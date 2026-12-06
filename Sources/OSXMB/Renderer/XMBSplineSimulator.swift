import Foundation
import simd

/// Authentic port of PS3 `spurs/moyou/spline/spline.elf` + `lib/moyou/ffd_shader0..3.fpo`.
/// Evaluates the two animated silk ribbon waves using uniform cubic B-spline basis weights
/// and the exact disassembled RSX Free-Form Deformation (FFD) wave equations.
public final class XMBSplineSimulator {
    /// Must match `WaveVertex` in `XMBShaders.metal` (32 bytes/vertex: 3+3+2 floats)
    public struct PackedWaveVertex {
        public var px: Float
        public var py: Float
        public var pz: Float
        public var nx: Float
        public var ny: Float
        public var nz: Float
        public var u: Float
        public var v: Float
    }

    public let numU: Int
    public let numV: Int
    public let ribbonCount: Int = 2

    private let ctrlCols: Int = 28
    private let ctrlRows: Int = 10
    private var controlGridA: [SIMD3<Float>]
    private var controlGridB: [SIMD3<Float>]

    public private(set) var vertices: [PackedWaveVertex]
    public private(set) var indices: [UInt32]

    public init(numU: Int = 220, numV: Int = 44) {
        self.numU = numU
        self.numV = numV
        self.controlGridA = Array(repeating: .zero, count: ctrlCols * ctrlRows)
        self.controlGridB = Array(repeating: .zero, count: ctrlCols * ctrlRows)
        self.vertices = Array(
            repeating: PackedWaveVertex(px: 0, py: 0, pz: 0, nx: 0, ny: 1, nz: 0, u: 0, v: 0),
            count: ribbonCount * numU * numV
        )
        self.indices = XMBSplineSimulator.buildIndexBuffer(ribbonCount: ribbonCount, numU: numU, numV: numV)
    }

