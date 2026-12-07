import AppKit
import CoreServices
import SwiftUI

public final class XMBAppDelegate: NSObject, NSApplicationDelegate {
    private var desktopManager: XMBDesktopWindowManager?
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var configurator: XMBConfiguratorWindowController?
    private var pendingOpenURLs: [URL] = []
    private var didFinishLaunching = false
    /// The shutdown animation runs (a quit was requested); the app quits when it ends.
    private var isPlayingShutdown = false
    /// The user logs out, restarts or shuts down the Mac (`NSWorkspace.willPowerOffNotification`).
    private var systemIsPoweringOff = false
    /// Lock that keeps one client on screen; held for the whole lifetime of this process (§3.9).
    private let singleInstanceLock: XMBSingleInstanceLock
    private let singleInstanceOutcome: XMBSingleInstanceOutcome

    public init(singleInstanceLock: XMBSingleInstanceLock, singleInstanceOutcome: XMBSingleInstanceOutcome) {
        self.singleInstanceLock = singleInstanceLock
        self.singleInstanceOutcome = singleInstanceOutcome
        super.init()
    }

    /// This copy lost the single-instance race: it reports the error and exits without creating or changing anything.
    private var isDuplicateInstance: Bool {
        if case .alreadyRunning = singleInstanceOutcome {
            return true
        }
        return false
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Уже запущенный клиент: вторая копия выдаёт ошибку и выходит, не создавая ни окон, ни значка в меню-баре (§3.9)
        switch singleInstanceOutcome {
        case .alreadyRunning(let pid, let lockPath):
            reportAlreadyRunning(pid: pid, lockPath: lockPath)
        case .unavailable(let reason, _):
            FileHandle.standardError.write(Data(
                "OSXMB: single-instance lock unavailable (\(reason)); starting anyway.\n".utf8
            ))
        case .acquired:
            break
        }

        let args = CommandLine.arguments
        let previewOnly = args.contains("--window") || args.contains("--preview")

        // Run as clean Menu Bar utility without cluttering the macOS Dock (unless launched with --window)
        NSApp.setActivationPolicy(previewOnly ? .regular : .accessory)
        installMainMenu()

        // A logout / restart / shutdown must never wait for the shutdown animation
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleWillPowerOff(_:)),
            name: NSWorkspace.willPowerOffNotification,
            object: nil
        )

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
        // A duplicate copy must not overwrite the settings the running client is using
        guard !isDuplicateInstance else { return }
        XMBSettings.shared.saveTuningNow()
    }

    // MARK: - Single Instance (§3.9)

    /// Error of the second copy: a critical alert plus a line in stderr, then the process exits with a failure status.
    /// `exit` (not `NSApp.terminate`) skips `applicationWillTerminate`, so the running client keeps its settings.
    private func reportAlreadyRunning(pid: pid_t?, lockPath: String) -> Never {
        let report = XMBSingleInstanceLock.report(pid: pid, lockPath: lockPath)
        FileHandle.standardError.write(Data((report.consoleLine + "\n").utf8))
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = report.title
        alert.informativeText = report.message
        alert.addButton(withTitle: "Закрыть эту копию")
        alert.runModal()
        exit(EXIT_FAILURE)
    }

    // MARK: - Shutdown Animation (`XMBShutdownAnimation`)

    /// Every quit through `NSApp.terminate` — the popover's «Выход», ⌘Q, a "quit" Apple event (script, Activity
    /// Monitor) — first plays the shutdown animation (user request: «затухание в черный цвет в 2 сек, а затем
    /// исчезновение черного фона с затуханием в 1 сек»), then quits. A logout / restart / shutdown of the Mac quits at
    /// once, and so does an app without a wallpaper on screen.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A duplicate copy has no wallpaper on screen and never plays the shutdown animation
        if isDuplicateInstance {
            return .terminateNow
        }
        let decision = XMBShutdownAnimation.decision(
            alreadyRunning: isPlayingShutdown,
            systemQuit: systemIsPoweringOff || Self.quitRequestedBySystem(),
            wallpaperOnScreen: desktopManager?.canPlayShutdownAnimation ?? false
        )
        switch decision {
        case .ignore:
            return .terminateCancel  // the running animation replies to the first request
        case .quitNow:
            return .terminateNow
        case .animate:
            break
        }
        isPlayingShutdown = true

        // Only the wallpaper plays the animation: the menu-bar item, the popover and the configurator go away now
        if popover.isShown {
            popover.performClose(nil)
        }
        configurator?.hideWindow()
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        desktopManager?.playShutdownAnimation {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @objc private func handleWillPowerOff(_ notification: Notification) {
        systemIsPoweringOff = true
    }

    /// The "quit" Apple event of a logout / restart / shutdown carries a reason (`kAEQuitReason`); a quit from a script
    /// or Activity Monitor carries none, and ⌘Q / «Выход» are no Apple event at all.
    private static func quitRequestedBySystem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEQuitApplication) else {
            return false
        }
        return event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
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

        // Один экземпляр: блокировка берётся до создания окон, чтобы вторая копия не нарисовала вторые обои (§3.9).
        // `--selftest` (CI) до этого места не доходит: он не создаёт окон и блокировку не берёт.
        let singleInstanceLock = XMBSingleInstanceLock()
        let singleInstanceOutcome = singleInstanceLock.acquire()

        let app = NSApplication.shared
        let delegate = XMBAppDelegate(
            singleInstanceLock: singleInstanceLock,
            singleInstanceOutcome: singleInstanceOutcome
        )
        app.delegate = delegate
        app.run()
    }
}
