import AppKit
import Foundation
import Metal
import MetalKit
import simd

// MARK: - Metal Uniform Buffer Layouts (matching XMBShaders.metal byte-for-byte)

private struct MetalBackgroundUniforms {
    var color1: SIMD4<Float>
    var color2: SIMD4<Float>
    var color3: SIMD4<Float>
    var color4: SIMD4<Float>
    var customColor: SIMD4<Float>
    var dayTime: Float
    var nightTime: Float
    var monthBlend: Float
    var nightDayBlend: Float
    var nightBrightness: Float
    var colourShader: Int32
    var exposure: Float
    var whiteSqrRcp: Float
    var tune: SIMD4<Float> // x/y = configurator background brightness/saturation, z = previous background (theme fade)
}

private struct MetalWaveUniforms {
    var hgradLeft: SIMD4<Float>
    var hgradRight: SIMD4<Float>
    var spacing: Float
    var thinness: Float
    var brightness: Float
    var mipmapBias: Float
    var fresnel: Float
    var falloff: Float
    var lineShader: Int32
    var radianceGain: Float
    var material: SIMD4<Float>  // configurator: x = boundary brightness, y = boundary width, z = depth falloff, w = gloss
    var material2: SIMD4<Float> // configurator: x = gloss sharpness, y = satin sheen, z = body fill, w = selvedge
    var material3: SIMD4<Float> // configurator: x = silk thread contrast, y = silhouette softness, zw = reserved
}

/// Matches `WaveTintUniforms` in `XMBShaders.msl` (80 bytes): configurator controls of the wave composite
/// (edge AA, blur veil, halo, background-adaptive tint) — shared with `particle_fragment` for "follow waves" sparkles.
private struct MetalWaveTintUniforms {
    var edge: SIMD4<Float>        // x = AA radius, y = AA strength, z = blur veil amount, w = halo gain
    var tint: SIMD4<Float>        // x = halo radius, y = tint saturation, z = hue shift (turns), w = overlap compression
    var customColor: SIMD4<Float> // rgb = custom wave color, w = custom color strength (0 = adaptive PS3 tint)
    var blackBody: SIMD4<Float>   // rgb = wave body tint on a pitch-black background
    var blackSpec: SIMD4<Float>   // rgb = wave clearcoat tint on a pitch-black background
}

private struct MetalParticleUniforms {
    var viewMatrix: simd_float4x4
    var viewProjMatrix: simd_float4x4
    var spotPos: SIMD4<Float>
    var camPos: SIMD4<Float>
    var sizeParams: SIMD4<Float>
    var focusNear: SIMD4<Float>
    var focusFar: SIMD4<Float>
    var shadeParams: SIMD4<Float>
    var extraParams: SIMD4<Float>
    var look: SIMD4<Float>      // configurator: x = glint strength, y = glint sharpness, z = point softness, w = bokeh
    var tintColor: SIMD4<Float> // configurator: rgb = custom sparkle color, w = color strength
    var look2: SIMD4<Float>     // configurator: x = iridescence, y = HDR glow, z = color mode (0 silver, 1 waves, 2 custom), w = 0
}

private struct MetalPostUniforms {
    var texelSize: SIMD2<Float>
    var blurDir: SIMD2<Float>
    var exposure: Float
    var whiteSqrRcp: Float
    var glareLevel: Float
    var glareThresh: Float
    var gaussianRad: SIMD4<Float> // xyz = R/G/B blur radii, w = ditherStrength
    var time: Float
    var glareEnabled: Int32
    var waveGlow: SIMD2<Float> // x = soft knee, y = gain of the wave-focused silk bloom (glare extract only)
    var extra: SIMD4<Float>    // x = final `LinesEdge.fpo` smoothing multiplier (tonemap pass), yzw = reserved
}

/// Matches `LifecycleUniforms` in `XMBShaders.msl` (16 bytes): levels of the startup animation (`XMBStartupAnimation`)
/// and of the shutdown animation (`XMBShutdownAnimation`).
private struct MetalLifecycleUniforms {
    var levels: SIMD4<Float>   // x = waves + sparkles, y = background (startup), z = whole picture (shutdown), w = 0
}

/// Matches `BlurKernelUniforms` in `XMBShaders.msl` (272 bytes): ripple-free chromatic Gaussian glare kernel.
/// `centerWeight.w` = number of active shared tap pairs (8 for the PS3 look, up to 16 for a wider configurator glow).
private struct MetalBlurKernel {
    var centerWeight: SIMD4<Float>
    var tapWeights: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                     SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                     SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                     SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
}

// MARK: - Shared GPU Core (Textures + Compiled Pipelines + Simulation State)

public final class XMBSharedGPUCore {
    public static let shared: XMBSharedGPUCore? = XMBSharedGPUCore()

    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue

    // Render pipelines + MSAA capability
    public let hdrSampleCount: Int
    fileprivate let backgroundPipeline: MTLRenderPipelineState
    fileprivate let wavePipeline: MTLRenderPipelineState
    fileprivate let waveCompositePipeline: MTLRenderPipelineState
    fileprivate let particlePipeline: MTLRenderPipelineState
    fileprivate let glareExtractPipeline: MTLRenderPipelineState
    fileprivate let gaussianBlurPipeline: MTLRenderPipelineState
    fileprivate let compositePipeline: MTLRenderPipelineState

    // Samplers
    fileprivate let linearClampSampler: MTLSamplerState
    fileprivate let linearRepeatSampler: MTLSamplerState

    // Extracted PS3 Textures
    fileprivate let monthDayTextures: [MTLTexture]    // 01..12
    fileprivate let monthNightTextures: [MTLTexture]  // 01..12
    fileprivate let glowTopTex: MTLTexture            // `light_up.png` over the top of the day textures (`XMBDayGlow`)
    fileprivate let glowBottomTex: MTLTexture         // `light_down.png` over the bottom of the day textures
    fileprivate let fresLutTex: MTLTexture
    fileprivate let fresLut0Tex: MTLTexture
    fileprivate let fresLut1Tex: MTLTexture
    fileprivate let stripesTex: MTLTexture
    fileprivate let noiseTex: MTLTexture
    fileprivate let iridescentTex: MTLTexture
    fileprivate let pointTex: MTLTexture
    /// Startup animation (black → waves → background), one clock for all displays (`XMBStartupAnimation`)
    fileprivate let startupClock = XMBStartupClock()
    /// Shutdown animation (fade to black → windows fade out), started by a quit request (`XMBShutdownAnimation`)
    private let shutdownClock = XMBShutdownClock()
    /// Wave tempo drift (the waves briefly speed up / slow down every 2–5 min), one clock for all displays (§3.10)
    fileprivate let waveDriftClock = XMBWaveDriftClock()

    // Presets
    public let presetBundle: XMBPresetBundle

    // Shared simulation (updated once per frame across multi-monitor setups!)
    fileprivate let splineSim: XMBSplineSimulator
    fileprivate let particleSim: XMBParticleSystem
    fileprivate let indexBuffer: MTLBuffer
    fileprivate var vertexBuffers: [MTLBuffer] = []
    fileprivate var particleBuffers: [MTLBuffer] = []
    fileprivate let maxFramesInFlight = 3
    fileprivate var currentFrameSlot = 0
    fileprivate var lastSimTimestamp: CFTimeInterval = 0
    /// GPU evaluation of the dense wave surface (`wave_surface`): the CPU keeps the cloth physics and uploads
    /// 361 control points instead of building 99 009 vertices (§4, notice `GPU surface`). `nil` → CPU fallback.
    fileprivate let surfaceGPU: XMBSurfaceGPU?
    /// Bumped by every simulation step; `encodeSurfaceIfNeeded` encodes the kernel once per step, however many
    /// displays draw it (multi-monitor setups share one sheet).
    private var simulationSerial: UInt64 = 0
    private var surfaceEncodedSerial: UInt64 = 0
    fileprivate var accumulatedTime: Float = 0
    /// Wave-clock seconds the drift schedule runs on (`rawDt × waveSpeed`, without the drift itself, so the events stay
    /// exactly 2–5 min apart; frozen while paused) (§3.10)
    private var waveDriftTime: TimeInterval = 0
    // Theme → parameters (`XMBThemeTransition`): the wave & sparkle motion stay on one scene for every theme, the
    // look eases over ~1 s after a theme change; `currentThemeFrame` is shared by all displays of a frame.
    fileprivate var themeTransition: XMBThemeTransition
    fileprivate var currentThemeFrame: XMBThemeFrame