    private static func buildIndexBuffer(ribbonCount: Int, numU: Int, numV: Int) -> [UInt32] {
        var idx: [UInt32] = []
        idx.reserveCapacity(ribbonCount * (numU - 1) * (numV - 1) * 6)
        let vertsPerRibbon = numU * numV
        for r in 0..<ribbonCount {
            let base = r * vertsPerRibbon
            for iu in 0..<(numU - 1) {
                for iv in 0..<(numV - 1) {
                    let i00 = UInt32(base + iu * numV + iv)
                    let i10 = UInt32(base + (iu + 1) * numV + iv)
                    let i01 = UInt32(base + iu * numV + (iv + 1))
                    let i11 = UInt32(base + (iu + 1) * numV + (iv + 1))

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

    // MARK: - Exact Disassembled RSX FFD Wave Equations (ffd_shader0..3.fpo)

    @inline(__always)
    private func evaluateFFD(u: Float, v: Float, w: Float, time t: Float, mode: Int, param1: Float) -> SIMD3<Float> {
        switch mode {
        case 0:
            // ffd_shader0.fpo: dual Gaussian soliton pulses + travelling sine wave
            let tShift = t + 2400.0
            let s1 = sin(tShift * 0.1)
            let s2 = sin(tShift * 0.1 + 20.0)
            let envY = (0.5 - v) * (1.0 - exp2(-u * 1.4427))
            let c1 = u - (s1 + 0.2) * 0.83333
            let c2 = u - (s2 + 0.2) * 0.83333
            let g1 = exp2(-14.427 * c1 * c1)
            let g2 = exp2(-72.135 * c2 * c2)
            let wavePhase = -u * 6.2831853 + (-u * t * 0.008 + t * 0.85)
            let dy = envY * sin(wavePhase) * 0.42 + (g2 - 0.15 * g1) * 0.55 + sin(u * 1.31 + t * 0.35) * 0.18
            let dz = cos(u * 4.2 - t * 0.65 + v * 2.4) * 0.32 * (0.4 + 0.6 * w)
            return SIMD3<Float>(0.0, dy, dz)

        case 2:
            // ffd_shader2.fpo: tanh-enveloped travelling harmonic ribbon
            let expTerm = exp2((u - 0.5) * 1.4427)
            let sig = (expTerm - 1.0) / (expTerm + 1.0)
            let env = (sig * 0.24 + 0.24) * (sin(t * 2.0) * 0.18 + 0.82)
            let phase = u * 7.85 - t * 1.15 - 1.25 + (v - 0.5) * 1.65
            let dy = env * sin(phase) * 1.45 + sin(u * 3.4 - t * 0.55 + v * 2.1) * 0.22
            let dz = cos(u * 5.1 - t * 0.75 + v * 1.9) * 0.36
            return SIMD3<Float>(0.0, dy, dz)

        case 3:
            // ffd_shader3.fpo: slow meditative deep wave
            let s1 = sin(t * 0.1)
            let s2 = sin(t * 0.1 + 20.0)
            let diff1 = s1 - s2
            let diff2 = u - s1 * 0.45 - 0.5
            let g1 = exp2(-14.427 * diff1 * diff1)
            let g2 = exp2(-72.135 * diff2 * diff2)
            let envY = (0.5 - v) * (1.0 - exp2(-u * 1.4427))
            let phase = -u * 6.2832 + t * 0.55 + v * 1.8
            let dy = envY * sin(phase) * 0.65 + (g2 * 0.35 - 0.15 * g1)
            let dz = sin(u * 4.4 - t * 0.45 + v * 2.2) * 0.34
            return SIMD3<Float>(0.0, dy, dz)

        default:
            // ffd_shader1.fpo (Default PS3 XMB `FFD SHADER:int:1`):
            // Iconic crossing silk ribbons with graceful folding crests!
            let slowSway = sin(t * 0.25) * 0.22
            let driftCenter = (sin(t * 0.18) + 0.2) * 0.42 + 0.38
            let du = u - driftCenter
            let crest = exp2(-18.5 * du * du) * 0.28

            let expU = exp2((u - 0.5) * 1.4427)
            let tanhU = (expU - 1.0) / (expU + 1.0)
            let amp = (tanhU * 0.24 + 0.32) * (0.88 + 0.12 * sin(t * 0.9))

            // Primary travelling wave + transverse twist (creates the 3D folding caustic!)
            let mainPhase = u * 7.85 - t * 0.92 - 1.25 + (v - 0.5) * (2.35 + 0.55 * sin(t * 0.31 + u * 2.0))
            let secondaryPhase = -w * 6.2831853 + u * 4.1 + t * 0.58 - (v - 0.5) * 1.85

            let dy = slowSway + crest + amp * sin(mainPhase) * 1.28 + 0.24 * sin(secondaryPhase)
            let dz = cos(u * 5.2 - t * 0.64 + (v - 0.5) * 2.1) * 0.44 + sin(u * 2.7 + t * 0.37) * 0.22
            let dx = sin(mainPhase * 0.5 + param1) * 0.08
            return SIMD3<Float>(dx, dy, dz)
        }
    }

    // MARK: - Uniform Cubic B-Spline Basis (exact weights from spline.elf .rodata 0x89c0)

    @inline(__always)
    private func bsplineWeights(_ t: Float) -> SIMD4<Float> {
        let t2 = t * t
        let t3 = t2 * t
        let w0 = (1.0 - 3.0 * t + 3.0 * t2 - t3) * (1.0 / 6.0)
        let w1 = (4.0 - 6.0 * t2 + 3.0 * t3) * (1.0 / 6.0)
        let w2 = (1.0 + 3.0 * t + 3.0 * t2 - 3.0 * t3) * (1.0 / 6.0)
        let w3 = t3 * (1.0 / 6.0)
        return SIMD4<Float>(w0, w1, w2, w3)
    }

    @inline(__always)
    private func bsplineDerivWeights(_ t: Float) -> SIMD4<Float> {
        let t2 = t * t
        let dw0 = (-3.0 + 6.0 * t - 3.0 * t2) * (1.0 / 6.0)
        let dw1 = (-12.0 * t + 9.0 * t2) * (1.0 / 6.0)
        let dw2 = (3.0 + 6.0 * t - 9.0 * t2) * (1.0 / 6.0)
        let dw3 = (3.0 * t2) * (1.0 / 6.0)
        return SIMD4<Float>(dw0, dw1, dw2, dw3)
    }

    // MARK: - Step & Tessellate Both Silk Ribbons

    public func update(time: Float, params: XMBResolvedParams, ffdModeOverride: Int?) {
        let mode = ffdModeOverride ?? params.ffdShader
        // Scale time by LINE1.mnu TIMESTEP (default 2.0 -> calm ~0.55 rad/s PS3 speed)
        let simTime = time * (params.timestep * 0.28)

        let spanX: Float = 18.5
        let ribbonDepthSpan: Float = 2.65 * params.ffdScale2.z / 2.88782
        let ampScaleY: Float = 1.08 * params.ffdScale2.y / 1.27579

        // Populate 3D control lattices for primary & secondary interwoven PS3 ribbons
        for iu in 0..<ctrlCols {
            let u = Float(iu) / Float(ctrlCols - 1)
            let baseX = (u - 0.5) * spanX

            // Slight natural arch from left-bottom to right-middle matching LINE1.mnu ANG ROT (18.12 deg)
            let slopeY = (u - 0.5) * 1.15 + params.ffdOffset.y * 0.65

            for iv in 0..<ctrlRows {
                let v = Float(iv) / Float(ctrlRows - 1)
                let centeredV = v - 0.5

                // Ribbon A (Foreground primary silk sheet)
                let dispA = evaluateFFD(
                    u: u,
                    v: v,
                    w: 0.35 + 0.3 * v,
                    time: simTime,
                    mode: mode,
                    param1: params.ffdParam1
                )
                let posA = SIMD3<Float>(
                    baseX + dispA.x,
                    slopeY + dispA.y * ampScaleY + centeredV * 0.38,
                    centeredV * ribbonDepthSpan + dispA.z
                )
                controlGridA[iu * ctrlRows + iv] = posA

                // Ribbon B (Phase-shifted companion silk sheet that gracefully crosses Ribbon A, just like PS3 XMB)
                let dispB = evaluateFFD(
                    u: u,
                    v: 1.0 - v,
                    w: 0.68 - 0.25 * v,
                    time: simTime * 0.86 + 3.7,
                    mode: mode,
                    param1: params.ffdParam1 + 1.2
                )
                let posB = SIMD3<Float>(
                    baseX + dispB.x,
                    slopeY + dispB.y * (ampScaleY * 0.92) - centeredV * 0.44 + 0.08,
                    centeredV * (ribbonDepthSpan * 1.12) - dispB.z * 0.95 - 0.35
                )
                controlGridB[iu * ctrlRows + iv] = posB
            }
        }

        // Evaluate bicubic B-spline surface positions & analytical tangents/normals
        tessellateRibbon(ribbonIndex: 0, grid: controlGridA, pinchScale: 1.0)
        tessellateRibbon(ribbonIndex: 1, grid: controlGridB, pinchScale: 0.85)
    }

    private func tessellateRibbon(ribbonIndex: Int, grid: [SIMD3<Float>], pinchScale: Float) {
        let baseVert = ribbonIndex * numU * numV
        let maxSegU = Float(ctrlCols - 3)
        let maxSegV = Float(ctrlRows - 3)

        for iu in 0..<numU {
            let uNorm = Float(iu) / Float(numU - 1)
            let uScaled = min(uNorm * maxSegU, maxSegU - 1e-4)
            let segU = Int(uScaled)
            let tu = uScaled - Float(segU)

            let wu = bsplineWeights(tu)
            let dwu = bsplineDerivWeights(tu)

            for iv in 0..<numV {
                let vNorm = Float(iv) / Float(numV - 1)
                let vScaled = min(vNorm * maxSegV, maxSegV - 1e-4)
                let segV = Int(vScaled)
                let tv = vScaled - Float(segV)

                let wv = bsplineWeights(tv)
                let dwv = bsplineDerivWeights(tv)

                var pos = SIMD3<Float>.zero
                var dPdu = SIMD3<Float>.zero
                var dPdv = SIMD3<Float>.zero

                for ku in 0..<4 {
                    let rowBase = (segU + ku) * ctrlRows + segV
                    let c0 = grid[rowBase]
                    let c1 = grid[rowBase + 1]
                    let c2 = grid[rowBase + 2]
                    let c3 = grid[rowBase + 3]

                    let blend01: SIMD3<Float> = c0 * wv[0] + c1 * wv[1]
                    let blend23: SIMD3<Float> = c2 * wv[2] + c3 * wv[3]
                    let colBlend: SIMD3<Float> = blend01 + blend23

                    let deriv01: SIMD3<Float> = c0 * dwv[0] + c1 * dwv[1]
                    let deriv23: SIMD3<Float> = c2 * dwv[2] + c3 * dwv[3]
                    let colDerivV: SIMD3<Float> = deriv01 + deriv23

                    pos += colBlend * wu[ku]
                    dPdu += colBlend * dwu[ku]
                    dPdv += colDerivV * wu[ku]
                }

                var nrm = simd_cross(dPdu, dPdv)
                let len = simd_length(nrm)
                if len > 1e-6 {
                    // Preserve subtle inverse-area pinch factor so folded edges glow brighter (lines1.vpo!)
                    let invPinch = simd_clamp(0.12 / (len + 0.04), 0.65, 1.55) * pinchScale
                    nrm = (nrm / len) * invPinch
                } else {
                    nrm = SIMD3<Float>(0, 1, 0)
                }

                vertices[baseVert + iu * numV + iv] = PackedWaveVertex(
                    px: pos.x, py: pos.y, pz: pos.z,
                    nx: nrm.x, ny: nrm.y, nz: nrm.z,
                    u: uNorm, v: vNorm
                )
            }
        }
    }
}
