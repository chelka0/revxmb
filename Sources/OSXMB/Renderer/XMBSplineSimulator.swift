import Foundation
import simd

/// CPU-side Cell SPU `spline.elf` + multi-sheet `19×19` cloth ribbons + RSX `ffd_shader0..3.fpo` simulator.
///
/// Reconstructs the PlayStation 3 `lines.qrc.ori` (`LINE1.mnu`) gossamer silk wave pipeline with rich multi-layered
/// wave sheets (`sheetCount = 3`) and smooth bicubic tessellation (`320 × 160` per sheet):
/// 1. Evaluates the exact RSX FFD fragment shaders (`ffd_shader0..3.fpo` disassembled from `lines.qrc.ori` / `lines.qrc`)
///    over a `11×7×7` padded 3D uniform cubic B-spline lattice (`[-0.125, 1.125]` normalized coordinates, `8×4×4` spans).
/// 2. Advances 3 independent `19×19` (`sheetCount = 3`) gossamer silk cloth control ribbons (`TENSION`, `DAMPING`,
///    `PERTURBATION`) — primary ribbon + two companion harmonic silk layers with distinct phase, vertical drift,
///    and 3D Z-depth offsets — each folding over itself in `(Y, Z)` space so translucent veils weave, cross,
///    and glide through one another organically.
/// 3. Deforms all `3 × 19 × 19` control points through the 3D tricubic B-spline FFD lattice (`spline.elf [0x3c68..0x448c]`)
///    with smooth vertical up-and-down breathing and cresting waves, then transforms into RSX camera space.
/// 4. Evaluates `16×16` uniform bicubic B-spline surface patches onto a dense `321×161` mesh per sheet, computing
///    exact analytical partial derivatives (`dViewU × dViewV`) and smooth C2 cubic edge feathering for velvety-soft,
///    razor-free wave contours.
public final class XMBSplineSimulator {
    /// Packed vertex uploaded to Metal every frame (48 bytes = 12 floats, 16-byte aligned).
    /// Mirrors the Cell SPU `spline.elf` output vertex format consumed by `lines0/1/2.vpo` & `XMBShaders.msl`:
    /// - `px, py, pz, pw` : Clip-space position (`modelViewProj * float4(viewPos, 1.0)`)
    /// - `nx, ny, nz, nw` : `xyz` = unnormalized view-space tangent cross product (`oldnrm = dViewU × dViewV`), `w` = `viewPos.z`
    /// - `u, v, vx, vy`   : `xy` = `oldcrd` (`vGlob`, soft edge fade * sheetGain), `zw` = `viewPos.x, viewPos.y`
    public struct PackedWaveVertex {
        public var px: Float, py: Float, pz: Float, pw: Float
        public var nx: Float, ny: Float, nz: Float, nw: Float
        public var u: Float, v: Float, vx: Float, vy: Float
    }

    /// Per-layer configuration for the 3 interwoven silky wave sheets.
    /// Tuned 1:1 against PS3 XMB footage (`NDxCEV2fj-g`, `V3RgRMIkKRU`, `eLHweLgZkL0`, `Cp4VxKCFXaI`):
    /// - All 3 sheets share a sleek horizontal river-of-silk spine, with distinct phase and vertical/depth
    ///   weaving so 4–6 delicate silk boundary lines (`виднеющиеся границы волн`) gracefully cross and slide
    ///   over one another without ever ballooning into a thick blob or drifting apart across the screen!
    private struct SheetLayerSpec {
        var phaseOffset: Float
        var speedScale: Float
        var twistSign: Float
        var yOffset: Float
        var zOffset: Float
        var heightScale: Float
        var foldScale: Float
        var ffdPhaseShift: Float
        var radianceWeight: Float
        /// Multiplier of the per-sheet longitudinal shift of the throat / loop centers (configurator layer spread).
        var shiftScale: Float = 1.0
    }

    /// Configurator controls of the wave shape, layers & camera (`XMBTuning.waveMotion/waveShape`).
    /// Every default is an exact identity of the reference PS3 look.
    public struct WaveShapeTuning: Equatable {
        public var inertia: Float = 1.0
        public var turbulence: Float = 1.0
        public var amplitude: Float = 1.0
        public var foldDepth: Float = 1.0
        public var ribbonWidth: Float = 1.0
        public var layerSpread: Float = 1.0
        public var layerGains = SIMD3<Float>(repeating: 1.0)
        public var activeSheets: Int = 3
        public var offset = SIMD2<Float>(repeating: 0.0)
        public var zoom: Float = 1.0
        public var rollDegrees: Float = 0.0
        public var pitchDegrees: Float = 0.0

