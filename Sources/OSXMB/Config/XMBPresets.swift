import Foundation
import simd

// MARK: - PS3 .mnu Preset Models (loaded from Sources/OSXMB/Resources/presets.json)

public struct XMBPresetBundle: Codable {
    public let source: String
    public let `default`: XMBPresetData
    public let overrides: [String: XMBPresetOverride]
}

public struct XMBPresetData: Codable {
    public var background: [String: Double]
    public var hdr: [String: Double]
    public var line1: [String: Double]
    public var particles: [String: Double]
    public var particles_spe: [String: Double]?
    public var particles_ui: [String: Double]?
}

public struct XMBPresetOverride: Codable {
    public var background: [String: Double]?
    public var hdr: [String: Double]?
    public var line1: [String: Double]?
    public var particles: [String: Double]?
}

// MARK: - Resolved Runtime Parameters

public struct XMBResolvedParams: Equatable {
    // BACKGROUND.mnu
    public var bgColor1: SIMD3<Float> = SIMD3<Float>(1.0, 1.0, 1.0)
    public var bgColor2: SIMD3<Float> = SIMD3<Float>(1.0, 1.0, 1.0)
    public var bgColor3: SIMD3<Float> = SIMD3<Float>(0.847347, 0.846155, 0.846448)
    public var bgColor4: SIMD3<Float> = SIMD3<Float>(0.92487, 0.922603, 0.922933)
    public var fovyDegrees: Float = 71.846
    public var colourShader: Int = 0
    public var nightBlend: Float = 0.499947
    public var night2DayBegin: Float = 0.0
    public var night2DayEnd: Float = 5.16611
    public var day2NightBegin: Float = 18.498
    public var day2NightEnd: Float = 20.3312
    public var daySpread: Float = 2.68038
    public var nightWhitBias: Float = 0.486059

    // HDR.mnu
    public var hdrEnabled: Bool = true
    public var exposure: Float = 1.05
    public var whiteLevel: Float = 0.899181
    public var glareLevel: Float = 1.10245
    public var glareThresh: Float = 0.738857
    public var gaussianRad: SIMD3<Float> = SIMD3<Float>(1.23888, 1.43176, 1.55787)
    public var glareSumPow: Float = 0.557478
    public var glareEnabled: Bool = true

    // LINE1.mnu
    public var lineShader: Int = 1
    public var damping: Float = 0.0001
    public var length: Float = 0.306001
    public var tension: Float = 0.25
    public var spacing: Float = 407.658
    public var thinness: Float = 1.0
    public var brightness: Float = 0.701917
    public var mipmapBias: Float = 1.86707
    public var fresnel: Float = 0.638971
    public var falloff: Float = 1.00318
    public var timestep: Float = 2.0
    public var perturbation: Float = 0.0998587
    public var pos: SIMD3<Float> = SIMD3<Float>(-8.2, -1.08844, -6.40287)
    public var angAxis: SIMD3<Float> = SIMD3<Float>(-0.994157, 0.0867576, 0.065364)
    public var angRotDegrees: Float = 18.1208
    public var endVec: SIMD3<Float> = SIMD3<Float>(3.0, 0.4, 0.2)
    public var ffdScale1: SIMD3<Float> = SIMD3<Float>(5.67726, 1.00077, 1.0)
    public var ffdScale2: SIMD3<Float> = SIMD3<Float>(3.2, 1.27579, 2.88782)
    public var ffdOffset: SIMD3<Float> = SIMD3<Float>(0.0, -0.469999, 0.0)
    public var ffdParam1: Float = -1.33509
    public var ffdShader: Int = 1

    // PARTICLES.mnu
    public var emitVelMin: Float = 0.15064
    public var emitVelMul: Float = 0.19
    public var emitVelVar: Float = 0.282567
    public var emitConeAngle: Float = 51.8695
    public var emitPerFrame: Float = 16.6539
    public var agingSpeed: Float = 0.00285223
    public var agingVariance: Float = 0.493003
    public var friction: Float = 0.030551
    public var spinTimeScale: Float = 2.74
    public var particleDeltaTime: Float = 0.0088883
    public var gravity: Float = -0.000068
    public var windDir: SIMD3<Float> = SIMD3<Float>(0.340188, 0.0, 0.35)
    public var brownianScale: Float = 0.225311
    public var spotPos: SIMD3<Float> = SIMD3<Float>(4.16, 2.63, -7.6)
    public var specularPower: Float = 35.2904
    public var specularCoeff: Float = 74.74
    public var lambertCoeff: Float = 8.0
    public var particleExposure: Float = 0.0390458
    public var particleFresnel: Float = 1.33319
    public var iridescentExp: Float = 1.0
    public var particleGlobalAlpha: Float = 1.0
    public var sizeMiddle: Float = 0.0536233
    public var sizeNear: Float = 0.0772033
    public var sizeFar: Float = 0.874062
    public var nearFocus: Float = 6.12435
    public var nearFocusDist: Float = 1.3193
    public var nearFocusPow: Float = 2.47206
    public var nearDarkness: Float = 6.24028
    public var farFocus: Float = 12.8327
    public var farFocusDist: Float = 3.54129
    public var farFocusPow: Float = 1.83324
    public var farDarkness: Float = 13.9
    public var particleGlare: Float = 0.159705

