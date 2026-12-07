import AppKit
import SwiftUI

// ============================================================================
// OSXMB Configurator window: sidebar (styles + 9 parameter groups + search), auto-generated parameter rows
// from the `XMBTuning.specs` registry (slider + numeric field + reset), background theme pane, style gallery,
// personal config library, import / export / clipboard, A/B comparison with the default look (OG XMB).
// Kept as many small views on purpose (fast Swift type-checking, see AGENTS.md §4.1).
// ============================================================================

// MARK: - Root

public struct XMBConfiguratorView: View {
    @ObservedObject var model: XMBConfiguratorModel
    @ObservedObject var settings: XMBSettings = .shared

    public init(model: XMBConfiguratorModel) {
        self.model = model
    }

    public var body: some View {
        HStack(spacing: 0) {
            XMBConfigSidebar(model: model, settings: settings)
                .frame(width: 252)
            Divider()
            VStack(spacing: 0) {
                XMBConfigToolbar(model: model, settings: settings)
                Divider()
                XMBConfigDetail(model: model, settings: settings)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                XMBConfigStatusBar(model: model, settings: settings)
            }
        }
        .frame(minWidth: 860, maxWidth: .infinity, minHeight: 580, maxHeight: .infinity)
    }
}

// MARK: - Sidebar

struct XMBConfigSidebar: View {
    @ObservedObject var model: XMBConfiguratorModel
    @ObservedObject var settings: XMBSettings

    private let categories: [String] = ["Волна", "Блестки", "Сцена"]

