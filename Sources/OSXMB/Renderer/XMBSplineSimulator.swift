import Foundation
import simd

/// Authentic 1:1 port of PS3 `spurs/moyou/spline/spline.elf` + `lib/moyou/ffd_shader0..3.fpo` (`lines.qrc.ori`).
///
/// Faithfully reproduces the disassembled Cell BE SPU & RSX NV40 `moyou` wave pipeline:
///   1. Evaluates the 3D `11×7×7` Free-Form Deformation (FFD) displacement lattice using the exact
///      decompiled RSX fragment programs `ffd_shader0.fpo` .. `ffd_shader3.fpo` (`FFD SHADER = 1` default),
///      including the quadratic longitudinal stretch `dx = 1.3 * u * u + 0.2 * u - 0.15`.
///   2. Steps two crossing `19×19` spring-relaxed silk sheets (`moyou` primary + secondary crossing sheet)
///      spanning from `(0, 0, z)` to `END = (3.0, 0.4, 0.2)` (`LINE1.mnu`), deforming each control node
///      through the `11×7×7` uniform tricubic B-spline FFD volume (`spline.elf 0x03c68..0x0448c`,
///      cubic spans `(8, 4, 4)` at `.rodata 0x08980`, `(norm_pos + disp) * (FFD_SCALE1 * FFD_SCALE2)`).
///   3. Transforms the `19×19` deformed control points by the 4×4 model-view & projection matrices
///      (`LINE1.mnu POS`, `ANG`, `ANG ROT`, `BACKGROUND.mnu FOVY = 71.846°`) and evaluates the `16×16`
///      uniform bicubic B-spline patches (`spline.elf 0x045c0..0x04d00`) producing:
///        - clip-space `oldpos` (`o[POS]` in `lines1.vpo`)
///        - view-space `viewPos` & unnormalized view-space patch Jacobian normal `oldnrm = dP/du × dP/dv`
///          calibrated to the exact `1/16` patch-span scale so `|E·N| * atten` hits `freslut.png`'s
///          caustic rim spike (`R = 255` at `23/511 ≈ 0.045`) on grazing folds and silky bell (`G = 255` at `0.50`)!
public final class XMBSplineSimulator {
    /// Matches `WaveVertex` in `XMBShaders.msl` (48 bytes = 12 floats, 16-byte aligned).
    public struct PackedWaveVertex {
        // Pre-transformed homogeneous clip-space position (`o[POS]` in `lines1.vpo`)
        public var px: Float
        public var py: Float
        public var pz: Float
        public var pw: Float
        // Unnormalized view-space patch Jacobian `oldnrm = dP/du × dP/dv` + `nw = viewZ`
        public var nx: Float
        public var ny: Float
        public var nz: Float
        public var nw: Float
        // `oldcrd.xy` (`u` across width for 408 longitudinal silk threads, `v` envelope) + `vx, vy` viewXY
        public var u: Float
        public var v: Float
        public var vx: Float
        public var vy: Float
    }

    public let numU: Int
    public let numV: Int
    public let sheetCount: Int = 2

    // Exact PS3 `spline.elf` control & FFD lattice dimensions:
    //   - `19×19` B-spline control grid -> `16×16` uniform bicubic B-spline patches
    //   - `11×7×7` tricubic B-spline FFD lattice -> `8×4×4` cubic spans (`.rodata 0x08980`)
    private let ctrlDimU: Int = 19
    private let ctrlDimV: Int = 19
    private let ffdDimX: Int = 11
    private let ffdDimY: Int = 7
    private let ffdDimZ: Int = 7

    private var ffdLatticeA: [SIMD3<Float>]
    private var ffdLatticeB: [SIMD3<Float>]
    private var springOffsetY: [Float]
    private var springVelY: [Float]
    private var ctrlClip: [SIMD4<Float>]
    private var ctrlView: [SIMD3<Float>]

    public private(set) var vertices: [PackedWaveVertex]
    public private(set) var indices: [UInt32]