    private init?() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            NSLog("[OSXMB] Failed to initialize Metal device / command queue.")
            return nil
        }
        self.device = dev
        self.commandQueue = queue

        // Compile Metal shaders from default library or runtime source file (`XMBShaders.msl`)
        let library: MTLLibrary
        if let defaultLib = dev.makeDefaultLibrary(),
           defaultLib.makeFunction(name: "wave_vertex") != nil {
            library = defaultLib
        } else if let shaderURL = XMBResourceLocator.shaderSourceURL(),
                  let source = try? String(contentsOf: shaderURL, encoding: .utf8) {
            do {
                library = try dev.makeLibrary(source: source, options: nil)
            } catch {
                NSLog("[OSXMB] Failed to compile Metal shader source (\(shaderURL.path)): \(error)")
                return nil
            }
        } else {
            NSLog("[OSXMB] Failed to locate Metal shader source XMBShaders.msl")
            return nil
        }

        // Load presets.json
        let presets: XMBPresetBundle
        if let bundle = XMBResourceLocator.loadPresetBundle() {
            presets = bundle
        } else {
            NSLog("[OSXMB] Warning: presets.json not found, using built-in PS3 defaults")
            presets = XMBPresetBundle(
                source: "builtin",
                default: XMBPresetData(background: [:], hdr: [:], line1: [:], particles: [:], particles_spe: nil, particles_ui: nil),
                overrides: [:]
            )
        }
        self.presetBundle = presets
        let transition = XMBThemeTransition(bundle: presets)
        self.themeTransition = transition
        self.currentThemeFrame = transition.restingFrame(theme: .standard)

        // Build Samplers
        let clampDesc = MTLSamplerDescriptor()
        clampDesc.minFilter = .linear
        clampDesc.magFilter = .linear
        clampDesc.mipFilter = .linear
        clampDesc.sAddressMode = .clampToEdge
        clampDesc.tAddressMode = .clampToEdge
        self.linearClampSampler = dev.makeSamplerState(descriptor: clampDesc)!

        let repeatDesc = MTLSamplerDescriptor()
        repeatDesc.minFilter = .linear
        repeatDesc.magFilter = .linear
        repeatDesc.mipFilter = .linear
        repeatDesc.sAddressMode = .repeat
        repeatDesc.tAddressMode = .repeat
        self.linearRepeatSampler = dev.makeSamplerState(descriptor: repeatDesc)!

        // Build Pipelines (with hardware 8x MSAA — or 4x fallback — on the wave pass for ultra-smooth silhouette AA!)
        let hdrFormat: MTLPixelFormat = .rgba16Float
        let displayFormat: MTLPixelFormat = .bgra8Unorm
        let msaaSamples: Int = dev.supportsTextureSampleCount(8) ? 8 : (dev.supportsTextureSampleCount(4) ? 4 : (dev.supportsTextureSampleCount(2) ? 2 : 1))
        self.hdrSampleCount = msaaSamples

        func makePipe(
            vertex: String,
            fragment: String,
            colorFormat: MTLPixelFormat,
            additive: Bool = false,
            destinationScaledByBlendColor: Bool = false,
            sampleCount: Int = 1,
            perSampleShading: Bool = false
        ) -> MTLRenderPipelineState? {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: vertex)
            desc.fragmentFunction = library.makeFunction(name: fragment)
            desc.rasterSampleCount = sampleCount
            if perSampleShading && sampleCount > 1 {
                desc.inputPrimitiveTopology = .triangle
            }
            desc.colorAttachments[0].pixelFormat = colorFormat
            if additive {
                // Exact PS3 additive energy accumulation for silk waves & bokeh particles!
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].rgbBlendOperation = .add
                desc.colorAttachments[0].alphaBlendOperation = .add
                desc.colorAttachments[0].sourceRGBBlendFactor = .one
                desc.colorAttachments[0].destinationRGBBlendFactor = .one
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .one
                if destinationScaledByBlendColor {
                    // `src + dst × blendColor`: the encoder's blend colour scales what is already in the target
                    // (the startup animation's background level; 1 = plain additive, exactly)
                    desc.colorAttachments[0].destinationRGBBlendFactor = .blendColor
                }
            }
            return try? dev.makeRenderPipelineState(descriptor: desc)
        }

        guard let bgPipe = makePipe(vertex: "fs_quad_vertex", fragment: "background_fragment", colorFormat: hdrFormat),
              let wvPipe = makePipe(vertex: "wave_vertex", fragment: "wave_fragment", colorFormat: hdrFormat, additive: true, sampleCount: msaaSamples, perSampleShading: true),
              let wcPipe = makePipe(vertex: "fs_quad_vertex", fragment: "wave_only_composite_fragment", colorFormat: hdrFormat, additive: true, destinationScaledByBlendColor: true),
              let ptPipe = makePipe(vertex: "particle_vertex", fragment: "particle_fragment", colorFormat: hdrFormat, additive: true),
              let glPipe = makePipe(vertex: "fs_quad_vertex", fragment: "glare_extract_fragment", colorFormat: hdrFormat),
              let gbPipe = makePipe(vertex: "fs_quad_vertex", fragment: "gaussian_blur_fragment", colorFormat: hdrFormat),
              let cmPipe = makePipe(vertex: "fs_quad_vertex", fragment: "composite_tonemap_fragment", colorFormat: displayFormat)
        else {
            NSLog("[OSXMB] Failed to build Metal render pipeline states.")
            return nil
        }

        self.backgroundPipeline = bgPipe
        self.wavePipeline = wvPipe
        self.waveCompositePipeline = wcPipe
        self.particlePipeline = ptPipe
        self.glareExtractPipeline = glPipe
        self.gaussianBlurPipeline = gbPipe
        self.compositePipeline = cmPipe

        // Load PS3 Textures from Sources/OSXMB/Resources/textures
        let resDir = XMBResourceLocator.resourcesDirectory()
        let fallbackWhite = XMBSharedGPUCore.makeSolidTexture(device: dev, rgba: [255, 255, 255, 255])

        func loadTex(_ relPath: String) -> MTLTexture {
            if let dir = resDir {
                let url = dir.appendingPathComponent(relPath)
                if let tex = XMBSharedGPUCore.loadPNGTexture(device: dev, url: url) {
                    return tex
                }
            }
            NSLog("[OSXMB] Missing texture \(relPath), using fallback.")
            return fallbackWhite
        }

        // The 24 original wallpapers, uploaded as `XMBWallpaperLoader` decodes them: day textures unchanged, night
        // textures flipped (light part at the bottom of the screen).
        func loadWallpaper(_ wallpaper: XMBWallpaper) -> MTLTexture {
            if let pixels = XMBWallpaperLoader.pixels(for: wallpaper, resources: resDir),
               let tex = XMBSharedGPUCore.makeTexture(device: dev, image: pixels) {
                return tex
            }
            NSLog("[OSXMB] Missing wallpaper \(wallpaper.resourcePath), using fallback.")
            return fallbackWhite
        }

        var dayTexs: [MTLTexture] = []
        var nightTexs: [MTLTexture] = []
        for m in 1...12 {
            dayTexs.append(loadWallpaper(XMBWallpaper(month: m, isNight: false)))
            nightTexs.append(loadWallpaper(XMBWallpaper(month: m, isNight: true)))
        }
        self.monthDayTextures = dayTexs
        self.monthNightTextures = nightTexs

        // Glows of the light (day) wallpapers; a missing file means no glow (transparent), never the white fallback
        let transparent = XMBSharedGPUCore.makeSolidTexture(device: dev, rgba: [0, 0, 0, 0])
        func loadGlow(_ relPath: String) -> MTLTexture {
            if let dir = resDir,
               let tex = XMBSharedGPUCore.loadPNGTexture(device: dev, url: dir.appendingPathComponent(relPath)) {
                return tex
            }
            NSLog("[OSXMB] Missing glow \(relPath): day wallpapers are shown without it.")
            return transparent
        }
        self.glowTopTex = loadGlow(XMBDayGlow.topResourcePath)
        self.glowBottomTex = loadGlow(XMBDayGlow.bottomResourcePath)
        self.fresLutTex = loadTex("textures/lut/freslut.png")
        self.fresLut0Tex = loadTex("textures/lut/freslut0.png")
        self.fresLut1Tex = loadTex("textures/lut/freslut1.png")
        self.stripesTex = loadTex("textures/lut/freslutstripes.png")
        self.noiseTex = loadTex("textures/lut/noise.png")
        self.iridescentTex = loadTex("textures/particles/proc_iridescent.png")
        self.pointTex = loadTex("textures/particles/point.png")

        // Initialize Spline & Particle simulators + triple-buffered dynamic Metal buffers
        // Ultra-dense longitudinal & cross-ribbon tessellation (`512 × 208` per layer) makes silhouette arcs liquid-smooth!
        // One firmware sheet: 16 × 32 segments along the 19 lines, 16 × 12 across them (console: 128 × 128 vertices)
        self.splineSim = XMBSplineSimulator(numU: 512, numV: 192)
        // Pool of 2 × 960 motes: `particles.density = 100%` keeps the exact PS3 count, up to 200% in the configurator
        self.particleSim = XMBParticleSystem(maxParticles: XMBParticleSystem.referenceCount * 2)

        let idxBytes = splineSim.indices.count * MemoryLayout<UInt32>.stride
        self.indexBuffer = dev.makeBuffer(bytes: splineSim.indices, length: idxBytes, options: .storageModeShared)!

        let vtxBytes = splineSim.vertices.count * MemoryLayout<XMBSplineSimulator.PackedWaveVertex>.stride
        let ptBytes = particleSim.gpuInstances.count * MemoryLayout<XMBParticleSystem.PackedParticleInstance>.stride

        for _ in 0..<maxFramesInFlight {
            vertexBuffers.append(dev.makeBuffer(length: vtxBytes, options: .storageModeShared)!)
            particleBuffers.append(dev.makeBuffer(length: ptBytes, options: .storageModeShared)!)
        }

        self.surfaceGPU = XMBSurfaceGPU(
            device: dev,
            library: library,
            simulator: splineSim,
            framesInFlight: maxFramesInFlight
        )

        // Prime initial frame
        stepSimulationIfNeeded(now: CACurrentMediaTime(), aspect: 16.0 / 9.0, settings: XMBSettings.shared)
    }

    // MARK: - Texture Loading via CoreGraphics (deterministic linear RGBA8, no sRGB gamma distortion)

    private static func loadPNGTexture(device: MTLDevice, url: URL) -> MTLTexture? {
        guard let image = XMBWallpaperLoader.decodePNG(url: url) else {
            return nil
        }
        return makeTexture(device: device, image: image)
    }

    /// `rgba8Unorm` texture of decoded pixels; row 0 of `image` becomes texture row 0 (sampled at the top of the screen).
    private static func makeTexture(device: MTLDevice, image: XMBPixelImage) -> MTLTexture? {
        guard image.width > 0, image.height > 0, image.rgba.count == image.height * image.bytesPerRow else {
            return nil
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: image.width,
            height: image.height,
            mipmapped: false
        )
        desc.usage = .shaderRead
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        image.rgba.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, image.width, image.height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: image.bytesPerRow
                )
            }
        }
        return tex
    }

    private static func makeSolidTexture(device: MTLDevice, rgba: [UInt8]) -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        desc.usage = .shaderRead
        let tex = device.makeTexture(descriptor: desc)!
        tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: rgba, bytesPerRow: 4)
        return tex
    }

    // MARK: - Shutdown Animation (`XMBShutdownAnimation`)

    /// Starts the shutdown animation (the picture fades to black, then the windows fade out); a second call keeps the
    /// first start.
    public func beginShutdown(now: CFTimeInterval) {
        shutdownClock.begin(now: now)
    }

    /// Shutdown state at `now` (`.normal` before `beginShutdown`).
    public func shutdownLevels(now: CFTimeInterval) -> XMBShutdownLevels {
        shutdownClock.levels(now: now)
    }

    // MARK: - Per-Frame Simulation Update (deduplicated across multi-display renderers)

    fileprivate func stepSimulationIfNeeded(now: CFTimeInterval, aspect: Float, settings: XMBSettings) {
        // Deduplicate within 4ms so 2-3 monitors share the exact same CPU B-spline & particle step!
        if abs(now - lastSimTimestamp) < 0.004 && lastSimTimestamp > 0 {
            return
        }

        let rawDt: Float
        if lastSimTimestamp == 0 {
            rawDt = 1.0 / 60.0
        } else {
            rawDt = Float(min(max(now - lastSimTimestamp, 0.0), 0.1))
        }
        lastSimTimestamp = now

        // Configurator look (PS3 reference while the A/B comparison is held)
        let tune = settings.effectiveTuning
        let speedMul = Float(tune.waveSpeed)
        let waveDt = settings.isPaused ? 0.0 : (rawDt * speedMul)
        // Wave tempo drift (§3.10): 5 s of ±5–15 % every 2–5 min, at the strength the user picked in the popover
        // (off → the scale is 0 and the frame is bit-identical to no drift). The number of fixed 60 Hz steps follows,
        // so the firmware step itself (cloth physics, lattice, clock) is untouched; sparkles keep their own clock below.
        waveDriftTime += TimeInterval(waveDt)
        let simDt = waveDt * waveDriftClock.factor(at: waveDriftTime, strengthScale: settings.waveDriftStrengthScale)
        if !settings.isPaused {
            accumulatedTime += simDt
        }

        // Theme of this frame: the look eases after a change, the motion never depends on the theme
        let themeFrame = themeTransition.frame(theme: settings.themeSnapshot, now: now)
        currentThemeFrame = themeFrame

        currentFrameSlot = (currentFrameSlot + 1) % maxFramesInFlight
        let ffdOverride: Int? = tune.ffdMode >= 0 ? min(tune.ffdMode, 3) : nil

        simulationSerial += 1
        if surfaceGPU != nil {
            // GPU path: the CPU stops after the firmware cloth physics (361 control points, 5776 bytes uploaded by
            // the kernel's encoder in `draw(in:)`) — the 99 009-vertex sheet and its 4.6 MB copy are gone from here.
            splineSim.updatePhysics(
                time: accumulatedTime,
                dt: simDt,
                aspect: aspect,
                params: themeFrame.simulation,
                ffdModeOverride: ffdOverride,
                shape: Self.makeWaveShape(tune)
            )
        } else {
            // CPU fallback (no Metal device or no `wave_surface` pipeline): evaluate the dense sheet here
            splineSim.update(
                time: accumulatedTime,
                dt: simDt,
                aspect: aspect,
                params: themeFrame.simulation,
                ffdModeOverride: ffdOverride,
                shape: Self.makeWaveShape(tune)
            )
            let vBuf = vertexBuffers[currentFrameSlot]
            let liveVertexBytes = splineSim.activeVertexCount * MemoryLayout<XMBSplineSimulator.PackedWaveVertex>.stride
            splineSim.vertices.withUnsafeBytes { rawPtr in
                if let base = rawPtr.baseAddress {
                    memcpy(vBuf.contents(), base, min(liveVertexBytes, rawPtr.count, vBuf.length))
                }
            }
        }

        if tune.particlesEnabled {
            // Sparkles run on their own clock (`particleMotion.timeScale`) so wave tempo and glint tempo are independent.
            let particleDt: Float = settings.isPaused ? 0.0 : rawDt * Float(tune.particleTimeScale)
            particleSim.step(
                dt: particleDt,
                params: themeFrame.simulation,
                tuning: Self.makeSparkleTuning(tune),
                surface: splineSim
            )
            let pBuf = particleBuffers[currentFrameSlot]
            let liveParticleBytes = particleSim.activeCount * MemoryLayout<XMBParticleSystem.PackedParticleInstance>.stride
            particleSim.gpuInstances.withUnsafeBytes { rawPtr in
                if let base = rawPtr.baseAddress, liveParticleBytes > 0 {
                    memcpy(pBuf.contents(), base, min(liveParticleBytes, rawPtr.count, pBuf.length))
                }
            }
        }
    }

    /// Encodes this frame's wave-surface evaluation into `vertexBuffers[slot]`, once per simulation step and before
    /// the pass that reads it (Metal's hazard tracking orders the kernel ahead of the draw in the same command
    /// buffer). If the compute encoder cannot be created, the CPU builds the sheet instead — the frame still draws.
    fileprivate func encodeSurfaceIfNeeded(on cmdBuf: MTLCommandBuffer, slot: Int) {
        guard let surfaceGPU = surfaceGPU, surfaceEncodedSerial != simulationSerial else { return }
        surfaceEncodedSerial = simulationSerial
        let output = vertexBuffers[slot]
        if !surfaceGPU.encode(commandBuffer: cmdBuf, slot: slot, simulator: splineSim, output: output) {
            splineSim.evaluateSurfaceOnCPU()
            let liveVertexBytes = splineSim.activeVertexCount * MemoryLayout<XMBSplineSimulator.PackedWaveVertex>.stride
            splineSim.vertices.withUnsafeBytes { rawPtr in
                if let base = rawPtr.baseAddress, let dst = output.contents() {
                    memcpy(dst, base, min(liveVertexBytes, rawPtr.count, output.length))
                }
            }
        }
    }

    // MARK: - Configurator -> Simulation Parameters

    private static func makeWaveShape(_ tune: XMBTuning) -> XMBSplineSimulator.WaveShapeTuning {
        var shape = XMBSplineSimulator.WaveShapeTuning()
        shape.inertia = Float(tune.clothInertia)
        shape.turbulence = Float(tune.turbulence)
        shape.amplitude = Float(tune.amplitude)
        shape.foldDepth = Float(tune.foldDepth)
        shape.ribbonWidth = Float(tune.ribbonWidth)
        shape.offset = SIMD2<Float>(Float(tune.offsetX), Float(tune.offsetY))
        shape.zoom = Float(tune.zoom)
        shape.rollDegrees = Float(tune.roll)
        shape.pitchDegrees = Float(tune.pitch)
        return shape
    }

    private static func makeSparkleTuning(_ tune: XMBTuning) -> XMBParticleSystem.SparkleTuning {
        var sparkle = XMBParticleSystem.SparkleTuning()
        sparkle.density = Float(tune.particleDensity)
        sparkle.lifetime = Float(tune.particleLifetime)
        sparkle.spin = Float(tune.spinSpeed)
        sparkle.emitSpeed = Float(tune.emitSpeed)
        sparkle.cone = Float(tune.emitCone)
        sparkle.spread = Float(tune.spawnSpread)
        sparkle.fallingShare = Float(tune.fallingShare)
        sparkle.brownian = Float(tune.brownian)
        sparkle.current = Float(tune.flowCurrent)
        sparkle.gravity = Float(tune.gravity)
        sparkle.drag = Float(tune.airDrag)
        sparkle.twinkleSpeed = Float(tune.twinkleSpeed)
        sparkle.twinkleDepth = Float(tune.twinkleDepth)
        sparkle.bigShare = Float(tune.bigParticleShare)
        return sparkle
    }
}

