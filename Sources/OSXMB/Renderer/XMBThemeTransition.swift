import Foundation
import simd

// ============================================================================
// Theme changes without jumps.
//
// - The waves and the sparkles never move because of the theme. Everything that shapes or moves them — the cloth
//   dynamics, FFD lattice, model position / rotation and silk-thread layout of `LINE1.mnu` (POS, ANG, FFD, TIMESTEP,
//   DAMPING, PERTURBATION, SPACING, THINNESS…) and the sparkle physics of `PARTICLES.mnu` (emission, aging, drift,
//   gravity) — always comes from ONE scene: the scene of the default theme (`XMBThemeSnapshot.standard`, PS3 `yoake`
//   of the OG XMB config). Switching themes therefore leaves the waves and the sparkles exactly where they are, and
//   the default look is unchanged bit for bit.
// - The look of the theme eases from the previous theme over `XMBThemeTransition.duration` (1 s, smoothstep):
//   every display keeps a copy of the background it showed and cross-fades it into the new one
//   (`previousBackgroundWeight` → `BackgroundUniforms.tune.z`, `background_fragment`), while the wave / sparkle / HDR
//   look (LINE1 brightness / fresnel / falloff, background gradient colours, HDR exposure / glare, sparkle light /
//   size / focus / alpha) is interpolated. The wave tint and the "follow the waves" sparkle tint are read from the
//   background per pixel (`wave_tint_at`), so they fade together with it.
// - The custom background colour follows the colour picker continuously (drags included) and settles on a new colour
//   within ~1 s (`customColorTimeConstant`) instead of restarting a cross-fade on every step of a drag.
// ============================================================================

/// What the renderers take from the theme in one frame (computed once per frame and shared by all displays).
public struct XMBThemeFrame {
    /// Theme of this frame.
    public var theme: XMBThemeSnapshot
    /// Wave and sparkle motion + silk-thread layout: the same for every theme (`XMBThemeTransition.simulation`).
    public var simulation: XMBResolvedParams
    /// Look of the theme (waves, sparkles, HDR), eased from the previous theme after a change.
    public var look: XMBResolvedParams
    /// The current theme exactly: background pass (gradient colours, colour shader, night brightness).
    public var target: XMBResolvedParams
    /// Month textures, scene hour and day / night texture blend of the current theme.
    public var background: XMBBackgroundState
    /// Custom background colour as shown (`theme.customColor`, eased while it is being changed).
    public var customColor: SIMD3<Float>
    /// Weight of the previously shown background: 1 right after a theme change → 0 after `XMBThemeTransition.duration`.
    public var previousBackgroundWeight: Float
    /// Increments on every theme change (and on a calendar month rollover): each display then copies the background
    /// it shows and fades it out.
    public var serial: Int
}

/// Per-frame theme resolution with a ~1 s cross-fade after every change (a value type without GPU state, so the
/// self-test drives exactly the code the renderer uses).
public struct XMBThemeTransition {
    /// Length of the cross-fade after a theme change, in seconds.
    public static let duration: Double = 1.0
    /// Time constant of the custom colour easing (≈ 98 % of the way after 1 s).
    public static let customColorTimeConstant: Double = 0.25

    /// Scene of the wave and sparkle motion for every theme: the default theme's (`yoake`, OG XMB config).
    public static var waveScenePreset: String {
        XMBThemeSnapshot.standard.presetName
    }

    public let bundle: XMBPresetBundle
    /// Wave and sparkle motion + silk-thread layout of every theme.
    public let simulation: XMBResolvedParams

    /// What starts a cross-fade: the theme without its custom colour (eased separately) + the month on screen.
    private struct Key: Equatable {
        var theme: XMBThemeSnapshot
        var month: Int

        init(theme: XMBThemeSnapshot, month: Int) {
            var t = theme
            t.customColor = XMBColorRGB(r: 0.0, g: 0.0, b: 0.0)
            self.theme = t
            self.month = month
        }
    }

