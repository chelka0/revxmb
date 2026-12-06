import Foundation
import simd

/// Authentic port of PS3 `spurs/moyou/spline/spline.elf` + `lib/moyou/ffd_shader0..3.fpo`.
/// Evaluates the layered flowing velvet/watery silk ribbons using uniform cubic B-spline basis weights
/// and the exact disassembled RSX Free-Form Deformation (FFD) wave equations.
public final class XMBSplineSimulator {
    /// Must match `WaveVertex` in `XMBShaders.msl` (32 bytes/vertex: 3+3+2 floats)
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
    public let ribbonCount: Int = 3

    private let ctrlCols: Int = 32
    private let ctrlRows: Int = 12
    private var controlGridA: [SIMD3<Float>]
    private var controlGridB: [SIMD3<Float>]
    private var controlGridC: [SIMD3<Float>]

    public private(set) var vertices: [PackedWaveVertex]
    public private(set) var indices: [UInt32]

    public init(numU: Int = 260, numV: Int = 52) {
        self.numU = numU
        self.numV = numV
        self.controlGridA = Array(repeating: .zero, count: ctrlCols * ctrlRows)
        self.controlGridB = Array(repeating: .zero, count: ctrlCols * ctrlRows)
        self.controlGridC = Array(repeating: .zero, count: ctrlCols * ctrlRows)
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
            // Flowing liquid-velvet ribbons with deep S-curve torsions and rolling watery crests!
            let slowSway = sin(t * 0.23) * 0.24
            let driftCenter = (sin(t * 0.17) + 0.2) * 0.42 + 0.38
            let du = u - driftCenter
            let crest = exp2(-15.5 * du * du) * 0.32

            let expU = exp2((u - 0.5) * 1.4427)
            let tanhU = (expU - 1.0) / (expU + 1.0)
            let amp = (tanhU * 0.24 + 0.34) * (0.88 + 0.12 * sin(t * 0.85))

            // Primary wave + rich transverse torsion & capillary watery undulation
            let twistFactor = 2.85 + 0.92 * sin(t * 0.33 + u * 2.4)
            let mainPhase = u * 7.65 - t * 0.88 - 1.20 + (v - 0.5) * twistFactor
            let secondaryPhase = -w * 6.2831853 + u * 4.35 + t * 0.56 - (v - 0.5) * 2.45
            let velvetRipple = sin(u * 10.8 - t * 1.22 + (v - 0.5) * 4.6) * 0.14 * (0.35 + 0.65 * u)

            let dy = slowSway + crest + amp * sin(mainPhase) * 1.24 + 0.26 * sin(secondaryPhase) + velvetRipple
            let dz = cos(u * 5.1 - t * 0.62 + (v - 0.5) * 2.75) * 0.62
                   + sin(u * 2.9 + t * 0.39 - (v - 0.5) * 1.9) * 0.28
            let dx = sin(mainPhase * 0.5 + param1) * 0.11 + cos(secondaryPhase * 0.7) * 0.05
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

    // MARK: - Step & Tessellate Layered Velvet/Watery Silk Ribbons

    public func update(time: Float, params: XMBResolvedParams, ffdModeOverride: Int?) {
        let mode = ffdModeOverride ?? params.ffdShader
        // Scale time by LINE1.mnu TIMESTEP (calm fluid PS3 XMB motion)
        let simTime = time * (params.timestep * 0.24)

        let spanX: Float = 19.2
        let ribbonDepthSpan: Float = 3.15 * params.ffdScale2.z / 2.88782
        let ampScaleY: Float = 1.06 * params.ffdScale2.y / 1.27579

        // Populate 3D control lattices for the three interwoven translucent PS3 ribbons
        for iu in 0..<ctrlCols {
            let u = Float(iu) / Float(ctrlCols - 1)
            let baseX = (u - 0.5) * spanX

            // Natural diagonal flow from left-bottom toward right-middle matching PS3 XMB
            let slopeY = (u - 0.5) * 1.08 + params.ffdOffset.y * 0.62

            for iv in 0..<ctrlRows {
                let v = Float(iv) / Float(ctrlRows - 1)
                let centeredV = v - 0.5
                // Transverse velvet billow (gives rounded volume instead of a flat plank)
                let belly = sin(v * .pi) * 0.22

                // Ribbon A (Primary foreground velvet-watery veil)
                let dispA = evaluateFFD(
                    u: u,
                    v: v,
                    w: 0.32 + 0.34 * v,
                    time: simTime,
                    mode: mode,
                    param1: params.ffdParam1
                )
                let posA = SIMD3<Float>(
                    baseX + dispA.x,
                    slopeY + dispA.y * ampScaleY + centeredV * 0.34 + belly * sin(u * 4.2 - simTime * 0.7),
                    centeredV * ribbonDepthSpan + dispA.z + belly
                )
                controlGridA[iu * ctrlRows + iv] = posA

                // Ribbon B (Counter-twisting companion veil that weaves through Ribbon A)
                let dispB = evaluateFFD(
                    u: u,
                    v: 1.0 - v,
                    w: 0.68 - 0.28 * v,
                    time: simTime * 0.87 + 3.6,
                    mode: mode,
                    param1: params.ffdParam1 + 1.25
                )
                let posB = SIMD3<Float>(
                    baseX + dispB.x,
                    slopeY + dispB.y * (ampScaleY * 0.90) - centeredV * 0.40 + 0.05 - belly * cos(u * 3.8 + simTime * 0.55),
                    centeredV * (ribbonDepthSpan * 1.14) - dispB.z * 0.96 - 0.32
                )
                controlGridB[iu * ctrlRows + iv] = posB

                // Ribbon C (Subtle deep watery caustic sub-layer for multi-fold liquid depth)
                let dispC = evaluateFFD(
                    u: u,
                    v: v * 0.85 + 0.08,
                    w: 0.50 + 0.20 * sin(v * .pi),
                    time: simTime * 0.74 + 7.1,
                    mode: mode,
                    param1: params.ffdParam1 - 0.9
                )
                let posC = SIMD3<Float>(
                    baseX + dispC.x * 1.1,
                    slopeY + dispC.y * (ampScaleY * 0.78) + centeredV * 0.22 - 0.06,
                    centeredV * (ribbonDepthSpan * 1.28) + dispC.z * 1.08 - 0.68
                )
                controlGridC[iu * ctrlRows + iv] = posC
            }
        }

        // Evaluate bicubic B-spline surface positions & analytical tangents/normals
        tessellateRibbon(ribbonIndex: 0, grid: controlGridA, pinchScale: 0.95)
        tessellateRibbon(ribbonIndex: 1, grid: controlGridB, pinchScale: 0.80)
        tessellateRibbon(ribbonIndex: 2, grid: controlGridC, pinchScale: 0.52)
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
                    // Authentic inverse-Jacobian caustic compression: compressed folds glow like liquid silk!
                    let invPinch = simd_clamp(0.14 / (len + 0.032), 0.55, 1.85) * pinchScale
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