    var body: some View {
        VStack(spacing: 0) {
            XMBSearchField(text: $model.searchText)
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 6)

            List(selection: $model.pane) {
                Section("Библиотека") {
                    Label("Готовые стили и конфиги", systemImage: "square.grid.2x2")
                        .tag(XMBConfiguratorModel.Pane.presets)
                }
                ForEach(categories, id: \.self) { category in
                    Section(category) {
                        ForEach(groups(in: category)) { group in
                            XMBSidebarGroupRow(group: group, modified: settings.tuning.modifiedCount(in: group))
                                .tag(XMBConfiguratorModel.Pane.group(group))
                        }
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }

    private func groups(in category: String) -> [XMBTuningGroup] {
        XMBTuningGroup.allCases.filter { $0.category == category }
    }
}

struct XMBSidebarGroupRow: View {
    let group: XMBTuningGroup
    let modified: Int

    var body: some View {
        Label(group.title, systemImage: group.symbol)
            .badge(modified)
            .help(group.subtitle)
    }
}

struct XMBSearchField: View {
    @Binding var text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Поиск параметра", text: $text)
                .textFieldStyle(.plain)
            if !text.isEmpty {
                Button(action: { text = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Очистить поиск")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        )
    }
}

// MARK: - Toolbar

struct XMBConfigToolbar: View {
    @ObservedObject var model: XMBConfiguratorModel
    @ObservedObject var settings: XMBSettings

    var body: some View {
        HStack(spacing: 10) {
            Text("Название:")
                .foregroundStyle(.secondary)
            TextField("OG XMB", text: $settings.tuningName)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 140, maxWidth: 230)
                .help("Имя вида — записывается в экспортируемый конфиг")

            Toggle("Тема фона", isOn: $settings.includeThemeInConfig)
                .toggleStyle(.checkbox)
                .help("Экспортировать и импортировать вместе с параметрами режим цвета фона (месяц, время суток, пресет, свой цвет)")

            Spacer(minLength: 8)

            Button(action: { model.importConfig() }) {
                Label("Импорт…", systemImage: "square.and.arrow.down")
            }
            .keyboardShortcut("o", modifiers: .command)
            .help("Загрузить конфиг .osxmb (⌘O)")

            Button(action: { model.exportConfig() }) {
                Label("Экспорт…", systemImage: "square.and.arrow.up")
            }
            .keyboardShortcut("s", modifiers: .command)
            .help("Сохранить все параметры в файл .osxmb (⌘S)")

            XMBMoreMenu(model: model)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

struct XMBMoreMenu: View {
    @ObservedObject var model: XMBConfiguratorModel

    var body: some View {
        Menu {
            Button("Сохранить в мою библиотеку") { model.saveToLibrary() }
            Button("Открыть папку библиотеки") { model.openLibraryFolder() }
            Divider()
            Button("Скопировать конфиг в буфер обмена") { model.copyToClipboard() }
            Button("Вставить конфиг из буфера обмена") { model.pasteFromClipboard() }
            Divider()
            Button("Окно предпросмотра волн") { model.onTogglePreview?() }
        } label: {
            Label("Ещё", systemImage: "ellipsis.circle")
        }
        .fixedSize()
        .help("Библиотека, буфер обмена, окно предпросмотра")
    }
}

// MARK: - Status Bar

struct XMBConfigStatusBar: View {
    @ObservedObject var model: XMBConfiguratorModel
    @ObservedObject var settings: XMBSettings
    @State private var showDetails = false

    var body: some View {
        HStack(spacing: 10) {
            Toggle(isOn: $settings.isComparingToReference) {
                Label("Сравнить с OG XMB", systemImage: "eye")
            }
            .toggleStyle(.button)
            .help("Временно показать вид по умолчанию — OG XMB (ваши настройки не теряются)")

            Button(action: { model.resetAll() }) {
                Label("Сбросить всё", systemImage: "arrow.counterclockwise")
            }
            .help("Вернуть все параметры к умолчанию — OG XMB (можно отменить)")

            if let undoLabel = model.undoLabel {
                Button(action: { model.undo() }) {
                    Label("Отменить", systemImage: "arrow.uturn.backward")
                }
                .help("Отменить: \(undoLabel)")
            }

            Divider()
                .frame(height: 16)

            statusMessage

            Spacer(minLength: 6)

            Text("Изменено: \(settings.tuning.modifiedCount()) из \(XMBTuning.specs.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var statusMessage: some View {
        if settings.isComparingToReference {
            Label("Сейчас показан вид по умолчанию (OG XMB) — отожмите «Сравнить», чтобы вернуть свой", systemImage: "eye.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(2)
        } else if let status = model.status {
            HStack(spacing: 6) {
                Image(systemName: Self.symbol(for: status.kind))
                    .foregroundStyle(Self.color(for: status.kind))
                Text(status.text)
                    .font(.caption)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if !status.details.isEmpty {
                    Button("Подробнее") { showDetails.toggle() }
                        .controlSize(.small)
                        .popover(isPresented: $showDetails, arrowEdge: .top) {
                            XMBStatusDetails(lines: status.details)
                        }
                }
                Button(action: { model.clearStatus() }) {
                    Image(systemName: "xmark")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Скрыть сообщение")
            }
        } else {
            Text("Все изменения применяются сразу и сохраняются автоматически.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    static func symbol(for kind: XMBConfiguratorModel.StatusKind) -> String {
        switch kind {
        case .info: return "info.circle"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    static func color(for kind: XMBConfiguratorModel.StatusKind) -> Color {
        switch kind {
        case .info: return .secondary
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }
}

struct XMBStatusDetails: View {
    let lines: [String]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(lines.enumerated()), id: \.offset) { item in
                    Text(item.element)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(12)
        }
        .frame(width: 440, height: min(CGFloat(lines.count) * 18.0 + 30.0, 320.0))
    }
}

// MARK: - Detail Router

struct XMBConfigDetail: View {
    @ObservedObject var model: XMBConfiguratorModel
    @ObservedObject var settings: XMBSettings

    var body: some View {
        if model.isSearching {
            XMBSearchResultsPane(model: model, settings: settings)
        } else {
            switch model.pane ?? .presets {
            case .presets:
                XMBPresetGalleryPane(model: model, settings: settings)
            case .group(let group):
                XMBGroupPane(group: group, model: model, settings: settings)
            }
        }
    }
}

// MARK: - Group Pane

struct XMBGroupPane: View {
    let group: XMBTuningGroup
    @ObservedObject var model: XMBConfiguratorModel
    @ObservedObject var settings: XMBSettings

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                XMBGroupHeader(group: group, model: model, settings: settings)
                if group == .background {
                    XMBThemeSection(settings: settings)
                }
                ForEach(XMBTuning.sectionList(in: group)) { section in
                    XMBSpecSectionBox(title: section.title, specs: section.specs, settings: settings)
                }
            }
            .padding(20)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(group)
    }
}

struct XMBGroupHeader: View {
    let group: XMBTuningGroup
    @ObservedObject var model: XMBConfiguratorModel
    @ObservedObject var settings: XMBSettings

    var body: some View {
        let modified = settings.tuning.modifiedCount(in: group)
        let resetTitle: String = modified > 0 ? "Сбросить раздел (\(modified))" : "Раздел по умолчанию"
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: group.symbol)
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(.tint)
                .frame(width: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(group.title)
                    .font(.title2.weight(.semibold))
                Text(group.subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Button(action: { model.resetGroup(group) }) {
                Label(resetTitle, systemImage: "arrow.counterclockwise")
            }
            .disabled(modified == 0)
            .help("Вернуть параметры этого раздела к умолчанию (OG XMB)")
        }
    }
}

struct XMBSpecSectionBox: View {
    let title: String
    let specs: [XMBTuningSpec]
    @ObservedObject var settings: XMBSettings

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(specs.enumerated()), id: \.element.key) { item in
                    if item.offset > 0 {
                        Divider()
                            .padding(.vertical, 8)
                    }
                    XMBSpecRow(spec: item.element, settings: settings)
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
        } label: {
            Text(title)
                .font(.headline)
        }
    }
}

// MARK: - Search Results

struct XMBSearchResultsPane: View {
    @ObservedObject var model: XMBConfiguratorModel
    @ObservedObject var settings: XMBSettings

    var body: some View {
        let results = model.searchResults
        let heading: String = results.isEmpty ? "Ничего не найдено" : "Найдено параметров: \(results.count)"
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(heading)
                    .font(.title3.weight(.semibold))
                if results.isEmpty {
                    Text("Попробуйте другое слово: например «блик», «размытие», «цвет», «скорость», «bloom».")
                        .foregroundStyle(.secondary)
                }
                ForEach(groupsWithResults(results)) { group in
                    XMBSpecSectionBox(
                        title: "\(group.category) · \(group.title)",
                        specs: results.filter { $0.group == group },
                        settings: settings
                    )
                }
            }
            .padding(20)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func groupsWithResults(_ results: [XMBTuningSpec]) -> [XMBTuningGroup] {
        XMBTuningGroup.allCases.filter { group in results.contains(where: { $0.group == group }) }
    }
}

// MARK: - Parameter Rows

struct XMBSpecRow: View {
    let spec: XMBTuningSpec
    @ObservedObject var settings: XMBSettings

    var body: some View {
        switch spec.control {
        case .slider(let keyPath, let range, let step, let format):
            XMBSliderRow(spec: spec, keyPath: keyPath, range: range, step: step, format: format, settings: settings)
        case .toggle(let keyPath):
            XMBToggleRow(spec: spec, keyPath: keyPath, settings: settings)
        case .color(let keyPath):
            XMBColorRow(spec: spec, keyPath: keyPath, settings: settings)
        case .choice(let keyPath, let options):
            XMBChoiceRow(spec: spec, keyPath: keyPath, options: options, settings: settings)
        }
    }
}

struct XMBRowTitle: View {
    let title: String
    let modified: Bool

    var body: some View {
        let hint: String = modified ? "Изменено относительно умолчания (OG XMB)" : "По умолчанию"
        return HStack(spacing: 6) {
            Circle()
                .fill(modified ? Color.accentColor : Color.clear)
                .frame(width: 6, height: 6)
            Text(title)
                .font(.body.weight(.medium))
        }
        .help(hint)
    }
}

struct XMBResetButton: View {
    let enabled: Bool
    let defaultText: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.counterclockwise")
        }
        .buttonStyle(.borderless)
        .disabled(!enabled)
        .help("Сбросить к умолчанию: \(defaultText)")
    }
}

struct XMBHelpText: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct XMBSliderRow: View {
    let spec: XMBTuningSpec
    let keyPath: WritableKeyPath<XMBTuning, Double>
    let range: ClosedRange<Double>
    let step: Double
    let format: XMBValueFormat
    @ObservedObject var settings: XMBSettings

    private var sliderBinding: Binding<Double> {
        let kp = keyPath
        let lower = range.lowerBound
        let upper = range.upperBound
        let quantum = step
        let store = settings
        return Binding<Double>(
            get: { store.tuning[keyPath: kp] },
            set: { newValue in
                let snapped = quantum > 0 ? (newValue / quantum).rounded() * quantum : newValue
                let clamped = min(max(snapped, lower), upper)
                if store.tuning[keyPath: kp] != clamped {
                    store.tuning[keyPath: kp] = clamped
                }
            }
        )
    }

    private var fieldBinding: Binding<Double> {
        let kp = keyPath
        let lower = range.lowerBound
        let upper = range.upperBound
        let scale = format.displayScale
        let quantum: Double = pow(10.0, Double(format.fractionDigits))
        let store = settings
        return Binding<Double>(
            get: { store.tuning[keyPath: kp] * scale },
            set: { typed in
                guard typed.isFinite else { return }
                // The field shows a rounded number (e.g. 0.1739 as "17 %"): committing it unchanged (focus loss,
                // Tab) must not overwrite the precise value with its rounded display.
                let shown: Double = (store.tuning[keyPath: kp] * scale * quantum).rounded() / quantum
                let entered: Double = (typed * quantum).rounded() / quantum
                if entered == shown { return }
                let stored = typed / scale
                store.tuning[keyPath: kp] = min(max(stored, lower), upper)
            }
        )
    }

    var body: some View {
        let isDefault = settings.tuning.isDefault(spec)
        let defaultValue = XMBTuning.defaults[keyPath: keyPath]
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                XMBRowTitle(title: spec.title, modified: !isDefault)
                Spacer(minLength: 8)
                TextField("", value: fieldBinding, formatter: XMBDecimalFormatter(digits: format.fractionDigits))
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .font(.body.monospacedDigit())
                    .frame(width: 76)
                Text(format.unitSuffix)
                    .foregroundStyle(.secondary)
                    .frame(width: 14, alignment: .leading)
                XMBResetButton(enabled: !isDefault, defaultText: format.string(defaultValue)) {
                    settings.tuning.reset(spec)
                }
            }
            HStack(spacing: 8) {
                Text(format.string(range.lowerBound))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .frame(width: 48, alignment: .trailing)
                Slider(value: sliderBinding, in: range)
                Text(format.string(range.upperBound))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .frame(width: 48, alignment: .leading)
            }
            XMBHelpText(text: "\(spec.help)  По умолчанию: \(format.string(defaultValue)).")
        }
        .contextMenu {
            Button("Сбросить «\(spec.title)» к умолчанию") { settings.tuning.reset(spec) }
            Button("Скопировать ключ конфига (\(spec.key))") { XMBClipboard.copy(spec.key) }
        }
    }
}

struct XMBToggleRow: View {
    let spec: XMBTuningSpec
    let keyPath: WritableKeyPath<XMBTuning, Bool>
    @ObservedObject var settings: XMBSettings

    var body: some View {
        let isDefault = settings.tuning.isDefault(spec)
        let defaultOn = XMBTuning.defaults[keyPath: keyPath]
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                XMBRowTitle(title: spec.title, modified: !isDefault)
                Spacer(minLength: 8)
                Toggle("", isOn: $settings.tuning[dynamicMember: keyPath])
                    .toggleStyle(.switch)
                    .labelsHidden()
                XMBResetButton(enabled: !isDefault, defaultText: defaultOn ? "вкл." : "выкл.") {
                    settings.tuning.reset(spec)
                }
            }
            XMBHelpText(text: spec.help)
        }
    }
}

struct XMBColorRow: View {
    let spec: XMBTuningSpec
    let keyPath: WritableKeyPath<XMBTuning, XMBColorRGB>
    @ObservedObject var settings: XMBSettings
    @State private var hexText: String = ""

    private var colorBinding: Binding<Color> {
        let kp = keyPath
        let store = settings
        return Binding<Color>(
            get: {
                let c = store.tuning[keyPath: kp]
                return Color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: 1.0)
            },
            set: { newColor in
                guard let ns = NSColor(newColor).usingColorSpace(.sRGB) else { return }
                let picked = XMBColorRGB(
                    r: Double(ns.redComponent),
                    g: Double(ns.greenComponent),
                    b: Double(ns.blueComponent)
                ).clamped
                if picked.hexString != store.tuning[keyPath: kp].hexString {
                    store.tuning[keyPath: kp] = picked
                }
            }
        )
    }

    var body: some View {
        let isDefault = settings.tuning.isDefault(spec)
        let currentHex = settings.tuning[keyPath: keyPath].hexString
        let defaultHex = XMBTuning.defaults[keyPath: keyPath].hexString
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                XMBRowTitle(title: spec.title, modified: !isDefault)
                Spacer(minLength: 8)
                TextField("#RRGGBB", text: $hexText)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                    .frame(width: 92)
                    .onSubmit { applyHex() }
                ColorPicker("", selection: colorBinding, supportsOpacity: false)
                    .labelsHidden()
                    .frame(width: 44)
                XMBResetButton(enabled: !isDefault, defaultText: defaultHex) {
                    settings.tuning.reset(spec)
                }
            }
            XMBHelpText(text: spec.help)
        }
        .onAppear { hexText = currentHex }
        .onChange(of: currentHex) { newHex in hexText = newHex }
    }

    private func applyHex() {
        if let color = XMBColorRGB(hexString: hexText) {
            let reference = XMBTuning.defaults[keyPath: keyPath]
            settings.tuning[keyPath: keyPath] = color.hexString == reference.hexString ? reference : color.clamped
            hexText = color.hexString
        } else {
            hexText = settings.tuning[keyPath: keyPath].hexString
            NSSound.beep()
        }
    }
}

struct XMBChoiceRow: View {
    let spec: XMBTuningSpec
    let keyPath: WritableKeyPath<XMBTuning, Int>
    let options: [XMBTuningChoice]
    @ObservedObject var settings: XMBSettings

