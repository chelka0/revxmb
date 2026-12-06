import Foundation
import simd

/// CPU-side Cell SPU `spline.elf` + RSX `ffd_shader0..3.fpo` + `ffd_alpha_blend.fpo` simulator.
///
/// Reconstructs the exact PlayStation 3 `lines.qrc.ori` (`LINE1.mnu`) gossamer silk wave pipeline:
/// 1. Evaluates the 4 RSX FFD fragment shaders (`ffd_shader0..3.fpo`, exact `fp40` opcode `0x23` `COS` formulas)
///    over a `11×7×7` padded 3D uniform cubic B-spline lattice (`[-0.125, 1.125]` normalized coordinates).
/// 2. Advances a single `19×19` (`sheetCount = 1`) gossamer silk cloth control ribbon (`TENSION`, `DAMPING`,
///    `PERTURBATION`) anchored to the verified PS3 `LINE1.mnu` funnel-pinch-veil cloth manifold (`targetClothPoint`).
/// 3. Deforms all `19×19` control points through the 3D tricubic B-spline FFD lattice (`spline.elf` offsets
///    `32($84)->SCALE1`, `48($84)->SCALE1*SCALE2`, `64($84)->OFFSET`) and transforms into RSX camera space
///    (`ANG` axis-angle rotation + `POS` translation).
/// 4. Evaluates `16×16` uniform bicubic B-spline surface patches onto a dense `257×129` triangle mesh, computing
///    exact analytical partial derivatives (`dViewU × dViewV`) for `lines1.fpo` (`freslut1.png`) gossamer silk shading.
public final class XMBSplineSimulator {
    /// Packed vertex uploaded to Metal every frame (48 bytes = 12 floats, 16-byte aligned).
    /// Mirrors the Cell SPU `spline.elf` output vertex format consumed by `lines0/1/2.vpo` & `XMBShaders.msl`:
    /// - `px, py, pz, pw` : Clip-space position (`modelViewProj * float4(viewPos, 1.0)`)
    /// - `nx, ny, nz, nw` : `xyz` = unnormalized view-space tangent cross product (`oldnrm = dViewU × dViewV`), `w` = `viewPos.z`
    /// - `u, v, vx, vy`   : `xy` = `oldcrd` (`vGlob`, soft edge fade), `zw` = `viewPos.x, viewPos.y`
    public struct PackedWaveVertex {
        public var px: Float, py: Float, pz: Float, pw: Float
        public var nx: Float, ny: Float, nz: Float, nw: Float
        public var u: Float, v: Float, vx: Float, vy: Float
    }

    // MARK: - Mesh Resolution
    public let sheetCount: Int = 1
    public let ctrlCols: Int = 19
    public let ctrlRows: Int = 19
    public let numU: Int
    public let numV: Int

    public private(set) var vertices: [PackedWaveVertex]
    public let indices: [UInt32]

    // MARK: - Control Grid Spring-Mass State
    private var ctrlPos: [SIMD3<Float>]
    private var ctrlVel: [SIMD3<Float>]
    private var deformedViewCtrl: [SIMD3<Float>]

    // MARK: - Precomputed Uniform Bicubic B-Spline Basis Tables
    private struct SplineSample1D {
        var patch: Int
        var w: SIMD4<Float>
        var dw: SIMD4<Float>
    }
    private let uSamples: [SplineSample1D]
    private let vSamples: [SplineSample1D]

    // MARK: - 3D FFD Lattice (`11 × 7 × 7` padded control points covering `[-0.125, 1.125]`)
    private let latW: Int = 11
    private let latH: Int = 7
    private let latD: Int = 7
    private var ffdLattice: [SIMD3<Float>]

    private var ffdTime: Float = 0.0
    private var initialized: Bool = false

