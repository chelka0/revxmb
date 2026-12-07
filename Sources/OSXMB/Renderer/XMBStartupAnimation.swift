import Foundation
import QuartzCore

// ============================================================================
// OSXMB — Startup Animation of the Wallpaper
// ----------------------------------------------------------------------------
// User request: «анимация запуска обоев: черный экран 1 сек, далее появление волн (затухание на 2 сек), затем
// ожидание 1 сек, а потом появление заднего фона (затухание на 1 сек)».
//
//   0 … 1 s   black screen
//   1 … 3 s   the waves (with their sparkles) fade in
//   3 … 4 s   the waves alone, on black
//   4 … 5 s   the background fades in
//   5 s …     the normal wallpaper
//
// Both fades are smoothstep curves, like the theme change (`XMBThemeTransition`). The animation plays once per launch:
// the clock starts with the first frame drawn on any wallpaper window and is shared by every display, so all screens
// fade in together. Rebuilding the windows (display connected, resolution changed), sleep / wake and screen lock do
// not replay it.
//
// The levels act where the layers meet in `hdrSceneTex` (`XMBMetalRenderer`, pass 1C): the copied background is scaled
// by the background level (blend colour of the wave composite pass), the waves and the sparkles by the wave level
// (`LifecycleUniforms`), and the glare pass separates the wave light from the equally faded background. `bgSceneTex`
// itself is never faded: the wave tint and the "waves" sparkle colour keep sampling the full background, so the waves
// appear in their final colour on black.
// ============================================================================

/// Levels of the two layers during the startup animation (0 = hidden, 1 = fully shown).
public struct XMBStartupLevels: Equatable {
    /// The waves and the sparkles.
    public var waves: Float
    /// The background (wallpaper texture, theme colours, glows).
    public var background: Float

    public init(waves: Float, background: Float) {
        self.waves = waves
        self.background = background
    }

    public static let hidden = XMBStartupLevels(waves: 0.0, background: 0.0)
    public static let shown = XMBStartupLevels(waves: 1.0, background: 1.0)
}

/// Timeline of the startup animation (pure function of the time since the first frame).
public enum XMBStartupAnimation {
    public static let blackDuration: Double = 1.0
    public static let wavesFadeDuration: Double = 2.0
    public static let holdDuration: Double = 1.0
    public static let backgroundFadeDuration: Double = 1.0

    /// The waves start to fade in (1 s).
    public static let wavesStart: Double = blackDuration
    /// The background starts to fade in (4 s).
    public static let backgroundStart: Double = blackDuration + wavesFadeDuration + holdDuration
    /// Everything is fully shown (5 s).
    public static let duration: Double = backgroundStart + backgroundFadeDuration

    /// Levels `elapsed` seconds after the first frame (before it: hidden; from `duration` on: shown).
    public static func levels(elapsed: Double) -> XMBStartupLevels {
        if elapsed >= duration {
            return .shown
        }
        guard elapsed > wavesStart else {
            return .hidden  // also for a negative or NaN time
        }
        return XMBStartupLevels(
            waves: fade(elapsed, start: wavesStart, length: wavesFadeDuration),
            background: fade(elapsed, start: backgroundStart, length: backgroundFadeDuration)
        )
    }

    private static func fade(_ t: Double, start: Double, length: Double) -> Float {
        let x = min(max((t - start) / length, 0.0), 1.0)
        return Float(x * x * (3.0 - 2.0 * x))
    }
}

/// Clock of the startup animation, shared by all displays (owned by `XMBSharedGPUCore`; used on the main thread).
public final class XMBStartupClock {
    /// `CACurrentMediaTime()` of the first frame, `nil` before it.
    public private(set) var startTime: CFTimeInterval?

    public init() {}

    /// Levels for a frame drawn at `now`; the first call starts the animation.
    public func levels(now: CFTimeInterval) -> XMBStartupLevels {
        let start: CFTimeInterval
        if let existing = startTime {
            start = existing
        } else {
            start = now
            startTime = now
        }
        return XMBStartupAnimation.levels(elapsed: now - start)
    }
}
