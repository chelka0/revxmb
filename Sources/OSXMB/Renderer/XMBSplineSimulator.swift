import Foundation
import simd

/// Firmware-accurate port of the PS3 XMB wave ("moyou"), as `custom_render_plugin` (PPU), `ffd_shader0..3.fpo` (RSX)
/// and `spline.elf` (SPU) build it every frame:
///
/// 1. **Lines (PPU)** — 19 lines × 19 points of unit mass, stepped at a fixed 60 Hz: springs one and two points apart
///    along each line and across the lines (`LENGTH` / `TENSION`, two apart: `2 × LENGTH` / `10 × TENSION`), hashed
///    noise (`PERTURBATION`), integration (`TIMESTEP × 1e-4`, `DAMPING × TIMESTEP`), the free end of every line pulled
///    outwards (`TIMESTEP × 0.02`) and the anchored end (column 18, x = 0) driven along a Lissajous curve
///    (`END Y` / `END Z`, `sin 11(r/19 + t)`, `cos 15(r/19 + t)`).
/// 2. **Shaping (PPU)** — the grid handed to the SPU is interpolated between the last two steps, its y and z scaled by
///    `s(x) = 1.3 − cos((x − P) π/2) (1 − smoothstep(clamp((x − P)/5)))`, `P = FFD PARAM 1` (0.3 below P).
/// 3. **Lattice (RSX)** — `ffd_shader1` (or 0/2/3) evaluated over an 8 × 4 × 4 grid at `_Time = 10 × clock`, scaled by
///    `FFD SCALE1`, offset by `FFD OFFSET` and edge-padded to 11 × 7 × 7; a 200-frame crossing over when the clock wraps.
/// 4. **Deformation (SPU)** — `u = (p − OFFSET) / SCALE1`, tricubic B-spline of the lattice at `clamp(u, 0, 0.999) × (8, 4, 4)`,
///    result `(u + Σ) × SCALE2`, then the camera: `P(53°) · translate(0, 0, −2) · translate(POS) · rotate(ANG ROT, ANG)`.
/// 5. **Surface (SPU)** — the uniform bicubic B-spline over the 19 × 19 control points (16 × 16 spans), tessellated here
///    finer than the console's 128 × 128 over exactly the same parametric extent.
///
/// Verified against the binaries in `lines.qrc` (our `spline.elf` disassembly, an emulator of the `ffd_shader*.fpo`
/// microcode) and the savestate/capture-verified research notes listed in `AGENTS.md` §3.1.
public final class XMBSplineSimulator {
    /// Packed vertex uploaded to Metal every frame (48 bytes = 12 floats, 16-byte aligned):
    /// - `px, py, pz, pw` : clip-space position
    /// - `nx, ny, nz, nw` : `xyz` = unnormalized view-space normal (`cross(dP/dline, dP/dalong) × normalScale`), `w` = view z
    /// - `u, v, vx, vy`   : `u` = line coordinate across the ribbon (`0..1`, firmware `oldcrd.x`), `v` = edge fade ×
    ///                      sheet radiance (firmware `oldcrd.y`), `vx, vy` = view-space x, y
    public struct PackedWaveVertex {
        public var px: Float, py: Float, pz: Float, pw: Float
        public var nx: Float, ny: Float, nz: Float, nw: Float
        public var u: Float, v: Float, vx: Float, vy: Float
    }

    /// Configurator controls of the wave motion, shape & camera (`XMBTuning.waveMotion/waveShape`).
    /// Every default (`1.0` / `0.0`) is an exact identity of the firmware behaviour.
    public struct WaveShapeTuning: Equatable {
        /// Mass of every cloth point: divides all forces (springs, noise, pull) — heavier silk, same shape statistics.
        public var inertia: Float = 1.0
        /// Multiplier of `PERTURBATION` (the hashed noise kicking every point each step).
        public var turbulence: Float = 1.0
        /// Gain of the lattice's moving vertical curve (`ffd_shader` y output).
        public var amplitude: Float = 1.0
        /// Multiplier of `END Y` / `END Z`: how far the anchored edge swings, i.e. how much the sheet twists and folds.
        public var foldDepth: Float = 1.0
        /// Multiplier of the lines' spread in y and z (`s(x)` shaping): the ribbon's width.
        public var ribbonWidth: Float = 1.0
        public var offset = SIMD2<Float>(repeating: 0.0)
        public var zoom: Float = 1.0
        public var rollDegrees: Float = 0.0
        public var pitchDegrees: Float = 0.0

        public init() {}
    }

    // MARK: - Firmware Constants

    /// Points per line and lines (`Lines` object `+0x2c`, `+0x30`).
    public static let gridSize: Int = 19
    /// Bicubic spans per direction over the 19 control points.
    public static let spanCount: Int = 16
    /// Vertical field of view of the XMB camera (`BackgroundView` default, captured `P[1][1] = 2.00569`).
    /// `BACKGROUND.mnu FOVY` does not reach the wave's or the particles' projection.
    public static let firmwareFovyDegrees: Float = 53.0
    /// Eye at `(0, 0, 2)` looking down −z (`gluLookAt` → modelview = translate(0, 0, −2)).
    public static let eyeDistance: Float = 2.0
    /// Parametric extent the console tessellates: 8 samples per span at `k × 16/127` stop at `15 + 112/127` spans.
    static let parametricExtent: Float = 15.0 + 112.0 / 127.0
    /// Keeps the shader's `atten` (thread contrast fade) on the scale the configurator was calibrated with.
    static let normalScale: Float = 112.0
    /// One authentic folding sheet replaces the former three synthetic layers; this carries their calibrated brightness.
    static let sheetRadiance: Float = 1.25
    /// Steps the 60 Hz clock may run in one frame before the backlog is dropped (stalls, App Nap).
    static let maxStepsPerFrame: Int = 6