    public init() {}

    public static func from(base: XMBPresetData, override ov: XMBPresetOverride?) -> XMBResolvedParams {
        var bg = base.background
        var hdr = base.hdr
        var l1 = base.line1
        var pt = base.particles

        if let ovBg = ov?.background { bg.merge(ovBg) { _, new in new } }
        if let ovHdr = ov?.hdr { hdr.merge(ovHdr) { _, new in new } }
        if let ovL1 = ov?.line1 { l1.merge(ovL1) { _, new in new } }
        if let ovPt = ov?.particles { pt.merge(ovPt) { _, new in new } }

        func f(_ dict: [String: Double], _ key: String, _ fallback: Float) -> Float {
            dict[key].map { Float($0) } ?? fallback
        }
        func i(_ dict: [String: Double], _ key: String, _ fallback: Int) -> Int {
            dict[key].map { Int($0.rounded()) } ?? fallback
        }

        var p = XMBResolvedParams()
        p.bgColor1 = SIMD3(f(bg, "1 RED", 1), f(bg, "1 GREEN", 1), f(bg, "1 BLUE", 1))
        p.bgColor2 = SIMD3(f(bg, "2 RED", 1), f(bg, "2 GREEN", 1), f(bg, "2 BLUE", 1))
        p.bgColor3 = SIMD3(f(bg, "3 RED", 0.847), f(bg, "3 GREEN", 0.846), f(bg, "3 BLUE", 0.846))
        p.bgColor4 = SIMD3(f(bg, "4 RED", 0.925), f(bg, "4 GREEN", 0.923), f(bg, "4 BLUE", 0.923))
        p.fovyDegrees = f(bg, "FOVY", 71.846)
        p.colourShader = i(bg, "COLOUR SHADER", 0)
        p.nightBlend = f(bg, "NIGHT BLEND", 0.5)
        p.night2DayBegin = f(bg, "NIGHT2DAY BEGIN", 0.0)
        p.night2DayEnd = f(bg, "NIGHT2DAY END", 5.16611)
        p.day2NightBegin = f(bg, "DAY2NIGHT BEGIN", 18.498)
        p.day2NightEnd = f(bg, "DAY2NIGHT END", 20.3312)
        p.daySpread = f(bg, "DAYSPREAD", 2.68038)
        p.nightWhitBias = f(bg, "NIGHT WHIT BIAS", 0.486059)

        p.hdrEnabled = i(hdr, "ENABLED", 1) != 0
        p.exposure = f(hdr, "EXPOSURE", 1.05)
        p.whiteLevel = max(0.1, f(hdr, "WHITE LEVEL", 0.899181))
        p.glareLevel = f(hdr, "GLARE LEVEL", 1.10245)
        p.glareThresh = f(hdr, "GLARE THRESH", 0.738857)
        p.gaussianRad = SIMD3(
            f(hdr, "GAUSSIAN RAD R", 1.23888),
            f(hdr, "GAUSSIAN RAD G", 1.43176),
            f(hdr, "GAUSSIAN RAD B", 1.55787)
        )
        p.glareSumPow = f(hdr, "GLARE SUM POW", 0.557478)
        p.glareEnabled = i(hdr, "GLARE", 1) != 0

        p.lineShader = i(l1, "SHADER", 1)
        p.damping = f(l1, "DAMPING", 0.0001)
        p.length = f(l1, "LENGTH", 0.306001)
        p.tension = f(l1, "TENSION", 0.25)
        p.spacing = f(l1, "SPACING", 407.658)
        p.thinness = f(l1, "THINNESS", 1.0)
        p.brightness = f(l1, "BRIGHTNESS", 0.701917)
        p.mipmapBias = f(l1, "MIPMAP BIAS", 1.86707)
        p.fresnel = f(l1, "FRESNEL", 0.638971)
        p.falloff = f(l1, "FALLOFF", 1.00318)
        p.timestep = f(l1, "TIMESTEP", 2.0)
        p.perturbation = f(l1, "PERTURBATION", 0.0998587)
        p.pos = SIMD3(f(l1, "POS X", -8.2), f(l1, "POS Y", -1.08844), f(l1, "POS Z", -6.40287))
        p.angAxis = SIMD3(f(l1, "ANG X", -0.994157), f(l1, "ANG Y", 0.0867576), f(l1, "ANG Z", 0.065364))
        p.angRotDegrees = f(l1, "ANG ROT", 18.1208)
        p.endVec = SIMD3(f(l1, "END X", 3.0), f(l1, "END Y", 0.4), f(l1, "END Z", 0.2))
        p.ffdScale1 = SIMD3(f(l1, "FFD SCALE1 X", 5.67726), f(l1, "FFD SCALE1 Y", 1.00077), f(l1, "FFD SCALE1 Z", 1.0))
        p.ffdScale2 = SIMD3(f(l1, "FFD SCALE2 X", 3.2), f(l1, "FFD SCALE2 Y", 1.27579), f(l1, "FFD SCALE2 Z", 2.88782))
        p.ffdOffset = SIMD3(f(l1, "FFD OFFSET X", 0.0), f(l1, "FFD OFFSET Y", -0.469999), f(l1, "FFD OFFSET Z", 0.0))
        p.ffdParam1 = f(l1, "FFD PARAM 1", -1.33509)
        p.ffdShader = i(l1, "FFD SHADER", 1)

        p.emitVelMin = f(pt, "emit vel min", 0.15064)
        p.emitVelMul = f(pt, "emit vel mul", 0.19)
        p.emitVelVar = f(pt, "emit vel var", 0.282567)
        p.emitConeAngle = f(pt, "emit cone angle", 51.8695)
        p.emitPerFrame = f(pt, "emit per frame", 16.6539)
        p.agingSpeed = f(pt, "aging speed", 0.00285223)
        p.agingVariance = f(pt, "aging variance", 0.493003)
        p.friction = f(pt, "friction", 0.030551)
        p.spinTimeScale = f(pt, "spin time scale", 2.74)
        p.particleDeltaTime = f(pt, "delta time", 0.0088883)
        p.gravity = f(pt, "gravity", -0.000068)
        p.windDir = SIMD3(f(pt, "wind dir x", 0.340188), f(pt, "wind dir y", 0.0), f(pt, "wind dir z", 0.35))
        p.brownianScale = f(pt, "brownian scale", 0.225311)
        p.spotPos = SIMD3(f(pt, "spot pos x", 4.16), f(pt, "spot pos y", 2.63), f(pt, "spot pos z", -7.6))
        p.specularPower = f(pt, "specular power", 35.2904)
        p.specularCoeff = f(pt, "specular coeff", 74.74)
        p.lambertCoeff = f(pt, "lambert coeff", 8.0)
        p.particleExposure = f(pt, "exposure", 0.0390458)
        p.particleFresnel = f(pt, "fresnel", 1.33319)
        p.iridescentExp = f(pt, "iridescent exp", 1.0)
        p.particleGlobalAlpha = f(pt, "global alpha", 1.0)
        p.sizeMiddle = f(pt, "size middle", 0.0536233)
        p.sizeNear = f(pt, "size near", 0.0772033)
        p.sizeFar = f(pt, "size far", 0.874062)
        p.nearFocus = f(pt, "near focus", 6.12435)
        p.nearFocusDist = f(pt, "near focus_dist", 1.3193)
        p.nearFocusPow = f(pt, "near focus_pow", 2.47206)
        p.nearDarkness = f(pt, "near darkness", 6.24028)
        p.farFocus = f(pt, "far focus", 12.8327)
        p.farFocusDist = f(pt, "far focus_dist", 3.54129)
        p.farFocusPow = f(pt, "far focus_pow", 1.83324)
        p.farDarkness = f(pt, "far darkness", 13.9)
        p.particleGlare = f(pt, "glare", 0.159705)

        return p
    }