// MARK: - Per-View / Per-Monitor Metal Renderer

public final class XMBMetalRenderer: NSObject, MTKViewDelegate {
    private let core: XMBSharedGPUCore
    private let settings: XMBSettings

    // Per-view offscreen HDR (4x MSAA wave + background + resolved scene) & Half-Res Bloom render targets
    private var hdrMsaaTex: MTLTexture?
    private var waveAccumTex: MTLTexture?
    private var bgSceneTex: MTLTexture?
    private var hdrSceneTex: MTLTexture?
    private var bloomPingTex: MTLTexture?
    private var bloomPongTex: MTLTexture?
    private var cachedWidth: Int = 0
    private var cachedHeight: Int = 0

    // Theme cross-fade (`XMBThemeTransition`): on a theme change this display copies the background it shows
    // (`bgSceneTex`) into `bgPreviousTex` and fades it out over ~1 s in `background_fragment`.
    private var bgPreviousTex: MTLTexture?
    private var capturedThemeSerial: Int = -1
    private var hasBackgroundImage = false
    private var previousBackgroundValid = false

    public init?(mtkView: MTKView, settings: XMBSettings = .shared) {
        guard let sharedCore = XMBSharedGPUCore.shared else { return nil }
        self.core = sharedCore
        self.settings = settings
        super.init()

        mtkView.device = sharedCore.device
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        mtkView.framebufferOnly = true
        mtkView.preferredFramesPerSecond = settings.targetFPS
        mtkView.isPaused = false
        mtkView.enableSetNeedsDisplay = false
        mtkView.delegate = self
    }