    // MARK: - Mesh

    /// Segments along each line (columns) and across the lines (rows).
    public let numU: Int
    public let numV: Int
    public private(set) var vertices: [PackedWaveVertex]
    public let indices: [UInt32]

    public var activeVertexCount: Int { vertices.count }
    public var activeIndexCount: Int { indices.count }

    /// Projection constants of the console's frustum (`glFrustum`: 53°, near 0.1, far 1000, Metal clip z in `[0, w]`).
    public struct SurfaceProjection {
        /// Focal length in x (`ys / aspect`) and y (`(1 / tan(fov/2)) × zoom`).
        public var scaleX: Float
        public var scaleY: Float
        /// `zFar / (zNear - zFar)` and `zNear × zFar / (zNear - zFar)`: clip z = `viewZ × zA + zB`, w = `-viewZ`.
        public var zA: Float
        public var zB: Float
    }

    private struct SplineSample {
        var span: Int
        var w: SIMD4<Float>
        var dw: SIMD4<Float>
    }

    private let alongSamples: [SplineSample]
    private let acrossSamples: [SplineSample]
    private let alongFade: [Float]
    private let acrossFade: [Float]
    private let acrossCoord: [Float]

    // MARK: - Lines State (`A2` = previous step, `A3` = current, `A6` = velocities)

    private var prevPos: [SIMD3<Float>]
    private var currPos: [SIMD3<Float>]
    private var vel: [SIMD3<Float>]
    private var clock: Float = 0.0
    private var smoothClock: Float = 0.0
    private var stepAccumulator: Float = 0.0
    private var noiseCounter: UInt32 = 0
    private var clockWrapped = false

    // MARK: - Lattice State

    private var lattice: [SIMD3<Float>]
    private var latticeTime: Float = 0.0
    private var oldLatticeTime: Float = 0.0
    private var latticeShader: Int = 1
    private var oldLatticeShader: Int = 1
    private var crossShare: Float = 0.0
    private var latticeInitialized = false

    // MARK: - Scratch

    private var viewCtrl: [SIMD3<Float>]
    private var rowCurves: [SIMD3<Float>]
    private var rowCurvesD: [SIMD3<Float>]
    private var shape = WaveShapeTuning()
    /// The console's `glFrustum` constants of the last `updatePhysics` (the GPU kernel and the CPU evaluation
    /// project with exactly these four numbers, so both paths agree). Meaningful after the first physics step.
    private var projection = SurfaceProjection(scaleX: 0.0, scaleY: 0.0, zA: 0.0, zB: 0.0)

    public init(numU: Int = 512, numV: Int = 192) {
        let n = Self.gridSize
        self.numU = max(numU, 16)
        self.numV = max(numV, 16)

        let cols = self.numU + 1
        let rows = self.numV + 1
        self.vertices = Array(
            repeating: PackedWaveVertex(px: 0, py: 0, pz: 0, pw: 1, nx: 0, ny: 0, nz: 1, nw: -8.5, u: 0, v: 0, vx: 0, vy: 0),
            count: cols * rows
        )

        var built: [UInt32] = []
        built.reserveCapacity(self.numU * self.numV * 6)
        for r in 0..<self.numV {
            let row0 = UInt32(r * cols)
            let row1 = UInt32((r + 1) * cols)
            for c in 0..<self.numU {
                let i00 = row0 + UInt32(c)
                let i10 = i00 + 1
                let i01 = row1 + UInt32(c)
                let i11 = i01 + 1
                built.append(i00)
                built.append(i01)
                built.append(i10)
                built.append(i10)
                built.append(i01)
                built.append(i11)
            }
        }
        self.indices = built

        self.alongSamples = Self.makeSamples(count: cols)
        self.acrossSamples = Self.makeSamples(count: rows)
        self.alongFade = Self.makeFade(count: cols)
        self.acrossFade = Self.makeFade(count: rows)
        var coords: [Float] = []
        coords.reserveCapacity(rows)
        for r in 0..<rows {
            coords.append(Float(r) / Float(rows - 1))
        }
        self.acrossCoord = coords

        self.prevPos = Array(repeating: .zero, count: n * n)
        self.currPos = Array(repeating: .zero, count: n * n)
        self.vel = Array(repeating: .zero, count: n * n)
        self.lattice = Array(repeating: .zero, count: 11 * 7 * 7)
        self.viewCtrl = Array(repeating: .zero, count: n * n)
        self.rowCurves = Array(repeating: .zero, count: n * cols)
        self.rowCurvesD = Array(repeating: .zero, count: n * cols)

        makeStartState()
    }

    // MARK: - Tables

