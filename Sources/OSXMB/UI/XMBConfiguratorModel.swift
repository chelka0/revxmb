import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Window Controller

/// Separate, resizable configurator window (the menu-bar popover is `.transient` and too small for 80+ controls).
public final class XMBConfiguratorWindowController: NSObject, NSWindowDelegate {
    public let model = XMBConfiguratorModel()
    private var window: NSWindow?

    public func showWindow() {
        if window == nil {
            let hosting = NSHostingController(rootView: XMBConfiguratorView(model: model))
            hosting.sizingOptions = [.minSize]
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1040, height: 740),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.contentViewController = hosting
            win.title = "OSXMB — Конфигуратор вида"
            win.minSize = NSSize(width: 860, height: 580)
            win.isReleasedWhenClosed = false
            win.delegate = self
            win.collectionBehavior.insert(.fullScreenPrimary)
            win.setContentSize(NSSize(width: 1040, height: 740))
            if !win.setFrameUsingName("OSXMBConfiguratorWindow") {
                win.center()
            }
            win.setFrameAutosaveName("OSXMBConfiguratorWindow")
            window = win
            model.hostWindow = win
        }
        model.refreshLibrary()
        // LSUIElement app: bring it forward so the window (and its text fields) can become key
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    public func windowWillClose(_ notification: Notification) {
        XMBSettings.shared.isComparingToReference = false
        XMBSettings.shared.saveTuningNow()
    }

    /// Hides the window at once (shutdown animation: only the wallpaper stays on screen); the tuning is saved when the
    /// app terminates.
    public func hideWindow() {
        guard let win = window, win.isVisible else { return }
        XMBSettings.shared.isComparingToReference = false
        win.orderOut(nil)
    }
}

// MARK: - Library Item

public struct XMBLibraryItem: Identifiable, Hashable {
    public let url: URL
    public let name: String
    public let modified: Date

    public var id: URL { url }
}

// MARK: - Configurator Model

public final class XMBConfiguratorModel: ObservableObject {
    public enum Pane: Hashable {
        case presets
        case group(XMBTuningGroup)
    }

    public enum StatusKind {
        case info
        case success
        case warning
        case error
    }

    public struct Status {
        public var kind: StatusKind
        public var text: String
        public var details: [String]
    }

    private struct UndoSnapshot {
        var tuning: XMBTuning
        var name: String
        var theme: XMBThemeSnapshot
        var label: String
    }

    @Published public var pane: Pane? = .group(.waveMotion)
    @Published public var searchText: String = ""
    @Published public private(set) var status: Status?
    @Published public private(set) var undoLabel: String?
    @Published public private(set) var libraryItems: [XMBLibraryItem] = []

    public let settings = XMBSettings.shared
    public var onTogglePreview: (() -> Void)?
    weak var hostWindow: NSWindow?

    private var undoSnapshot: UndoSnapshot?

    public init() {}

    public var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var searchResults: [XMBTuningSpec] {
        XMBTuning.specs.filter { $0.matches(searchText) }
    }

    // MARK: Status & Undo

    public func setStatus(_ kind: StatusKind, _ text: String, details: [String] = []) {
        status = Status(kind: kind, text: text, details: details)
    }

    public func clearStatus() {
        status = nil
    }

    /// Remembers the look (+ theme) before a bulk change so it can be restored with one click.
    private func rememberForUndo(_ label: String) {
        undoSnapshot = UndoSnapshot(
            tuning: settings.tuning,
            name: settings.tuningName,
            theme: settings.themeSnapshot,
            label: label
        )
        undoLabel = label
    }

    public func undo() {
        guard let snapshot = undoSnapshot else { return }
        settings.tuning = snapshot.tuning
        settings.tuningName = snapshot.name
        settings.applyTheme(snapshot.theme)
        undoSnapshot = nil
        undoLabel = nil
        setStatus(.info, "Отменено: \(snapshot.label).")
    }

    // MARK: Presets & Reset

    public func applyPreset(_ preset: XMBTuningPreset) {
        rememberForUndo("стиль «\(preset.title)»")
        var look = preset.make()
        look.sanitize()
        settings.isComparingToReference = false
        settings.tuning = look
        settings.tuningName = preset.title
        setStatus(.success, "Применён стиль «\(preset.title)». Любой параметр можно доработать вручную.")
    }

    public func isPresetActive(_ preset: XMBTuningPreset) -> Bool {
        settings.tuning == preset.make()
    }

    public func resetAll() {
        guard settings.tuning.modifiedCount() > 0 else {
            setStatus(.info, "Все параметры уже совпадают с умолчанием (OG XMB).")
            return
        }
        rememberForUndo("сброс всех параметров")
        settings.isComparingToReference = false
        settings.tuning = XMBTuning.defaults
        setStatus(.success, "Все параметры сброшены к умолчанию — OG XMB.")
    }

    public func resetGroup(_ group: XMBTuningGroup) {
        let count = settings.tuning.modifiedCount(in: group)
        guard count > 0 else { return }
        rememberForUndo("сброс раздела «\(group.title)»")
        var look = settings.tuning
        look.reset(group: group)
        settings.tuning = look
        setStatus(.success, "Раздел «\(group.title)» сброшен к умолчанию (параметров: \(count)).")
    }

    // MARK: Export