    public static func interpolate(_ a: XMBResolvedParams, _ b: XMBResolvedParams, t rawT: Float) -> XMBResolvedParams {
        let t = simd_clamp(rawT, 0, 1)
        func mixF(_ x: Float, _ y: Float) -> Float { x + (y - x) * t }
        func mix3(_ x: SIMD3<Float>, _ y: SIMD3<Float>) -> SIMD3<Float> { simd_mix(x, y, SIMD3(repeating: t)) }

        var r = t < 0.5 ? a : b
        r.bgColor1 = mix3(a.bgColor1, b.bgColor1)
        r.bgColor2 = mix3(a.bgColor2, b.bgColor2)
        r.bgColor3 = mix3(a.bgColor3, b.bgColor3)
        r.bgColor4 = mix3(a.bgColor4, b.bgColor4)
        r.fovyDegrees = mixF(a.fovyDegrees, b.fovyDegrees)
        r.exposure = mixF(a.exposure, b.exposure)
        r.whiteLevel = mixF(a.whiteLevel, b.whiteLevel)
        r.glareLevel = mixF(a.glareLevel, b.glareLevel)
        r.glareThresh = mixF(a.glareThresh, b.glareThresh)
        r.gaussianRad = mix3(a.gaussianRad, b.gaussianRad)
        r.glareSumPow = mixF(a.glareSumPow, b.glareSumPow)
        r.spacing = mixF(a.spacing, b.spacing)
        r.thinness = mixF(a.thinness, b.thinness)
        r.brightness = mixF(a.brightness, b.brightness)
        r.mipmapBias = mixF(a.mipmapBias, b.mipmapBias)
        r.fresnel = mixF(a.fresnel, b.fresnel)
        r.falloff = mixF(a.falloff, b.falloff)
        r.timestep = mixF(a.timestep, b.timestep)
        r.perturbation = mixF(a.perturbation, b.perturbation)
        r.pos = mix3(a.pos, b.pos)
        r.angAxis = simd_normalize(mix3(a.angAxis, b.angAxis))
        r.angRotDegrees = mixF(a.angRotDegrees, b.angRotDegrees)
        r.ffdScale1 = mix3(a.ffdScale1, b.ffdScale1)
        r.ffdScale2 = mix3(a.ffdScale2, b.ffdScale2)
        r.ffdOffset = mix3(a.ffdOffset, b.ffdOffset)
        r.ffdParam1 = mixF(a.ffdParam1, b.ffdParam1)
        return r
    }
}