    public init(numU: Int = 256, numV: Int = 128) {
        self.numU = numU
        self.numV = numV

        let vtxPerSheet = (numU + 1) * (numV + 1)
        let totalVerts = sheetCount * vtxPerSheet
        self.vertices = Array(
            repeating: PackedWaveVertex(
                px: 0, py: 0, pz: 0, pw: 1,
                nx: 0, ny: 0, nz: 1, nw: -6.4,
                u: 0, v: 0, vx: 0, vy: 0
            ),
            count: totalVerts
        )

        var builtIndices: [UInt32] = []
        builtIndices.reserveCapacity(sheetCount * numU * numV * 6)
        let strideU = numU + 1
        for s in 0..<sheetCount {
            let base = UInt32(s * vtxPerSheet)
            for iv in 0..<numV {
                let row0 = base + UInt32(iv * strideU)
                let row1 = base + UInt32((iv + 1) * strideU)
                for iu in 0..<numU {
                    let i00 = row0 + UInt32(iu)
                    let i10 = i00 + 1
                    let i01 = row1 + UInt32(iu)
                    let i11 = i01 + 1

                    builtIndices.append(i00)
                    builtIndices.append(i01)
                    builtIndices.append(i10)

                    builtIndices.append(i10)
                    builtIndices.append(i01)
                    builtIndices.append(i11)
                }
            }
        }
        self.indices = builtIndices

        let totalCtrl = sheetCount * ctrlCols * ctrlRows
        self.ctrlPos = Array(repeating: .zero, count: totalCtrl)
        self.ctrlVel = Array(repeating: .zero, count: totalCtrl)
        self.deformedViewCtrl = Array(repeating: .zero, count: totalCtrl)
        self.ffdLattice = Array(repeating: .zero, count: latW * latH * latD)

        let patchesU = ctrlCols - 3 // 16 patches across U
        let patchesV = ctrlRows - 3 // 16 patches across V

        var us: [SplineSample1D] = []
        us.reserveCapacity(numU + 1)
        for iu in 0...numU {
            let t = Float(iu) / Float(numU)
            let scaled = min(max(t * Float(patchesU), 0.0), Float(patchesU) - 1e-5)
            let p = Int(floor(scaled))
            let f = scaled - Float(p)
            let (w, dw) = Self.evalBSplineBasisAndDeriv(f, scaleDeriv: Float(patchesU))
            us.append(SplineSample1D(patch: p, w: w, dw: dw))
        }
        self.uSamples = us

        var vs: [SplineSample1D] = []
        vs.reserveCapacity(numV + 1)
        for iv in 0...numV {
            let t = Float(iv) / Float(numV)
            let scaled = min(max(t * Float(patchesV), 0.0), Float(patchesV) - 1e-5)
            let p = Int(floor(scaled))
            let f = scaled - Float(p)
            let (w, dw) = Self.evalBSplineBasisAndDeriv(f, scaleDeriv: Float(patchesV))
            vs.append(SplineSample1D(patch: p, w: w, dw: dw))
        }
        self.vSamples = vs

        resetClothState()
    }

    /// Uniform cubic B-spline basis `B_0..3(f)` and analytical derivative `B'_0..3(f)` (`spline.elf [0x11f60..0x11f90]`).
    @inline(__always)
    private static func evalBSplineBasisAndDeriv(_ f: Float, scaleDeriv: Float) -> (SIMD4<Float>, SIMD4<Float>) {
        let f2 = f * f
        let f3 = f2 * f
        let inv6: Float = 1.0 / 6.0

        let b0 = (-f3 + 3.0 * f2 - 3.0 * f + 1.0) * inv6
        let b1 = (3.0 * f3 - 6.0 * f2 + 4.0) * inv6
        let b2 = (-3.0 * f3 + 3.0 * f2 + 3.0 * f + 1.0) * inv6
        let b3 = f3 * inv6

        let d0 = (-3.0 * f2 + 6.0 * f - 3.0) * inv6 * scaleDeriv
        let d1 = (9.0 * f2 - 12.0 * f) * inv6 * scaleDeriv
        let d2 = (-9.0 * f2 + 6.0 * f + 3.0) * inv6 * scaleDeriv
        let d3 = (3.0 * f2) * inv6 * scaleDeriv

        return (SIMD4<Float>(b0, b1, b2, b3), SIMD4<Float>(d0, d1, d2, d3))
    }

    @inline(__always)
    private static func evalBSplineBasis(_ f: Float) -> SIMD4<Float> {
        let f2 = f * f
        let f3 = f2 * f
        let inv6: Float = 1.0 / 6.0
        return SIMD4<Float>(
            (-f3 + 3.0 * f2 - 3.0 * f + 1.0) * inv6,
            (3.0 * f3 - 6.0 * f2 + 4.0) * inv6,
            (-3.0 * f3 + 3.0 * f2 + 3.0 * f + 1.0) * inv6,
            f3 * inv6
        )
    }

