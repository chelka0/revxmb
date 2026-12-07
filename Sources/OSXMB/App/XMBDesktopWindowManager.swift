import AppKit
import Combine
import MetalKit

/// Manages desktop-level borderless Metal wallpaper windows across all connected displays
/// (`NSScreen.screens`), plus an optional movable preview window for quick inspection.
public final class XMBDesktopWindowManager {
    private struct ScreenSurface {
        let window: NSWindow
        let view: MTKView
        let renderer: XMBMetalRenderer
    }

    private var surfaces: [ScreenSurface] = []
    private var previewSurface: ScreenSurface?
    private var cancellables = Set<AnyCancellable>()
    private var isScreenLockedOrAsleep = false
    /// The shutdown animation runs: the windows are left alone until the app quits.
    private var isShuttingDown = false
    private var shutdownTimers: [Timer] = []

    public init() {
        setupNotifications()
        rebuildDesktopWindows()
    }

    private func setupNotifications() {
        // Hot-plug / resolution / arrangement changes on macOS displays
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        // Pause GPU rendering when display sleeps or session resigns active
        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(
            self,
            selector: #selector(handleScreensDidSleep),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        wsCenter.addObserver(
            self,
            selector: #selector(handleScreensDidWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        wsCenter.addObserver(
            self,
            selector: #selector(handleScreensDidSleep),
            name: NSWorkspace.sessionDidResignActiveNotification,
            object: nil
        )
        wsCenter.addObserver(
            self,
            selector: #selector(handleScreensDidWake),
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleScreensDidSleep),
            name: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleScreensDidWake),
            name: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )

        // React to pause / targetFPS settings updates
        XMBSettings.shared.$isPaused
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updatePlaybackState()
            }
            .store(in: &cancellables)

        XMBSettings.shared.$targetFPS
            .receive(on: RunLoop.main)
            .sink { [weak self] fps in
                self?.surfaces.forEach { $0.view.preferredFramesPerSecond = fps }
                self?.previewSurface?.view.preferredFramesPerSecond = fps
            }
            .store(in: &cancellables)
    }

    @objc private func handleScreenChange() {
        guard !isShuttingDown else { return }
        rebuildDesktopWindows()
    }

    @objc private func handleScreensDidSleep() {
        isScreenLockedOrAsleep = true
        updatePlaybackState()
    }

    @objc private func handleScreensDidWake() {
        isScreenLockedOrAsleep = false
        updatePlaybackState()
    }

    private func updatePlaybackState() {
        guard !isShuttingDown else { return }  // the shutdown animation draws the views itself
        let shouldPauseMTK = isScreenLockedOrAsleep
        for surface in surfaces {
            surface.view.isPaused = shouldPauseMTK
        }
        previewSurface?.view.isPaused = shouldPauseMTK
    }

    public func rebuildDesktopWindows() {
        // Close previous windows cleanly
        for surface in surfaces {
            surface.view.isPaused = true
            surface.view.delegate = nil
            surface.window.orderOut(nil)
            surface.window.close()
        }
        surfaces.removeAll()

        let desktopLevel = Int(CGWindowLevelForKey(.desktopWindow))

        for screen in NSScreen.screens {
            let frame = screen.frame
            let window = NSWindow(
                contentRect: frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            // Position strictly above the static macOS wallpaper and below Finder desktop icons
            window.level = NSWindow.Level(rawValue: desktopLevel)
            window.collectionBehavior = [
                .canJoinAllSpaces,
                .stationary,
                .ignoresCycle,
                .fullScreenAuxiliary
            ]
            window.ignoresMouseEvents = true
            window.isOpaque = true
            window.hasShadow = false
            window.backgroundColor = .black
            window.isReleasedWhenClosed = false
            // Captured like the system wallpaper by screenshots, screen recording and screen sharing. `.none` opted the
            // window out of every capture: screenshots showed white and recordings the stock wallpaper beneath it.
            window.sharingType = .readOnly

            let mtkView = MTKView(frame: NSRect(origin: .zero, size: frame.size))
            mtkView.autoresizingMask = [.width, .height]

            if let renderer = XMBMetalRenderer(mtkView: mtkView) {
                window.contentView = mtkView
                window.setFrame(frame, display: true)
                window.orderFrontRegardless()
                surfaces.append(ScreenSurface(window: window, view: mtkView, renderer: renderer))
            }
        }

        updatePlaybackState()
    }

    // MARK: - Shutdown Animation (`XMBShutdownAnimation`)

    /// `true` when a wallpaper window is on screen to play the shutdown animation.
    public var canPlayShutdownAnimation: Bool {
        !isShuttingDown && !isScreenLockedOrAsleep && XMBSharedGPUCore.shared != nil
            && surfaces.contains { $0.window.isVisible }
    }

    /// Shutdown animation of the client: the wallpaper fades to black in 2 s, then the black windows fade out in 1 s
    /// (the macOS desktop picture shows through); `completion` runs once at the end (the app then quits).
    /// While AppKit waits for `reply(toApplicationShouldTerminate:)` the run loop is in the modal-panel mode, where the
    /// views' own draw loop is not guaranteed to run: a timer in the common modes draws them and sets the window alpha.
    public func playShutdownAnimation(completion: @escaping () -> Void) {
        guard !isShuttingDown, let core = XMBSharedGPUCore.shared else {
            completion()
            return
        }
        isShuttingDown = true

        // The preview window is not part of the animation
        if let preview = previewSurface {
            preview.view.isPaused = true
            preview.window.orderOut(nil)
        }
        let animated = surfaces.filter { $0.window.isVisible }
        for surface in animated {
            surface.view.isPaused = true
            surface.view.enableSetNeedsDisplay = false
            surface.window.isOpaque = false  // so the window alpha lets the desktop picture show through
        }
        core.beginShutdown(now: CACurrentMediaTime())

        var finished = false
        let finish: () -> Void = { [weak self] in
            guard !finished else { return }
            finished = true
            self?.shutdownTimers.forEach { $0.invalidate() }
            self?.shutdownTimers.removeAll()
            completion()
        }
        let frameTimer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { _ in
            let levels = core.shutdownLevels(now: CACurrentMediaTime())
            for surface in animated {
                surface.window.alphaValue = CGFloat(levels.window)
                if levels.window > 0.0 {
                    surface.view.draw()
                }
            }
            if levels.finished {
                finish()
            }
        }
        // Safety net: quit even if the frame timer stalls
        let safetyTimer = Timer(timeInterval: XMBShutdownAnimation.duration + 2.0, repeats: false) { _ in
            finish()
        }
        shutdownTimers = [frameTimer, safetyTimer]
        RunLoop.main.add(frameTimer, forMode: .common)
        RunLoop.main.add(safetyTimer, forMode: .common)
    }

    // MARK: - Standalone Preview Window (useful for testing or windowed inspection)

    public func togglePreviewWindow() {
        guard !isShuttingDown else { return }
        if let existing = previewSurface {
            if existing.window.isVisible {
                existing.window.orderOut(nil)
                existing.view.isPaused = true
                return
            } else {
                existing.view.isPaused = false
                existing.window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                return
            }
        }

        let rect = NSRect(x: 0, y: 0, width: 960, height: 540)
        let window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "OSXMB — PS3 XMB Waves Preview"
        window.center()
        window.isReleasedWhenClosed = false

        let mtkView = MTKView(frame: rect)
        mtkView.autoresizingMask = [.width, .height]

        if let renderer = XMBMetalRenderer(mtkView: mtkView) {
            window.contentView = mtkView
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            previewSurface = ScreenSurface(window: window, view: mtkView, renderer: renderer)
        }
    }
}