public final class XMBResourceLocator {
    private static func swiftPMBundle() -> Bundle? {
        let bundleName = "OSXMB_OSXMB.bundle"
        var candidates: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent(bundleName))
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent(bundleName))
        if let execURL = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(execURL.appendingPathComponent(bundleName))
        }
        for url in candidates {
            if let bundle = Bundle(url: url) {
                return bundle
            }
        }
        return nil
    }

    public static func resourcesDirectory() -> URL? {
        // 1. App Bundle Contents/Resources/Resources or Contents/Resources
        if let resURL = Bundle.main.resourceURL {
            let nested = resURL.appendingPathComponent("Resources")
            if FileManager.default.fileExists(atPath: nested.appendingPathComponent("presets.json").path) {
                return nested
            }
            if FileManager.default.fileExists(atPath: resURL.appendingPathComponent("presets.json").path) {
                return resURL
            }
        }
        // 2. SwiftPM OSXMB_OSXMB.bundle (when run directly via `swift run` without .app packaging)
        if let spmBundle = swiftPMBundle(),
           let url = spmBundle.url(forResource: "Resources", withExtension: nil),
           FileManager.default.fileExists(atPath: url.appendingPathComponent("presets.json").path) {
            return url
        }
        // 3. Relative to working directory during development
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Sources/OSXMB/Resources")
        if FileManager.default.fileExists(atPath: cwd.appendingPathComponent("presets.json").path) {
            return cwd
        }
        return nil
    }

    public static func shaderSourceURL() -> URL? {
        // 1. App Bundle Contents/Resources/XMBShaders.msl (or .metal)
        if let resURL = Bundle.main.resourceURL {
            for name in ["XMBShaders.msl", "XMBShaders.metal"] {
                let direct = resURL.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: direct.path) {
                    return direct
                }
            }
        }
        // 2. SwiftPM OSXMB_OSXMB.bundle
        if let spmBundle = swiftPMBundle() {
            if let url = spmBundle.url(forResource: "XMBShaders", withExtension: "msl") {
                return url
            }
            if let url = spmBundle.url(forResource: "XMBShaders", withExtension: "metal") {
                return url
            }
        }
        // 3. Relative to working directory during development
        for rel in ["Sources/OSXMB/Shaders/XMBShaders.msl", "Sources/OSXMB/Shaders/XMBShaders.metal"] {
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: cwd.path) {
                return cwd
            }
        }
        return nil
    }

    public static func loadPresetBundle() -> XMBPresetBundle? {
        guard let dir = resourcesDirectory() else { return nil }
        let url = dir.appendingPathComponent("presets.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(XMBPresetBundle.self, from: data)
    }
}