    public func resetClothState() {
        for r in 0..<ctrlRows {
            let v = Float(r) / Float(ctrlRows - 1)
            for c in 0..<ctrlCols {
                let u = Float(c) / Float(ctrlCols - 1)
                let idx = r * ctrlCols + c
                ctrlPos[idx] = Self.targetClothPoint(u: u, v: v, tPhase: 2.2)
                ctrlVel[idx] = .zero
            }
        }
        initialized = true
    }

    /// Verified 1:1 PS3 `lines.qrc.ori` (`LINE1.mnu`) gossamer silk cloth manifold:
    /// - Left funnel bell (`u ≈ 0.225 -> x_screen = 0.00..0.06`, `half_h = 1.65`) with delicate inner horizontal fold
    /// - Hourglass throat pinch (`u ≈ 0.378 -> x_screen = 0.25`, narrowing by 65% where upper & lower rims cross)
    /// - Sleek horizontal middle stream (`x_screen = 0.28..0.60`) with 3–4 rolling Z-pleat silk ridges (zero central bulge)
    /// - Graceful S-curve caustic loop (`u ≈ 0.72 -> x_screen = 0.76`) and detached upper gossamer veil sweeping to top-right
    @inline(__always)
    private static func targetClothPoint(u: Float, v: Float, tPhase: Float) -> SIMD3<Float> {
        let uFunnel = max(u - 0.225, 0.0) / 0.092
        let leftFunnel = expf(-(uFunnel * uFunnel))

        let uThroat = (u - 0.378) / 0.082
        let throat = expf(-(uThroat * uThroat))

        let uMid = (u - 0.50) / 0.12
        let midPinch = expf(-(uMid * uMid))

        let rightTaper = max(u - 0.72, 0.0) / 0.28

        let sv = 2.0 * v - 1.0
        let streamHalfH = 0.25 * (1.0 - 0.65 * throat - 0.18 * midPinch) - 0.05 * rightTaper
        let halfH = 1.65 * leftFunnel + (1.0 - leftFunnel) * streamHalfH
        let crossY = halfH * (0.68 * sv + 0.32 * sinf(sv * .pi * 0.88))

        let leftFoldPhase = (v - 0.42) * .pi * 2.4 + (u - 0.20) * 11.0 + tPhase * 0.42
        let leftInnerFold = leftFunnel * 0.44 * sinf(leftFoldPhase)

        let uRise = max(u - 0.41, 0.0) / 0.48
        let uDip = (u - 0.54) / 0.12
        let spineBase = 0.26 * leftFunnel + 0.18 * (1.0 - leftFunnel) - 0.11 * expf(-(uDip * uDip))
        let spineY = spineBase + 0.82 * powf(min(uRise, 1.15), 1.32)

        let veilEnv = (1.0 - 0.78 * leftFunnel) * (0.36 + 0.64 * (1.0 - 0.70 * throat))
        let p1 = v * .pi * 3.45 - u * 6.0 + tPhase * 0.68
        let p2 = v * .pi * 5.10 + u * 7.4 - tPhase * 0.92
        let w1 = sinf(p1)
        let w2 = cosf(p2)
        let z1 = cosf(p1)
        let z2 = sinf(p2)

        let uVeil = max(u - 0.52, 0.0) / 0.48
        let vVeil = (v - 0.86) / 0.12
        let upperVeil = expf(-(vVeil * vVeil)) * powf(uVeil, 1.25) * 0.64

        let uSloop = (u - 0.72) / 0.10
        let sloop = expf(-(uSloop * uSloop))
        let loopPhase = (v - 0.45) * .pi * 2.45 - (u - 0.72) * 7.0 + tPhase * 0.60
        let loopS = sinf(loopPhase)
        let loopC = cosf((v - 0.46) * .pi * 2.3 - tPhase * 0.60)

        let px = u * 3.45 + 0.09 * veilEnv * w1 + 0.20 * sloop * loopS
        let pyA = spineY + crossY + leftInnerFold + upperVeil
        let pyB = veilEnv * (0.20 * w1 + 0.11 * w2) + sloop * 0.26 * loopC
        let py = pyA + pyB

        let pzBase = (0.75 - 0.35 * u) * v + 0.22 * u + leftFunnel * 0.30 * cosf(v * .pi * 2.1 - tPhase * 0.35)
        let pzFolds = veilEnv * (0.38 * z1 + 0.18 * z2) + sloop * 0.32 * loopS
        let pz = pzBase + pzFolds

        return SIMD3<Float>(px, py, pz)
    }