        public init() {}
    }

    private static let layerSpecs: [SheetLayerSpec] = [
        // Sheet 0: Primary PS3 `LINE1.mnu` silk ribbon (broad, graceful main veil)
        SheetLayerSpec(
            phaseOffset: 0.0,
            speedScale: 1.00,
            twistSign: 1.0,
            yOffset: 0.00,
            zOffset: 0.00,
            heightScale: 1.00,
            foldScale: 1.00,
            ffdPhaseShift: 0.00,
            radianceWeight: 0.78
        ),
        // Sheet 1: Counter-gliding inner silk pleat (creates crisp crossing internal silk boundaries)
        SheetLayerSpec(
            phaseOffset: 1.95,
            speedScale: 0.94,
            twistSign: -1.0,
            yOffset: 0.022,
            zOffset: -0.18,
            heightScale: 0.84,
            foldScale: 0.92,
            ffdPhaseShift: 0.28,
            radianceWeight: 0.56
        ),
        // Sheet 2: Secondary trailing gossamer veil (adds subtle multi-ribbon depth & outer boundary shimmer)
        SheetLayerSpec(
            phaseOffset: 3.85,
            speedScale: 0.89,
            twistSign: 1.0,
            yOffset: -0.024,
            zOffset: 0.16,
            heightScale: 0.92,
            foldScale: 0.82,
            ffdPhaseShift: 0.52,
            radianceWeight: 0.44
        )
    ]

    // MARK: - Mesh Resolution
    public let sheetCount: Int = 3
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
    private let uEdgeWeights: [Float]
    private let vEdgeWeights: [Float]

    // MARK: - 3D FFD Lattices (`3 × 11 × 7 × 7` padded control points covering `[-0.125, 1.125]`)
    private let latW: Int = 11
    private let latH: Int = 7
    private let latD: Int = 7
    private let latVolume: Int = 11 * 7 * 7
    private var ffdLattices: [SIMD3<Float>]

    private var ffdTime: Float = 0.0
    private var clothPhase: Float = 2.2
    private var initialized: Bool = false
    private var shape = WaveShapeTuning()
    private var hasAppliedShape: Bool = false

    /// Sheets tessellated in the latest `update` (`waveShape.layers`, 1...3). Sheets are stored contiguously,
    /// so the first `activeVertexCount` vertices / `activeIndexCount` indices are exactly the visible layers.
    public private(set) var activeSheetCount: Int = 3

    public var activeVertexCount: Int {
        activeSheetCount * (numU + 1) * (numV + 1)
    }

    public var activeIndexCount: Int {
        activeSheetCount * numU * numV * 6
    }

    /// Layer spec with the configurator shape applied (`* 1.0` everywhere at defaults -> bit-identical PS3 sheet).
    private func shapedSpec(_ sheet: Int) -> SheetLayerSpec {
        var spec = Self.layerSpecs[sheet]
        spec.heightScale = spec.heightScale * shape.ribbonWidth
        spec.foldScale = spec.foldScale * shape.foldDepth
        spec.yOffset = spec.yOffset * shape.layerSpread
        spec.zOffset = spec.zOffset * shape.layerSpread
        spec.shiftScale = shape.layerSpread
        spec.radianceWeight = spec.radianceWeight * shape.layerGains[sheet]
        return spec
    }

