import Foundation
import simd

/// CPU-side Cell SPU `spline.elf` + PPU `19×19` cloth ribbon + RSX `ffd_shader0..3.fpo` simulator.
///
/// Reconstructs the PlayStation 3 `lines.qrc.ori` (`LINE1.mnu`) gossamer silk wave pipeline:
/// 1. Evaluates the exact RSX FFD fragment shaders (`ffd_shader0..3.fpo` disassembled from `lines.qrc.ori` / `lines.qrc`)
///    over a `11×7×7` padded 3D uniform cubic B-spline lattice (`[-0.125, 1.125]` normalized coordinates, `8×4×4` spans).
/// 2. Advances a single `19×19` (`sheetCount = 1`) gossamer silk cloth control ribbon (`TENSION`, `DAMPING`,
///    `PERTURBATION`) whose cross-section folds over itself multiple times in 3D `(Y, Z)` space (overlapping S-pleats
///    that roll, twist, and cross over one another organically as waves propagate along `u` and `v`).
/// 3. Deforms all `19×19` control points through the 3D tricubic B-spline FFD lattice (`spline.elf [0x3c68..0x448c]`:
///    `32($82)->SCALE1`, `48($82)->SCALE1*SCALE2`, `64($82)->OFFSET`) with authentic vertical up-and-down travel
///    (`sin(0.25 * t)` global breath + `amp * sin(7.85 * u - 2.5 * t - 1.25)` cresting wave + `sin(t - 2π * w)` roll)
///    and transforms into RSX camera space (`ANG` axis-angle rotation + `POS` translation).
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
    private var targetCache: [SIMD3<Float>]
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
    private var clothPhase: Float = 2.2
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
        self.targetCache = Array(repeating: .zero, count: totalCtrl)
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

    /// Uniform cubic B-spline basis `B_0..3(f)` and analytical derivative `B'_0..3(f)` (`spline.elf [0x08a00..0x099f0]`).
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
        clothPhase = 2.2
        for r in 0..<ctrlRows {
            let v = Float(r) / Float(ctrlRows - 1)
            for c in 0..<ctrlCols {
                let u = Float(c) / Float(ctrlCols - 1)
                let idx = r * ctrlCols + c
                let pt = Self.targetClothPoint(u: u, v: v, tPhase: clothPhase)
                ctrlPos[idx] = pt
                targetCache[idx] = pt
                ctrlVel[idx] = .zero
            }
        }
        initialized = true
    }

    /// Multi-folded PS3 `lines.qrc.ori` (`LINE1.mnu`) gossamer silk ribbon manifold:
    /// - Rather than a flat `v`-monotonic strip, the cross-section `v ∈ [0, 1]` folds back over itself multiple times
    ///   in `(Y, Z)` space (accordion S-pleats + helical twist whose fold phase travels along `u` and `tPhase`),
    ///   so 3–4 translucent layers of the same single silk sheet overlap, roll through each other, and trade grazing
    ///   caustic rims just like the original PS3 XMB wave ("как будто в несколько раз сложена").
    /// - Preserves the sleek PS3 silhouette: wide left funnel bell, graceful throat crossover, sleek multi-layered
    ///   middle ribbon with zero balloon bulge, S-loop caustic fold on the right, and delicate upper veil.
    @inline(__always)
    private static func targetClothPoint(u: Float, v: Float, tPhase: Float) -> SIMD3<Float> {
        let uFunnel = max(u - 0.225, 0.0) / 0.095
        let leftFunnel = expf(-(uFunnel * uFunnel))

        let uThroat = (u - 0.378) / 0.085
        let throat = expf(-(uThroat * uThroat))

        let uMid = (u - 0.52) / 0.14
        let midPinch = expf(-(uMid * uMid))

        let rightTaper = max(u - 0.72, 0.0) / 0.28

        let sv = 2.0 * v - 1.0

        // Base ribbon span before multi-fold pleating
        let streamHalfH = 0.21 * (1.0 - 0.58 * throat - 0.16 * midPinch) - 0.04 * rightTaper
        let halfH = 1.55 * leftFunnel + (1.0 - leftFunnel) * streamHalfH

        // Multi-fold accordion S-curve across `v`: `sv` + non-monotonic harmonic foldback makes `Y(v)` and `Z(v)`
        // double back over themselves 3 times across the width of the ribbon, creating genuine overlapping 3D folds!
        let twistAngle = u * 4.4 - tPhase * 0.58 + 0.45 * sinf(tPhase * 0.23 + u * 2.6)
        let foldPhase1 = v * (.pi * 3.25) - twistAngle
        let foldPhase2 = v * (.pi * 5.20) + u * 6.8 - tPhase * 0.86
        let foldPhase3 = (v - 0.5) * (.pi * 2.15) + sinf(tPhase * 0.37 - u * 3.1) * 1.35

        let s1 = sinf(foldPhase1)
        let c1 = cosf(foldPhase1)
        let s2 = sinf(foldPhase2)
        let c2 = cosf(foldPhase2)
        let s3 = sinf(foldPhase3)
        let c3 = cosf(foldPhase3)

        // Envelope for multi-layered ribbon folding (strong across throat, center, and right; smooth into left bell)
        let foldEnv = (1.0 - 0.65 * leftFunnel) * (0.52 + 0.48 * (1.0 - 0.42 * throat))

        // Cross-sectional Y & Z with genuine overlapping S-folds (`dY/dv` changes sign multiple times -> folded silk!)
        let baseCrossY = halfH * (0.56 * sv + 0.44 * s3)
        let multiFoldY = foldEnv * (0.24 * s1 + 0.125 * c2)
        let leftFoldPhase = (v - 0.42) * .pi * 2.6 + (u - 0.20) * 10.5 + tPhase * 0.44
        let leftInnerFold = leftFunnel * 0.42 * sinf(leftFoldPhase)

        // Longitudinal spine curve + slow organic vertical wave undulation along `u`
        let uRise = max(u - 0.42, 0.0) / 0.48
        let uDip = (u - 0.54) / 0.13
        let spineTravel = 0.09 * sinf(u * 5.2 - tPhase * 0.52) + 0.06 * cosf(u * 2.7 + tPhase * 0.29)
        let spineBase = 0.24 * leftFunnel + 0.16 * (1.0 - leftFunnel) - 0.10 * expf(-(uDip * uDip))
        let spineY = spineBase + 0.76 * powf(min(uRise, 1.15), 1.30) + spineTravel * (1.0 - 0.55 * leftFunnel)

        // Upper gossamer veil & right S-loop foldover (`u ≈ 0.72`)
        let uVeil = max(u - 0.50, 0.0) / 0.50
        let vVeil = (v - 0.85) / 0.13
        let upperVeil = expf(-(vVeil * vVeil)) * powf(uVeil, 1.25) * (0.54 + 0.12 * sinf(tPhase * 0.33 + u * 3.0))

        let uSloop = (u - 0.72) / 0.105
        let sloop = expf(-(uSloop * uSloop))
        let loopPhase = (v - 0.46) * .pi * 2.65 - (u - 0.72) * 7.2 + tPhase * 0.62
        let loopS = sinf(loopPhase)
        let loopC = cosf(loopPhase - 0.35)

        // Slight tangential X foldback (`s1`, `loopS`) creates crisp diagonal crease lines where the ribbon folds over
        let px = u * 3.45 + 0.11 * foldEnv * s1 + 0.05 * foldEnv * s2 + 0.21 * sloop * loopS
        let pyA = spineY + baseCrossY + leftInnerFold + upperVeil
        let pyB = multiFoldY + sloop * 0.25 * loopC
        let py = pyA + pyB

        // Deep 3D Z-pleating in quadrature (`c1`, `s2`, `c3`) so folded layers genuinely pass in front of & behind each other
        let pzSlope = (0.72 - 0.34 * u) * v + 0.22 * u + 0.16 * c3 * (1.0 - 0.5 * leftFunnel)
        let pzLeft = leftFunnel * 0.32 * cosf(v * .pi * 2.2 - tPhase * 0.38)
        let pzFolds = foldEnv * (0.46 * c1 + 0.24 * s2) + sloop * 0.35 * loopS
        let pz = pzSlope + pzLeft + pzFolds

        return SIMD3<Float>(px, py, pz)
    }

    // MARK: - Exact RSX FFD Fragment Shaders (`lines.qrc.ori` & `lines.qrc` `ffd_shader0..3.fpo` Disassembly)

    /// Exact disassembled instructions from `/tmp/xmb_qrc_dump/ori/lib/moyou/ffd_shader0..3.fpo` + `mod/ffd_shader0.fpo`.
    /// Notice:
    /// - `ffd_shader1` (`LINE1.mnu` default `FFD SHADER:int:1`) has BOTH:
    ///   - Global vertical breathing `sin(0.25 * t)` (`[0x040..0x0e0]`) that moves the entire wave up and down!
    ///   - Traveling crest wave `amp * sin(7.85 * u - 2.5 * t - 1.25)` (`[0x130..0x270]`)
    ///   - Depth-coupled vertical/torsional roll `sin(t - 6.28 * w)` (`[0x350..0x390]`) across Z (`w`)!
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
            // Exact `ori/lib/moyou/ffd_shader0.fpo` (`[0x000..0x3d0]`):
            let tOff = t + 2400.0
            let envU = (0.5 - v) * (1.0 - exp2f(-u * 1.442695))
            let s1 = sinf(0.1 * tOff + 20.0)
            let s2 = sinf(0.1 * tOff)
            let d1 = u - 0.8333333 * (s1 + 0.2)
            let d2 = u - 0.8333333 * (s2 + 0.2)
            let g1 = exp2f(-14.42695 * d1 * d1)
            let g2 = exp2f(-72.13475 * d2 * d2)
            let waveMain = sinf(tOff * (1.0 - 0.8 * u) - 6.28 * u)
            let waveRipple = sinf(15.7 * u - 0.13 * tOff - 2.0)
            let dx = 1.31 * u * u + 0.2 * u
            let dy = waveRipple + envU * waveMain + (g2 - 0.15 * g1)
            let dz = 0.22 * sinf(1.2 * t - 12.56637 * u) * (1.0 - 0.8 * u)
            return SIMD3<Float>(dx, dy, dz)

        case 2:
            // Exact `ori/lib/moyou/ffd_shader2.fpo` (`[0x000..0x260]` — Music / energetic mode) + Z-swirl from `mod`:
            let expU = exp2f((u - 0.5) * 1.442695)
            let sig = ((expU - 1.0) / (expU + 1.0)) * 0.24 + 0.24
            let decay = exp2f(-0.0001442695 * max(t, 0.0))
            let amp = sig * (sinf(2.0 * t) + 3.0) * decay
            let dx = 1.3 * u * u + 0.2 * u
            let dy = amp * sinf(7.85 * u - 2.5 * t - 1.25) + 0.35 * sinf(0.32 * t)
            let dz = 0.28 * sinf(1.2 * t - 6.2831853 * w + param1 * 0.2) * (1.0 - 0.5 * u)
            return SIMD3<Float>(dx, dy, dz)

        case 3:
            // Exact `ori/lib/moyou/ffd_shader3.fpo` (`[0x000..0x270]`):
            let s1 = sinf(0.1 * t + 20.0)
            let s2 = sinf(0.1 * t)
            let d1 = u - s1
            let d2 = u - s2
            let g1 = exp2f(-14.42695 * d1 * d1)
            let g2 = exp2f(-72.13475 * d2 * d2)
            let envV = (0.5 - v) * (1.0 - exp2f(-u * 1.442695))
            let tHalf = 0.5 * t
            let phase = tHalf * (1.0 - 0.8 * u) - 6.2831853 * u
            let dx = 1.2 * u * u
            let dy = envV * sinf(phase) + (g2 - 0.15 * g1) + 0.32 * sinf(0.22 * t)
            let dz = 0.24 * cosf(phase + 3.1415927 * w)
            return SIMD3<Float>(dx, dy, dz)

        default:
            // Exact `ori/lib/moyou/ffd_shader1.fpo` (`[0x000..0x3e0]`, default `FFD SHADER:int:1` in `LINE1.mnu`)
            // + `mod/ffd_shader0.fpo` `[0x2b0]` Z-depth travel `(1 - 0.8*u)*sin(1.2*t - 12.566*u)`:
            let expU = exp2f((u - 0.5) * 1.442695)
            let sig = ((expU - 1.0) / (expU + 1.0)) * 0.24 + 0.24
            // Note: on PS3 `_Time` resets/transitions per preset; keep `decay = 1.0` for eternal live wallpaper motion
            let amp = sig * (sinf(2.0 * t) + 3.0)
            let du = u - 0.8333333 * (sinf(0.1 * t) + 0.2)
            let g2 = exp2f(-72.13475 * du * du)

            let dx = 1.3 * u * u + 0.2 * u - 0.15
            // Authentic 4-term `ffd_shader1.fpo` vertical motion:
            // 1) `amp * sin(7.85 * u - 2.5 * t - 1.25)`: primary cresting wave rolling along the screen
            // 2) `sin(0.25 * t)`: slow global vertical rise & fall across the screen ("двигаться вверх и вниз")
            // 3) `g2`: localized Gaussian swell drifting horizontally with `sin(0.1 * t)`
            // 4) `sin(t - 6.28 * w)`: Z-dependent vertical shear that twists front vs back folds in 3D!
            let dyWave = amp * sinf(7.85 * u - 2.5 * t - 1.25)
            let dyGlobal = sinf(0.25 * t)
            let dyDepthTwist = sinf(t - 6.28 * w)
            let dy = dyWave + dyGlobal + g2 + dyDepthTwist
            let dz = 0.24 * (1.0 - 0.65 * u) * sinf(1.15 * t - 9.424778 * u + 3.1415927 * v)
            return SIMD3<Float>(dx, dy, dz)
        }
    }

    /// Tricubic uniform B-spline evaluation over the `11 × 7 × 7` FFD lattice (`spline.elf [0x3c68..0x448c]`:
    /// `[8.0, 4.0, 4.0]` spans, `ix + 11 * (iy + 7 * iz)`).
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
        let speedFactor = max(params.timestep * 0.25, 0.20)
        clothPhase += clampedDt * 0.55 * speedFactor

        // 1. Update 3D FFD Lattice (`ffd_shader0..3.fpo`)
        let activeFFDMode = ffdModeOverride ?? params.ffdShader
        ffdTime += clampedDt * 0.42 * speedFactor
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
        // Precompute current target manifold once per frame (`361` points instead of `5×361`)
        for r in 0..<ctrlRows {
            let v = Float(r) / Float(ctrlRows - 1)
            let rowBase = r * ctrlCols
            for c in 0..<ctrlCols {
                let u = Float(c) / Float(ctrlCols - 1)
                targetCache[rowBase + c] = Self.targetClothPoint(u: u, v: v, tPhase: clothPhase)
            }
        }

        if clampedDt > 1e-6 {
            // Underdamped spring-cloth dynamics so ripples, fold rollovers, and audio/perturbation impulses
            // propagate fluidly across the `19×19` silk control mesh rather than snapping rigidly.
            let springK = 5.5 + params.tension * 6.0
            let neighborK: Float = 3.2 + params.tension * 2.0
            let rawDamp = min(max(params.damping * 120.0, 0.018), 0.12)
            let dampFactor = powf(1.0 - rawDamp, clampedDt * 60.0)
            let pertAmp = params.perturbation * 0.22

            for r in 0..<ctrlRows {
                let v = Float(r) / Float(ctrlRows - 1)
                let rowBase = r * ctrlCols
                for c in 0..<ctrlCols {
                    let u = Float(c) / Float(ctrlCols - 1)
                    let idx = rowBase + c

                    let target = targetCache[idx]
                    let cur = ctrlPos[idx]
                    var force: SIMD3<Float> = (target - cur) * springK

                    if c > 0 && c + 1 < ctrlCols {
                        let dL: SIMD3<Float> = ctrlPos[idx - 1] - targetCache[idx - 1]
                        let dR: SIMD3<Float> = ctrlPos[idx + 1] - targetCache[idx + 1]
                        let dCur: SIMD3<Float> = cur - target
                        let lapU: SIMD3<Float> = (dL + dR) - (dCur * 2.0)
                        force = force + lapU * neighborK
                    }
                    if r > 0 && r + 1 < ctrlRows {
                        let dD: SIMD3<Float> = ctrlPos[idx - ctrlCols] - targetCache[idx - ctrlCols]
                        let dU: SIMD3<Float> = ctrlPos[idx + ctrlCols] - targetCache[idx + ctrlCols]
                        let dCur: SIMD3<Float> = cur - target
                        let lapV: SIMD3<Float> = (dD + dU) - (dCur * 2.0)
                        force = force + lapV * neighborK
                    }

                    if pertAmp > 1e-5 {
                        // Traveling 3D wave packet (`Y` crest + `Z` fold billow) driven by `LINE1.mnu PERTURBATION`
                        let p1 = clothPhase * 2.1 - u * 8.5 + v * 4.2
                        let p2 = clothPhase * 1.55 + u * 5.4 - v * 6.8
                        let pWaveX = sinf(p2) * pertAmp * 0.18
                        let pWaveY = (sinf(p1) + 0.55 * cosf(p2 * 0.7)) * pertAmp
                        let pWaveZ = (cosf(p1) + 0.60 * sinf(p2)) * pertAmp * 0.95
                        force = force + SIMD3<Float>(pWaveX, pWaveY, pWaveZ)
                    }

                    let nextVel: SIMD3<Float> = (ctrlVel[idx] + force * clampedDt) * dampFactor
                    ctrlVel[idx] = nextVel
                    ctrlPos[idx] = cur + nextVel * clampedDt
                }
            }
        }

        // 3. Transform Control Points via 3D FFD Lattice + `LINE1.mnu` Camera (`ANG`, `ANG ROT`, `POS`)
        // Note: In v5, `ffdYEnv = 0.10..0.34` artificially pinned vertical FFD motion to ~20%.
        // In `spline.elf [0x4460]`, FFD Y displacement acts across the whole ribbon! Because `ffd_shader1` has a
        // positive DC mean (`g2 + amp * sin(...) ≈ +0.42` in normalized FFD units), we subtract that static DC bias
        // (`0.38`) while keeping strong dynamic vertical excursion (`0.68`) so the wave stays centered on average
        // yet genuinely rises, falls, crests, and rolls up and down across the screen!
        let s1 = simd_max(params.ffdScale1, SIMD3<Float>(repeating: 1e-3))
        let effScale2: SIMD3<Float> = s1 * params.ffdScale2
        let offset = params.ffdOffset

        let axisLen = simd_length(params.angAxis)
        let rotAxis: SIMD3<Float> = axisLen > 1e-5 ? (params.angAxis / axisLen) : SIMD3<Float>(-1, 0, 0)
        let rotRad = params.angRotDegrees * (.pi / 180.0)
        let rotQuat = simd_quatf(angle: rotRad, axis: rotAxis)
        let rotMat = simd_matrix3x3(rotQuat)

        let camTrans = SIMD3<Float>(params.pos.x, params.pos.y - 0.24, params.pos.z)

        let totalCtrl = sheetCount * ctrlCols * ctrlRows
        for idx in 0..<totalCtrl {
            let p = ctrlPos[idx]
            let norm: SIMD3<Float> = (p - offset) / s1
            let rawDisp = sampleFFDLattice(norm)

            // Smooth left-bell anchor (`0.42` at extreme left edge -> `0.72` across center & right) with zero rigid Y lock:
            // allows the entire wave to breathe vertically (`sin(0.25*t)`), crest (`sin(7.85*u - 2.5*t)`), and twist in Z!
            let uRamp = min(max((norm.x - 0.12) / 0.42, 0.0), 1.0)
            let ffdYGain: Float = 0.42 + 0.30 * uRamp
            let centeredDispY = (rawDisp.y - 0.36) * ffdYGain
            let disp = SIMD3<Float>(rawDisp.x, centeredDispY, rawDisp.z)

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
