import AppKit
import SwiftUI

public final class XMBAppDelegate: NSObject, NSApplicationDelegate {
    private var desktopManager: XMBDesktopWindowManager?
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()

    public func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        let previewOnly = args.contains("--window") || args.contains("--preview")

        // Run as clean Menu Bar utility without cluttering the macOS Dock (unless launched with --window)
        NSApp.setActivationPolicy(previewOnly ? .regular : .accessory)

        desktopManager = XMBDesktopWindowManager()
        if previewOnly {
            desktopManager?.togglePreviewWindow()
        }

        setupMenuBarItem()
    }

    private func setupMenuBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            if let img = NSImage(systemSymbolName: "water.waves", accessibilityDescription: "OSXMB Wallpaper") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "XMB"
            }
            button.action = #selector(togglePopover(_:))
            button.target = self
        }
        self.statusItem = item

        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 360, height: 520)
        popover.contentViewController = NSHostingController(
            rootView: XMBSettingsView(
                onTogglePreviewWindow: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.desktopManager?.togglePreviewWindow()
                },
                onQuit: {
                    NSApp.terminate(nil)
                }
            )
        )
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}

@main
struct OSXMBMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = XMBAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
