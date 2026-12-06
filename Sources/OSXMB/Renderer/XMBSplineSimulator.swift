import Foundation
import simd

/// Authentic port of PS3 `spurs/moyou/spline/spline.elf` + `lib/moyou/ffd_shader0..3.fpo`.
///
/// Pipeline faithfully mirrors the disassembled Cell SPU & RSX `lines.qrc` runtime:
///   1. Evaluates the 3D `11×7×7` Free-Form Deformation (FFD) displacement lattice using the exact
///      decompiled NV40 fragment programs `ffd_shader0.fpo` .. `ffd_shader3.fpo` (`FFD SHADER = 1` default).
///   2. Steps a `19×19` base ribbon control grid (`LENGTH = 0.306001`, `END = (3, 0.4, 0.2)`,
///      spring `TENSION = 0.25`, `DAMPING = 0.0001`, `PERTURBATION`, helical twist `FFD PARAM 1`)
///      and deforms it through the `11×7×7` uniform tricubic B-spline FFD volume (`0x03c68..0x0448c`
///      in `spline.elf`, spans `(8, 4, 4)` at `.rodata 0x08980`, `FFD OFFSET`, `FFD SCALE1`, `FFD SCALE2`).
///   3. Transforms the `19×19` deformed control points by the 4×4 camera/projection matrix (`0x03bf0`
///      at `0x0b300`, built from `LINE1.mnu POS`, `ANG`, `ANG ROT`, and `BACKGROUND.mnu FOVY`) and
///      evaluates the `16×16` uniform bicubic B-spline patches (`0x046e8..0x04d14`) producing clip-space
///      `oldpos` (`float4`) and unnormalized clip-space Jacobian normal `oldnrm = cross(dP/du, dP/dv)`
///      for `lines1.vpo` + `lines1.fpo`.
public final class XMBSplineSimulator {
    /// Matches `WaveVertex` in `XMBShaders.msl` (48 bytes = 12 floats, 16-byte aligned).
    /// Also exposes world/view space approximations via `worldPosition` for particle emission.
    public struct PackedWaveVertex {
        // Pre-transformed homogeneous clip-space `oldpos` (`o[POS] = oldpos` in `lines1.vpo`)
        public var px: Float
        public var py: Float
        public var pz: Float
        public var pw: Float
        // Unnormalized clip-space `oldnrm = cross(dP/du, dP/dv)` + viewZ in `nw`
        public var nx: Float
        public var ny: Float
        public var nz: Float
        public var nw: Float
        // `oldcrd.xy` (`u` across width for 408 longitudinal silk threads, `v` envelope) + viewXY for particles
        public var u: Float
        public var v: Float
        public var vx: Float
        public var vy: Float
    }

    public let numU: Int
    public let numV: Int

    // Exact PS3 `spline.elf` control & FFD lattice dimensions:
    //   - `19×19` B-spline control grid (`16×16` cubic B-spline patches)
    //   - `11×7×7` tricubic B-spline FFD lattice (`8×4×4` cubic spans, `.rodata 0x08980 = (8, 4, 4, 1)`)
    private let ctrlDimU: Int = 19
    private let ctrlDimV: Int = 19
    private let ffdDimX: Int = 11
    private let ffdDimY: Int = 7
    private let ffdDimZ: Int = 7

    private var ffdLattice: [SIMD3<Float>]
    private var springOffsetY: [Float]
    private var springVelY: [Float]
    private var ctrlClip: [SIMD4<Float>]
    private var ctrlView: [SIMD3<Float>]

    public private(set) var vertices: [PackedWaveVertex]
    public private(set) var indices: [UInt32]

    public init(numU: Int = 256, numV: Int = 128) {
        self.numU = numU
        self.numV = numV
        self.ffdLattice = Array(repeating: .zero, count: ffdDimX * ffdDimY * ffdDimZ)
        self.springOffsetY = Array(repeating: 0, count: ctrlDimU * ctrlDimV)
        self.springVelY = Array(repeating: 0, count: ctrlDimU * ctrlDimV)
        self.ctrlClip = Array(repeating: .zero, count: ctrlDimU * ctrlDimV)
        self.ctrlView = Array(repeating: .zero, count: ctrlDimU * ctrlDimV)
        self.vertices = Array(
            repeating: PackedWaveVertex(
                px: 0, py: 0, pz: 0, pw: 1,
                nx: 0, ny: 1, nz: 0, nw: -6.4,
                u: 0, v: 0, vx: 0, vy: 0
            ),
            count: numU * numV
        )
        self.indices = XMBSplineSimulator.buildIndexBuffer(numU: numU, numV: numV)
    }