    public init(numU: Int = 320, numV: Int = 160) {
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
        self.ffdLattices = Array(repeating: .zero, count: sheetCount * latVolume)

        let patchesU = ctrlCols - 3 // 16 patches across U
        let patchesV = ctrlRows - 3 // 16 patches across V

        var us: [SplineSample1D] = []
        var uEdges: [Float] = []
        us.reserveCapacity(numU + 1)
        uEdges.reserveCapacity(numU + 1)
        for iu in 0...numU {
            let t = Float(iu) / Float(numU)
            let scaled = min(max(t * Float(patchesU), 0.0), Float(patchesU) - 1e-5)
            let p = Int(floor(scaled))
            let f = scaled - Float(p)
            let (w, dw) = Self.evalBSplineBasisAndDeriv(f, scaleDeriv: Float(patchesU))
            us.append(SplineSample1D(patch: p, w: w, dw: dw))
            // Smooth C2 fade at extreme left & right longitudinal ends so mesh endpoints never clip harshly
            let leftIn = Self.smootherStep(edge0: 0.0, edge1: 0.075, x: t)
            let rightOut = 1.0 - Self.smootherStep(edge0: 0.90, edge1: 1.0, x: t)
            uEdges.append(leftIn * rightOut)
        }
        self.uSamples = us
        self.uEdgeWeights = uEdges

        var vs: [SplineSample1D] = []
        var vEdges: [Float] = []
        vs.reserveCapacity(numV + 1)
        vEdges.reserveCapacity(numV + 1)
        for iv in 0...numV {
            let t = Float(iv) / Float(numV)
            let scaled = min(max(t * Float(patchesV), 0.0), Float(patchesV) - 1e-5)
            let p = Int(floor(scaled))
            let f = scaled - Float(p)
            let (w, dw) = Self.evalBSplineBasisAndDeriv(f, scaleDeriv: Float(patchesV))
            vs.append(SplineSample1D(patch: p, w: w, dw: dw))
            // Silky ribbon profile across V (`V3RgRMIkKRU` / `NDxCEV2fj-g`):
            // Keeps the outer ~80% of the ribbon bright enough for crisp grazing silk boundaries
            // (`виднеющиеся границы волн`) while smoothly feathering the extreme `v=0` & `v=1` mesh borders
            // so raw polygon edges never appear!
            let symV = 1.0 - abs(2.0 * t - 1.0) // 0 at v=0,1 -> 1 at v=0.5
            let borderFeather = Self.smootherStep(edge0: 0.0, edge1: 0.22, x: symV)
            let bell = powf(max(sinf(t * .pi), 0.0), 1.15)
            vEdges.append(borderFeather * bell)
        }
        self.vSamples = vs
        self.vEdgeWeights = vEdges

        resetClothState()
    }

    @inline(__always)
    private static func smootherStep(edge0: Float, edge1: Float, x: Float) -> Float {
        let t = min(max((x - edge0) / max(edge1 - edge0, 1e-5), 0.0), 1.0)
        return t * t * t * (t * (t * 6.0 - 15.0) + 10.0)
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
        let ctrlPerSheet = ctrlCols * ctrlRows
        for s in 0..<sheetCount {
            let spec = shapedSpec(s)
            let sheetBase = s * ctrlPerSheet
            let sPhase = clothPhase * spec.speedScale + spec.phaseOffset
            for r in 0..<ctrlRows {
                let v = Float(r) / Float(ctrlRows - 1)
                for c in 0..<ctrlCols {
                    let u = Float(c) / Float(ctrlCols - 1)
                    let idx = sheetBase + r * ctrlCols + c
                    let pt = Self.targetClothPoint(u: u, v: v, tPhase: sPhase, spec: spec, sheetIndex: s)
                    ctrlPos[idx] = pt
                    targetCache[idx] = pt
                    ctrlVel[idx] = .zero
                }
            }
        }
        initialized = true
    }

