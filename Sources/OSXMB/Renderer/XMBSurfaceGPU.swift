import Foundation
import Metal
import simd

/// GPU evaluation of the dense wave surface: `513 × 193 = 99 009` vertices per frame, kernel `wave_surface`
/// in `Shaders/XMBShaders.msl`.
///
/// The firmware cloth physics stays on the CPU — a 19 × 19 lattice stepped at a fixed 60 Hz is a sequential
/// recurrence and costs a fraction of a millisecond — but the surface it defines used to be built on the CPU too:
/// ~100 000 cubic B-spline evaluations plus a 4.6 MB copy into the vertex buffer, about 2 ms of every frame
/// (§4, notice `Wave perf`). This class uploads the sheet's 361 view-space control points (**5776 bytes**) instead
/// and lets the GPU evaluate the surface straight into the vertex buffer the wave pass draws from.
///
/// The kernel runs the same arithmetic in the same order of terms as `XMBSplineSimulator.evaluateSurfaceOnCPU()`, and
/// writes the same 48-byte `WaveVertex` layout, so the waves look exactly as before — `OSXMB --selftest` compares
/// all 99 009 vertices against the CPU result and reports the largest difference (§4, notice `GPU surface`).
/// When no device or no pipeline is available the renderer falls back to the CPU evaluation.
final class XMBSurfaceGPU {
    /// Mirrors `SurfaceArgs` in the shader: 48 bytes, checked by `static_assert` there and by the self-test here.
    struct Args {
        var cols: UInt32
        var rows: UInt32
        var lineStride: UInt32
        var normalScale: Float
        var proj: SIMD4<Float>
        var sheet: SIMD2<Float>
    }

    /// Size of the evaluated mesh (`numU + 1` × `numV + 1`).
    let cols: Int
    let rows: Int

    private let pipeline: MTLComputePipelineState
    private let threadsPerGroup: MTLSize
    private let grid: MTLSize

    // Static tables: the B-spline samples and edge fades of both mesh directions, built once from the simulator
    // (they depend only on the mesh resolution, never on the frame).
    private let alongSpanBuf: MTLBuffer
    private let alongWBuf: MTLBuffer
    private let alongDWBuf: MTLBuffer
    private let alongFadeBuf: MTLBuffer
    private let acrossSpanBuf: MTLBuffer
    private let acrossWBuf: MTLBuffer
    private let acrossDWBuf: MTLBuffer
    private let acrossFadeBuf: MTLBuffer
    private let acrossCoordBuf: MTLBuffer

    /// One control-point buffer per frame in flight: the CPU never writes a buffer the GPU may still be reading.
    private let ctrlBuffers: [MTLBuffer]
    /// Scratch for widening the CPU's `SIMD3` control points to the shader's 16-byte-aligned `float4` (361 points,
    /// reused every frame: microseconds of work, aligned loads on the GPU).
    private var ctrlUpload: [SIMD4<Float>]

    init?(device: MTLDevice, library: MTLLibrary, simulator: XMBSplineSimulator, framesInFlight: Int) {
        guard let function = library.makeFunction(name: "wave_surface"),
              let state = try? device.makeComputePipelineState(function: function) else {
            NSLog("[OSXMB] wave_surface compute pipeline unavailable — the wave surface stays on the CPU.")
            return nil
        }
        self.pipeline = state
        self.cols = simulator.surfaceColumnCount
        self.rows = simulator.surfaceRowCount

        let tables = simulator.surfaceTables()
        guard let alongSpan = Self.upload(device: device, values: tables.alongSpan),
              let alongW = Self.upload(device: device, values: tables.alongW),
              let alongDW = Self.upload(device: device, values: tables.alongDW),
              let alongFade = Self.upload(device: device, values: tables.alongFade),
              let acrossSpan = Self.upload(device: device, values: tables.acrossSpan),
              let acrossW = Self.upload(device: device, values: tables.acrossW),
              let acrossDW = Self.upload(device: device, values: tables.acrossDW),
              let acrossFade = Self.upload(device: device, values: tables.acrossFade),
              let acrossCoord = Self.upload(device: device, values: tables.acrossCoord) else {
            NSLog("[OSXMB] Failed to allocate the wave surface tables — the wave surface stays on the CPU.")
            return nil
        }
        self.alongSpanBuf = alongSpan
        self.alongWBuf = alongW
        self.alongDWBuf = alongDW
        self.alongFadeBuf = alongFade
        self.acrossSpanBuf = acrossSpan
        self.acrossWBuf = acrossW
        self.acrossDWBuf = acrossDW
        self.acrossFadeBuf = acrossFade
        self.acrossCoordBuf = acrossCoord

        // 361 control points × `float4` (16 bytes), one buffer per frame in flight
        let ctrlCount = simulator.surfaceControlPoints.count
        guard ctrlCount > 0 else {
            NSLog("[OSXMB] The wave simulator has no control points — the wave surface stays on the CPU.")
            return nil
        }
        self.ctrlUpload = Array(repeating: .zero, count: ctrlCount)
        let ctrlBytes = ctrlCount * MemoryLayout<SIMD4<Float>>.stride
        var buffers: [MTLBuffer] = []
        for _ in 0..<max(framesInFlight, 1) {
            guard let buf = device.makeBuffer(length: ctrlBytes, options: .storageModeShared) else {
                NSLog("[OSXMB] Failed to allocate the control-point buffer — the wave surface stays on the CPU.")
                return nil
            }
            buffers.append(buf)
        }
        self.ctrlBuffers = buffers

        // Threadgroup: 32 × 8 threads where the GPU allows it, halved until it fits the pipeline's limit
        // (`dispatchThreads` rejects a group larger than `maxTotalThreadsPerThreadgroup`)
        let maxThreads = max(state.maxTotalThreadsPerThreadgroup, 1)
        var width = min(32, max(cols, 1))
        var height = min(8, max(rows, 1))
        while width * height > maxThreads && height > 1 {
            height /= 2
        }
        while width * height > maxThreads && width > 1 {
            width = max(width / 2, 1)
        }
        let tg = MTLSize(width: width, height: height, depth: 1)
        self.threadsPerGroup = tg
        // `dispatchThreads` covers the grid and may run threads past its edges, which the kernel discards
        self.grid = MTLSize(width: cols, height: rows, depth: 1)
    }