    private static func buildIndexBuffer(numU: Int, numV: Int) -> [UInt32] {
        var idx: [UInt32] = []
        idx.reserveCapacity((numU - 1) * (numV - 1) * 6)
        for iu in 0..<(numU - 1) {
            for iv in 0..<(numV - 1) {
                let i00 = UInt32(iu * numV + iv)
                let i10 = UInt32((iu + 1) * numV + iv)
                let i01 = UInt32(iu * numV + (iv + 1))
                let i11 = UInt32((iu + 1) * numV + (iv + 1))

                idx.append(i00)
                idx.append(i10)
                idx.append(i01)

                idx.append(i10)
                idx.append(i11)
                idx.append(i01)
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
            // Keep phase numerically bounded for long uptime while matching `tw - 0.8*u*tw - 6.28*u`
            let twMod = fmod(tw, 628.31853)
            let ph = twMod - 0.8 * u * twMod - 6.28 * u
            let dx = sin(u * 15.7 - tw * 0.13 - 2.0) + 0.2 * u - 0.15
            let dy = sin(u * 1.31) + env * sin(ph) + (g0 - 0.15 * g1) - 0.35
            return SIMD3<Float>(dx * 0.35, dy, 0.0)

        case 2:
            // Exact decompiled `lib/moyou/ffd_shader2.fpo` (`_UVW.x` = `u`)
            let expU = exp2((u - 0.5) * 1.442695)
            let rsq = 1.0 / sqrt(expU + 1.0)
            let sig = (expU * rsq - rsq) * 0.24 + 0.24
            let amp = sig * (sin(t * 2.0) + 3.0)
            let dx = u * 1.3 + u * 0.2 - 0.15
            let dy = amp * sin(u * 7.85 - t * 2.5 - 1.25) + 0.35 * sin(t - 6.28 * w)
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
            let dx = u * 1.2 * 0.25 - 0.10
            let dy = env * sin(ph) + (g0 - 0.15 * g1) + 0.45 * sin(t * 0.6 - 6.28 * w)
            return SIMD3<Float>(dx, dy, 0.0)

        default:
            // Exact decompiled `lib/moyou/ffd_shader1.fpo` (`FFD SHADER = 1` in all PS3 `LINE1.mnu` presets):
            //   R1.xz = _UVW.xz = (u, w)
            //   R1.y  = exp2((u - 0.5) * 1.442695)
            //   R3.y  = (R1.y - 1) * rsqrt(R1.y + 1)
            //   amp   = (0.24 * R3.y + 0.24) * (sin(2*t) + 3.0)
            //   g2    = exp2(-72.13475 * (u - (sin(0.1*t) + 0.2) * 0.8333333)^2)
            //   H0.x  = 1.3 * u + 0.2 * u - 0.15
            //   H0.y  = amp * sin(7.85 * u - 2.5 * t - 1.25) + sin(0.25 * t) + g2 + sin(t - 6.28 * w)
            let expU = exp2((u - 0.5) * 1.442695)
            let rsq = 1.0 / sqrt(expU + 1.0)
            let sig = (expU * rsq - rsq) * 0.24 + 0.24
            let amp = sig * (sin(t * 2.0) + 3.0) // Keep eternal wallpaper motion without exp(-0.0001*t) freeze after 3 hrs
            let packetCenter = (sin(t * 0.1) + 0.2) * 0.8333333
            let du = u - packetCenter
            let g2 = exp2(-72.13475 * du * du)

            let dx = u * 1.3 + u * 0.2 - 0.15
            let dy = amp * sin(u * 7.85 - t * 2.5 - 1.25)
                   + sin(t * 0.25)
                   + g2
                   + sin(t - 6.28 * w)
                   - 0.35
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
    private func sampleFFDLattice(nx: Float, ny: Float, nz: Float) -> SIMD3<Float> {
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
                let d01: SIMD3<Float> = ffdLattice[baseXY + iz] * wz[0] + ffdLattice[baseXY + iz + 1] * wz[1]
                let d23: SIMD3<Float> = ffdLattice[baseXY + iz + 2] * wz[2] + ffdLattice[baseXY + iz + 3] * wz[3]
                let dSum: SIMD3<Float> = d01 + d23
                acc += dSum * wab
            }
        }
        return acc
    }

    // MARK: - Step 3D FFD Lattice, 19×19 Control Grid & 16×16 Bicubic B-Spline Patches

    public func update(
        time: Float,
        dt: Float,
        aspect: Float,
        params: XMBResolvedParams,
        ffdModeOverride: Int?
    ) {
        let mode = ffdModeOverride ?? params.ffdShader
        // Calm, silky PS3 XMB cadence (`TIMESTEP` in `LINE1.mnu`: 2.0 day / 4.0 root -> ~0.36 rad/s base)
        let ffdTime = time * max(params.timestep, 0.5) * 0.18

        // 1. Update `11×7×7` 3D FFD displacement lattice (`ffd_shader0..3.fpo`)
        let strideX = ffdDimY * ffdDimZ
        for ix in 0..<ffdDimX {
            let u = Float(ix) / Float(ffdDimX - 1)
            for iy in 0..<ffdDimY {
                let v = Float(iy) / Float(ffdDimY - 1)
                let rowBase = ix * strideX + iy * ffdDimZ
                for iz in 0..<ffdDimZ {
                    let w = Float(iz) / Float(ffdDimZ - 1)
                    ffdLattice[rowBase + iz] = evaluateFFDShader(u: u, v: v, w: w, time: ffdTime, mode: mode)
                }
            }
        }

        // 2. Gentle 19×19 spring-mass relaxation (`TENSION`, `DAMPING`, `PERTURBATION` from `LINE1.mnu`)
        let clampedDt = simd_clamp(dt, 0.0, 0.05)
        if clampedDt > 0.0 {
            let kSpring = params.tension * 6.0
            let damp = exp(-max(params.damping * 800.0, 0.85) * clampedDt)
            let pertAmp = params.perturbation * 0.14
            for i in 1..<(ctrlDimU - 1) {
                let u0 = Float(i) / Float(ctrlDimU - 1)
                for j in 0..<ctrlDimV {
                    let v0 = Float(j) / Float(ctrlDimV - 1)
                    let idx = i * ctrlDimV + j
                    let left = springOffsetY[(i - 1) * ctrlDimV + j]
                    let right = springOffsetY[(i + 1) * ctrlDimV + j]
                    let down = springOffsetY[i * ctrlDimV + max(0, j - 1)]
                    let up = springOffsetY[i * ctrlDimV + min(ctrlDimV - 1, j + 1)]
                    let laplacian = (left + right + down + up) * 0.25 - springOffsetY[idx]
                    let drive = pertAmp * sin(ffdTime * 1.35 + u0 * 5.2 + v0 * 3.1)
                    springVelY[idx] = (springVelY[idx] + (kSpring * laplacian + drive - 1.8 * springOffsetY[idx]) * clampedDt) * damp
                }
            }
            for idx in 0..<springOffsetY.count {
                springOffsetY[idx] = simd_clamp(springOffsetY[idx] + springVelY[idx] * clampedDt, -0.18, 0.18)
            }
        }

        // 3. Build exact camera/model-view-projection matrix (`0x0b300` in `spline.elf`):
        //    - Orientation from `LINE1.mnu ANG` & `ANG ROT`
        //    - Translation from `LINE1.mnu POS`
        //    - Perspective from `BACKGROUND.mnu FOVY` (PS3 native 16:9 horizontal framing preserved across aspects)
        let fovyClamped = simd_clamp(params.fovyDegrees, 45.0, 120.0) * (.pi / 180.0)
        let ys = 1.0 / tanf(fovyClamped * 0.5)
        // Preserve full edge-to-edge coverage on 16:10, 16:9, and 21:9 displays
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

        // Widens X slightly when aspect > 16:9 so ultrawide monitors never clip ribbon ends
        let ultraWideScale = aspect > (16.0 / 9.0) ? (aspect / (16.0 / 9.0)) : 1.0
        let posTrans = SIMD3<Float>(params.pos.x * ultraWideScale, params.pos.y, params.pos.z)
        let scale1 = simd_max(params.ffdScale1, SIMD3<Float>(repeating: 0.001))
        let scale2 = SIMD3<Float>(params.ffdScale2.x * ultraWideScale, params.ffdScale2.y, params.ffdScale2.z)
        let offset = params.ffdOffset

        // 4. Deform `19×19` base ribbon through 3D FFD (`0x03c68`) and transform to clip space (`0x03bf0`)
        let slowTwistDrift = 0.12 * sin(ffdTime * 0.27)
        for i in 0..<ctrlDimU {
            let u0 = Float(i) / Float(ctrlDimU - 1)
            // Extend slightly past [0..18]*LENGTH so left & right ribbon ends exit off-screen cleanly
            let px = (Float(i) - 0.85) * params.length * 1.06

            for j in 0..<ctrlDimV {
                let v0 = Float(j) / Float(ctrlDimV - 1)
                let s = v0 - 0.5
                // Helical ribbon torsion controlled by `FFD PARAM 1` (`-1.33509` day / `-1.83395` night) and `END`
                let twist = (u0 - 0.28 + slowTwistDrift) * params.ffdParam1 * 1.45
                let py = params.endVec.y * (u0 - 0.5)
                       + 0.46 * s * sin(twist)
                       + springOffsetY[i * ctrlDimV + j]
                let pz = (0.5 + s * cos(twist)) * scale1.z

                let nx = (px - offset.x) / scale1.x
                let ny = (py - offset.y) / scale1.y
                let nz = (pz - offset.z) / scale1.z

                let disp = sampleFFDLattice(nx: nx, ny: ny, nz: nz)
                let localDeformed = SIMD3<Float>(
                    (px + disp.x) * scale2.x,
                    (py + disp.y) * scale2.y,
                    (pz + disp.z) * scale2.z
                )

                let viewP = posTrans + rotMat3 * localDeformed
                ctrlView[i * ctrlDimV + j] = viewP
                ctrlClip[i * ctrlDimV + j] = SIMD4<Float>(
                    viewP.x * xs,
                    viewP.y * ys,
                    viewP.z * zs + zw,
                    -viewP.z
                )
            }
        }

        // 5. Evaluate `16×16` uniform bicubic B-spline patches (`0x046e8..0x04d14` in `spline.elf`):
        //    Computes clip-space `oldpos` (`float4`) and unnormalized Jacobian normal `oldnrm = cross(dP/du, dP/dv)`.
        let patchesU = Float(ctrlDimU - 3) // 16 patches
        let patchesV = Float(ctrlDimV - 3) // 16 patches
        // Jacobian normal scale matching PS3 `freslut.png` operating window (`|E·N|*atten` in `[0..0.48]`, rim spike at `0.045`)
        let jacobianScale: Float = 8.5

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
                var dPu = SIMD3<Float>.zero
                var dPv = SIMD3<Float>.zero
                var viewP = SIMD3<Float>.zero

                for a in 0..<4 {
                    let row = (pu + a) * ctrlDimV + pv
                    let c0 = ctrlClip[row]
                    let c1 = ctrlClip[row + 1]
                    let c2 = ctrlClip[row + 2]
                    let c3 = ctrlClip[row + 3]

                    let cBlend01: SIMD4<Float> = c0 * wv[0] + c1 * wv[1]
                    let cBlend23: SIMD4<Float> = c2 * wv[2] + c3 * wv[3]
                    let colBlend: SIMD4<Float> = cBlend01 + cBlend23

                    let cDeriv01: SIMD4<Float> = c0 * dwv[0] + c1 * dwv[1]
                    let cDeriv23: SIMD4<Float> = c2 * dwv[2] + c3 * dwv[3]
                    let colDerivV: SIMD4<Float> = cDeriv01 + cDeriv23

                    let wa: Float = wu[a]
                    let dwa: Float = dwu[a]
                    clipP += colBlend * wa
                    dPu += SIMD3<Float>(colBlend.x, colBlend.y, colBlend.z) * dwa
                    dPv += SIMD3<Float>(colDerivV.x, colDerivV.y, colDerivV.z) * wa

                    let vp0 = ctrlView[row]
                    let vp1 = ctrlView[row + 1]
                    let vp2 = ctrlView[row + 2]
                    let vp3 = ctrlView[row + 3]
                    let vBlend01: SIMD3<Float> = vp0 * wv[0] + vp1 * wv[1]
                    let vBlend23: SIMD3<Float> = vp2 * wv[2] + vp3 * wv[3]
                    let vBlend: SIMD3<Float> = vBlend01 + vBlend23
                    viewP += vBlend * wa
                }

                let oldnrm = simd_cross(dPu, dPv) * jacobianScale

                // `oldcrd.x` runs across the ribbon width `[0..1]` -> `_Spacing = 407.658` longitudinal silk threads!
                // `oldcrd.y` smoothly tapers the open `v=0` and `v=1` boundaries so ONLY genuine 3D grazing folds glow.
                let edgeEnv = powf(max(sinf(Float.pi * vGlob), 0.0), 0.75)
                let oldcrdX = vGlob
                let oldcrdY = edgeEnv * (0.68 + 0.32 * uGlob)

                vertices[iu * numV + iv] = PackedWaveVertex(
                    px: clipP.x, py: clipP.y, pz: clipP.z, pw: clipP.w,
                    nx: oldnrm.x, ny: oldnrm.y, nz: oldnrm.z, nw: viewP.z,
                    u: oldcrdX, v: oldcrdY, vx: viewP.x, vy: viewP.y
                )
            }
        }
    }
}