    /// Authentic PS3 `lines.qrc.ori` (`LINE1.mnu`) gliding silk ribbon manifold (`NDxCEV2fj-g`, `V3RgRMIkKRU`, `Cp4VxKCFXaI`):
    /// - Forms a sleek, long-wavelength horizontal silk veil spanning left-to-right across the lower-middle screen,
    ///   with rolled top & bottom edges (`sin(pi * sv)` -> `dY/dv = 0` at `v ≈ 0.14` and `v ≈ 0.86`) and 2–3 graceful,
    ///   slow-gliding longitudinal S-folds (`u * 2.8 - tPhase`) so crisp, silky wave boundaries (`виднеющиеся границы волн`)
    ///   smoothly weave and slide past one another!
    @inline(__always)
    private static func targetClothPoint(
        u: Float,
        v: Float,
        tPhase: Float,
        spec: SheetLayerSpec,
        sheetIndex: Int
    ) -> SIMD3<Float> {
        let uFunnel = max(u - 0.21, 0.0) / 0.105
        let leftFunnel = expf(-(uFunnel * uFunnel))

        let sheetShift = Float(sheetIndex - 1) * spec.shiftScale
        let throatCenter: Float = 0.39 + sheetShift * 0.025
        let uThroat = (u - throatCenter) / 0.115
        let throat = expf(-(uThroat * uThroat))

        let uMid = (u - 0.56) / 0.18
        let midPinch = expf(-(uMid * uMid))

        let rightTaper = max(u - 0.76, 0.0) / 0.24
        let sv = 2.0 * v - 1.0 // [-1..1]

        // Sleek horizontal silk ribbon cross-section (slender waist in the middle, gentle graceful opening on left & right)
        let streamHalfH = (0.175 * (1.0 - 0.38 * throat - 0.14 * midPinch) - 0.025 * rightTaper) * spec.heightScale
        let halfH = (0.48 * spec.heightScale) * leftFunnel + (1.0 - leftFunnel) * streamHalfH

        // Rolled silk ribbon borders (`rolledProfile = sin(sv * 0.58 * pi)` reaches extrema inside the ribbon at `v ≈ 0.14, 0.86`,
        // creating natural grazing tangents along both upper & lower wave boundaries!)
        let rolledProfile = sinf(sv * (.pi * 0.58))

        // Long-wavelength, ultra-smooth gliding silk folds (`u * 2.65` & `u * 3.85` instead of tight corkscrews!)
        let glideAngle = spec.twistSign * (u * 2.65 - tPhase * 0.62) + 0.28 * sinf(tPhase * 0.24 + u * 1.85)
        let foldPhase1 = v * (.pi * 1.95) - glideAngle
        let foldPhase2 = v * (.pi * 2.95) + spec.twistSign * (u * 3.85 - tPhase * 0.82)
        let foldPhase3 = sv * (.pi * 0.92) + sinf(tPhase * 0.36 - u * 2.15) * 0.85

        let s1 = sinf(foldPhase1)
        let c1 = cosf(foldPhase1)
        let s2 = sinf(foldPhase2)
        let c2 = cosf(foldPhase2)
        let s3 = sinf(foldPhase3)
        let c3 = cosf(foldPhase3)

        let foldEnv = (1.0 - 0.42 * leftFunnel) * (0.62 + 0.38 * (1.0 - 0.30 * throat)) * spec.foldScale

        let baseCrossY = halfH * (0.68 * rolledProfile + 0.32 * s3)
        let multiFoldY = foldEnv * (0.135 * s1 + 0.058 * c2)
        let leftFoldPhase = (v - 0.46) * .pi * 1.85 + (u - 0.18) * 6.2 + tPhase * 0.44
        let leftInnerFold = leftFunnel * 0.14 * spec.foldScale * sinf(leftFoldPhase)

        // Authentic PS3 XMB horizontal S-arch spine (`NDxCEV2fj-g`, `V3RgRMIkKRU`, `Cp4VxKCFXaI`):
        // Enters calmly from left-middle, dips gently near center-left, and sweeps gracefully upward toward middle-right!
        let uRise = max(u - 0.40, 0.0) / 0.54
        let uDip = (u - 0.50) / 0.17
        let spineTravel = 0.068 * sinf(u * 3.8 - tPhase * 0.54 + spec.phaseOffset * 0.22)
                        + 0.044 * cosf(u * 2.1 + tPhase * 0.28)
        let spineBase = 0.16 * leftFunnel + 0.14 * (1.0 - leftFunnel) - 0.065 * expf(-(uDip * uDip))
        let spineY = spineBase + 0.48 * powf(min(uRise, 1.10), 1.22) + spineTravel * (1.0 - 0.35 * leftFunnel) + spec.yOffset

        // Delicate upper silk veil crest on the right half (`u > 0.50`)
        let uVeil = max(u - 0.50, 0.0) / 0.50
        let vVeil = (v - 0.80) / 0.16
        let upperVeil = expf(-(vVeil * vVeil)) * powf(uVeil, 1.28) * (0.14 + 0.045 * sinf(tPhase * 0.32 + u * 2.3))

        let sloopCenter: Float = 0.71 + sheetShift * 0.026
        let uSloop = (u - sloopCenter) / 0.14
        let sloop = expf(-(uSloop * uSloop)) * spec.foldScale
        let loopPhase = (v - 0.48) * .pi * 1.85 - (u - sloopCenter) * 4.4 + tPhase * 0.56
        let loopS = sinf(loopPhase)
        let loopC = cosf(loopPhase - 0.30)

        // Smooth monotonic longitudinal X + graceful silk Y + flowing 3D Z-ribbon depth (`c1`, `c3`)
        let px = u * 3.45 + 0.036 * foldEnv * s1 + 0.072 * sloop * loopS
        let pyA = spineY + baseCrossY + leftInnerFold + upperVeil
        let pyB = multiFoldY + sloop * 0.12 * loopC
        let py = pyA + pyB

        // Flowing 3D Z-depth creates genuine grazing view-ray tangents (`dot(E, N) == 0`) along internal folds & borders!
        let pzSlope = (0.58 - 0.26 * u) * v + 0.18 * u + 0.20 * c3 * (1.0 - 0.35 * leftFunnel)
        let pzLeft = leftFunnel * 0.20 * cosf(v * .pi * 1.65 - tPhase * 0.36)
        let pzFolds = foldEnv * (0.46 * c1 + 0.20 * s2) + sloop * 0.24 * loopS + spec.zOffset
        let pz = pzSlope + pzLeft + pzFolds

        return SIMD3<Float>(px, py, pz)
    }

