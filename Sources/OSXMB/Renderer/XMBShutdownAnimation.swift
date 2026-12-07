import Foundation
import QuartzCore

// ============================================================================
// OSXMB — Shutdown Animation of the Client
// ----------------------------------------------------------------------------
// User request: «анимация завершения клиента: затухание в черный цвет в 2 сек, а затем исчезновение черного фона с
// затуханием в 1 сек».
//
//   0 … 2 s   the whole wallpaper (waves, sparkles, background, glow) fades to black
//   2 … 3 s   the black wallpaper windows fade out: the macOS desktop picture shows through
//   3 s       the app quits
//
// Smoothstep fades, like the startup animation and the theme change. Every quit through `NSApp.terminate` plays it —
// the popover's «Выход» button, ⌘Q, a "quit" Apple event from a script or Activity Monitor — except a logout, restart or
// shutdown of the Mac, which quits at once (`XMBAppDelegate.applicationShouldTerminate`, `decision`).
//
// The picture fade is `LifecycleUniforms.levels.z` in the final pass (display space, dither included, so the end is
// exactly black); the window fade is `NSWindow.alphaValue`. Both follow one clock in `XMBSharedGPUCore`;
// `XMBDesktopWindowManager.playShutdownAnimation` draws the views itself while AppKit waits for
// `reply(toApplicationShouldTerminate:)` (the run loop is then in the modal-panel mode).
// ============================================================================

/// State of the shutdown animation at one moment.
public struct XMBShutdownLevels: Equatable {
    /// Brightness of the whole picture (1 = normal, 0 = black).
    public var scene: Float
    /// Opacity of the wallpaper windows (1 = opaque, 0 = gone).
    public var window: Float
    /// The animation is over: the app may quit.
    public var finished: Bool

    public init(scene: Float, window: Float, finished: Bool) {
        self.scene = scene
        self.window = window
        self.finished = finished
    }

    /// No shutdown in progress (or its very first moment).
    public static let normal = XMBShutdownLevels(scene: 1.0, window: 1.0, finished: false)
    /// The end: black picture, invisible windows.
    public static let done = XMBShutdownLevels(scene: 0.0, window: 0.0, finished: true)
}

/// Timeline of the shutdown animation (pure function of the time since the quit request) and the quit policy.
public enum XMBShutdownAnimation {
    public static let fadeToBlackDuration: Double = 2.0
    public static let windowFadeDuration: Double = 1.0
    /// The app quits (3 s).
    public static let duration: Double = fadeToBlackDuration + windowFadeDuration

    /// Levels `elapsed` seconds after the quit request (before it, and for NaN: normal; from `duration` on: done).
    public static func levels(elapsed: Double) -> XMBShutdownLevels {
        if elapsed >= duration {
            return .done
        }
        guard elapsed > 0.0 else {
            return .normal
        }
        return XMBShutdownLevels(
            scene: 1.0 - fade(elapsed, start: 0.0, length: fadeToBlackDuration),
            window: 1.0 - fade(elapsed, start: fadeToBlackDuration, length: windowFadeDuration),
            finished: false
        )
    }

    /// What a quit request does.
    public enum QuitDecision: Equatable {
        /// Play the animation, then quit.
        case animate
        /// Quit right away.
        case quitNow
        /// Another request while the animation runs: the running animation finishes the quit.
        case ignore
    }

    /// A logout / restart / shutdown of the Mac (`systemQuit`) is never delayed, and without a wallpaper on screen
    /// there is nothing to fade: both quit at once.
    public static func decision(alreadyRunning: Bool, systemQuit: Bool, wallpaperOnScreen: Bool) -> QuitDecision {
        if alreadyRunning {
            return .ignore
        }
        if systemQuit || !wallpaperOnScreen {
            return .quitNow
        }
        return .animate
    }

    private static func fade(_ t: Double, start: Double, length: Double) -> Float {
        let x = min(max((t - start) / length, 0.0), 1.0)
        return Float(x * x * (3.0 - 2.0 * x))
    }
}

/// Clock of the shutdown animation, shared by the renderers and the window manager (owned by `XMBSharedGPUCore`;
/// used on the main thread).
public final class XMBShutdownClock {
    /// `CACurrentMediaTime()` of the quit request, `nil` while the app runs normally.
    public private(set) var startTime: CFTimeInterval?

    public var isRunning: Bool {
        startTime != nil
    }

    public init() {}

    /// Starts the animation; a second call keeps the first start.
    public func begin(now: CFTimeInterval) {
        if startTime == nil {
            startTime = now
        }
    }

    /// State at `now` (`.normal` before `begin`).
    public func levels(now: CFTimeInterval) -> XMBShutdownLevels {
        guard let start = startTime else {
            return .normal
        }
        return XMBShutdownAnimation.levels(elapsed: now - start)
    }
}