    /// Uniform samples over the console's parametric extent with the cubic B-spline basis and its derivative per span.
    private static func makeSamples(count: Int) -> [SplineSample] {
        var out: [SplineSample] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let s = Float(i) / Float(count - 1) * parametricExtent
            let span = min(Int(s), spanCount - 1)
            let t = s - Float(span)
            out.append(SplineSample(span: span, w: basis(t), dw: basisDerivative(t)))
        }
        return out
    }

    /// Firmware `oldcrd.y` edge fade: `min(1, 10 min(i, 127 − i) / 127)` along both mesh directions.
    private static func makeFade(count: Int) -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let a = Float(i) / Float(count - 1)
            out.append(min(1.0, 10.0 * min(a, 1.0 - a)))
        }
        return out
    }

    @inline(__always)
    private static func basis(_ t: Float) -> SIMD4<Float> {
        let t2 = t * t
        let t3 = t2 * t
        let omt = 1.0 - t
        let inv6: Float = 1.0 / 6.0
        return SIMD4<Float>(
            omt * omt * omt * inv6,
            (3.0 * t3 - 6.0 * t2 + 4.0) * inv6,
            (-3.0 * t3 + 3.0 * t2 + 3.0 * t + 1.0) * inv6,
            t3 * inv6
        )
    }

    @inline(__always)
    private static func basisDerivative(_ t: Float) -> SIMD4<Float> {
        let omt = 1.0 - t
        return SIMD4<Float>(
            -0.5 * omt * omt,
            0.5 * (3.0 * t * t - 4.0 * t),
            0.5 * (-3.0 * t * t + 2.0 * t + 1.0),
            0.5 * t * t
        )
    }

    // MARK: - Lines (`custom_render_plugin` 0x4bed0 step, 0x4bce4 ends, 0x4ab04 noise)

    /// Hugo Elias integer hash, `1 − (y & 0x7fffffff) / 2^30` in `[-1, 1]`.
    @inline(__always)
    static func hashNoise(_ n: UInt32) -> Float {
        let x = (n << 13) ^ n
        let y = x &* (x &* x &* 15731 &+ 789_221) &+ 1_376_312_589
        return 1.0 - Float(y & 0x7fff_ffff) / 1_073_741_824.0
    }

    private struct LineParams {
        var timestep: Float
        var damping: Float
        var length: Float
        var tension: Float
        var perturbation: Float
        var endY: Float
        var endZ: Float
    }

    /// One fixed 1/60 s step of the lines.
    private func step(_ p: LineParams, dampingScale: Float = 1.0) {
        let n = Self.gridSize
        let mass = max(shape.inertia, 0.05)
        let k1 = p.tension / mass
        let k2 = 10.0 * p.tension / mass
        let rest1 = p.length
        let rest2 = 2.0 * p.length
        let noiseGain = p.perturbation * max(shape.turbulence, 0.0) / mass
        let dtSim = p.timestep * 0.0001
        let damp = min(max(p.damping * dampingScale * p.timestep, 0.0), 1.0)

        prevPos = currPos
        clock += p.timestep * 0.0001
        if clock > 10.0 {
            clock = 0.0
            clockWrapped = true
        }

        var counter = noiseCounter
        currPos.withUnsafeBufferPointer { posBuf in
            vel.withUnsafeMutableBufferPointer { velBuf in
                guard let pos = posBuf.baseAddress, let v = velBuf.baseAddress else { return }

                @inline(__always)
                func spring(_ i: Int, _ j: Int, _ rest: Float, _ k: Float) {
                    let d: SIMD3<Float> = pos[j] - pos[i]
                    let distSq = simd_length_squared(d)
                    guard distSq > 1e-24 else { return }
                    let dist = distSq.squareRoot()
                    let f: SIMD3<Float> = d * ((dist - rest) * k / dist)
                    v[i] += f
                    v[j] -= f
                }

                for row in 0..<n {
                    for col in 0..<n {
                        let i = row * n + col
                        if col > 0 { spring(i, i - 1, rest1, k1) }
                        if col > 1 { spring(i, i - 2, rest2, k2) }
                        if row > 0 { spring(i, i - n, rest1, k1) }
                        if row > 1 { spring(i, i - 2 * n, rest2, k2) }
                        let h1 = Self.hashNoise(counter &+ 1)
                        let h2 = Self.hashNoise(counter &+ 2)
                        let h3 = Self.hashNoise(counter &+ 3)
                        counter = counter &+ 3
                        v[i] += SIMD3<Float>(h1, h2, h3) * noiseGain
                    }
                }
            }
        }
        noiseCounter = counter

        for i in 0..<(n * n) {
            let vi = vel[i]
            currPos[i] += vi * dtSim
            vel[i] = vi - vi * damp
        }

        // The ends: smoothed clock, outward pull on the free end, anchored end on its Lissajous curve
        smoothClock += (clock - smoothClock) * 0.1
        let pull = p.timestep * 0.02 / mass
        for r in 0..<n {
            vel[r * n].x += pull
            let phase = Float(r) / 19.0 + smoothClock
            let y = p.endY * (0.5 * sinf(11.0 * phase) + 0.5)
            let z = p.endZ * 0.5 * (cosf(15.0 * phase) + 1.0)
            currPos[r * n + (n - 1)] = SIMD3<Float>(0.0, y, z)
            vel[r * n + (n - 1)] = .zero
        }
    }

    /// The console resets its lines to a state baked into its module (a run of these same lines). It is made the same
    /// way here, without firmware data: a sheet at rest with every line straight out from its anchor, settled for 600
    /// steps at 100 × `DAMPING`, run under `LINE1.mnu`'s base values at a `TIMESTEP` of 7.4 until the smoothed clock
    /// reaches the baked state's 4.37234, the first and last lines averaged into one, then the clock reset.
    private func makeStartState() {
        let n = Self.gridSize
        let base = LineParams(timestep: 4.0, damping: 0.0001, length: 0.306001, tension: 0.25,
                              perturbation: 0.0998587, endY: 0.4, endZ: 0.2)
        shape = WaveShapeTuning()
        for r in 0..<n {
            let phase = Float(r) / 19.0
            let y = base.endY * (0.5 * sinf(11.0 * phase) + 0.5)
            let z = base.endZ * 0.5 * (cosf(15.0 * phase) + 1.0)
            for c in 0..<n {
                currPos[r * n + c] = SIMD3<Float>(Float(n - 1 - c) * base.length, y, z)
                vel[r * n + c] = .zero
            }
        }
        prevPos = currPos
        clock = 0.0
        smoothClock = 0.0
        noiseCounter = 0

        for _ in 0..<600 {
            step(base, dampingScale: 100.0)
        }
        var fast = base
        fast.timestep = 7.4
        var guardSteps = 0
        while smoothClock < 4.37234 && guardSteps < 20_000 {
            step(fast)
            guardSteps += 1
        }

        for c in 0..<n {
            let avgP: SIMD3<Float> = (currPos[c] + currPos[(n - 1) * n + c]) * 0.5
            let avgV: SIMD3<Float> = (vel[c] + vel[(n - 1) * n + c]) * 0.5
            currPos[c] = avgP
            currPos[(n - 1) * n + c] = avgP
            vel[c] = avgV
            vel[(n - 1) * n + c] = avgV
        }
        prevPos = currPos
        clock = 0.0
        smoothClock = 0.0
        stepAccumulator = 0.0
        noiseCounter = 0
        clockWrapped = false
        latticeInitialized = false
        crossShare = 0.0
    }

    // MARK: - Lattice (`ffd_shader0..3.fpo`, decoded from the NV40 microcode and verified by emulation)

    /// Output `(x, y)` of `ffd_shader<n>` for the base lattice point `(U, V, W)` at `_Time = t`.
    @inline(__always)
    static func ffdShader(_ n: Int, _ u: Float, _ v: Float, _ w: Float, _ t: Float) -> SIMD2<Float> {
        switch n {
        case 0:
            let tt = t + 2400.0
            let x = 1.31 * u * u + 0.2 * u
            let rise: Float = (0.5 - v) * (1.0 - expf(-2.0 * u))
            let main: Float = rise * sinf(0.5 * tt * (1.0 - 0.8 * u) - 6.28 * u)
            let c1 = 0.833333 * (sinf(0.1 * tt) + 0.2)
            let c2 = 0.833333 * (sinf(0.1 * tt + 20.0) + 0.2)
            let g1 = expf(-50.0 * (u - c1) * (u - c1))
            let g2 = expf(-10.0 * (u - c2) * (u - c2))
            let ripple = sinf(15.7 * u - 0.13 * tt - 2.0) * 0.25
            return SIMD2<Float>(x, main + g1 - 0.15 * g2 + ripple)
        case 2:
            let x = 1.3 * u * u + 0.2 * u
            let envelope: Float = ffdEnvelope(u, t)
            return SIMD2<Float>(x, envelope * sinf(7.85 * u - 2.5 * t - 1.25))
        case 3:
            let x = 1.2 * u * u
            let rise: Float = 2.0 * (0.5 - v) * (1.0 - expf(-2.0 * u))
            let main: Float = rise * sinf(0.5 * t * (1.0 - 0.8 * u) - 6.28319 * u)
            let d1 = u - sinf(0.1 * t)
            let d2 = u - sinf(0.1 * t + 20.0)
            return SIMD2<Float>(x, main + expf(-50.0 * d1 * d1) - 0.15 * expf(-10.0 * d2 * d2))
        default:
            // `ffd_shader1` — the one every PS3 parameter set selects (`FFD SHADER 1`)
            let x = 1.3 * u * u + 0.2 * u - 0.15
            let envelope: Float = ffdEnvelope(u, t)
            let wave: Float = envelope * sinf(7.85 * u - 2.5 * t - 1.25)
            let c = 0.833333 * (sinf(0.1 * t) + 0.2)
            let bump = expf(-50.0 * (u - c) * (u - c))
            let y = wave + sinf(0.25 * t) * 0.5 + bump + sinf(t - 6.28 * w) * 0.125
            return SIMD2<Float>(x, y)
        }
    }

    /// Shared envelope of `ffd_shader1/2`: `0.24 (tanh(U − 0.5) + 1) (sin 2T + 3) e^(−0.0001 T)`.
    @inline(__always)
    private static func ffdEnvelope(_ u: Float, _ t: Float) -> Float {
        let sigmoid: Float = 0.24 * (tanhf(u - 0.5) + 1.0)
        let breathing: Float = sinf(2.0 * t) + 3.0
        return sigmoid * breathing * expf(-0.0001 * t)
    }

    private func updateLattice(params: XMBResolvedParams, shader: Int, frameDt: Float) {
        let handed = 10.0 * clock
        if !latticeInitialized {
            latticeInitialized = true
            latticeShader = shader
            latticeTime = handed
            crossShare = 0.0
        } else if clockWrapped {
            // Setting the clock back starts a crossing over from the time the lattice was last drawn at
            oldLatticeTime = latticeTime
            oldLatticeShader = latticeShader
            crossShare = 1.0
            latticeTime = handed
        } else {
            if crossShare > 0.0 {
                oldLatticeTime += max(handed - latticeTime, 0.0)
            }
            latticeTime = handed
        }
        clockWrapped = false
        if shader != latticeShader {
            // A change of `FFD SHADER` crosses over between the two programs the same way
            oldLatticeShader = latticeShader
            oldLatticeTime = latticeTime
            latticeShader = shader
            crossShare = 1.0
        }

        let share = min(max(crossShare, 0.0), 1.0)
        let alpha = share * share * (3.0 - 2.0 * share)
        let s1 = params.ffdScale1
        let off = params.ffdOffset
        let amp = shape.amplitude
        var raw = [SIMD3<Float>](repeating: .zero, count: 128)
        for k in 0..<4 {
            let w = Float(k) * 0.25
            for j in 0..<4 {
                let v = Float(j) * 0.25
                for i in 0..<8 {
                    let u = Float(i) * 0.125
                    var xy = Self.ffdShader(latticeShader, u, v, w, latticeTime)
                    if alpha > 0.0 {
                        let old = Self.ffdShader(oldLatticeShader, u, v, w, oldLatticeTime)
                        xy = xy + (old - xy) * alpha
                    }
                    raw[(k * 4 + j) * 8 + i] = SIMD3<Float>(
                        xy.x * s1.x + off.x,
                        xy.y * amp * s1.y + off.y,
                        off.z
                    )
                }
            }
        }
        if crossShare > 0.0 {
            crossShare = max(crossShare - 0.005 * frameDt * 60.0, 0.0)
        }

        // Edge-padded 8 × 4 × 4 → 11 × 7 × 7 (index −1..9 / −1..5 clamped), stored [k][j][i]
        for kz in 0..<7 {
            let cz = min(max(kz - 1, 0), 3)
            for jy in 0..<7 {
                let cy = min(max(jy - 1, 0), 3)
                for ix in 0..<11 {
                    let cx = min(max(ix - 1, 0), 7)
                    lattice[(kz * 7 + jy) * 11 + ix] = raw[(cz * 4 + cy) * 8 + cx]
                }
            }
        }
    }

    // MARK: - Deformation & Camera (`spline.elf` 0x3c68, 0x3bf0)

    private func deform(_ p: SIMD3<Float>, scale1: SIMD3<Float>, scale2: SIMD3<Float>, offset: SIMD3<Float>) -> SIMD3<Float> {
        let u: SIMD3<Float> = (p - offset) / scale1
        let clamped: SIMD3<Float> = simd_clamp(u, SIMD3<Float>(repeating: 0.0), SIMD3<Float>(repeating: 0.999))
        let q: SIMD3<Float> = clamped * SIMD3<Float>(8.0, 4.0, 4.0)
        let ix = Int(q.x)
        let iy = Int(q.y)
        let iz = Int(q.z)
        let wx = Self.basis(q.x - Float(ix))
        let wy = Self.basis(q.y - Float(iy))
        let wz = Self.basis(q.z - Float(iz))
        var sum = SIMD3<Float>.zero
        for c in 0..<4 {
            let zBase = (iz + c) * 7
            for b in 0..<4 {
                let wzy = wz[c] * wy[b]
                let rowBase = (zBase + iy + b) * 11 + ix
                let l0: SIMD3<Float> = lattice[rowBase] * wx[0]
                let l1: SIMD3<Float> = lattice[rowBase + 1] * wx[1]
                let l2: SIMD3<Float> = lattice[rowBase + 2] * wx[2]
                let l3: SIMD3<Float> = lattice[rowBase + 3] * wx[3]
                let l01: SIMD3<Float> = l0 + l1
                let l23: SIMD3<Float> = l2 + l3
                let row: SIMD3<Float> = (l01 + l23) * wzy
                sum += row
            }
        }
        let moved: SIMD3<Float> = u + sum
        return moved * scale2
    }

    // MARK: - Frame Update

    /// Steps the firmware cloth physics and the projection for one frame and leaves the sheet's 361 view-space
    /// control points in `viewCtrl`. The dense `513 × 193` surface is *not* built here: the renderer asks the GPU
    /// for it (`XMBSurfaceGPU` — the CPU then pays only for the physics and a 5776-byte upload, §3.11),
    /// or calls `update(...)` for the full CPU evaluation (fallback, self-test reference).
    public func updatePhysics(
        time: Float,
        dt: Float,
        aspect: Float,
        params: XMBResolvedParams,
        ffdModeOverride: Int? = nil,
        shape newShape: WaveShapeTuning = WaveShapeTuning()
    ) {
        let n = Self.gridSize
        shape = newShape
        let frameDt = min(max(dt, 0.0), 0.25)

        // 1. Lines at a fixed 60 Hz, whatever the frame rate (`0x4f814`)
        let lineParams = LineParams(
            timestep: max(params.timestep, 0.0),
            damping: max(params.damping, 0.0),
            length: max(params.length, 0.001),
            tension: max(params.tension, 0.0),
            perturbation: max(params.perturbation, 0.0),
            endY: params.endVec.y * newShape.foldDepth,
            endZ: params.endVec.z * newShape.foldDepth
        )
        stepAccumulator += frameDt * 60.0
        var steps = 0
        while stepAccumulator >= 1.0 && steps < Self.maxStepsPerFrame {
            step(lineParams)
            stepAccumulator -= 1.0
            steps += 1
        }
        if stepAccumulator >= 1.0 {
            stepAccumulator -= floorf(stepAccumulator)
        }

        // 2. Lattice at ten times the clock
        let shader = min(max(ffdModeOverride ?? params.ffdShader, 0), 3)
        updateLattice(params: params, shader: shader, frameDt: frameDt)

        // 3. Shaping, deformation, model & view → view-space control points
        let scale1 = simd_max(simd_abs(params.ffdScale1), SIMD3<Float>(repeating: 1e-3))
        let scale2 = params.ffdScale2
        let offset = params.ffdOffset
        let axisLen = simd_length(params.angAxis)
        let axis: SIMD3<Float> = axisLen > 1e-5 ? params.angAxis / axisLen : SIMD3<Float>(-1.0, 0.0, 0.0)
        let rotation = simd_matrix3x3(simd_quatf(angle: params.angRotDegrees * (.pi / 180.0), axis: axis))
        let translation = SIMD3<Float>(params.pos.x, params.pos.y, params.pos.z - Self.eyeDistance)

        let rollRad = newShape.rollDegrees * (.pi / 180.0)
        let pitchRad = newShape.pitchDegrees * (.pi / 180.0)
        let cameraShift = SIMD3<Float>(newShape.offset.x, newShape.offset.y, 0.0)
        let hasCameraTweak = rollRad != 0.0 || pitchRad != 0.0 || newShape.offset.x != 0.0 || newShape.offset.y != 0.0
        let pitchPivot = SIMD3<Float>(0.0, params.pos.y + 0.45, params.pos.z - Self.eyeDistance - 0.1)
        let pitchMat = simd_matrix3x3(simd_quatf(angle: pitchRad, axis: SIMD3<Float>(1.0, 0.0, 0.0)))
        let rollMat = simd_matrix3x3(simd_quatf(angle: rollRad, axis: SIMD3<Float>(0.0, 0.0, 1.0)))

        let a = min(max(stepAccumulator, 0.0), 1.0)
        let pinch = params.ffdParam1
        let width = max(newShape.ribbonWidth, 0.0)
        for i in 0..<(n * n) {
            let prevP: SIMD3<Float> = prevPos[i] * (1.0 - a)
            let currP: SIMD3<Float> = currPos[i] * a
            let p: SIMD3<Float> = prevP + currP
            let d = p.x - pinch
            var s: Float = 0.3
            if d >= 0.0 {
                let m = min(d / 5.0, 1.0)
                let smooth = m * m * (3.0 - 2.0 * m)
                s = 1.3 - cosf(d * (.pi * 0.5)) * (1.0 - smooth)
            }
            let spread = s * width
            let shaped = SIMD3<Float>(p.x, p.y * spread, p.z * spread)
            let world = deform(shaped, scale1: scale1, scale2: scale2, offset: offset)
            let rotated: SIMD3<Float> = rotation * world
            var viewPt: SIMD3<Float> = rotated + translation
            if hasCameraTweak {
                let rel: SIMD3<Float> = viewPt - pitchPivot
                let tilted: SIMD3<Float> = pitchMat * rel
                let pivoted: SIMD3<Float> = tilted + pitchPivot
                let rolled: SIMD3<Float> = rollMat * pivoted
                viewPt = rolled + cameraShift
            }
            viewCtrl[i] = viewPt
        }

        // 4. Projection (the console's `glFrustum`: 53°, near 0.1, far 1000; Metal clip z in `[0, w]`;
        //    `waveShape.zoom` scales the focal length)
        let fovRad = Self.firmwareFovyDegrees * (.pi / 180.0)
        let ys = (1.0 / tanf(fovRad * 0.5)) * max(newShape.zoom, 0.1)
        let xs = ys / max(aspect, 0.3)
        let zNear: Float = 0.1
        let zFar: Float = 1000.0
        let zA = zFar / (zNear - zFar)
        let zB = (zNear * zFar) / (zNear - zFar)
        projection = SurfaceProjection(scaleX: xs, scaleY: ys, zA: zA, zB: zB)
    }

    /// Physics **and** the dense surface on the CPU, in one call: the fallback when no Metal device or no
    /// `wave_surface` pipeline is available, and the reference the GPU kernel is verified against.
    public func update(
        time: Float,
        dt: Float,
        aspect: Float,
        params: XMBResolvedParams,
        ffdModeOverride: Int? = nil,
        shape newShape: WaveShapeTuning = WaveShapeTuning()
    ) {
        updatePhysics(
            time: time,
            dt: dt,
            aspect: aspect,
            params: params,
            ffdModeOverride: ffdModeOverride,
            shape: newShape
        )
        evaluateSurfaceOnCPU()
    }

    /// 5. Surface: curves along every control line first, then across the lines (`513 × 193 = 99 009` vertices).
    /// Called by `update(...)`; also the fallback of the GPU path when a compute encoder cannot be created.
    public func evaluateSurfaceOnCPU() {
        let n = Self.gridSize
        let cols = numU + 1
        let rows = numV + 1
        let xs = projection.scaleX
        let ys = projection.scaleY
        let zA = projection.zA
        let zB = projection.zB
        for line in 0..<n {
            let lineBase = line * n
            let outBase = line * cols
            for c in 0..<cols {
                let sample = alongSamples[c]
                let k = lineBase + sample.span
                let c0 = viewCtrl[k]
                let c1 = viewCtrl[k + 1]
                let c2 = viewCtrl[k + 2]
                let c3 = viewCtrl[k + 3]
                let p01: SIMD3<Float> = c0 * sample.w[0] + c1 * sample.w[1]
                let p23: SIMD3<Float> = c2 * sample.w[2] + c3 * sample.w[3]
                rowCurves[outBase + c] = p01 + p23
                let d01: SIMD3<Float> = c0 * sample.dw[0] + c1 * sample.dw[1]
                let d23: SIMD3<Float> = c2 * sample.dw[2] + c3 * sample.dw[3]
                rowCurvesD[outBase + c] = d01 + d23
            }
        }

        let normalScale = Self.normalScale
        let radiance = Self.sheetRadiance
        vertices.withUnsafeMutableBufferPointer { outBuf in
            guard let out = outBuf.baseAddress else { return }
            for r in 0..<rows {
                let sample = acrossSamples[r]
                let b0 = sample.span * cols
                let b1 = b0 + cols
                let b2 = b1 + cols
                let b3 = b2 + cols
                let w = sample.w
                let dw = sample.dw
                let rowFade = acrossFade[r] * radiance
                let lineCoord = acrossCoord[r]
                let outRow = r * cols
                for c in 0..<cols {
                    let q0 = rowCurves[b0 + c]
                    let q1 = rowCurves[b1 + c]
                    let q2 = rowCurves[b2 + c]
                    let q3 = rowCurves[b3 + c]
                    let p01: SIMD3<Float> = q0 * w[0] + q1 * w[1]
                    let p23: SIMD3<Float> = q2 * w[2] + q3 * w[3]
                    let pos: SIMD3<Float> = p01 + p23
                    let t01: SIMD3<Float> = q0 * dw[0] + q1 * dw[1]
                    let t23: SIMD3<Float> = q2 * dw[2] + q3 * dw[3]
                    let dAcross: SIMD3<Float> = t01 + t23
                    let e0 = rowCurvesD[b0 + c]
                    let e1 = rowCurvesD[b1 + c]
                    let e2 = rowCurvesD[b2 + c]
                    let e3 = rowCurvesD[b3 + c]
                    let s01: SIMD3<Float> = e0 * w[0] + e1 * w[1]
                    let s23: SIMD3<Float> = e2 * w[2] + e3 * w[3]
                    let dAlong: SIMD3<Float> = s01 + s23
                    let normal: SIMD3<Float> = simd_cross(dAcross, dAlong) * normalScale

                    out[outRow + c] = PackedWaveVertex(
                        px: pos.x * xs,
                        py: pos.y * ys,
                        pz: pos.z * zA + zB,
                        pw: -pos.z,
                        nx: normal.x,
                        ny: normal.y,
                        nz: normal.z,
                        nw: pos.z,
                        u: lineCoord,
                        v: rowFade * alongFade[c],
                        vx: pos.x,
                        vy: pos.y
                    )
                }
            }
        }
    }

    // MARK: - Sparse Surface Evaluation

    /// Curve point and derivative along one control line at column sample `a`, starting at control point `k`:
    /// the same four fetches and the same pairing of terms as `evaluateSurfaceOnCPU()`, so the two agree bit for bit.
    private func lineCurve(
        _ k: Int,
        _ a: SplineSample,
        _ p: inout SIMD3<Float>,
        _ d: inout SIMD3<Float>
    ) {
        let c0 = viewCtrl[k]
        let c1 = viewCtrl[k + 1]
        let c2 = viewCtrl[k + 2]
        let c3 = viewCtrl[k + 3]
        let p01: SIMD3<Float> = c0 * a.w[0] + c1 * a.w[1]
        let p23: SIMD3<Float> = c2 * a.w[2] + c3 * a.w[3]
        p = p01 + p23
        let d01: SIMD3<Float> = c0 * a.dw[0] + c1 * a.dw[1]
        let d23: SIMD3<Float> = c2 * a.dw[2] + c3 * a.dw[3]
        d = d01 + d23
    }

    /// One vertex of the dense mesh, evaluated straight from the control points of the last `updatePhysics`.
    /// Identical arithmetic to `evaluateSurfaceOnCPU()` — the sparkle emitter uses it when the sheet is built on
    /// the GPU: a few dozen points per frame instead of 99 009 (`OSXMB --selftest` checks them against the mesh).
    public func surfaceVertex(column: Int, row: Int) -> PackedWaveVertex {
        let n = Self.gridSize
        let c = min(max(column, 0), numU)
        let r = min(max(row, 0), numV)
        let a = alongSamples[c]
        let b = acrossSamples[r]
        var q0 = SIMD3<Float>.zero
        var e0 = SIMD3<Float>.zero
        var q1 = SIMD3<Float>.zero
        var e1 = SIMD3<Float>.zero
        var q2 = SIMD3<Float>.zero
        var e2 = SIMD3<Float>.zero
        var q3 = SIMD3<Float>.zero
        var e3 = SIMD3<Float>.zero
        lineCurve(b.span * n + a.span, a, &q0, &e0)
        lineCurve((b.span + 1) * n + a.span, a, &q1, &e1)
        lineCurve((b.span + 2) * n + a.span, a, &q2, &e2)
        lineCurve((b.span + 3) * n + a.span, a, &q3, &e3)

        let p01: SIMD3<Float> = q0 * b.w[0] + q1 * b.w[1]
        let p23: SIMD3<Float> = q2 * b.w[2] + q3 * b.w[3]
        let pos: SIMD3<Float> = p01 + p23
        let t01: SIMD3<Float> = q0 * b.dw[0] + q1 * b.dw[1]
        let t23: SIMD3<Float> = q2 * b.dw[2] + q3 * b.dw[3]
        let dAcross: SIMD3<Float> = t01 + t23
        let s01: SIMD3<Float> = e0 * b.w[0] + e1 * b.w[1]
        let s23: SIMD3<Float> = e2 * b.w[2] + e3 * b.w[3]
        let dAlong: SIMD3<Float> = s01 + s23
        let normal: SIMD3<Float> = simd_cross(dAcross, dAlong) * Self.normalScale

        return PackedWaveVertex(
            px: pos.x * projection.scaleX,
            py: pos.y * projection.scaleY,
            pz: pos.z * projection.zA + projection.zB,
            pw: -pos.z,
            nx: normal.x,
            ny: normal.y,
            nz: normal.z,
            nw: pos.z,
            u: acrossCoord[r],
            v: acrossFade[r] * Self.sheetRadiance * alongFade[c],
            vx: pos.x,
            vy: pos.y
        )
    }
}