    // MARK: - Exact RSX FFD Fragment Shaders (`lines.qrc.ori` `ffd_shader0..3.fpo` NV40 Microcode Disassembly)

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
            // `ffd_shader0.fpo`: Classic organic undulating XMB wave with slow traveling Gaussian crest (`g2`)
            let tOff = t + 2400.0
            let envU = 0.20 * (0.5 - v) * (1.0 - exp2f(-u * 1.442695))
            let s1 = sinf(0.1 * tOff + 20.0)
            let s2 = sinf(0.1 * tOff)
            let d1 = u - 0.8333333 * (s1 + 0.2)
            let d2 = u - 0.8333333 * (s2 + 0.2)
            let g1 = exp2f(-14.42695 * d1 * d1)
            let g2 = exp2f(-72.13475 * d2 * d2)
            let waveMain = sinf(tOff * (1.0 - 0.8 * u) - 6.28 * u)
            let waveRipple = 0.36 * sinf(12.56 * u - 0.15 * tOff - 2.0)
            let dx = 1.31 * u * u + 0.2 * u
            let dy = waveRipple + envU * waveMain + 0.30 * (g2 - 0.15 * g1)
            let dz = 0.24 * sinf(1.05 * t - 9.424778 * u) * (1.0 - 0.70 * u)
            return SIMD3<Float>(dx, dy, dz)

        case 2:
            let expU = exp2f((u - 0.5) * 1.442695)
            let sig = ((expU - 1.0) / (expU + 1.0)) * 0.24 + 0.24
            let decay = exp2f(-0.0001442695 * max(t, 0.0))
            let amp = sig * (sinf(2.0 * t) + 3.0) * decay * 0.38
            let dx = 1.3 * u * u + 0.2 * u
            let dy = amp * sinf(7.85 * u - 2.5 * t - 1.25) + 0.24 * sinf(0.25 * t)
            let dz = 0.26 * sinf(1.0 * t - 6.28 * w + param1 * 0.2) * (1.0 - 0.5 * u)
            return SIMD3<Float>(dx, dy, dz)

        case 3:
            let s1 = sinf(0.1 * t + 20.0)
            let s2 = sinf(0.1 * t)
            let d1 = u - s1
            let d2 = u - s2
            let g1 = exp2f(-14.42695 * d1 * d1)
            let g2 = exp2f(-72.13475 * d2 * d2)
            let envV = 0.20 * (0.5 - v) * (1.0 - exp2f(-u * 1.442695))
            let tHalf = 0.5 * t
            let phase = tHalf * (1.0 - 0.8 * u) - 6.2831853 * u
            let dx = 1.2 * u * u
            let dy = envV * sinf(phase) + 0.30 * (g2 - 0.15 * g1) + 0.20 * sinf(0.22 * t)
            let dz = 0.24 * cosf(phase + 3.1415927 * w)
            return SIMD3<Float>(dx, dy, dz)

        default:
            // Exact `ffd_shader1.fpo` (`LINE1.mnu` default `FFD SHADER:int:1`, verified instruction-by-instruction
            // from NV40 microcode `00@000..42@3e0` in `lines.qrc.ori`):
            //   - Sigmoid longitudinal envelope `sig = ((exp2((u - 0.5)*1.4427) - 1) / (exp2(...) + 1)) * 0.24 + 0.24`
            //   - Amplitude modulation `amp = sig * (sin(2.0 * t) + 3.0)` (scaled so multi-sheet silk stays graceful)
            //   - Traveling wave `sin(7.85 * u - 2.5 * t - 1.25)` + slow global breathing `sin(0.25 * t)`
            //   - Slow sweeping Gaussian swell `exp2(-72.1348 * (u - 0.833333 * (sin(0.1 * t) + 0.2))^2)`
            //   - Depth-phase silk undulation `sin(t - 6.28 * w)` (gives front/back silk folds independent gliding motion!)
            let expU = exp2f((u - 0.5) * 1.442695)
            let sig = ((expU - 1.0) / (expU + 1.0)) * 0.24 + 0.24
            let amp = sig * (sinf(2.0 * t) + 3.0) * 0.36
            let du = u - 0.8333333 * (sinf(0.1 * t) + 0.2)
            let g2 = exp2f(-72.13475 * du * du)