    var body: some View {
        let isDefault = settings.tuning.isDefault(spec)
        let defaultValue = XMBTuning.defaults[keyPath: keyPath]
        let defaultTitle: String = options.first(where: { $0.value == defaultValue })?.title ?? String(defaultValue)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                XMBRowTitle(title: spec.title, modified: !isDefault)
                Spacer(minLength: 8)
                XMBChoicePicker(keyPath: keyPath, options: options, settings: settings)
                XMBResetButton(enabled: !isDefault, defaultText: defaultTitle) {
                    settings.tuning.reset(spec)
                }
            }
            XMBHelpText(text: spec.help)
        }
    }
}

struct XMBChoicePicker: View {
    let keyPath: WritableKeyPath<XMBTuning, Int>
    let options: [XMBTuningChoice]
    @ObservedObject var settings: XMBSettings

    var body: some View {
        if options.count <= 3 {
            picker
                .pickerStyle(.segmented)
                .frame(maxWidth: 360)
        } else {
            picker
                .pickerStyle(.menu)
                .frame(maxWidth: 280)
        }
    }

    private var picker: some View {
        Picker("", selection: $settings.tuning[dynamicMember: keyPath]) {
            ForEach(options, id: \.value) { option in
                Text(option.title).tag(option.value)
            }
        }
        .labelsHidden()
    }
}

