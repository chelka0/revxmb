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

    /// Per-layer configuration for the 3 interwoven glossy wave sheets.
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
    }

    private static let layerSpecs: [SheetLayerSpec] = [
        // Sheet 0: Primary hero PS3 XMB liquid-glass silk ribbon (cohesive thick core)
        SheetLayerSpec(
            phaseOffset: 0.0,
            speedScale: 1.00,
            twistSign: 1.0,
            yOffset: 0.00,
            zOffset: 0.00,
            heightScale: 0.92,
            foldScale: 0.95,
            ffdPhaseShift: 0.0,
            radianceWeight: 0.72
        ),
        // Sheet 1: Tightly bound counter-twisting inner glass tube/pleat (locked to primary spine!)
        SheetLayerSpec(
            phaseOffset: 1.85,
            speedScale: 0.96,
            twistSign: -1.0,
            yOffset: 0.015,
            zOffset: -0.14,
            heightScale: 0.80,
            foldScale: 0.86,
            ffdPhaseShift: 0.18,
            radianceWeight: 0.54
        ),
        // Sheet 2: Cohesive outer satin/glass sheath (wraps around the same core without drifting apart!)
        SheetLayerSpec(
            phaseOffset: 3.70,
            speedScale: 0.92,
            twistSign: 1.0,
            yOffset: -0.018,
            zOffset: 0.13,
            heightScale: 0.96,
            foldScale: 0.76,
            ffdPhaseShift: 0.34,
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
            // Wide, velvety Gaussian/cosine feathering across V so outer top/bottom ribbon borders
            // dissolve imperceptibly into the sky just like the original PS3 XMB reference!
            let symV = 1.0 - abs(2.0 * t - 1.0) // 0 at v=0,1 -> 1 at v=0.5
            let borderFeather = Self.smootherStep(edge0: 0.0, edge1: 0.42, x: symV)
            let bell = powf(max(sinf(t * .pi), 0.0), 2.15)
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
            let spec = Self.layerSpecs[s]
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

    /// Multi-folded PS3 `lines.qrc.ori` (`LINE1.mnu`) cohesive thick silk-glass tube manifold:
    /// - Keeps all 3 layers tightly bound around a single cohesive wave spine (never sprawling across the screen!),
    ///   forming a sleek, thick, rolled tubular silk-glass wave (`image-2..9.png`) with gentle left flare and
    ///   smooth internal helical pleats that glide along the core.
    @inline(__always)
    private static func targetClothPoint(
        u: Float,
        v: Float,
        tPhase: Float,
        spec: SheetLayerSpec,
        sheetIndex: Int
    ) -> SIMD3<Float> {
        let uFunnel = max(u - 0.225, 0.0) / 0.095
        let leftFunnel = expf(-(uFunnel * uFunnel))

        let sheetShift = Float(sheetIndex - 1)
        let throatCenter: Float = 0.378 + sheetShift * 0.020
        let uThroat = (u - throatCenter) / 0.095
        let throat = expf(-(uThroat * uThroat))

        let uMid = (u - 0.54) / 0.16
        let midPinch = expf(-(uMid * uMid))

        let rightTaper = max(u - 0.74, 0.0) / 0.26
        let sv = 2.0 * v - 1.0

        // Compact, cohesive thick-wave cross-section (no giant left fan or runaway upper veil!)
        let streamHalfH = (0.195 * (1.0 - 0.44 * throat - 0.12 * midPinch) - 0.035 * rightTaper) * spec.heightScale
        let halfH = (0.68 * spec.heightScale) * leftFunnel + (1.0 - leftFunnel) * streamHalfH

        // Smooth cylindrical/tubular S-folds across `v` (wide, glossy curvature like `image-4.png` & `image-9.png`)
        let twistAngle = spec.twistSign * (u * 3.6 - tPhase * 0.52) + 0.32 * sinf(tPhase * 0.21 + u * 2.2)
        let foldPhase1 = v * (.pi * 2.35) - twistAngle
        let foldPhase2 = v * (.pi * 3.60) + spec.twistSign * (u * 4.8 - tPhase * 0.74)
        let foldPhase3 = (v - 0.5) * (.pi * 1.85) + sinf(tPhase * 0.33 - u * 2.6) * 0.95

        let s1 = sinf(foldPhase1)
        let c1 = cosf(foldPhase1)
        let s2 = sinf(foldPhase2)
        let c2 = cosf(foldPhase2)
        let s3 = sinf(foldPhase3)
        let c3 = cosf(foldPhase3)

        let foldEnv = (1.0 - 0.50 * leftFunnel) * (0.58 + 0.42 * (1.0 - 0.32 * throat)) * spec.foldScale

        let baseCrossY = halfH * (0.60 * sv + 0.40 * s3)
        let multiFoldY = foldEnv * (0.165 * s1 + 0.075 * c2)
        let leftFoldPhase = (v - 0.44) * .pi * 2.1 + (u - 0.20) * 8.5 + tPhase * 0.40
        let leftInnerFold = leftFunnel * 0.20 * spec.foldScale * sinf(leftFoldPhase)

        // Cohesive gentle arch spine along `u` (shared closely across all 3 layers so they move as one thick wave!)
        let uRise = max(u - 0.42, 0.0) / 0.50
        let uDip = (u - 0.54) / 0.15
        let spineTravel = 0.075 * sinf(u * 4.5 - tPhase * 0.48 + spec.phaseOffset * 0.18)
                        + 0.048 * cosf(u * 2.4 + tPhase * 0.26)
        let spineBase = 0.20 * leftFunnel + 0.16 * (1.0 - leftFunnel) - 0.07 * expf(-(uDip * uDip))
        let spineY = spineBase + 0.58 * powf(min(uRise, 1.12), 1.24) + spineTravel * (1.0 - 0.45 * leftFunnel) + spec.yOffset

        // Subtle, tucked-in upper crest & right S-fold (never detaches or sprawls vertically!)
        let uVeil = max(u - 0.52, 0.0) / 0.48
        let vVeil = (v - 0.82) / 0.15
        let upperVeil = expf(-(vVeil * vVeil)) * powf(uVeil, 1.30) * (0.18 + 0.05 * sinf(tPhase * 0.30 + u * 2.6))

        let sloopCenter: Float = 0.72 + sheetShift * 0.022
        let uSloop = (u - sloopCenter) / 0.12
        let sloop = expf(-(uSloop * uSloop)) * spec.foldScale
        let loopPhase = (v - 0.46) * .pi * 2.05 - (u - sloopCenter) * 5.6 + tPhase * 0.55
        let loopS = sinf(loopPhase)
        let loopC = cosf(loopPhase - 0.35)

        // Strictly smooth monotonic X + cohesive Y + deep, rounded 3D tubular Z-volume (`0.50 * c1`)
        let px = u * 3.45 + 0.045 * foldEnv * s1 + 0.095 * sloop * loopS
        let pyA = spineY + baseCrossY + leftInnerFold + upperVeil
        let pyB = multiFoldY + sloop * 0.15 * loopC
        let py = pyA + pyB

        // Deep rounded Z-depth (`c1`, `c3`) gives the wave its thick 3D blown-glass cylinder feel (`image-9.png`)!
        let pzSlope = (0.64 - 0.30 * u) * v + 0.20 * u + 0.18 * c3 * (1.0 - 0.4 * leftFunnel)
        let pzLeft = leftFunnel * 0.24 * cosf(v * .pi * 1.9 - tPhase * 0.35)
        let pzFolds = foldEnv * (0.50 * c1 + 0.22 * s2) + sloop * 0.28 * loopS + spec.zOffset
        let pz = pzSlope + pzLeft + pzFolds

        return SIMD3<Float>(px, py, pz)
    }

    // MARK: - Exact RSX FFD Fragment Shaders (`lines.qrc.ori` & `lines.qrc` `ffd_shader0..3.fpo` Disassembly)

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
            let tOff = t + 2400.0
            // Keep FFD vertical v-fan compact (`0.22 * (0.5 - v)`) so the thick wave never stretches/sprawls vertically!
            let envU = 0.22 * (0.5 - v) * (1.0 - exp2f(-u * 1.442695))
            let s1 = sinf(0.1 * tOff + 20.0)
            let s2 = sinf(0.1 * tOff)
            let d1 = u - 0.8333333 * (s1 + 0.2)
            let d2 = u - 0.8333333 * (s2 + 0.2)
            let g1 = exp2f(-14.42695 * d1 * d1)
            let g2 = exp2f(-72.13475 * d2 * d2)
            let waveMain = sinf(tOff * (1.0 - 0.8 * u) - 6.28 * u)
            let waveRipple = 0.42 * sinf(15.7 * u - 0.13 * tOff - 2.0)
            let dx = 1.31 * u * u + 0.2 * u
            let dy = waveRipple + envU * waveMain + 0.34 * (g2 - 0.15 * g1)
            let dz = 0.26 * sinf(1.2 * t - 12.56637 * u) * (1.0 - 0.75 * u)
            return SIMD3<Float>(dx, dy, dz)

        case 2:
            let expU = exp2f((u - 0.5) * 1.442695)
            let sig = ((expU - 1.0) / (expU + 1.0)) * 0.24 + 0.24
            let decay = exp2f(-0.0001442695 * max(t, 0.0))
            let amp = sig * (sinf(2.0 * t) + 2.4) * decay * 0.48
            let dx = 1.3 * u * u + 0.2 * u
            let dy = amp * sinf(7.85 * u - 2.5 * t - 1.25) + 0.22 * sinf(0.32 * t)
            let dz = 0.30 * sinf(1.2 * t - 6.2831853 * w + param1 * 0.2) * (1.0 - 0.5 * u)
            return SIMD3<Float>(dx, dy, dz)

        case 3:
            let s1 = sinf(0.1 * t + 20.0)
            let s2 = sinf(0.1 * t)
            let d1 = u - s1
            let d2 = u - s2
            let g1 = exp2f(-14.42695 * d1 * d1)
            let g2 = exp2f(-72.13475 * d2 * d2)
            let envV = 0.22 * (0.5 - v) * (1.0 - exp2f(-u * 1.442695))
            let tHalf = 0.5 * t
            let phase = tHalf * (1.0 - 0.8 * u) - 6.2831853 * u
            let dx = 1.2 * u * u
            let dy = envV * sinf(phase) + 0.34 * (g2 - 0.15 * g1) + 0.20 * sinf(0.22 * t)
            let dz = 0.26 * cosf(phase + 3.1415927 * w)
            return SIMD3<Float>(dx, dy, dz)

        default:
            let expU = exp2f((u - 0.5) * 1.442695)
            let sig = ((expU - 1.0) / (expU + 1.0)) * 0.24 + 0.24
            let amp = sig * (sinf(2.0 * t) + 2.4) * 0.46
            let du = u - 0.8333333 * (sinf(0.1 * t) + 0.2)
            let g2 = exp2f(-72.13475 * du * du)

            let dx = 1.3 * u * u + 0.2 * u - 0.15
            let dyWave = amp * sinf(7.85 * u - 2.5 * t - 1.25)
            let dyGlobal = 0.22 * sinf(0.25 * t)
            // Tamed depth-twist in Y so front & back pleats of the tube don't shear apart across the screen!
            let dyDepthTwist = 0.24 * sinf(t - 4.2 * w)
            let dy = dyWave + dyGlobal + 0.32 * g2 + dyDepthTwist
            let dz = 0.28 * (1.0 - 0.60 * u) * sinf(1.15 * t - 9.424778 * u + 3.1415927 * v)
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
        ffdModeOverride: Int? = nil
    ) {
        if !initialized {
            resetClothState()
        }

        let clampedDt = min(max(dt, 0.0), 1.0 / 20.0)
        let speedFactor = max(params.timestep * 0.25, 0.20)
        clothPhase += clampedDt * 0.52 * speedFactor

        // 1. Update 3D FFD Lattices (`ffd_shader0..3.fpo`) for each of the 3 wave layers
        let activeFFDMode = ffdModeOverride ?? params.ffdShader
        ffdTime += clampedDt * 0.40 * speedFactor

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
        let ctrlPerSheet = ctrlCols * ctrlRows
        for s in 0..<sheetCount {
            let spec = Self.layerSpecs[s]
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
            let springK = 6.2 + params.tension * 6.5
            let neighborK: Float = 3.8 + params.tension * 2.4
            let rawDamp = min(max(params.damping * 120.0, 0.024), 0.14)
            let dampFactor = powf(1.0 - rawDamp, clampedDt * 60.0)
            // Keep vertical cloth perturbation subtle so presets with higher PERTURBATION don't splay the wave open
            let pertAmp = min(params.perturbation * 0.11, 0.045)

            for s in 0..<sheetCount {
                let spec = Self.layerSpecs[s]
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

        for s in 0..<sheetCount {
            let sheetBase = s * ctrlPerSheet
            for i in 0..<ctrlPerSheet {
                let idx = sheetBase + i
                let p = ctrlPos[idx]
                let norm: SIMD3<Float> = (p - offset) / s1
                let rawDisp = sampleFFDLattice(sheet: s, normPos: norm)

                let uRamp = min(max((norm.x - 0.12) / 0.42, 0.0), 1.0)
                let ffdYGain: Float = 0.28 + 0.20 * uRamp
                let centeredDispY = (rawDisp.y - 0.18) * ffdYGain
                let disp = SIMD3<Float>(rawDisp.x, centeredDispY, rawDisp.z)

                let combined: SIMD3<Float> = norm + disp
                let worldP: SIMD3<Float> = combined * effScale2
                let rotated: SIMD3<Float> = rotMat * worldP
                deformedViewCtrl[idx] = rotated + camTrans
            }
        }

        // 4. Perspective Projection (`BACKGROUND.mnu FOVY = 71.846°`, Metal NDC Z in `[0, 1]`, right-handed `-Z`)
        let fovRad = min(max(params.fovyDegrees, 25.0), 120.0) * (.pi / 180.0)
        let ys = 1.0 / tanf(fovRad * 0.5)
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

            for s in 0..<sheetCount {
                let spec = Self.layerSpecs[s]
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