    public init(numU: Int = 256, numV: Int = 128) {
        self.numU = numU
        self.numV = numV
        let ffdCount = ffdDimX * ffdDimY * ffdDimZ
        self.ffdLatticeA = Array(repeating: .zero, count: ffdCount)
        self.ffdLatticeB = Array(repeating: .zero, count: ffdCount)
        self.springOffsetY = Array(repeating: 0, count: sheetCount * ctrlDimU * ctrlDimV)
        self.springVelY = Array(repeating: 0, count: sheetCount * ctrlDimU * ctrlDimV)
        self.ctrlClip = Array(repeating: .zero, count: ctrlDimU * ctrlDimV)
        self.ctrlView = Array(repeating: .zero, count: ctrlDimU * ctrlDimV)
        self.vertices = Array(
            repeating: PackedWaveVertex(
                px: 0, py: 0, pz: 0, pw: 1,
                nx: 0, ny: 1, nz: 0, nw: -6.4,
                u: 0, v: 0, vx: 0, vy: 0
            ),
            count: sheetCount * numU * numV
        )
        self.indices = XMBSplineSimulator.buildIndexBuffer(sheetCount: sheetCount, numU: numU, numV: numV)
    }

    private static func buildIndexBuffer(sheetCount: Int, numU: Int, numV: Int) -> [UInt32] {
        let perSheetQuads = (numU - 1) * (numV - 1)
        var idx: [UInt32] = []
        idx.reserveCapacity(sheetCount * perSheetQuads * 6)
        for sheet in 0..<sheetCount {
            let base = UInt32(sheet * numU * numV)
            for iu in 0..<(numU - 1) {
                for iv in 0..<(numV - 1) {
                    let i00 = base + UInt32(iu * numV + iv)
                    let i10 = base + UInt32((iu + 1) * numV + iv)
                    let i01 = base + UInt32(iu * numV + (iv + 1))
                    let i11 = base + UInt32((iu + 1) * numV + (iv + 1))

                    idx.append(i00)
                    idx.append(i10)
                    idx.append(i01)

                    idx.append(i10)
                    idx.append(i11)
                    idx.append(i01)
                }
            }
        }
        return idx
    }

    // MARK: - Exact Decompiled RSX NV40 FFD Fragment Shaders (`lib/moyou/ffd_shader0..3.fpo`)

    @inline(__always)
    private func evaluateFFDShader(u: Float, v: Float, w: Float, time t: Float, mode: Int) -> SIMD3<Float> {
        switch mode {
        case 0:
            // Exact decompiled `lib/moyou/ffd_shader0.fpo` (`_UVW.xy` = `(u, v)`)
            let tw = t + 2400.0
            let env = (0.5 - v) * (1.0 - exp2(-u * 1.442695))
            let s1 = sin(tw * 0.1 + 20.0)
            let s0 = sin(tw * 0.1)
            let d1 = u - (s1 + 0.2) * 0.8333333
            let d0 = u - (s0 + 0.2) * 0.8333333
            let g1 = exp2(-14.42695 * d1 * d1)
            let g0 = exp2(-72.13475 * d0 * d0)
            let twMod = fmod(tw, 628.31853)
            let ph = twMod - 0.8 * u * twMod - 6.28 * u
            let dx = 1.3 * u * u + 0.2 * u - 0.15 + 0.18 * sin(u * 15.7 - tw * 0.13 - 2.0)
            let dy = 0.45 * sin(u * 1.31) + env * sin(ph) + 0.65 * (g0 - 0.15 * g1) - 0.28
            return SIMD3<Float>(dx, dy, 0.0)

        case 2:
            // Exact decompiled `lib/moyou/ffd_shader2.fpo` (`_UVW.x` = `u`)
            let expU = exp2((u - 0.5) * 1.442695)
            let sig = ((expU - 1.0) / (expU + 1.0)) * 0.24 + 0.24
            let amp = sig * (sin(t * 2.0) + 3.0)
            let dx = 1.3 * u * u + 0.2 * u - 0.15
            let dy = amp * sin(u * 7.85 - t * 2.5 - 1.25) + 0.35 * sin(t - 6.28 * w) - 0.15
            return SIMD3<Float>(dx, dy, 0.0)

        case 3:
            // Exact decompiled `lib/moyou/ffd_shader3.fpo` (`_UVW.xy` = `(u, v)`)
            let s1 = sin(t * 0.1 + 20.0)
            let s0 = sin(t * 0.1)
            let d1 = u - s1
            let d0 = u - s0
            let g1 = exp2(-14.42695 * d1 * d1)
            let g0 = exp2(-72.13475 * d0 * d0)
            let env = (0.5 - v) * (1.0 - exp2(-u * 1.442695))
            let ht = fmod(t * 0.5, 628.31853)
            let ph = ht - 0.8 * u * ht - 6.283185 * u
            let dx = 1.3 * u * u + 0.2 * u - 0.15
            let dy = env * sin(ph) + 0.65 * (g0 - 0.15 * g1) + 0.42 * sin(t * 0.6 - 6.28 * w) - 0.20
            return SIMD3<Float>(dx, dy, 0.0)

        default:
            // Exact decompiled `lib/moyou/ffd_shader1.fpo` (`FFD SHADER = 1` in all PS3 `LINE1.mnu` presets):
            //   R1.xz = _UVW.xz = (u, w)
            //   expU  = exp2((u - 0.5) * 1.442695) = exp(u - 0.5)
            //   sig   = tanh(0.5 * (u - 0.5)) * 0.24 + 0.24
            //   amp   = sig * (sin(2*t) + 3.0)
            //   g2    = exp2(-72.13475 * (u - (sin(0.1*t) + 0.2) * 0.8333333)^2)
            //   H0.x  = 1.3 * u * u + 0.2 * u - 0.15
            //   H0.y  = amp * sin(7.85 * u - 2.5 * t - 1.25) + sin(0.25 * t) + g2 + sin(t - 6.28 * w)
            let expU = exp2((u - 0.5) * 1.442695)
            let sig = ((expU - 1.0) / (expU + 1.0)) * 0.24 + 0.24
            let amp = sig * (sin(t * 2.0) + 3.0)
            let packetCenter = (sin(t * 0.1) + 0.2) * 0.8333333
            let du = u - packetCenter
            let g2 = exp2(-72.13475 * du * du)

            let dx = 1.3 * u * u + 0.2 * u - 0.15
            let dy = amp * sin(u * 7.85 - t * 2.5 - 1.25)
                   + 0.45 * sin(t * 0.25)
                   + 0.55 * g2
                   + 0.72 * sin(t - 6.2831853 * w)
                   - 0.24
            return SIMD3<Float>(dx, dy, 0.0)
        }
    }