    private func ensureRenderTargets(width: Int, height: Int) {
        guard width > 0 && height > 0 else { return }
        if width == cachedWidth && height == cachedHeight && hdrSceneTex != nil {
            return
        }
        cachedWidth = width
        cachedHeight = height

        let hdrDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: false
        )
        hdrDesc.usage = [.renderTarget, .shaderRead]
        hdrDesc.storageMode = .private
        hdrSceneTex = core.device.makeTexture(descriptor: hdrDesc)
        bgSceneTex = core.device.makeTexture(descriptor: hdrDesc)
        waveAccumTex = core.device.makeTexture(descriptor: hdrDesc)
        bgPreviousTex = core.device.makeTexture(descriptor: hdrDesc)
        // New (undefined) contents: nothing to fade from until a background has been drawn again
        hasBackgroundImage = false
        previousBackgroundValid = false

        if core.hdrSampleCount > 1 {
            let msaaDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: width,
                height: height,
                mipmapped: false
            )
            msaaDesc.textureType = .type2DMultisample
            msaaDesc.sampleCount = core.hdrSampleCount
            msaaDesc.usage = .renderTarget
            msaaDesc.storageMode = .private
            hdrMsaaTex = core.device.makeTexture(descriptor: msaaDesc)
        } else {
            hdrMsaaTex = nil
        }

        // Quarter-area (half width/height) HDR targets for silky PS3 glare/bloom
        let bloomW = max(1, width / 2)
        let bloomH = max(1, height / 2)
        let bloomDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: bloomW,
            height: bloomH,
            mipmapped: false
        )
        bloomDesc.usage = [.renderTarget, .shaderRead]
        bloomDesc.storageMode = .private
        bloomPingTex = core.device.makeTexture(descriptor: bloomDesc)
        bloomPongTex = core.device.makeTexture(descriptor: bloomDesc)
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        ensureRenderTargets(width: Int(size.width), height: Int(size.height))
    }

    public func draw(in view: MTKView) {
        // Respect battery low-power mode if enabled
        if settings.pauseOnBatteryPowerSave && ProcessInfo.processInfo.isLowPowerModeEnabled {
            view.preferredFramesPerSecond = 15
        } else if view.preferredFramesPerSecond != settings.targetFPS {
            view.preferredFramesPerSecond = settings.targetFPS
        }

        let size = view.drawableSize
        let width = Int(size.width)
        let height = Int(size.height)
        guard width > 4, height > 4 else { return }
        ensureRenderTargets(width: width, height: height)

        guard let hdrTex = hdrSceneTex,
              let bgTex = bgSceneTex,
              let waveTex = waveAccumTex,
              let pingTex = bloomPingTex,
              let pongTex = bloomPongTex,
              let drawable = view.currentDrawable,
              let finalPassDesc = view.currentRenderPassDescriptor,
              let cmdBuf = core.commandQueue.makeCommandBuffer() else {
            return
        }

        let aspect = Float(size.width / max(size.height, 1.0))

        // Advance shared PS3 SPU `spline.elf` + particle simulation once for this frame timestamp
        let frameTime = CACurrentMediaTime()
        core.stepSimulationIfNeeded(now: frameTime, aspect: aspect, settings: settings)

        // Startup animation (the first frame on any display starts it): black 1 s → waves fade in 2 s → 1 s →
        // background fades in 1 s. Applied where the layers meet in `hdrSceneTex`; `bgSceneTex` stays unfaded.
        let startup = core.startupClock.levels(now: frameTime)
        // Shutdown animation (after a quit request): the whole picture fades to black in 2 s (final pass)
        let shutdown = core.shutdownLevels(now: frameTime)
        var lifecycleUniforms = MetalLifecycleUniforms(
            levels: SIMD4<Float>(startup.waves, startup.background, shutdown.scene, 0.0)
        )

        // Theme of this frame (shared by all displays): `look` = waves / sparkles / HDR, eased for ~1 s after a theme
        // change; `target` + `background` = the current theme exactly (background pass, cross-faded below);
        // `simulation` = wave structure that never depends on the theme.
        let themeFrame = core.currentThemeFrame
        let params = themeFrame.look
        let target = themeFrame.target
        let bgState = themeFrame.background
        let slot = core.currentFrameSlot
        // Configurator look (the PS3 reference while the A/B comparison is held)
        let tune = settings.effectiveTuning
        let brightnessMul = Float(tune.exposure)

        // Theme changed: keep a copy of the background this display shows right now (possibly itself mid-fade) and
        // fade it out while the new one fades in. Encoded first, so it copies the previous frame's `bgSceneTex`.
        if themeFrame.serial != capturedThemeSerial {
            capturedThemeSerial = themeFrame.serial
            previousBackgroundValid = false
            if hasBackgroundImage, let previousTex = bgPreviousTex, let blit = cmdBuf.makeBlitCommandEncoder() {
                blit.copy(from: bgTex, to: previousTex)
                blit.endEncoding()
                previousBackgroundValid = true
            }
        }
        let previousWeight: Float = previousBackgroundValid ? themeFrame.previousBackgroundWeight : 0.0
        if previousWeight <= 0.0 {
            previousBackgroundValid = false
        }

        let isCustom = (themeFrame.theme.colorMode == .customColor)
        let customRGB = themeFrame.customColor

        var bgUniforms = MetalBackgroundUniforms(
            color1: SIMD4<Float>(target.bgColor1, 1.0),
            color2: SIMD4<Float>(target.bgColor2, 1.0),
            color3: SIMD4<Float>(target.bgColor3, 1.0),
            color4: SIMD4<Float>(target.bgColor4, 1.0),
            customColor: SIMD4<Float>(customRGB, isCustom ? 1.0 : 0.0),
            dayTime: bgState.dayMinutes,
            nightTime: bgState.dayMinutes,
            monthBlend: bgState.monthBlend,
            nightDayBlend: bgState.nightDayBlend,
            nightBrightness: target.nightWhitBias,
            colourShader: Int32(target.colourShader),
            exposure: params.exposure * brightnessMul,
            whiteSqrRcp: 1.0 / max(params.whiteLevel * params.whiteLevel, 0.05),
            tune: SIMD4<Float>(
                Float(tune.backgroundBrightness),
                Float(tune.backgroundSaturation),
                previousWeight,
                0.0
            )
        )

        // Camera & projection: the firmware draws the wave and the particles with one camera — eye at (0, 0, 2),
        // 53° vertical FOV, near 0.1 (not `BACKGROUND.mnu FOVY`). `spline.elf` pre-transforms the wave into clip space,
        // so the particles must use exactly the same aspect as `XMBSplineSimulator` to stay on the ribbon.
        let fovyRad = XMBSplineSimulator.firmwareFovyDegrees * (.pi / 180.0)
        let effectiveAspect = max(aspect, 0.3)
        var projMatrix = Self.makePerspectiveMatrix(fovyRadians: fovyRad, aspect: effectiveAspect, nearZ: 0.1, farZ: 1000.0)
        // `waveShape.zoom` = focal-length zoom about the screen center (same factor as `XMBSplineSimulator`)
        let zoom = max(Float(tune.zoom), 0.1)
        if zoom != 1.0 {
            projMatrix.columns.0.x *= zoom
            projMatrix.columns.1.y *= zoom
        }
        let viewMatrix = matrix_identity_float4x4
        let viewProj = projMatrix * viewMatrix

        var waveUniforms = MetalWaveUniforms(
            hgradLeft: SIMD4<Float>(params.bgColor3, 1.0),
            hgradRight: SIMD4<Float>(params.bgColor4, 1.0),
            // Silk-thread layout belongs to the wave structure: the same for every theme (no sliding threads)
            spacing: themeFrame.simulation.spacing * Float(tune.threadDensity),
            thinness: themeFrame.simulation.thinness,
            brightness: params.brightness * brightnessMul,
            mipmapBias: params.mipmapBias,
            fresnel: params.fresnel * brightnessMul * Float(tune.rimGlow),
            falloff: params.falloff,
            lineShader: Int32(params.lineShader),
            radianceGain: 1.05 * Float(tune.waveIntensity),
            material: Self.makeWaveMaterial(tune),
            material2: Self.makeWaveMaterial2(tune),
            material3: Self.makeWaveMaterial3(tune)
        )
        var tintUniforms = Self.makeWaveTint(tune)

        // Dense wave surface of this frame: one compute dispatch instead of ~100 000 CPU B-spline evaluations
        // and a 4.6 MB copy into the vertex buffer (`XMBSurfaceGPU`). Shared by every display of this frame.
        core.encodeSurfaceIfNeeded(on: cmdBuf, slot: slot)

        // ====================================================================
        // PASS 1A: Render 3 Interwoven Silk/Glass Wave Layers into Isolated 4x MSAA
        //          Buffer (`waveAccumTex`) so Layer Junctions Can Be Soft-Compressed!
        // ====================================================================
        let wavePass = MTLRenderPassDescriptor()
        if core.hdrSampleCount > 1, let msaaTex = hdrMsaaTex {
            wavePass.colorAttachments[0].texture = msaaTex
            wavePass.colorAttachments[0].resolveTexture = waveTex
            wavePass.colorAttachments[0].loadAction = .clear
            wavePass.colorAttachments[0].storeAction = .multisampleResolve
        } else {
            wavePass.colorAttachments[0].texture = waveTex
            wavePass.colorAttachments[0].loadAction = .clear
            wavePass.colorAttachments[0].storeAction = .store
        }
        wavePass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        if let wEnc = cmdBuf.makeRenderCommandEncoder(descriptor: wavePass) {
            wEnc.setRenderPipelineState(core.wavePipeline)
            wEnc.setCullMode(.none) // Double-sided translucent glass/silk sheet
            wEnc.setVertexBuffer(core.vertexBuffers[slot], offset: 0, index: 0)
            wEnc.setVertexBytes(&waveUniforms, length: MemoryLayout<MetalWaveUniforms>.stride, index: 1)
            wEnc.setFragmentBytes(&waveUniforms, length: MemoryLayout<MetalWaveUniforms>.stride, index: 0)
            wEnc.setFragmentTexture(core.stripesTex, index: 0)
            wEnc.setFragmentTexture(core.fresLut1Tex, index: 1)
            wEnc.setFragmentSamplerState(core.linearRepeatSampler, index: 0)
            wEnc.setFragmentSamplerState(core.linearClampSampler, index: 1)
            wEnc.drawIndexedPrimitives(
                type: .triangle,
                indexCount: core.splineSim.activeIndexCount,
                indexType: .uint32,
                indexBuffer: core.indexBuffer,
                indexBufferOffset: 0
            )
            wEnc.endEncoding()
        }

        // ====================================================================
        // PASS 1B: Render Dynamic PS3 Background into `bgSceneTex`
        // ====================================================================
        let bgPass = MTLRenderPassDescriptor()
        bgPass.colorAttachments[0].texture = bgTex
        bgPass.colorAttachments[0].loadAction = .dontCare
        bgPass.colorAttachments[0].storeAction = .store

        if let bgEnc = cmdBuf.makeRenderCommandEncoder(descriptor: bgPass) {
            bgEnc.setRenderPipelineState(core.backgroundPipeline)
            bgEnc.setVertexBytes(&bgUniforms, length: MemoryLayout<MetalBackgroundUniforms>.stride, index: 0)
            bgEnc.setFragmentBytes(&bgUniforms, length: MemoryLayout<MetalBackgroundUniforms>.stride, index: 0)
            bgEnc.setFragmentTexture(core.monthDayTextures[bgState.month1 - 1], index: 0)
            bgEnc.setFragmentTexture(core.monthDayTextures[bgState.month2 - 1], index: 1)
            bgEnc.setFragmentTexture(core.monthNightTextures[bgState.month1 - 1], index: 2)
            bgEnc.setFragmentTexture(core.monthNightTextures[bgState.month2 - 1], index: 3)
            // Previous background of the theme cross-fade (weight `tune.z`; never the pass's own target)
            bgEnc.setFragmentTexture(bgPreviousTex ?? core.noiseTex, index: 4)
            // Glows of the light (day) wallpapers: top / bottom edge, stretched across the full width
            bgEnc.setFragmentTexture(core.glowTopTex, index: 5)
            bgEnc.setFragmentTexture(core.glowBottomTex, index: 6)
            bgEnc.setFragmentSamplerState(core.linearClampSampler, index: 0)
            bgEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            bgEnc.endEncoding()
            hasBackgroundImage = true
        }

        // Copy rendered background into `hdrSceneTex` so `wave_only_composite_fragment` can simultaneously
        // sample `bgSceneTex` (to adaptively tint waves into medium-pastel of bg hue, or PS3 steel-blue on black!)
        // and additively composite onto `hdrSceneTex` (scaling the copy by the startup background level on the way).
        if let blit = cmdBuf.makeBlitCommandEncoder() {
            blit.copy(from: bgTex, to: hdrTex)
            blit.endEncoding()
        }

        // ====================================================================
        // PASS 1C: Composite Background-Tinted, Blurred Waves + Sparkle Particles onto `hdrSceneTex`
        // ====================================================================
        let hdrPass = MTLRenderPassDescriptor()
        hdrPass.colorAttachments[0].texture = hdrTex
        hdrPass.colorAttachments[0].loadAction = .load
        hdrPass.colorAttachments[0].storeAction = .store

        if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: hdrPass) {
            // 1. Background-Adaptive Tinted & Soft-Blurred Multi-Layer Wave Composite
            enc.setRenderPipelineState(core.waveCompositePipeline)
            // `hdr = waves × startup.waves + background × startup.background` (destination factor = blend colour;
            // must be set for every draw with this pipeline — the default blend colour is 0)
            let bgLevel = startup.background
            enc.setBlendColor(red: bgLevel, green: bgLevel, blue: bgLevel, alpha: 1.0)
            enc.setVertexBytes(&bgUniforms, length: MemoryLayout<MetalBackgroundUniforms>.stride, index: 0)
            enc.setFragmentBytes(&tintUniforms, length: MemoryLayout<MetalWaveTintUniforms>.stride, index: 0)
            enc.setFragmentBytes(&lifecycleUniforms, length: MemoryLayout<MetalLifecycleUniforms>.stride, index: 1)
            enc.setFragmentTexture(waveTex, index: 0)
            enc.setFragmentTexture(bgTex, index: 1)
            enc.setFragmentSamplerState(core.linearClampSampler, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

            // 2. Fine Iridescent Sparkle Particles
            let liveParticles = core.particleSim.activeCount
            if tune.particlesEnabled && params.particleGlobalAlpha > 0.01 && liveParticles > 0 {
                let pSizeMul = Float(tune.particleSize)
                var ptUniforms = MetalParticleUniforms(
                    viewMatrix: viewMatrix,
                    viewProjMatrix: viewProj,
                    // `PARTICLES.mnu spot pos` is in the scene's space; the eye sits at (0, 0, 2) like for the wave
                    spotPos: SIMD4<Float>(params.spotPos - SIMD3<Float>(0.0, 0.0, XMBSplineSimulator.eyeDistance), 1.0),
                    camPos: SIMD4<Float>(0, 0, 0, 1),
                    sizeParams: SIMD4<Float>(
                        params.sizeNear * pSizeMul,
                        params.sizeMiddle * pSizeMul,
                        params.sizeFar * pSizeMul,
                        params.particleGlobalAlpha * brightnessMul * Float(tune.particleBrightness)
                    ),
                    focusNear: SIMD4<Float>(
                        params.nearFocus,
                        params.nearFocusDist,
                        params.nearFocusPow,
                        params.nearDarkness
                    ),
                    focusFar: SIMD4<Float>(
                        params.farFocus,
                        params.farFocusDist,
                        params.farFocusPow,
                        params.farDarkness
                    ),
                    shadeParams: SIMD4<Float>(
                        params.specularPower,
                        params.specularCoeff,
                        params.lambertCoeff,
                        params.particleExposure
                    ),
                    extraParams: SIMD4<Float>(
                        params.iridescentExp,
                        params.particleFresnel,
                        params.particleGlare,
                        aspect
                    ),
                    look: Self.makeParticleLook(tune),
                    tintColor: Self.makeParticleTint(tune),
                    look2: Self.makeParticleLook2(tune)
                )

                enc.setRenderPipelineState(core.particlePipeline)
                enc.setVertexBuffer(core.particleBuffers[slot], offset: 0, index: 0)
                enc.setVertexBytes(&ptUniforms, length: MemoryLayout<MetalParticleUniforms>.stride, index: 1)
                enc.setFragmentBytes(&ptUniforms, length: MemoryLayout<MetalParticleUniforms>.stride, index: 0)
                enc.setFragmentBytes(&tintUniforms, length: MemoryLayout<MetalWaveTintUniforms>.stride, index: 1)
                enc.setFragmentBytes(&lifecycleUniforms, length: MemoryLayout<MetalLifecycleUniforms>.stride, index: 2)
                enc.setFragmentTexture(core.iridescentTex, index: 0)
                enc.setFragmentTexture(core.pointTex, index: 1)
                enc.setFragmentTexture(bgTex, index: 2)
                enc.setFragmentSamplerState(core.linearClampSampler, index: 0)
                enc.drawPrimitives(
                    type: .triangleStrip,
                    vertexStart: 0,
                    vertexCount: 4,
                    instanceCount: liveParticles
                )
            }

            enc.endEncoding()
        }

        // ====================================================================
        // PASS 2: Chromatic HDR Glare Extract & Separable Gaussian Blur
        // ====================================================================
        let bloomEnabled = tune.hdrGlare && params.glareEnabled
        let whiteSqrRcp = 1.0 / max(params.whiteLevel * params.whiteLevel, 0.05)

        if bloomEnabled {
            let bloomW = Float(pingTex.width)
            let bloomH = Float(pingTex.height)

            // 2A. Bright Pass Extraction -> pingTex
            // Background bright pass keeps the gentle threshold (`* 0.80`, capped at `0.58`) so bright backgrounds
            // are not hazed, while a wave-focused silk glow (`hdrScene - bgScene`, soft knee `0.035`, gain `0.55`)
            // gives luminous crests & boundaries a little more PS3 HDR bloom (`еще немного bloom`).
            var extractPost = MetalPostUniforms(
                texelSize: SIMD2<Float>(1.0 / bloomW, 1.0 / bloomH),
                blurDir: .zero,
                exposure: min(params.exposure * brightnessMul, 2.2),
                whiteSqrRcp: whiteSqrRcp,
                glareLevel: min(params.glareLevel, 2.5),
                glareThresh: min(params.glareThresh * 0.80, 0.58) * Float(tune.glareThreshold),
                gaussianRad: SIMD4<Float>(params.gaussianRad, 1.5 / 255.0),
                time: core.accumulatedTime,
                glareEnabled: 1,
                waveGlow: SIMD2<Float>(Float(tune.waveBloomKnee), 0.55 * Float(tune.waveBloom)),
                extra: SIMD4<Float>(1.0, 0.0, 0.0, 0.0)
            )

            // Ripple-free chromatic Gaussian (`sigma = 3.5 × GAUSSIAN RAD R/G/B` half-res texels, ~15% wider and
            // much smoother than the former sparse 9-tap kernel at `rad * 1.14`)
            var glareKernel = Self.makeChromaticGlareKernel(
                radii: params.gaussianRad,
                radiusScale: Float(tune.bloomRadius),
                chromaticSpread: Float(tune.chromaticSpread)
            )

            let pExtract = MTLRenderPassDescriptor()
            pExtract.colorAttachments[0].texture = pingTex
            pExtract.colorAttachments[0].loadAction = .dontCare
            pExtract.colorAttachments[0].storeAction = .store
            if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pExtract) {
                enc.setRenderPipelineState(core.glareExtractPipeline)
                enc.setVertexBytes(&bgUniforms, length: MemoryLayout<MetalBackgroundUniforms>.stride, index: 0)
                enc.setFragmentBytes(&extractPost, length: MemoryLayout<MetalPostUniforms>.stride, index: 0)
                // the background in `hdrSceneTex` carries the startup level: subtract it at the same level
                enc.setFragmentBytes(&lifecycleUniforms, length: MemoryLayout<MetalLifecycleUniforms>.stride, index: 1)
                enc.setFragmentTexture(hdrTex, index: 0)
                enc.setFragmentTexture(bgTex, index: 1)
                enc.setFragmentSamplerState(core.linearClampSampler, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                enc.endEncoding()
            }

            // 2B. Horizontal Chromatic Gaussian Blur -> pongTex
            extractPost.blurDir = SIMD2<Float>(1.0, 0.0)
            let pBlurH = MTLRenderPassDescriptor()
            pBlurH.colorAttachments[0].texture = pongTex
            pBlurH.colorAttachments[0].loadAction = .dontCare
            pBlurH.colorAttachments[0].storeAction = .store
            if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pBlurH) {
                enc.setRenderPipelineState(core.gaussianBlurPipeline)
                enc.setVertexBytes(&bgUniforms, length: MemoryLayout<MetalBackgroundUniforms>.stride, index: 0)
                enc.setFragmentBytes(&extractPost, length: MemoryLayout<MetalPostUniforms>.stride, index: 0)
                enc.setFragmentBytes(&glareKernel, length: MemoryLayout<MetalBlurKernel>.stride, index: 1)
                enc.setFragmentTexture(pingTex, index: 0)
                enc.setFragmentSamplerState(core.linearClampSampler, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                enc.endEncoding()
            }

            // 2C. Vertical Chromatic Gaussian Blur -> pingTex
            extractPost.blurDir = SIMD2<Float>(0.0, 1.0)
            let pBlurV = MTLRenderPassDescriptor()
            pBlurV.colorAttachments[0].texture = pingTex
            pBlurV.colorAttachments[0].loadAction = .dontCare
            pBlurV.colorAttachments[0].storeAction = .store
            if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pBlurV) {
                enc.setRenderPipelineState(core.gaussianBlurPipeline)
                enc.setVertexBytes(&bgUniforms, length: MemoryLayout<MetalBackgroundUniforms>.stride, index: 0)
                enc.setFragmentBytes(&extractPost, length: MemoryLayout<MetalPostUniforms>.stride, index: 0)
                enc.setFragmentBytes(&glareKernel, length: MemoryLayout<MetalBlurKernel>.stride, index: 1)
                enc.setFragmentTexture(pongTex, index: 0)
                enc.setFragmentSamplerState(core.linearClampSampler, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                enc.endEncoding()
            }
        }

        // ====================================================================
        // PASS 3: Reinhard Extended Tone Mapping + Glare + PS3 Noise Dither
        // ====================================================================
        var finalPost = MetalPostUniforms(
            texelSize: SIMD2<Float>(1.0 / Float(width), 1.0 / Float(height)),
            blurDir: .zero,
            exposure: min(params.exposure * brightnessMul, 2.2),
            whiteSqrRcp: whiteSqrRcp,
            glareLevel: min(params.glareLevel, 2.2) * 0.76 * Float(tune.glareLevel),
            glareThresh: params.glareThresh * 0.80,
            gaussianRad: SIMD4<Float>(params.gaussianRad, (1.5 / 255.0) * Float(tune.dither)),
            time: core.accumulatedTime,
            glareEnabled: bloomEnabled ? 1 : 0,
            waveGlow: .zero,
            extra: SIMD4<Float>(Float(tune.finalSmoothing), 0.0, 0.0, 0.0)
        )

        if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: finalPassDesc) {
            enc.setRenderPipelineState(core.compositePipeline)
            enc.setVertexBytes(&bgUniforms, length: MemoryLayout<MetalBackgroundUniforms>.stride, index: 0)
            enc.setFragmentBytes(&finalPost, length: MemoryLayout<MetalPostUniforms>.stride, index: 0)
            // startup levels scale the anti-banding dither (the black second stays exactly black)
            enc.setFragmentBytes(&lifecycleUniforms, length: MemoryLayout<MetalLifecycleUniforms>.stride, index: 1)
            enc.setFragmentTexture(hdrTex, index: 0)
            enc.setFragmentTexture(pingTex, index: 1)
            enc.setFragmentTexture(core.noiseTex, index: 2)
            enc.setFragmentSamplerState(core.linearClampSampler, index: 0)
            enc.setFragmentSamplerState(core.linearRepeatSampler, index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()
        }

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    // MARK: - Chromatic HDR Glare Kernel

    /// Builds the ripple-free chromatic Gaussian used by `gaussian_blur_fragment`.
    /// Discrete per-channel Gaussian (`sigma = 3.5 × HDR.mnu GAUSSIAN RAD R/G/B`, clamped to `0.75...6.2` half-res
    /// texels for the PS3 look so the 17-tap support always covers ≥ 2.5 sigma); texel pairs `(2k+1, 2k+2)` share
    /// one bilinear tap at `±(2k + 1.5)` texels, so the weight of each tap is the sum of both texel weights.
    /// Configurator: `glow.radius` scales the radii (the cap grows with it and the kernel switches to 16 tap pairs =
    /// 33 texels once any sigma exceeds 6.2), `glow.chroma` scales the R/G/B radius differences around their mean.
    private static func makeChromaticGlareKernel(
        radii: SIMD3<Float>,
        radiusScale: Float,
        chromaticSpread: Float
    ) -> MetalBlurKernel {
        var spreadRadii: SIMD3<Float> = radii
        if chromaticSpread != 1.0 {
            let meanRadius: Float = (radii.x + radii.y + radii.z) / 3.0
            let meanVec = SIMD3<Float>(repeating: meanRadius)
            let delta: SIMD3<Float> = radii - meanVec
            let scaledDelta: SIMD3<Float> = delta * chromaticSpread
            spreadRadii = meanVec + scaledDelta
        }
        let scale: Float = max(radiusScale, 0.05)
        let tunedRadii: SIMD3<Float> = spreadRadii * scale

        // Short, explicitly typed SIMD steps (keeps the Swift type-checker fast, see AGENTS.md §4.1)
        let sigmaCap: Float = 6.2 * max(scale, 1.0)
        let scaledRadii: SIMD3<Float> = tunedRadii * Float(3.5)
        let sigmaLow: SIMD3<Float> = pointwiseMax(scaledRadii, SIMD3<Float>(repeating: 0.75))
        let sigma: SIMD3<Float> = pointwiseMin(sigmaLow, SIMD3<Float>(repeating: sigmaCap))
        let maxSigma: Float = max(sigma.x, max(sigma.y, sigma.z))
        let tapPairs: Int = maxSigma > 6.2 ? 16 : 8
        let sigmaSq: SIMD3<Float> = sigma * sigma
        let twoSigmaSq: SIMD3<Float> = sigmaSq * Float(2.0)
        let invTwoSigmaSq: SIMD3<Float> = SIMD3<Float>(repeating: 1.0) / twoSigmaSq

        func texelWeight(_ n: Int) -> SIMD3<Float> {
            let negDistSq: Float = -Float(n * n)
            let d: SIMD3<Float> = invTwoSigmaSq * negDistSq
            return SIMD3<Float>(expf(d.x), expf(d.y), expf(d.z))
        }

        let center: SIMD3<Float> = texelWeight(0)
        var pairWeights: [SIMD3<Float>] = []
        pairWeights.reserveCapacity(tapPairs)
        var norm: SIMD3<Float> = center
        for k in 0..<tapPairs {
            let wOdd: SIMD3<Float> = texelWeight(2 * k + 1)
            let wEven: SIMD3<Float> = texelWeight(2 * k + 2)
            let pairWeight: SIMD3<Float> = wOdd + wEven
            pairWeights.append(pairWeight)
            let mirrored: SIMD3<Float> = pairWeight * Float(2.0)
            norm += mirrored
        }

        let finalNorm: SIMD3<Float> = norm
        func tap(_ k: Int) -> SIMD4<Float> {
            guard k < tapPairs else { return SIMD4<Float>(repeating: 0.0) }
            let normalized: SIMD3<Float> = pairWeights[k] / finalNorm
            return SIMD4<Float>(normalized, 0.0)
        }

        let centerNormalized: SIMD3<Float> = center / finalNorm
        return MetalBlurKernel(
            centerWeight: SIMD4<Float>(centerNormalized, Float(tapPairs)),
            tapWeights: (
                tap(0), tap(1), tap(2), tap(3), tap(4), tap(5), tap(6), tap(7),
                tap(8), tap(9), tap(10), tap(11), tap(12), tap(13), tap(14), tap(15)
            )
        )
    }

    // MARK: - Configurator -> Shader Uniforms (all defaults are exact identities of the PS3 look)

    /// `WaveUniforms.material`: x = boundary brightness, y = boundary width, z = depth falloff, w = gloss.
    private static func makeWaveMaterial(_ t: XMBTuning) -> SIMD4<Float> {
        SIMD4<Float>(Float(t.boundaryBrightness), Float(t.boundaryWidth), Float(t.depthFalloff), Float(t.gloss))
    }

    /// `WaveUniforms.material2`: x = gloss sharpness, y = satin sheen, z = body fill, w = selvedge.
    private static func makeWaveMaterial2(_ t: XMBTuning) -> SIMD4<Float> {
        SIMD4<Float>(Float(t.glossSharpness), Float(t.satinSheen), Float(t.bodyFill), Float(t.selvedge))
    }

    /// `WaveUniforms.material3`: x = silk thread contrast, y = silhouette softness.
    private static func makeWaveMaterial3(_ t: XMBTuning) -> SIMD4<Float> {
        SIMD4<Float>(Float(t.silkThreads), Float(t.edgeSoftness), 0.0, 0.0)
    }

    private static func makeWaveTint(_ t: XMBTuning) -> MetalWaveTintUniforms {
        let edge = SIMD4<Float>(Float(t.edgeAARadius), Float(t.edgeAAStrength), Float(t.waveBlur), Float(t.waveHalo))
        let hueTurns: Float = Float(t.hueShift / 360.0)
        let tint = SIMD4<Float>(Float(t.waveHaloRadius), Float(t.tintSaturation), hueTurns, Float(t.overlapCompression))
        let customStrength: Float = t.waveColorMode == 1 ? Float(t.waveColorStrength) : 0.0
        let customColor = SIMD4<Float>(t.waveColor.clamped.simdValue, customStrength)

        // Pitch-black background tint: the PS3 steel-blue pair stays bit-exact at the default color; a custom color
        // gets a lighter, pearlescent clearcoat derived from it.
        let blackBody: SIMD3<Float> = t.blackBgTint.clamped.simdValue
        let blackSpec: SIMD3<Float>
        if t.blackBgTint == XMBTuning.defaults.blackBgTint {
            blackSpec = SIMD3<Float>(0.87, 0.92, 1.0)
        } else {
            let white = SIMD3<Float>(repeating: 1.0)
            let lift: SIMD3<Float> = (white - blackBody) * Float(0.55)
            blackSpec = blackBody + lift
        }
        return MetalWaveTintUniforms(
            edge: edge,
            tint: tint,
            customColor: customColor,
            blackBody: SIMD4<Float>(blackBody, 0.0),
            blackSpec: SIMD4<Float>(blackSpec, 0.0)
        )
    }

    /// `ParticleUniforms.look`: x = glint strength, y = glint sharpness, z = point softness, w = bokeh.
    private static func makeParticleLook(_ t: XMBTuning) -> SIMD4<Float> {
        SIMD4<Float>(Float(t.glintStrength), Float(t.glintSharpness), Float(t.pointSoftness), Float(t.bokehAmount))
    }

    /// `ParticleUniforms.tintColor`: rgb = custom sparkle color, w = color strength (used by color modes 1 & 2).
    private static func makeParticleTint(_ t: XMBTuning) -> SIMD4<Float> {
        SIMD4<Float>(t.particleColor.clamped.simdValue, Float(t.particleColorStrength))
    }

    /// `ParticleUniforms.look2`: x = iridescence, y = HDR glow, z = color mode (0 silver, 1 waves, 2 custom).
    private static func makeParticleLook2(_ t: XMBTuning) -> SIMD4<Float> {
        SIMD4<Float>(Float(t.iridescence), Float(t.particleGlow), Float(t.particleColorMode), 0.0)
    }

    /// Swift-side uniform strides (verified by `OSXMB --selftest`; the MSL side is pinned by `static_assert`s).
    public static var uniformLayoutReport: [(name: String, stride: Int, expected: Int)] {
        [
            ("BackgroundUniforms", MemoryLayout<MetalBackgroundUniforms>.stride, 128),
            ("WaveUniforms", MemoryLayout<MetalWaveUniforms>.stride, 112),
            ("WaveTintUniforms", MemoryLayout<MetalWaveTintUniforms>.stride, 80),
            ("ParticleUniforms", MemoryLayout<MetalParticleUniforms>.stride, 288),
            ("PostUniforms", MemoryLayout<MetalPostUniforms>.stride, 80),
            ("LifecycleUniforms", MemoryLayout<MetalLifecycleUniforms>.stride, 16),
            ("BlurKernelUniforms", MemoryLayout<MetalBlurKernel>.stride, 272),
            ("WaveVertex", MemoryLayout<XMBSplineSimulator.PackedWaveVertex>.stride, 48),
            ("ParticleInstance", MemoryLayout<XMBParticleSystem.PackedParticleInstance>.stride, 48)
        ]
    }

    // MARK: - Matrix Utilities (Right-Handed Camera Looking Down -Z, Metal NDC Z in [0, 1])

    private static func makePerspectiveMatrix(fovyRadians: Float, aspect: Float, nearZ: Float, farZ: Float) -> simd_float4x4 {
        let ys = 1.0 / tanf(fovyRadians * 0.5)
        let xs = ys / max(aspect, 0.01)
        let zs = farZ / (nearZ - farZ)
        return simd_float4x4(columns: (
            SIMD4<Float>(xs, 0,  0,   0),
            SIMD4<Float>(0,  ys, 0,   0),
            SIMD4<Float>(0,  0,  zs, -1),
            SIMD4<Float>(0,  0,  zs * nearZ, 0)
        ))
    }

    private static func makeTranslationMatrix(_ t: SIMD3<Float>) -> simd_float4x4 {
        simd_float4x4(columns: (
            SIMD4<Float>(1, 0, 0, 0),
            SIMD4<Float>(0, 1, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(t.x, t.y, t.z, 1)
        ))
    }
}