    private var lastKey: Key?
    private var lastLook: XMBResolvedParams
    private var fromLook: XMBResolvedParams
    private var startTime: Double?
    private var lastNow: Double?
    private var shownCustomColor: SIMD3<Float>?
    public private(set) var serial: Int = 0

    public init(bundle: XMBPresetBundle) {
        self.bundle = bundle
        let scene = XMBResolvedParams.from(base: bundle.default, override: bundle.overrides[Self.waveScenePreset])
        self.simulation = scene
        self.lastLook = scene
        self.fromLook = scene
    }

    /// Eased progress of a cross-fade `elapsed` seconds after the change: 0 → 1 (smoothstep).
    public static func progress(elapsed: Double) -> Float {
        let x = min(max(elapsed / duration, 0.0), 1.0)
        return Float(x * x * (3.0 - 2.0 * x))
    }

    /// Frame of `theme` at `date` (scene clock) and `now` (monotonic seconds, drives the fade). A change of the theme
    /// (or of the calendar month shown) starts a new cross-fade from exactly what is on screen — also in the middle of
    /// a running one. Slow changes of the scene clock (`ps3Auto`) are no theme change and follow directly.
    public mutating func frame(
        theme: XMBThemeSnapshot,
        date: Date = Date(),
        now: Double,
        calendar: Calendar = .current
    ) -> XMBThemeFrame {
        let background = XMBBackgroundState.resolve(theme: theme, date: date, calendar: calendar)
        let target = XMBResolvedParams.forTheme(theme, bundle: bundle, hour: background.dayMinutes / 60.0)
        let key = Key(theme: theme, month: background.month1)
        var changed = false
        if let last = lastKey, last != key {
            fromLook = lastLook
            startTime = now
            serial += 1
            changed = true
        }
        lastKey = key

        // Custom colour: snap when it is not on screen or the cross-fade covers the change, else ease toward it
        let targetCustom = SIMD3<Float>(Float(theme.customColor.r), Float(theme.customColor.g), Float(theme.customColor.b))
        var custom = shownCustomColor ?? targetCustom
        if changed || theme.colorMode != .customColor {
            custom = targetCustom
        } else if let last = lastNow {
            let dt = min(max(now - last, 0.0), 0.25)
            let k = Float(1.0 - exp(-dt / Self.customColorTimeConstant))
            custom += (targetCustom - custom) * k
            if simd_reduce_max(simd_abs(targetCustom - custom)) < 1.0e-4 {
                custom = targetCustom
            }
        }
        shownCustomColor = custom
        lastNow = now

        let t: Float = startTime.map { Self.progress(elapsed: now - $0) } ?? 1.0
        let look = t >= 1.0 ? target : XMBResolvedParams.blendLook(fromLook, target, t: t)
        lastLook = look
        return XMBThemeFrame(
            theme: theme,
            simulation: simulation,
            look: look,
            target: target,
            background: background,
            customColor: custom,
            previousBackgroundWeight: 1.0 - t,
            serial: serial
        )
    }

    /// Frame of `theme` exactly as it looks at rest (no cross-fade, no easing).
    public func restingFrame(
        theme: XMBThemeSnapshot,
        date: Date = Date(),
        calendar: Calendar = .current
    ) -> XMBThemeFrame {
        let background = XMBBackgroundState.resolve(theme: theme, date: date, calendar: calendar)
        let target = XMBResolvedParams.forTheme(theme, bundle: bundle, hour: background.dayMinutes / 60.0)
        return XMBThemeFrame(
            theme: theme,
            simulation: simulation,
            look: target,
            target: target,
            background: background,
            customColor: SIMD3<Float>(Float(theme.customColor.r), Float(theme.customColor.g), Float(theme.customColor.b)),
            previousBackgroundWeight: 0.0,
            serial: serial
        )
    }
}