// MARK: - Background Theme (same settings as the menu-bar popover)

struct XMBThemeSection: View {
    @ObservedObject var settings: XMBSettings

    private var customColorBinding: Binding<Color> {
        let store = settings
        return Binding<Color>(
            get: {
                Color(.sRGB, red: store.customColorRed, green: store.customColorGreen, blue: store.customColorBlue, opacity: 1.0)
            },
            set: { newColor in
                if let ns = NSColor(newColor).usingColorSpace(.sRGB) {
                    store.customColorRed = Double(ns.redComponent)
                    store.customColorGreen = Double(ns.greenComponent)
                    store.customColorBlue = Double(ns.blueComponent)
                }
            }
        )
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Режим цвета фона", selection: $settings.colorMode) {
                    ForEach(XMBColorMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .frame(maxWidth: 460)
                modeControls
                Divider()
                Text("Оригинальные обои PS3 — 24 варианта")
                    .font(.subheadline.weight(.semibold))
                // Largest grid that fits the pane (the window can be as narrow as 860 pt next to the sidebar)
                ViewThatFits(in: .horizontal) {
                    XMBWallpaperGrid(
                        settings: settings,
                        cellSize: CGSize(width: 48, height: 30),
                        spacing: 6,
                        labelWidth: 40,
                        showsMonthNumbers: true
                    )
                    XMBWallpaperGrid(
                        settings: settings,
                        cellSize: CGSize(width: 34, height: 22),
                        spacing: 5,
                        labelWidth: 36,
                        showsMonthNumbers: true
                    )
                    XMBWallpaperGrid(
                        settings: settings,
                        cellSize: CGSize(width: 21, height: 14),
                        spacing: 3,
                        labelWidth: 30,
                        showsMonthNumbers: false
                    )
                }
                XMBHelpText(text: "Фоны прошивки PS3 (textures/month_bg) как есть: 12 месяцев днём и ночью. Ночные перевёрнуты — светлая часть внизу. Щелчок по варианту включает режим «Оригинальные обои PS3». Яркость и насыщенность фона — в параметрах ниже (100 % и 100 % — текстура точь-в-точь).")
                XMBHelpText(text: "Тема фона сохраняется в конфиг, если в панели сверху включено «Тема фона».")
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
        } label: {
            Text("Цветовая схема PS3")
                .font(.headline)
        }
    }