// MARK: - Sparkle Surface Source

/// A wave surface the sparkle emitter can sample. The dense mesh (`vertices`) and the analytic point evaluation
/// (`surfaceVertex(column:row:)`) are the same surface: while the GPU builds the 99 009-vertex sheet, the emitter
/// still needs a few dozen positions per frame on the CPU, and evaluating them one by one is ~100× cheaper than
/// building the whole mesh there.
public protocol XMBWaveSurfaceSource {
    /// Vertices along a line (`numU + 1`) and across the lines (`numV + 1`).
    var surfaceColumnCount: Int { get }
    var surfaceRowCount: Int { get }
    /// Vertex `(column, row)`, row-major — exactly `vertices[row × surfaceColumnCount + column]` on the CPU path.
    func surfaceVertex(column: Int, row: Int) -> XMBSplineSimulator.PackedWaveVertex
}

extension XMBWaveSurfaceSource {
    /// Vertices of the dense mesh (`513 × 193 = 99 009` in production).
    public var surfaceVertexCount: Int { surfaceColumnCount * surfaceRowCount }

    /// Flat row-major index → vertex: a random index keeps the distribution the dense array gave the emitter.
    public func surfaceVertex(index: Int) -> XMBSplineSimulator.PackedWaveVertex {
        surfaceVertex(column: index % surfaceColumnCount, row: index / surfaceColumnCount)
    }
}

