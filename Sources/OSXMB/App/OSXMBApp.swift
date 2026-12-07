import AppKit
import SwiftUI

public final class XMBAppDelegate: NSObject, NSApplicationDelegate {
    private var desktopManager: XMBDesktopWindowManager?
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var configurator: XMBConfiguratorWindowController?
    private var pendingOpenURLs: [URL] = []
    private var didFinishLaunching = false

    public func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        let previewOnly = args.contains("--window") || args.contains("--preview")

        // Run as clean Menu Bar utility without cluttering the macOS Dock (unless launched with --window)
        NSApp.setActivationPolicy(previewOnly ? .regular : .accessory)
        installMainMenu()

        desktopManager = XMBDesktopWindowManager()
        if previewOnly {
            desktopManager?.togglePreviewWindow()
        }

        setupMenuBarItem()

        didFinishLaunching = true
        if args.contains("--configurator") {
            showConfigurator()
        }
        if !pendingOpenURLs.isEmpty {
            let urls = pendingOpenURLs
            pendingOpenURLs.removeAll()
            openConfigFiles(urls)
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        XMBSettings.shared.saveTuningNow()
    }

    /// Double-click / "Open With" on an `*.osxmb` config in Finder applies it through the configurator.
    public func application(_ application: NSApplication, open urls: [URL]) {
        if didFinishLaunching {
            openConfigFiles(urls)
        } else {
            pendingOpenURLs.append(contentsOf: urls)
        }
    }

    private func openConfigFiles(_ urls: [URL]) {
        let accepted = ["osxmb", "json"]
        guard let url = urls.first(where: { accepted.contains($0.pathExtension.lowercased()) }) else { return }
        let controller = showConfigurator()
        controller.model.importConfig(from: url)
    }

    @discardableResult
    private func showConfigurator() -> XMBConfiguratorWindowController {
        if popover.isShown {
            popover.performClose(nil)
        }
        let controller: XMBConfiguratorWindowController
        if let existing = configurator {
            controller = existing
        } else {
            controller = XMBConfiguratorWindowController()
            controller.model.onTogglePreview = { [weak self] in
                self?.desktopManager?.togglePreviewWindow()
            }
            configurator = controller
        }
        controller.showWindow()
        return controller
    }

    /// Accessory (LSUIElement) apps show no menu bar, but key equivalents still route through `mainMenu`:
    /// without an Edit menu, ⌘C / ⌘V / ⌘A / ⌘Z would not work in the configurator text fields.
    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Закрыть окно", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Выйти из OSXMB", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Правка")
        editMenu.addItem(withTitle: "Отменить", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = NSMenuItem(title: "Повторить", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Копировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Выделить всё", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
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
        let hosting = NSHostingController(
            rootView: XMBSettingsView(
                onTogglePreviewWindow: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.desktopManager?.togglePreviewWindow()
                },
                onOpenConfigurator: { [weak self] in
                    _ = self?.showConfigurator()
                },
                onQuit: {
                    NSApp.terminate(nil)
                }
            )
        )
        // Let the popover follow the SwiftUI content height (sparkle sliders appear / disappear)
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        popover.contentSize = NSSize(width: 360, height: 600)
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
        // Headless registry / config-file self-test (used by CI): `OSXMB --selftest [--default-config <file>]`
        let arguments = CommandLine.arguments
        if arguments.contains("--selftest") {
            var defaultConfigPath: String?
            if let flag = arguments.firstIndex(of: "--default-config"), flag + 1 < arguments.count {
                defaultConfigPath = arguments[flag + 1]
            }
            let passed = XMBConfigSelfTest.run(defaultConfigPath: defaultConfigPath)
            exit(passed ? 0 : 1)
        }

        let app = NSApplication.shared
        let delegate = XMBAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