    @ViewBuilder
    private var modeControls: some View {
        switch settings.colorMode {
        case .ps3Auto:
            XMBHelpText(text: "Оригинальный фон меняется по 12 месяцам PS3 и плавно переходит между дневной и ночной текстурой на рассвете и закате.")
        case .wallpaper:
            XMBHelpText(text: "Фон — оригинальная текстура PS3 «\(settings.selectedWallpaper.fullTitle)» без перекраски. Выберите любой из 24 вариантов ниже.")
        case .fixedMonth:
            Picker("Месяц", selection: $settings.selectedMonth) {
                ForEach(1...12, id: \.self) { m in
                    Text(XMBSettings.monthNamesRU[m - 1]).tag(m)
                }
            }
            .frame(maxWidth: 460)
            Picker("Время суток", selection: $settings.timeOfDayChoice) {
                ForEach(XMBTimeOfDayChoice.allCases) { tod in
                    Text(tod.title).tag(tod)
                }
            }
            .frame(maxWidth: 460)
        case .originalPreset:
            Picker("Пресет lines.qrc", selection: $settings.selectedPresetName) {
                ForEach(XMBSettings.availablePresets, id: \.id) { item in
                    Text(item.label).tag(item.id)
                }
            }
            .frame(maxWidth: 460)
        case .customColor:
            HStack(spacing: 16) {
                ColorPicker("Оттенок фона", selection: customColorBinding, supportsOpacity: false)
                Picker("Освещение", selection: $settings.timeOfDayChoice) {
                    Text("День").tag(XMBTimeOfDayChoice.day)
                    Text("Ночь").tag(XMBTimeOfDayChoice.night)
                }
                .pickerStyle(.segmented)
                .frame(width: 200)
            }
        }
    }
}