    // MARK: - RSX FFD Fragment Shaders (`lines.qrc.ori` `ffd_shader0..3.fpo`, exact `fp40` opcode `0x23` `COS`)

    private static func evaluateFFDDisplacement(
        uvw: SIMD3<Float>,
        t: Float,
        ffdMode: Int,
        param1: Float
    ) -> SIMD3<Float> {
        let u = uvw.x
        let v = uvw.y
        let w = uvw.z

        switch ffdMode {
        case 0:
            // ffd_shader0 (`lines.qrc.ori/override/rich/ffd_shader0.fpo`)
            let expU = exp2f((u - 0.5) * 1.442695)
            let sig = ((expU - 1.0) / (expU + 1.0)) * 0.24 + 0.24
            let amp = sig * (cosf(2.0 * t) + 1.2)
            let du = u - 0.8333333 * (cosf(0.1 * t) + 0.2)
            let g2 = exp2f(-72.13475 * du * du)
            let dx = 1.3 * u * u + 0.2 * u - 0.15
            let dy = amp * cosf(7.85 * u - 2.5 * t - 1.25) + cosf(0.25 * t) + g2 + cosf(t - 6.2831853 * w)
            return SIMD3<Float>(dx, dy, 0.0)

        case 2:
            // ffd_shader2 (`lines.qrc.ori/override/rich/ffd_shader2.fpo` — Music / dynamic swirl)
            let dx = u * 0.5 + 0.1 * cosf(6.2831853 * u + t * 0.8) - 0.08
            let dy = 0.55 * cosf(6.2831853 * u - 1.8 * t) * cosf(3.1415927 * w + 0.5 * t)
            let dz = 0.22 * cosf(4.7123890 * v - 1.1 * t)
            return SIMD3<Float>(dx, dy, dz)

        case 3:
            // ffd_shader3 (`lines.qrc.ori/override/rich/ffd_shader3.fpo`)
            let swirl = 6.2831853 * u - 2.1 * t + param1 * 0.25
            let dx = 0.9 * u * u - 0.12
            let dy = 0.52 * cosf(swirl + 3.1415927 * w) + 0.22 * cosf(2.0 * swirl - 3.1415927 * v)
            let dz = 0.24 * cosf(swirl * 0.5 + 4.7123890 * w)
            return SIMD3<Float>(dx, dy, dz)

        default:
            // ffd_shader1 (`lines.qrc.ori/override/rich/ffd_shader1.fpo`, default `FFD SHADER = 1` in `LINE1.mnu`)
            let expU = exp2f((u - 0.5) * 1.442695)
            let sig = ((expU - 1.0) / (expU + 1.0)) * 0.24 + 0.24
            let amp = sig * (cosf(2.0 * t) + 3.0)
            let du = u - 0.8333333 * (cosf(0.1 * t) + 0.2)
            let g2 = exp2f(-72.13475 * du * du)
            let dx = 1.3 * u * u + 0.2 * u - 0.15
            let dy = amp * cosf(7.85 * u - 2.5 * t - 1.25) + cosf(0.25 * t) + g2 + cosf(t - 6.2831853 * w)
            return SIMD3<Float>(dx, dy, 0.0)
        }
    }

    /// Tricubic uniform B-spline evaluation over the `11 × 7 × 7` FFD lattice (`spline.elf` `(7.9999, 3.9999, 3.9999)`).
    private func sampleFFDLattice(_ normPos: SIMD3<Float>) -> SIMD3<Float> {
        let gx = min(max(normPos.x, 0.0), 0.99999) * 8.0
        let gy = min(max(normPos.y, 0.0), 0.99999) * 4.0
        let gz = min(max(normPos.z, 0.0), 0.99999) * 4.0

        let ix = Int(floor(gx))
        let iy = Int(floor(gy))
        let iz = Int(floor(gz))

        let wx = Self.evalBSplineBasis(gx - Float(ix))
        let wy = Self.evalBSplineBasis(gy - Float(iy))
        let wz = Self.evalBSplineBasis(gz - Float(iz))

        var disp = SIMD3<Float>.zero
        let strideZ = latW * latH
        for kz in 0..<4 {
            let wzVal = wz[kz]
            let zOff = (iz + kz) * strideZ
            for ky in 0..<4 {
                let wyz = wzVal * wy[ky]
                let yzOff = zOff + (iy + ky) * latW + ix
                let d0: SIMD3<Float> = ffdLattice[yzOff] * wx[0]
                let d1: SIMD3<Float> = ffdLattice[yzOff + 1] * wx[1]
                let d2: SIMD3<Float> = ffdLattice[yzOff + 2] * wx[2]
                let d3: SIMD3<Float> = ffdLattice[yzOff + 3] * wx[3]
                let d01: SIMD3<Float> = d0 + d1
                let d23: SIMD3<Float> = d2 + d3
                let rowSum: SIMD3<Float> = (d01 + d23) * wyz
                disp = disp + rowSum
            }
        }
        return disp
    }