    public func exportConfig() {
        let panel = NSSavePanel()
        panel.title = "Экспорт конфига OSXMB"
        panel.message = "Сохранить все параметры вида в файл .osxmb (JSON)."
        panel.prompt = "Экспортировать"
        panel.allowedContentTypes = [XMBConfigFile.contentType]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = XMBConfigFile.suggestedFileName(for: settings.tuningName)

        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.writeConfig(to: url)
        }
        if let window = hostWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    private func writeConfig(to url: URL) {
        let includeTheme = settings.includeThemeInConfig
        let document = settings.makeConfigDocument(includeTheme: includeTheme)
        do {
            try XMBConfigFile.write(document, to: url)
            let themeNote = includeTheme ? " вместе с темой фона" : ""
            setStatus(.success, "Конфиг сохранён\(themeNote): \(url.lastPathComponent)", details: [url.path])
            refreshLibrary()
        } catch {
            setStatus(.error, "Не удалось сохранить «\(url.lastPathComponent)»: \(error.localizedDescription)")
        }
    }

    // MARK: Import

    public func importConfig() {
        let panel = NSOpenPanel()
        panel.title = "Импорт конфига OSXMB"
        panel.message = "Выберите файл .osxmb (или .json), экспортированный из OSXMB."
        panel.prompt = "Импортировать"
        panel.allowedContentTypes = [XMBConfigFile.contentType, .json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.importConfig(from: url)
        }
        if let window = hostWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    public func importConfig(from url: URL) {
        do {
            let (document, report) = try XMBConfigFile.load(from: url)
            apply(document, report: report, source: url.lastPathComponent)
        } catch {
            setStatus(.error, "Не удалось импортировать «\(url.lastPathComponent)»: \(error.localizedDescription)")
        }
    }

    private func apply(_ document: XMBConfigDocument, report: XMBConfigImportReport, source: String) {
        rememberForUndo("импорт «\(source)»")
        settings.isComparingToReference = false
        settings.tuning = document.tuning
        if !document.name.isEmpty {
            settings.tuningName = document.name
        }
        var themeApplied = false
        if let theme = document.theme, settings.includeThemeInConfig {
            settings.applyTheme(theme)
            themeApplied = true
        }

        var details: [String] = []
        for key in report.clampedKeys {
            details.append("ограничено диапазоном: \(key)")
        }
        for key in report.invalidKeys {
            details.append("неверное значение (оставлено по умолчанию): \(key)")
        }
        for key in report.unknownKeys {
            details.append("неизвестный ключ пропущен: \(key)")
        }
        for key in report.legacyKeys {
            details.append("движение/форма старой волны (конфиг v1) пропущены: \(key)")
        }
        let hasProblems = !report.clampedKeys.isEmpty || !report.invalidKeys.isEmpty || !report.unknownKeys.isEmpty
        let kind: StatusKind = (hasProblems || report.isNewerVersion) ? .warning : .success
        setStatus(kind, report.summary(source: source, themeApplied: themeApplied), details: details)
    }

    // MARK: Clipboard

    public func copyToClipboard() {
        let document = settings.makeConfigDocument(includeTheme: settings.includeThemeInConfig)
        let data = XMBConfigFile.encode(document)
        guard let text = String(data: data, encoding: .utf8) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        setStatus(.success, "Конфиг скопирован в буфер обмена как JSON — его можно вставить в чат или заметку.")
    }

    public func pasteFromClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            setStatus(.error, "В буфере обмена нет текста конфига OSXMB.")
            return
        }
        do {
            let (document, report) = try XMBConfigFile.decode(Data(text.utf8))
            apply(document, report: report, source: "буфер обмена")
        } catch {
            setStatus(.error, "Не удалось вставить конфиг из буфера: \(error.localizedDescription)")
        }
    }

    // MARK: Library (`~/Library/Application Support/OSXMB/Configs`)

    public static var libraryDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("OSXMB/Configs", isDirectory: true)
    }

    public func refreshLibrary() {
        let dir = Self.libraryDirectory
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )) ?? []
        var items: [XMBLibraryItem] = []
        for url in urls where url.pathExtension.lowercased() == XMBConfigFile.fileExtension {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let modified = values?.contentModificationDate ?? Date.distantPast
            items.append(XMBLibraryItem(url: url, name: url.deletingPathExtension().lastPathComponent, modified: modified))
        }
        items.sort { $0.modified > $1.modified }
        libraryItems = items
    }

    public func saveToLibrary() {
        let dir = Self.libraryDirectory
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            setStatus(.error, "Не удалось создать папку библиотеки: \(error.localizedDescription)")
            return
        }
        let base = XMBConfigFile.sanitizedFileBaseName(settings.tuningName)
        var url = dir.appendingPathComponent(base).appendingPathExtension(XMBConfigFile.fileExtension)
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base) \(suffix)").appendingPathExtension(XMBConfigFile.fileExtension)
            suffix += 1
        }
        writeConfig(to: url)
    }

    public func applyLibraryItem(_ item: XMBLibraryItem) {
        importConfig(from: item.url)
    }

    public func revealLibraryItem(_ item: XMBLibraryItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    public func deleteLibraryItem(_ item: XMBLibraryItem) {
        do {
            try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
            setStatus(.info, "«\(item.name)» перемещён в Корзину.")
        } catch {
            setStatus(.error, "Не удалось удалить «\(item.name)»: \(error.localizedDescription)")
        }
        refreshLibrary()
    }

    public func openLibraryFolder() {
        let dir = Self.libraryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }
}