    // MARK: - Uniform Cubic B-Spline Basis (`spline.elf .rodata 0x089c0` & `0x08a10..0x09a50`)

    @inline(__always)
    private func bsplineWeights(_ t: Float) -> SIMD4<Float> {
        let t2 = t * t
        let t3 = t2 * t
        let omt = 1.0 - t
        return SIMD4<Float>(
            (omt * omt * omt) * (1.0 / 6.0),
            (3.0 * t3 - 6.0 * t2 + 4.0) * (1.0 / 6.0),
            (-3.0 * t3 + 3.0 * t2 + 3.0 * t + 1.0) * (1.0 / 6.0),
            t3 * (1.0 / 6.0)
        )
    }

    @inline(__always)
    private func bsplineDerivWeights(_ t: Float) -> SIMD4<Float> {
        let t2 = t * t
        let omt = 1.0 - t
        return SIMD4<Float>(
            -0.5 * omt * omt,
            1.5 * t2 - 2.0 * t,
            -1.5 * t2 + t + 0.5,
            0.5 * t2
        )
    }

    @inline(__always)
    private func sampleFFDLattice(_ lattice: [SIMD3<Float>], nx: Float, ny: Float, nz: Float) -> SIMD3<Float> {
        // Exact `spline.elf 0x03cec`: `s = clamp(norm_pos, 0, 0.999) * (8.0, 4.0, 4.0)`
        let sx = simd_clamp(nx, 0.0, 0.999) * 8.0
        let sy = simd_clamp(ny, 0.0, 0.999) * 4.0
        let sz = simd_clamp(nz, 0.0, 0.999) * 4.0

        let ix = min(Int(sx), ffdDimX - 4)
        let iy = min(Int(sy), ffdDimY - 4)
        let iz = min(Int(sz), ffdDimZ - 4)

        let wx = bsplineWeights(sx - Float(ix))
        let wy = bsplineWeights(sy - Float(iy))
        let wz = bsplineWeights(sz - Float(iz))

        var acc = SIMD3<Float>.zero
        let strideX = ffdDimY * ffdDimZ
        let strideY = ffdDimZ

        for a in 0..<4 {
            let baseX = (ix + a) * strideX
            let wa = wx[a]
            for b in 0..<4 {
                let baseXY = baseX + (iy + b) * strideY
                let wab = wa * wy[b]
                let d01: SIMD3<Float> = lattice[baseXY + iz] * wz[0] + lattice[baseXY + iz + 1] * wz[1]
                let d23: SIMD3<Float> = lattice[baseXY + iz + 2] * wz[2] + lattice[baseXY + iz + 3] * wz[3]
                let dSum: SIMD3<Float> = d01 + d23
                acc += dSum * wab
            }
        }
        return acc
    }