extension XMBSplineSimulator: XMBWaveSurfaceSource {
    public var surfaceColumnCount: Int { numU + 1 }
    public var surfaceRowCount: Int { numV + 1 }
}

// MARK: - GPU Surface Kernel Inputs (`XMBSurfaceGPU`)

extension XMBSplineSimulator {
    /// The static B-spline tables flattened for Metal: they depend only on the mesh resolution, so the kernel's
    /// caller builds them once. `along*` are indexed by column (`numU + 1`), `across*` by row (`numV + 1`).
    public struct SurfaceTables {
        public var alongSpan: [UInt32]
        public var alongW: [SIMD4<Float>]
        public var alongDW: [SIMD4<Float>]
        public var alongFade: [Float]
        public var acrossSpan: [UInt32]
        public var acrossW: [SIMD4<Float>]
        public var acrossDW: [SIMD4<Float>]
        public var acrossFade: [Float]
        public var acrossCoord: [Float]
    }

    public func surfaceTables() -> SurfaceTables {
        var alongSpan: [UInt32] = []
        var alongW: [SIMD4<Float>] = []
        var alongDW: [SIMD4<Float>] = []
        alongSpan.reserveCapacity(alongSamples.count)
        alongW.reserveCapacity(alongSamples.count)
        alongDW.reserveCapacity(alongSamples.count)
        for sample in alongSamples {
            alongSpan.append(UInt32(sample.span))
            alongW.append(sample.w)
            alongDW.append(sample.dw)
        }
        var acrossSpan: [UInt32] = []
        var acrossW: [SIMD4<Float>] = []
        var acrossDW: [SIMD4<Float>] = []
        acrossSpan.reserveCapacity(acrossSamples.count)
        acrossW.reserveCapacity(acrossSamples.count)
        acrossDW.reserveCapacity(acrossSamples.count)
        for sample in acrossSamples {
            acrossSpan.append(UInt32(sample.span))
            acrossW.append(sample.w)
            acrossDW.append(sample.dw)
        }
        return SurfaceTables(
            alongSpan: alongSpan,
            alongW: alongW,
            alongDW: alongDW,
            alongFade: alongFade,
            acrossSpan: acrossSpan,
            acrossW: acrossW,
            acrossDW: acrossDW,
            acrossFade: acrossFade,
            acrossCoord: acrossCoord
        )
    }

