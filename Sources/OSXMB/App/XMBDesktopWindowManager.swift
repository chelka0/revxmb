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

    // MARK: - Standalone Preview Window (useful for testing or windowed inspection)

    public func togglePreviewWindow() {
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