// MARK: - Style Gallery & Library

struct XMBPresetGalleryPane: View {
    @ObservedObject var model: XMBConfiguratorModel
    @ObservedObject var settings: XMBSettings

    private let columns: [GridItem] = [GridItem(.adaptive(minimum: 220, maximum: 320), spacing: 12)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Готовые стили")
                        .font(.title2.weight(.semibold))
                    Text("Стиль задаёт стартовую точку — любой параметр потом можно доработать. «Отменить» в нижней панели вернёт предыдущий вид.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                    ForEach(XMBTuning.builtInPresets) { preset in
                        XMBPresetCard(preset: preset, isActive: model.isPresetActive(preset)) {
                            model.applyPreset(preset)
                        }
                    }
                }
                XMBLibrarySection(model: model)
                XMBFileFormatNote()
            }
            .padding(20)
            .frame(maxWidth: 980, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { model.refreshLibrary() }
    }
}

struct XMBPresetCard: View {
    let preset: XMBTuningPreset
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: preset.symbol)
                    .font(.system(size: 20))
                    .foregroundStyle(.tint)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(preset.title)
                            .font(.headline)
                        if isActive {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                    Text(preset.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(isActive ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: isActive ? 2 : 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Применить стиль «\(preset.title)»")
    }
}

struct XMBLibrarySection: View {
    @ObservedObject var model: XMBConfiguratorModel

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Сохранённые виды из папки OSXMB/Configs — применяются одним щелчком.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Сохранить текущий вид") { model.saveToLibrary() }
                    Button("Открыть папку") { model.openLibraryFolder() }
                }
                if model.libraryItems.isEmpty {
                    Text("Пока пусто. Нажмите «Сохранить текущий вид» или экспортируйте конфиг в эту папку.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    ForEach(model.libraryItems) { item in
                        XMBLibraryRow(item: item, model: model)
                    }
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
        } label: {
            Text("Моя библиотека конфигов")
                .font(.headline)
        }
    }
}