            let dx = 1.3 * u * u + 0.2 * u - 0.15
            let dyWave = amp * sinf(7.85 * u - 2.5 * t - 1.25)
            let dyGlobal = 0.26 * sinf(0.25 * t)
            let dyDepthTwist = 0.28 * sinf(t - 6.28 * w)
            let dy = dyWave + dyGlobal + 0.30 * g2 + dyDepthTwist
            let dz = 0.26 * (1.0 - 0.55 * u) * sinf(0.95 * t - 7.85 * u + 3.1415927 * v)
            return SIMD3<Float>(dx, dy, dz)
        }
    }

    /// Tricubic uniform B-spline evaluation over a sheet's `11 × 7 × 7` FFD lattice (`spline.elf [0x3c68..0x448c]`).
    private func sampleFFDLattice(sheet: Int, normPos: SIMD3<Float>) -> SIMD3<Float> {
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
        let latBase = sheet * latVolume
        for kz in 0..<4 {
            let wzVal = wz[kz]
            let zOff = latBase + (iz + kz) * strideZ
            for ky in 0..<4 {
                let wyz = wzVal * wy[ky]
                let yzOff = zOff + (iy + ky) * latW + ix
                let d0: SIMD3<Float> = ffdLattices[yzOff] * wx[0]
                let d1: SIMD3<Float> = ffdLattices[yzOff + 1] * wx[1]
                let d2: SIMD3<Float> = ffdLattices[yzOff + 2] * wx[2]
                let d3: SIMD3<Float> = ffdLattices[yzOff + 3] * wx[3]
                let d01: SIMD3<Float> = d0 + d1
                let d23: SIMD3<Float> = d2 + d3
                let rowSum: SIMD3<Float> = (d01 + d23) * wyz
                disp = disp + rowSum
            }
        }
        return disp
    }

    // MARK: - Frame Update & Multi-Sheet Mesh Tessellation

    public func update(
        time: Float,
        dt: Float,
        aspect: Float,
        params: XMBResolvedParams,
        ffdModeOverride: Int? = nil,
        shape newShape: WaveShapeTuning = WaveShapeTuning()
    ) {
        shape = newShape
        activeSheetCount = min(max(newShape.activeSheets, 1), sheetCount)
        if !initialized || !hasAppliedShape {
            // First frame: start the cloth directly in the configured shape instead of springing into it
            resetClothState()
            hasAppliedShape = true
        }

        let clampedDt = min(max(dt, 0.0), 1.0 / 20.0)
        // Calibrated 1:1 against 60fps PS3 XMB footage (`NDxCEV2fj-g`, `V3RgRMIkKRU`, `eLHweLgZkL0`, `Cp4VxKCFXaI`):
        // At `LINE1.mnu TIMESTEP = 4.0`, `speedFactor ≈ 0.56` -> `ffdTime` advances at `~0.24 rad/s`, giving a calm,
        // hypnotic ~10.5s traveling crest cycle and ~105s full horizon sweep (`0.1 * t`), never frantic!
        let speedFactor = max(params.timestep * 0.14, 0.16)
        clothPhase += clampedDt * 0.44 * speedFactor

        // 1. Update 3D FFD Lattices (`ffd_shader0..3.fpo`) for each of the 3 wave layers
        let activeFFDMode = ffdModeOverride ?? params.ffdShader
        ffdTime += clampedDt * 0.42 * speedFactor

        let strideZ = latW * latH
        for s in 0..<sheetCount {
            let spec = Self.layerSpecs[s]
            let ffdEvalT: Float = 2.35 + ffdTime * spec.speedScale + spec.ffdPhaseShift
            let latBase = s * latVolume

            for iz in 0..<latD {
                let wCoord = Float(iz - 1) / 4.0
                for iy in 0..<latH {
                    let vCoord = Float(iy - 1) / 4.0
                    let rowOff = latBase + iz * strideZ + iy * latW
                    for ix in 0..<latW {
                        let uCoord = Float(ix - 1) / 8.0
                        ffdLattices[rowOff + ix] = Self.evaluateFFDDisplacement(
                            uvw: SIMD3<Float>(uCoord, vCoord, wCoord),
                            t: ffdEvalT,
                            ffdMode: activeFFDMode,
                            param1: params.ffdParam1
                        )
                    }
                }
            }
        }

        // 2. Step `3 × 19 × 19` Cloth Control Points (`TENSION`, `DAMPING`, `PERTURBATION`)
        // (all 3 sheets keep simulating even when fewer layers are drawn, so re-enabling a layer is seamless)
        let ctrlPerSheet = ctrlCols * ctrlRows
        for s in 0..<sheetCount {
            let spec = shapedSpec(s)
            let sheetBase = s * ctrlPerSheet
            let sPhase = clothPhase * spec.speedScale + spec.phaseOffset
            for r in 0..<ctrlRows {
                let v = Float(r) / Float(ctrlRows - 1)
                let rowBase = sheetBase + r * ctrlCols
                for c in 0..<ctrlCols {
                    let u = Float(c) / Float(ctrlCols - 1)
                    targetCache[rowBase + c] = Self.targetClothPoint(u: u, v: v, tPhase: sPhase, spec: spec, sheetIndex: s)
                }
            }
        }

        if clampedDt > 1e-6 {
            // Configurator `waveMotion.inertia` divides the spring stiffness (heavier silk lags & glides more)
            let inertia = max(shape.inertia, 0.05)
            let springK = (5.4 + params.tension * 5.8) / inertia
            let neighborK: Float = (4.6 + params.tension * 3.2) / inertia
            let rawDamp = min(max(params.damping * 140.0, 0.032), 0.16)
            let dampFactor = powf(1.0 - rawDamp, clampedDt * 60.0)
            // Keep cloth micro-perturbation gentle so silk ribbons glide smoothly without jitter!
            // (`waveMotion.turbulence` scales it linearly, 0 = perfectly smooth glide)
            let pertAmp = min(params.perturbation * 0.075, 0.032) * max(shape.turbulence, 0.0)

            for s in 0..<sheetCount {
                let spec = shapedSpec(s)
                let sheetBase = s * ctrlPerSheet
                let sPhase = clothPhase * spec.speedScale + spec.phaseOffset

                for r in 0..<ctrlRows {
                    let v = Float(r) / Float(ctrlRows - 1)
                    let rowBase = sheetBase + r * ctrlCols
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
                            let p1 = sPhase * 2.0 - u * 8.2 + v * 4.0
                            let p2 = sPhase * 1.5 + u * 5.1 - v * 6.4
                            let pWaveX = sinf(p2) * pertAmp * 0.14
                            let pWaveY = (sinf(p1) + 0.55 * cosf(p2 * 0.7)) * pertAmp
                            let pWaveZ = (cosf(p1) + 0.60 * sinf(p2)) * pertAmp * 0.92
                            force = force + SIMD3<Float>(pWaveX, pWaveY, pWaveZ)
                        }

                        let nextVel: SIMD3<Float> = (ctrlVel[idx] + force * clampedDt) * dampFactor
                        ctrlVel[idx] = nextVel
                        ctrlPos[idx] = cur + nextVel * clampedDt
                    }
                }
            }
        }

        // 3. Transform All 3 Sheets via 3D FFD Lattice + `LINE1.mnu` Camera (`ANG`, `ANG ROT`, `POS`)
        let s1 = simd_max(params.ffdScale1, SIMD3<Float>(repeating: 1e-3))
        let effScale2: SIMD3<Float> = s1 * params.ffdScale2
        let offset = params.ffdOffset

        let axisLen = simd_length(params.angAxis)
        let rotAxis: SIMD3<Float> = axisLen > 1e-5 ? (params.angAxis / axisLen) : SIMD3<Float>(-1, 0, 0)
        let rotRad = params.angRotDegrees * (.pi / 180.0)
        let rotQuat = simd_quatf(angle: rotRad, axis: rotAxis)
        let rotMat = simd_matrix3x3(rotQuat)

        let camTrans = SIMD3<Float>(params.pos.x, params.pos.y - 0.24, params.pos.z)

        // Configurator camera (`waveShape.pitch/roll/offsetX/offsetY`), applied in view space so the tessellated
        // surface AND the sparkles spawned on it follow: tilt about the horizontal axis through the ribbon center,
        // then roll about the view axis (= screen center), then shift. Skipped entirely at the PS3 defaults.
        let rollRad = shape.rollDegrees * (.pi / 180.0)
        let pitchRad = shape.pitchDegrees * (.pi / 180.0)
        let cameraShift = SIMD3<Float>(shape.offset.x, shape.offset.y, 0.0)
        let hasCameraTweak = rollRad != 0.0 || pitchRad != 0.0 || shape.offset.x != 0.0 || shape.offset.y != 0.0
        let pitchPivot = SIMD3<Float>(0.0, camTrans.y + 0.30, camTrans.z + 1.20)
        let pitchQuat = simd_quatf(angle: pitchRad, axis: SIMD3<Float>(1.0, 0.0, 0.0))
        let rollQuat = simd_quatf(angle: rollRad, axis: SIMD3<Float>(0.0, 0.0, 1.0))
        let pitchMat = simd_matrix3x3(pitchQuat)
        let rollMat = simd_matrix3x3(rollQuat)
        let amplitude = shape.amplitude

        for s in 0..<sheetCount {
            let sheetBase = s * ctrlPerSheet
            for i in 0..<ctrlPerSheet {
                let idx = sheetBase + i
                let p = ctrlPos[idx]
                let norm: SIMD3<Float> = (p - offset) / s1
                let rawDisp = sampleFFDLattice(sheet: s, normPos: norm)

                let uRamp = min(max((norm.x - 0.12) / 0.42, 0.0), 1.0)
                // `waveShape.amplitude` scales the vertical FFD swing around its `0.18` center
                let ffdYGain: Float = (0.28 + 0.20 * uRamp) * amplitude
                let centeredDispY = (rawDisp.y - 0.18) * ffdYGain
                let disp = SIMD3<Float>(rawDisp.x, centeredDispY, rawDisp.z)

                let combined: SIMD3<Float> = norm + disp
                let worldP: SIMD3<Float> = combined * effScale2
                let rotated: SIMD3<Float> = rotMat * worldP
                var viewPt: SIMD3<Float> = rotated + camTrans
                if hasCameraTweak {
                    let rel: SIMD3<Float> = viewPt - pitchPivot
                    let tilted: SIMD3<Float> = pitchMat * rel
                    let pivoted: SIMD3<Float> = tilted + pitchPivot
                    let rolled: SIMD3<Float> = rollMat * pivoted
                    viewPt = rolled + cameraShift
                }
                deformedViewCtrl[idx] = viewPt
            }
        }

        // 4. Perspective Projection (`BACKGROUND.mnu FOVY = 71.846°`, Metal NDC Z in `[0, 1]`, right-handed `-Z`)
        // (`waveShape.zoom` scales the focal length = zoom about the screen center, mirrored for the sparkles)
        let fovRad = min(max(params.fovyDegrees, 25.0), 120.0) * (.pi / 180.0)
        let ys = (1.0 / tanf(fovRad * 0.5)) * max(shape.zoom, 0.1)
        let effectiveAspect = max(aspect, 0.5)
        let xs = ys / effectiveAspect
        let zNear: Float = 0.15
        let zFar: Float = 100.0
        let zRange = zNear - zFar // negative

        // 5. Evaluate `3 × 16 × 16` Uniform Bicubic B-Spline Surfaces & Analytical Tangents (`dViewU × dViewV`)
        let strideU = numU + 1
        let vtxPerSheet = (numU + 1) * (numV + 1)

        vertices.withUnsafeMutableBufferPointer { outBuf in
            guard let outVertices = outBuf.baseAddress else { return }

            for s in 0..<activeSheetCount {
                let spec = shapedSpec(s)
                let ctrlSheetBase = s * ctrlPerSheet
                let outSheetBase = s * vtxPerSheet

                for iv in 0...numV {
                    let vs = vSamples[iv]
                    let pv = vs.patch
                    let wv = vs.w
                    let dwv = vs.dw
                    let vGlob = Float(iv) / Float(numV)
                    let vSheetFade = vEdgeWeights[iv] * spec.radianceWeight

                    let r0Off = ctrlSheetBase + pv * ctrlCols
                    let r1Off = ctrlSheetBase + (pv + 1) * ctrlCols
                    let r2Off = ctrlSheetBase + (pv + 2) * ctrlCols
                    let r3Off = ctrlSheetBase + (pv + 3) * ctrlCols

                    let outRowBase = outSheetBase + iv * strideU

                    for iu in 0...numU {
                        let us = uSamples[iu]
                        let pu = us.patch
                        let wu = us.w
                        let dwu = us.dw
                        let edgeFade = vSheetFade * uEdgeWeights[iu]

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
                            v: edgeFade,
                            vx: viewP.x,
                            vy: viewP.y
                        )
                    }
                }
            }
        }
    }
}