extension XMBResolvedParams {
    /// Parameters of a theme at a scene hour: a raw `lines.qrc` preset as is, otherwise the PS3 time-of-day scenes
    /// `night` → `yoake` → `day` → `higure` blended by the hour.
    public static func forTheme(_ theme: XMBThemeSnapshot, bundle: XMBPresetBundle, hour h: Float) -> XMBResolvedParams {
        let base = bundle.default
        if theme.colorMode == .originalPreset {
            return from(base: base, override: bundle.overrides[theme.presetName])
        }

        // Interpolate smoothly between PS3 `night`, `yoake` (dawn), `day`, and `higure` (dusk) overrides
        let dayP = from(base: base, override: bundle.overrides["day"])
        let nightP = from(base: base, override: bundle.overrides["night"])
        let yoakeP = from(base: base, override: bundle.overrides["yoake"])
        let higureP = from(base: base, override: bundle.overrides["higure"])

        if h < 4.0 || h >= 21.5 {
            return nightP
        } else if h < 6.0 {
            return interpolate(nightP, yoakeP, t: (h - 4.0) / 2.0)
        } else if h < 8.5 {
            return interpolate(yoakeP, dayP, t: (h - 6.0) / 2.5)
        } else if h < 17.5 {
            return dayP
        } else if h < 19.5 {
            return interpolate(dayP, higureP, t: (h - 17.5) / 2.0)
        } else {
            return interpolate(higureP, nightP, t: (h - 19.5) / 2.0)
        }
    }

    /// Look of `a` → `b` at `t` for the theme cross-fade: everything `interpolate` blends plus the sparkle look of
    /// `PARTICLES.mnu` (light, size, focus, alpha, glare). Motion fields do not matter here (the simulation runs on
    /// `XMBThemeTransition.simulation`); discrete switches flip at the midpoint like in `interpolate`.
    public static func blendLook(_ a: XMBResolvedParams, _ b: XMBResolvedParams, t rawT: Float) -> XMBResolvedParams {
        let t = simd_clamp(rawT, 0.0, 1.0)
        if t <= 0.0 {
            return a
        }
        if t >= 1.0 {
            return b
        }
        func mixF(_ x: Float, _ y: Float) -> Float { x + (y - x) * t }

        var r = interpolate(a, b, t: t)
        r.nightWhitBias = mixF(a.nightWhitBias, b.nightWhitBias)
        r.spotPos = simd_mix(a.spotPos, b.spotPos, SIMD3<Float>(repeating: t))
        r.specularPower = mixF(a.specularPower, b.specularPower)
        r.specularCoeff = mixF(a.specularCoeff, b.specularCoeff)
        r.lambertCoeff = mixF(a.lambertCoeff, b.lambertCoeff)
        r.particleExposure = mixF(a.particleExposure, b.particleExposure)
        r.particleFresnel = mixF(a.particleFresnel, b.particleFresnel)
        r.iridescentExp = mixF(a.iridescentExp, b.iridescentExp)
        r.particleGlobalAlpha = mixF(a.particleGlobalAlpha, b.particleGlobalAlpha)
        r.sizeNear = mixF(a.sizeNear, b.sizeNear)
        r.sizeMiddle = mixF(a.sizeMiddle, b.sizeMiddle)
        r.sizeFar = mixF(a.sizeFar, b.sizeFar)
        r.nearFocus = mixF(a.nearFocus, b.nearFocus)
        r.nearFocusDist = mixF(a.nearFocusDist, b.nearFocusDist)
        r.nearFocusPow = mixF(a.nearFocusPow, b.nearFocusPow)
        r.nearDarkness = mixF(a.nearDarkness, b.nearDarkness)
        r.farFocus = mixF(a.farFocus, b.farFocus)
        r.farFocusDist = mixF(a.farFocusDist, b.farFocusDist)
        r.farFocusPow = mixF(a.farFocusPow, b.farFocusPow)
        r.farDarkness = mixF(a.farDarkness, b.farDarkness)
        r.particleGlare = mixF(a.particleGlare, b.particleGlare)
        return r
    }
}