struct XMBLibraryRow: View {
    let item: XMBLibraryItem
    @ObservedObject var model: XMBConfiguratorModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name)
                    .font(.body.weight(.medium))
                Text(item.modified.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Применить") { model.applyLibraryItem(item) }
            Button(action: { model.revealLibraryItem(item) }) {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .help("Показать в Finder")
            Button(action: { model.deleteLibraryItem(item) }) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Переместить в Корзину")
        }
        .padding(.vertical, 2)
    }
}

struct XMBFileFormatNote: View {
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Text("Конфиг — обычный JSON-файл .osxmb: разделы waveMotion, waveShape, waveMaterial, waveEdges, waveColor, particles, particleMotion, glow, background (+ theme). Цвета записываются как «#RRGGBB», варианты — словами («ffd1», «custom»).")
                Text("При импорте недостающие параметры берутся из умолчания (OG XMB), значения вне диапазона ограничиваются, неизвестные ключи пропускаются — о каждом таком случае сообщается внизу окна. В конфигах версии 1 (OSXMB 1.1) параметры движения и формы старой волны пропускаются: волна теперь повторяет прошивку PS3. Двойной щелчок по .osxmb в Finder тоже применяет конфиг.")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)
            .padding(.horizontal, 4)
        } label: {
            Text("Формат файлов")
                .font(.headline)
        }
    }
}

// MARK: - Helpers

enum XMBClipboard {
    static func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

/// Locale-independent numeric field formatter: shows `.` decimals, accepts `,` or `.` plus optional `×`, `%`, `°`.
final class XMBDecimalFormatter: Formatter {
    let digits: Int

    init(digits: Int) {
        self.digits = max(0, min(digits, 6))
        super.init()
    }

    required init?(coder: NSCoder) {
        self.digits = 2
        super.init(coder: coder)
    }

    override func string(for obj: Any?) -> String? {
        let value: Double
        if let number = obj as? NSNumber {
            value = number.doubleValue
        } else if let double = obj as? Double {
            value = double
        } else {
            return nil
        }
        guard value.isFinite else { return nil }
        var text = String(format: "%.\(digits)f", value)
        if text.hasPrefix("-") && Double(text) == 0.0 {
            text.removeFirst()
        }
        return text
    }

    override func getObjectValue(
        _ obj: AutoreleasingUnsafeMutablePointer<AnyObject?>?,
        for string: String,
        errorDescription error: AutoreleasingUnsafeMutablePointer<NSString?>?
    ) -> Bool {
        var cleaned = string.trimmingCharacters(in: .whitespacesAndNewlines)
        for symbol in ["×", "x", "%", "°", " ", "\u{00A0}"] {
            cleaned = cleaned.replacingOccurrences(of: symbol, with: "")
        }
        cleaned = cleaned.replacingOccurrences(of: ",", with: ".")
        cleaned = cleaned.replacingOccurrences(of: "−", with: "-")
        if let value = Double(cleaned), value.isFinite {
            obj?.pointee = NSNumber(value: value)
            return true
        }
        error?.pointee = "Введите число" as NSString
        return false
    }
}