    /// One immutable copy of a static table (`makeBuffer(bytes:)` copies, so the Swift array may go away).
    private static func upload<T>(device: MTLDevice, values: [T]) -> MTLBuffer? {
        guard !values.isEmpty else { return nil }
        let bytes = values.count * MemoryLayout<T>.stride
        return values.withUnsafeBytes { raw -> MTLBuffer? in
            // `baseAddress` is Optional even for a non-empty array; an absent one means there is
            // nothing to upload, which is the same failure as `makeBuffer` returning nil.
            guard let base = raw.baseAddress else { return nil }
            return device.makeBuffer(bytes: base, length: bytes, options: .storageModeShared)
        }
    }

    /// Encodes the evaluation of this frame's surface into `output` — the vertex buffer the wave pass draws.
    /// Call after `XMBSplineSimulator.updatePhysics(...)`, on a command buffer that is committed before the render
    /// command buffers: they then only *read* the sheet, so several displays stay parallel (§3.11).
    /// Returns `false` when the encoder could not be created; the caller then falls back to the CPU surface.
    @discardableResult
    func encode(
        commandBuffer: MTLCommandBuffer,
        slot: Int,
        simulator: XMBSplineSimulator,
        output: MTLBuffer
    ) -> Bool {
        guard let enc = commandBuffer.makeComputeCommandEncoder() else { return false }
        let points = simulator.surfaceControlPoints
        guard !points.isEmpty else {
            enc.endEncoding()
            return false
        }
        guard points.count == ctrlUpload.count else {
            enc.endEncoding()
            return false
        }
        for i in 0..<points.count {
            ctrlUpload[i] = SIMD4<Float>(points[i], 0.0)
        }
        let ctrlBuf = ctrlBuffers[abs(slot) % ctrlBuffers.count]
        let bytes = ctrlUpload.count * MemoryLayout<SIMD4<Float>>.stride
        ctrlUpload.withUnsafeBytes { raw in
            // `contents()` is non-Optional; only the source pointer needs the conditional binding.
            if let base = raw.baseAddress {
                memcpy(ctrlBuf.contents(), base, min(bytes, raw.count, ctrlBuf.length))
            }
        }
        let proj = simulator.surfaceProjection
        var args = Args(
            cols: UInt32(cols),
            rows: UInt32(rows),
            lineStride: UInt32(XMBSplineSimulator.surfaceLineStride),
            normalScale: XMBSplineSimulator.surfaceNormalScale,
            proj: SIMD4<Float>(proj.scaleX, proj.scaleY, proj.zA, proj.zB),
            sheet: SIMD2<Float>(XMBSplineSimulator.surfaceSheetRadiance, 0.0)
        )

        enc.setComputePipelineState(pipeline)
        enc.setBuffer(output, offset: 0, index: 0)
        enc.setBytes(&args, length: MemoryLayout<Args>.stride, index: 1)
        enc.setBuffer(ctrlBuf, offset: 0, index: 2)
        enc.setBuffer(alongSpanBuf, offset: 0, index: 3)
        enc.setBuffer(alongWBuf, offset: 0, index: 4)
        enc.setBuffer(alongDWBuf, offset: 0, index: 5)
        enc.setBuffer(alongFadeBuf, offset: 0, index: 6)
        enc.setBuffer(acrossSpanBuf, offset: 0, index: 7)
        enc.setBuffer(acrossWBuf, offset: 0, index: 8)
        enc.setBuffer(acrossDWBuf, offset: 0, index: 9)
        enc.setBuffer(acrossFadeBuf, offset: 0, index: 10)
        enc.setBuffer(acrossCoordBuf, offset: 0, index: 11)
        enc.dispatchThreads(grid, threadsPerThreadgroup: threadsPerGroup)
        enc.endEncoding()
        return true
    }
}