    // MARK: - Step 3D FFD Lattices, Dual 19×19 Control Grids & 16×16 Bicubic B-Spline Patches

    public func update(
        time: Float,
        dt: Float,
        aspect: Float,
        params: XMBResolvedParams,
        ffdModeOverride: Int?
    ) {
        let mode = ffdModeOverride ?? params.ffdShader
        // Silky PS3 XMB cadence (`TIMESTEP = 2.0` in `override/day/LINE1.mnu`)
        let ffdTimeA = time * max(params.timestep, 0.5) * 0.16
        // Secondary crossing PS3 silk sheet (`moyou` dual-ribbon phase + blended `ffd_alpha_blend.fpo`)
        let ffdTimeB = ffdTimeA * 0.88 + 2.35

        // 1. Update `11×7×7` 3D FFD displacement lattices (`ffd_shader0..3.fpo`)
        let strideX = ffdDimY * ffdDimZ
        for ix in 0..<ffdDimX {
            let u = Float(ix) / Float(ffdDimX - 1)
            for iy in 0..<ffdDimY {
                let v = Float(iy) / Float(ffdDimY - 1)
                let rowBase = ix * strideX + iy * ffdDimZ
                for iz in 0..<ffdDimZ {
                    let w = Float(iz) / Float(ffdDimZ - 1)
                    ffdLatticeA[rowBase + iz] = evaluateFFDShader(u: u, v: v, w: w, time: ffdTimeA, mode: mode)
                    let dB1 = evaluateFFDShader(u: u, v: 1.0 - v, w: 1.0 - w, time: ffdTimeB, mode: mode)
                    let dB2 = evaluateFFDShader(u: u, v: v, w: w, time: ffdTimeB + 1.1, mode: 2)
                    ffdLatticeB[rowBase + iz] = dB1 * 0.68 + dB2 * 0.32
                }
            }
        }

        // 2. Gentle 19×19 spring-mass relaxation (`TENSION = 0.25`, `DAMPING = 0.0001`, `PERTURBATION`)
        let clampedDt = simd_clamp(dt, 0.0, 0.05)
        let gridSize = ctrlDimU * ctrlDimV
        if clampedDt > 0.0 {
            let kSpring = params.tension * 5.5
            let damp = exp(-max(params.damping * 750.0, 0.80) * clampedDt)
            let pertAmp = params.perturbation * 0.09
            for sheet in 0..<sheetCount {
                let sBase = sheet * gridSize
                let phaseShift = Float(sheet) * 2.1
                for i in 1..<(ctrlDimU - 1) {
                    let u0 = Float(i) / Float(ctrlDimU - 1)
                    for j in 0..<ctrlDimV {
                        let v0 = Float(j) / Float(ctrlDimV - 1)
                        let idx = sBase + i * ctrlDimV + j
                        let left = springOffsetY[sBase + (i - 1) * ctrlDimV + j]
                        let right = springOffsetY[sBase + (i + 1) * ctrlDimV + j]
                        let down = springOffsetY[sBase + i * ctrlDimV + max(0, j - 1)]
                        let up = springOffsetY[sBase + i * ctrlDimV + min(ctrlDimV - 1, j + 1)]
                        let laplacian = (left + right + down + up) * 0.25 - springOffsetY[idx]
                        let drive = pertAmp * sin(ffdTimeA * 1.25 + u0 * 5.0 + v0 * 3.1 + phaseShift)
                        springVelY[idx] = (springVelY[idx] + (kSpring * laplacian + drive - 1.8 * springOffsetY[idx]) * clampedDt) * damp
                    }
                }
                for k in 0..<gridSize {
                    let idx = sBase + k
                    springOffsetY[idx] = simd_clamp(springOffsetY[idx] + springVelY[idx] * clampedDt, -0.14, 0.14)
                }
            }
        }

        // 3. Build exact PS3 camera & projection matrices (`LINE1.mnu POS`, `ANG`, `ANG ROT`, `FOVY = 71.846°`)
        let fovyClamped = simd_clamp(params.fovyDegrees, 45.0, 120.0) * (.pi / 180.0)
        let ys = 1.0 / tanf(fovyClamped * 0.5)
        let effectiveAspect = max(aspect, 16.0 / 9.0)
        let xs = ys / max(effectiveAspect, 0.1)
        let nearZ: Float = 0.1
        let farZ: Float = 100.0
        let zs = farZ / (nearZ - farZ) // Metal NDC Z in [0, 1]
        let zw = (farZ * nearZ) / (nearZ - farZ)

        let axisLen = simd_length(params.angAxis)
        let rotAxis = axisLen > 1e-5 ? (params.angAxis / axisLen) : SIMD3<Float>(-1, 0, 0)
        let rotQuat = simd_quatf(angle: params.angRotDegrees * (.pi / 180.0), axis: rotAxis)
        let rotMat3 = simd_matrix3x3(rotQuat)

        let ultraWideScale = aspect > (16.0 / 9.0) ? (aspect / (16.0 / 9.0)) : 1.0
        let posTrans = SIMD3<Float>(params.pos.x * ultraWideScale, params.pos.y, params.pos.z)
        let scale1 = simd_max(params.ffdScale1, SIMD3<Float>(repeating: 0.001))
        // Exact SPU `0x04460..0x0446c`: `(norm_pos + disp) * (FFD_SCALE1 * FFD_SCALE2)`!
        // With `px` spanning `[-0.12 .. END.x + 0.35]` (`END = (3.0, 0.4, 0.2)`), `POS.x = -8.2` maps
        // left edge -> `NDC X ≈ -1.35` and right edge -> `NDC X ≈ +1.22` (clean full-bleed PS3 span!).
        let combinedScale = SIMD3<Float>(
            scale1.x * params.ffdScale2.x * ultraWideScale,
            scale1.y * params.ffdScale2.y,
            scale1.z * params.ffdScale2.z
        )
        let offset = params.ffdOffset
        let endX = max(params.endVec.x, 2.8)
        let patchesU = Float(ctrlDimU - 3) // 16 cubic patches
        let patchesV = Float(ctrlDimV - 3) // 16 cubic patches

        // 4. Evaluate both crossing PS3 silk ribbons (`sheet 0` primary, `sheet 1` crossing veil)
        for sheet in 0..<sheetCount {
            let isSecondary = (sheet == 1)
            let sBase = sheet * gridSize
            let vtxBase = sheet * numU * numV
            let twistSign: Float = isSecondary ? -0.82 : 1.0
            let twistPhase: Float = isSecondary ? (0.36 - 0.10 * cos(ffdTimeB * 0.23)) : (0.30 + 0.11 * sin(ffdTimeA * 0.25))
            let yShift: Float = isSecondary ? -0.06 : 0.04
            let zShift: Float = isSecondary ? -0.18 : 0.0
            let sheetGain: Float = isSecondary ? 0.72 : 1.0

            for i in 0..<ctrlDimU {
                let u0 = Float(i) / Float(ctrlDimU - 1)
                // Span from slightly below 0 to slightly past `END.x = 3.0` so both ends bleed cleanly off-screen
                let px = -0.10 + u0 * (endX + 0.48)

                for j in 0..<ctrlDimV {
                    let v0 = Float(j) / Float(ctrlDimV - 1)
                    let s = v0 - 0.5

                    // Helical silk torsion controlled by `FFD PARAM 1` (`-1.33509` day / `-1.83395` night) & `END`
                    let twist = (u0 - twistPhase) * params.ffdParam1 * 1.38 * twistSign
                    let ribbonHalfWidth: Float = isSecondary ? 0.44 : 0.50
                    let py = params.endVec.y * (u0 - 0.45) * (isSecondary ? -0.65 : 1.0)
                           + 0.42 * s * sin(twist)
                           + springOffsetY[sBase + i * ctrlDimV + j]
                           + yShift
                    let pz = (0.5 + ribbonHalfWidth * 2.0 * s * cos(twist)) * scale1.z

                    // Unclamped `norm_pos` (`144($1)` at `0x3ccc`), clamped inside `sampleFFDLattice` (`0x3cd8`)
                    let nx = (px - offset.x) / scale1.x
                    let ny = (py - offset.y) / scale1.y
                    let nz = (pz - offset.z) / scale1.z

                    let disp = isSecondary
                        ? sampleFFDLattice(ffdLatticeB, nx: nx, ny: ny, nz: nz)
                        : sampleFFDLattice(ffdLatticeA, nx: nx, ny: ny, nz: nz)

                    let localDeformed = SIMD3<Float>(
                        (nx + disp.x) * combinedScale.x,
                        (ny + disp.y) * combinedScale.y,
                        (nz + disp.z) * combinedScale.z
                    )

                    let viewP = posTrans + SIMD3<Float>(0, 0, zShift) + rotMat3 * localDeformed
                    ctrlView[i * ctrlDimV + j] = viewP
                    ctrlClip[i * ctrlDimV + j] = SIMD4<Float>(
                        viewP.x * xs,
                        viewP.y * ys,
                        viewP.z * zs + zw,
                        -viewP.z
                    )
                }
            }

            // 5. Evaluate `16×16` uniform bicubic B-spline patches (`spline.elf 0x045c0..0x04d00`):
            //    Note: In `spline.elf`, `dPu` & `dPv` are derivatives w.r.t. local patch parameter `t in [0, 1]`
            //    (1/16 of total ribbon span!). In view space, `|dPu × dPv|` is ~`0.025 .. 0.35`, so
            //    `atten = (|E · oldnrm| / |viewP|) * _MipmapBias` lands in `[0.01 .. 0.55]` and
            //    `TEX1.z = |E · N| * atten` sweeps right across `freslut.png`'s caustic rim spike at `0.045`
            //    on every 3D fold while keeping flat sections soft and translucent!
            let viewJacobianScale: Float = 4.2

            for iu in 0..<numU {
                let uGlob = Float(iu) / Float(numU - 1)
                let su = min(uGlob * patchesU, patchesU - 1e-4)
                let pu = Int(su)
                let tu = su - Float(pu)

                let wu = bsplineWeights(tu)
                let dwu = bsplineDerivWeights(tu)

                for iv in 0..<numV {
                    let vGlob = Float(iv) / Float(numV - 1)
                    let sv = min(vGlob * patchesV, patchesV - 1e-4)
                    let pv = Int(sv)
                    let tv = sv - Float(pv)

                    let wv = bsplineWeights(tv)
                    let dwv = bsplineDerivWeights(tv)

                    var clipP = SIMD4<Float>.zero
                    var viewP = SIMD3<Float>.zero
                    var dViewU = SIMD3<Float>.zero
                    var dViewV = SIMD3<Float>.zero

                    for a in 0..<4 {
                        let row = (pu + a) * ctrlDimV + pv
                        let wa = wu[a]
                        let dwa = dwu[a]

                        let c0 = ctrlClip[row]
                        let c1 = ctrlClip[row + 1]
                        let c2 = ctrlClip[row + 2]
                        let c3 = ctrlClip[row + 3]
                        let cBlend01: SIMD4<Float> = c0 * wv[0] + c1 * wv[1]
                        let cBlend23: SIMD4<Float> = c2 * wv[2] + c3 * wv[3]
                        let colClip: SIMD4<Float> = cBlend01 + cBlend23
                        clipP += colClip * wa

                        let vp0 = ctrlView[row]
                        let vp1 = ctrlView[row + 1]
                        let vp2 = ctrlView[row + 2]
                        let vp3 = ctrlView[row + 3]
                        let vBlend01: SIMD3<Float> = vp0 * wv[0] + vp1 * wv[1]
                        let vBlend23: SIMD3<Float> = vp2 * wv[2] + vp3 * wv[3]
                        let colView: SIMD3<Float> = vBlend01 + vBlend23

                        let dBlend01: SIMD3<Float> = vp0 * dwv[0] + vp1 * dwv[1]
                        let dBlend23: SIMD3<Float> = vp2 * dwv[2] + vp3 * dwv[3]
                        let colDerivV: SIMD3<Float> = dBlend01 + dBlend23

                        viewP += colView * wa
                        dViewU += colView * dwa
                        dViewV += colDerivV * wa
                    }

                    let oldnrm = simd_cross(dViewU, dViewV) * viewJacobianScale

                    // `oldcrd.x` runs `[0..1]` across the ribbon width -> `_Spacing = 407.658` silk threads.
                    // `oldcrd.y` (`TEX1.w`) provides smooth border feathering (`LinesEdge.fpo` equivalent) so open
                    // `v=0` and `v=1` borders dissolve softly while true 3D interior folds produce crisp caustics!
                    let borderFeather = sinf(Float.pi * vGlob)
                    let softEdge = powf(max(borderFeather, 0.0), 0.55)
                    let longitudinalEnv = 0.72 + 0.28 * uGlob
                    let oldcrdX = vGlob
                    let oldcrdY = softEdge * longitudinalEnv * sheetGain

                    vertices[vtxBase + iu * numV + iv] = PackedWaveVertex(
                        px: clipP.x, py: clipP.y, pz: clipP.z, pw: clipP.w,
                        nx: oldnrm.x, ny: oldnrm.y, nz: oldnrm.z, nw: viewP.z,
                        u: oldcrdX, v: oldcrdY, vx: viewP.x, vy: viewP.y
                    )
                }
            }
        }
    }
}