    /// The sheet's 361 view-space control points of the last `updatePhysics`, uploaded to the GPU kernel (5776 B).
    public var surfaceControlPoints: [SIMD3<Float>] { viewCtrl }

    /// Projection constants of the last `updatePhysics`.
    public var surfaceProjection: SurfaceProjection { projection }

    /// Control points per cloth line: the kernel's stride from a line to the next.
    public static var surfaceLineStride: Int { gridSize }
    /// Normal multiplier (`cross(dP/dacross, dP/dalong) × 112`) and sheet radiance (`oldcrd.y` scale).
    public static var surfaceNormalScale: Float { normalScale }
    public static var surfaceSheetRadiance: Float { sheetRadiance }
}

// MARK: - Headless Self-Test (`OSXMB --selftest`)

extension XMBSplineSimulator {
    public struct SelfTestStatistics {
        public var finite: Bool
        public var onScreenShare: Float
        public var medianDepth: Float
        public var medianMotion: Float
    }

    private static func median(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    /// Runs the wave under the default (`day`) parameter set and measures it the way the console's frames were
    /// measured: share of the mesh on a 16:9 screen, median view depth on screen, median NDC motion per frame.
    static func selfTestStatistics(seconds: Float) -> SelfTestStatistics {
        let sim = XMBSplineSimulator(numU: 128, numV: 64)
        let params = XMBResolvedParams()
        let frames = max(Int(seconds * 60.0), 2)
        var finite = true
        var shareSum: Float = 0.0
        var shareCount: Float = 0.0
        var depths: [Float] = []
        var motions: [Float] = []
        var previous: [SIMD2<Float>] = []
        for frame in 0..<frames {
            sim.update(time: 0.0, dt: 1.0 / 60.0, aspect: 16.0 / 9.0, params: params)
            let phase = frame % 30
            guard phase <= 1 else { continue }
            var ndc: [SIMD2<Float>] = []
            ndc.reserveCapacity(sim.vertices.count)
            var onScreen = 0
            for v in sim.vertices {
                if !(v.px.isFinite && v.py.isFinite && v.pz.isFinite && v.pw.isFinite && v.nx.isFinite && v.ny.isFinite && v.nz.isFinite) {
                    finite = false
                }
                let w = max(v.pw, 1e-4)
                let p = SIMD2<Float>(v.px / w, v.py / w)
                ndc.append(p)
                if abs(p.x) <= 1.0 && abs(p.y) <= 1.0 && v.pw > 0.1 {
                    onScreen += 1
                    if phase == 0 {
                        depths.append(v.pw)
                    }
                }
            }
            if phase == 0 {
                shareSum += Float(onScreen) / Float(max(sim.vertices.count, 1))
                shareCount += 1.0
                previous = ndc
            } else if previous.count == ndc.count {
                var frameMotion: [Float] = []
                for i in 0..<ndc.count where abs(ndc[i].x) <= 1.0 && abs(ndc[i].y) <= 1.0 {
                    frameMotion.append(simd_length(ndc[i] - previous[i]))
                }
                if !frameMotion.isEmpty {
                    motions.append(median(frameMotion))
                }
            }
        }
        return SelfTestStatistics(
            finite: finite,
            onScreenShare: shareSum / max(shareCount, 1.0),
            medianDepth: median(depths),
            medianMotion: median(motions)
        )
    }
}