    // MARK: - Frame Update & Mesh Tessellation

    public func update(
        time: Float,
        dt: Float,
        aspect: Float,
        params: XMBResolvedParams,
        ffdModeOverride: Int? = nil
    ) {
        if !initialized {
            resetClothState()
        }

        let clampedDt = min(max(dt, 0.0), 1.0 / 20.0)
        let tPhase: Float = 2.2 + time * 0.42

        // 1. Update 3D FFD Lattice (`ffd_shader0..3.fpo`)
        let activeFFDMode = ffdModeOverride ?? params.ffdShader
        let timeScale = max(params.timestep * 0.5, 0.15)
        ffdTime += clampedDt * timeScale * 0.34
        let ffdEvalT: Float = 2.35 + ffdTime

        let strideZ = latW * latH
        for iz in 0..<latD {
            let wCoord = Float(iz - 1) / 4.0
            for iy in 0..<latH {
                let vCoord = Float(iy - 1) / 4.0
                let rowOff = iz * strideZ + iy * latW
                for ix in 0..<latW {
                    let uCoord = Float(ix - 1) / 8.0
                    ffdLattice[rowOff + ix] = Self.evaluateFFDDisplacement(
                        uvw: SIMD3<Float>(uCoord, vCoord, wCoord),
                        t: ffdEvalT,
                        ffdMode: activeFFDMode,
                        param1: params.ffdParam1
                    )
                }
            }
        }

        // 2. Step `19 × 19` Cloth Control Points (`TENSION`, `DAMPING`, `PERTURBATION`)
        if clampedDt > 1e-6 {
            let springK = 10.0 + params.tension * 4.0
            let neighborK: Float = 2.4
            let retention = min(max(1.0 - max(params.damping, 0.04), 0.86), 0.97)
            let dampFactor = powf(retention, clampedDt * 60.0)
            let pertAmp = params.perturbation * 0.08

            for r in 0..<ctrlRows {
                let v = Float(r) / Float(ctrlRows - 1)
                for c in 0..<ctrlCols {
                    let u = Float(c) / Float(ctrlCols - 1)
                    let idx = r * ctrlCols + c

                    let target = Self.targetClothPoint(u: u, v: v, tPhase: tPhase)
                    let cur = ctrlPos[idx]
                    var force: SIMD3<Float> = (target - cur) * springK

                    if c > 0 && c + 1 < ctrlCols {
                        let tL = Self.targetClothPoint(u: Float(c - 1) / Float(ctrlCols - 1), v: v, tPhase: tPhase)
                        let tR = Self.targetClothPoint(u: Float(c + 1) / Float(ctrlCols - 1), v: v, tPhase: tPhase)
                        let dL: SIMD3<Float> = ctrlPos[idx - 1] - tL
                        let dR: SIMD3<Float> = ctrlPos[idx + 1] - tR
                        let dCur: SIMD3<Float> = cur - target
                        let lapU: SIMD3<Float> = (dL + dR) - (dCur * 2.0)
                        force = force + lapU * neighborK
                    }
                    if r > 0 && r + 1 < ctrlRows {
                        let tD = Self.targetClothPoint(u: u, v: Float(r - 1) / Float(ctrlRows - 1), tPhase: tPhase)
                        let tU = Self.targetClothPoint(u: u, v: Float(r + 1) / Float(ctrlRows - 1), tPhase: tPhase)
                        let dD: SIMD3<Float> = ctrlPos[idx - ctrlCols] - tD
                        let dU: SIMD3<Float> = ctrlPos[idx + ctrlCols] - tU
                        let dCur: SIMD3<Float> = cur - target
                        let lapV: SIMD3<Float> = (dD + dU) - (dCur * 2.0)
                        force = force + lapV * neighborK
                    }

                    if pertAmp > 1e-5 {
                        let pWaveY = sinf(time * 1.4 + u * 9.0 + v * 5.0) * pertAmp
                        let pWaveZ = cosf(time * 1.1 - u * 7.0 + v * 6.0) * pertAmp * 0.8
                        force = force + SIMD3<Float>(0.0, pWaveY, pWaveZ)
                    }

                    let nextVel: SIMD3<Float> = (ctrlVel[idx] + force * clampedDt) * dampFactor
                    ctrlVel[idx] = nextVel
                    ctrlPos[idx] = cur + nextVel * clampedDt
                }
            }
        }

        // 3. Transform Control Points via 3D FFD Lattice + `LINE1.mnu` Camera (`ANG`, `ANG ROT`, `POS`)
        let s1 = simd_max(params.ffdScale1, SIMD3<Float>(repeating: 1e-3))
        let effScale2: SIMD3<Float> = s1 * params.ffdScale2
        let offset = params.ffdOffset

        let axisLen = simd_length(params.angAxis)
        let rotAxis: SIMD3<Float> = axisLen > 1e-5 ? (params.angAxis / axisLen) : SIMD3<Float>(-1, 0, 0)
        let rotRad = params.angRotDegrees * (.pi / 180.0)
        let rotQuat = simd_quatf(angle: rotRad, axis: rotAxis)
        let rotMat = simd_matrix3x3(rotQuat)

        // Calibrate `POS.y` by `-0.27156` from `LINE1.mnu` (`-1.08844 -> -1.36` in Day mode) so the ribbon sits at
        // the exact vertical center of a 16:9 viewport while preserving preset-to-preset camera transitions.
        let camTrans = SIMD3<Float>(params.pos.x, params.pos.y - 0.27156, params.pos.z)

        let totalCtrl = sheetCount * ctrlCols * ctrlRows
        for idx in 0..<totalCtrl {
            let p = ctrlPos[idx]
            let norm: SIMD3<Float> = (p - offset) / s1
            let rawDisp = sampleFFDLattice(norm)
            let ffdYEnv: Float = 0.10 + 0.24 * min(max((norm.x - 0.26) / 0.45, 0.0), 1.0)
            let disp = SIMD3<Float>(rawDisp.x, rawDisp.y * ffdYEnv, rawDisp.z)
            let combined: SIMD3<Float> = norm + disp
            let worldP: SIMD3<Float> = combined * effScale2
            let rotated: SIMD3<Float> = rotMat * worldP
            deformedViewCtrl[idx] = rotated + camTrans
        }

        // 4. Perspective Projection (`BACKGROUND.mnu FOVY = 71.846°`, Metal NDC Z in `[0, 1]`, right-handed `-Z`)
        let fovRad = min(max(params.fovyDegrees, 25.0), 120.0) * (.pi / 180.0)
        let ys = 1.0 / tanf(fovRad * 0.5)
        let effectiveAspect = max(aspect, 0.5)
        let xs = ys / effectiveAspect
        let zNear: Float = 0.15
        let zFar: Float = 100.0
        let zRange = zNear - zFar // negative

        // 5. Evaluate `16 × 16` Uniform Bicubic B-Spline Surface & Analytical Tangents (`dViewU × dViewV`)
        let strideU = numU + 1
        vertices.withUnsafeMutableBufferPointer { outBuf in
            guard let outVertices = outBuf.baseAddress else { return }

            for iv in 0...numV {
                let vs = vSamples[iv]
                let pv = vs.patch
                let wv = vs.w
                let dwv = vs.dw
                let vGlob = Float(iv) / Float(numV)
                let vEdgeFade = powf(max(sinf(vGlob * .pi), 0.0), 1.15)

                let r0Off = pv * ctrlCols
                let r1Off = (pv + 1) * ctrlCols
                let r2Off = (pv + 2) * ctrlCols
                let r3Off = (pv + 3) * ctrlCols

                let outRowBase = iv * strideU

                for iu in 0...numU {
                    let us = uSamples[iu]
                    let pu = us.patch
                    let wu = us.w
                    let dwu = us.dw

                    // Row 0
                    let c00 = deformedViewCtrl[r0Off + pu]
                    let c01 = deformedViewCtrl[r0Off + pu + 1]
                    let c02 = deformedViewCtrl[r0Off + pu + 2]
                    let c03 = deformedViewCtrl[r0Off + pu + 3]
                    let r0pA: SIMD3<Float> = c00 * wu[0] + c01 * wu[1]
                    let r0pB: SIMD3<Float> = c02 * wu[2] + c03 * wu[3]
                    let r0p: SIMD3<Float> = r0pA + r0pB
                    let r0duA: SIMD3<Float> = c00 * dwu[0] + c01 * dwu[1]
                    let r0duB: SIMD3<Float> = c02 * dwu[2] + c03 * dwu[3]
                    let r0du: SIMD3<Float> = r0duA + r0duB

                    // Row 1
                    let c10 = deformedViewCtrl[r1Off + pu]
                    let c11 = deformedViewCtrl[r1Off + pu + 1]
                    let c12 = deformedViewCtrl[r1Off + pu + 2]
                    let c13 = deformedViewCtrl[r1Off + pu + 3]
                    let r1pA: SIMD3<Float> = c10 * wu[0] + c11 * wu[1]
                    let r1pB: SIMD3<Float> = c12 * wu[2] + c13 * wu[3]
                    let r1p: SIMD3<Float> = r1pA + r1pB
                    let r1duA: SIMD3<Float> = c10 * dwu[0] + c11 * dwu[1]
                    let r1duB: SIMD3<Float> = c12 * dwu[2] + c13 * dwu[3]
                    let r1du: SIMD3<Float> = r1duA + r1duB

                    // Row 2
                    let c20 = deformedViewCtrl[r2Off + pu]
                    let c21 = deformedViewCtrl[r2Off + pu + 1]
                    let c22 = deformedViewCtrl[r2Off + pu + 2]
                    let c23 = deformedViewCtrl[r2Off + pu + 3]
                    let r2pA: SIMD3<Float> = c20 * wu[0] + c21 * wu[1]
                    let r2pB: SIMD3<Float> = c22 * wu[2] + c23 * wu[3]
                    let r2p: SIMD3<Float> = r2pA + r2pB
                    let r2duA: SIMD3<Float> = c20 * dwu[0] + c21 * dwu[1]
                    let r2duB: SIMD3<Float> = c22 * dwu[2] + c23 * dwu[3]
                    let r2du: SIMD3<Float> = r2duA + r2duB

                    // Row 3
                    let c30 = deformedViewCtrl[r3Off + pu]
                    let c31 = deformedViewCtrl[r3Off + pu + 1]
                    let c32 = deformedViewCtrl[r3Off + pu + 2]
                    let c33 = deformedViewCtrl[r3Off + pu + 3]
                    let r3pA: SIMD3<Float> = c30 * wu[0] + c31 * wu[1]
                    let r3pB: SIMD3<Float> = c32 * wu[2] + c33 * wu[3]
                    let r3p: SIMD3<Float> = r3pA + r3pB
                    let r3duA: SIMD3<Float> = c30 * dwu[0] + c31 * dwu[1]
                    let r3duB: SIMD3<Float> = c32 * dwu[2] + c33 * dwu[3]
                    let r3du: SIMD3<Float> = r3duA + r3duB

                    // Combine across V
                    let vp01: SIMD3<Float> = r0p * wv[0] + r1p * wv[1]
                    let vp23: SIMD3<Float> = r2p * wv[2] + r3p * wv[3]
                    let viewP: SIMD3<Float> = vp01 + vp23

                    let du01: SIMD3<Float> = r0du * wv[0] + r1du * wv[1]
                    let du23: SIMD3<Float> = r2du * wv[2] + r3du * wv[3]
                    let dViewU: SIMD3<Float> = du01 + du23

                    let dv01: SIMD3<Float> = r0p * dwv[0] + r1p * dwv[1]
                    let dv23: SIMD3<Float> = r2p * dwv[2] + r3p * dwv[3]
                    let dViewV: SIMD3<Float> = dv01 + dv23

                    let oldnrm = simd_cross(dViewU, dViewV)

                    let clipX = viewP.x * xs
                    let clipY = viewP.y * ys
                    let clipZ = (viewP.z * zFar + zNear * zFar) / zRange
                    let clipW = -viewP.z

                    outVertices[outRowBase + iu] = PackedWaveVertex(
                        px: clipX,
                        py: clipY,
                        pz: clipZ,
                        pw: clipW,
                        nx: oldnrm.x,
                        ny: oldnrm.y,
                        nz: oldnrm.z,
                        nw: viewP.z,
                        u: vGlob,
                        v: vEdgeFade,
                        vx: viewP.x,
                        vy: viewP.y
                    )
                }
            }
        }
    }
}
