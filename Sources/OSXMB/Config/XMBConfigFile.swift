import CoreFoundation
import Foundation
import UniformTypeIdentifiers

// ============================================================================
// OSXMB config file (`*.osxmb`, plain UTF-8 JSON) — export / import of the configurator look.
//
// {
//   "format": "osxmb-config",
//   "version": 2,
//   "name": "OG XMB",
//   "app": "OSXMB 1.2.0",
//   "createdAt": "2026-12-07T12:00:00Z",
//   "waveMotion": { "speed": 1, "ffdMode": "preset", ... },
//   "waveShape":  { "amplitude": 1, "folds": 1, ... },
//   ...
//   "theme": { "colorMode": "preset", "month": 4, "timeOfDay": "day", "preset": "yoake", "customColor": "#1F5CC7" }
// }
//
// `theme.colorMode` = `ps3_auto` | `wallpaper` | `fixed_month` | `preset` | `custom_color`. `wallpaper` (OSXMB 1.3) is one
// of the 24 original backgrounds stored in the existing keys: `month` + `timeOfDay` (`night` = night texture).
//
// Reading is deliberately tolerant: missing keys fall back to the defaults (OG XMB), out-of-range numbers are
// clamped, unknown keys are skipped and reported, numbers may be written as strings ("1,25"), colors as "#RRGGBB",
// [r, g, b] (0...1 or 0...255) or {"r":…,"g":…,"b":…}, choices by id ("ffd1") or by number.
//
// Version 2 (OSXMB 1.2) replaced the approximate wave by the firmware port: version-1 files keep their look, but
// their six motion/shape multipliers belonged to the old engine and are skipped (reported); the synthetic layer keys
// of version 1 (`waveShape.layers/layer1..3/spread`) are accepted silently.
// ============================================================================

// MARK: - Theme Snapshot (background color scheme stored alongside the look)

public struct XMBThemeSnapshot: Equatable {
    public var colorMode: XMBColorMode
    public var month: Int
    public var timeOfDay: XMBTimeOfDayChoice
    public var presetName: String
    public var customColor: XMBColorRGB

    public init(
        colorMode: XMBColorMode,
        month: Int,
        timeOfDay: XMBTimeOfDayChoice,
        presetName: String,
        customColor: XMBColorRGB
    ) {
        self.colorMode = colorMode
        self.month = month
        self.timeOfDay = timeOfDay
        self.presetName = presetName
        self.customColor = customColor
    }

    /// Default theme (the OG XMB config's: PS3 `yoake` preset) used as the base for partially specified `theme` sections.
    public static var standard: XMBThemeSnapshot {
        XMBThemeSnapshot(
            colorMode: .originalPreset,
            month: 4,
            timeOfDay: .day,
            presetName: "yoake",
            customColor: XMBColorRGB(r: 0.12, g: 0.36, b: 0.78)
        )
    }
}

// MARK: - Document & Import Report

public struct XMBConfigDocument: Equatable {
    public var name: String
    public var tuning: XMBTuning
    public var theme: XMBThemeSnapshot?

    public init(name: String, tuning: XMBTuning, theme: XMBThemeSnapshot?) {
        self.name = name
        self.tuning = tuning
        self.theme = theme
    }
}

public struct XMBConfigImportReport {
    public var appliedKeys: Int = 0
    public var missingKeys: Int = 0
    public var clampedKeys: [String] = []
    public var invalidKeys: [String] = []
    public var unknownKeys: [String] = []
    /// Motion/shape multipliers of a version-1 file (old approximate wave), skipped on import.
    public var legacyKeys: [String] = []
    public var fileVersion: Int = XMBConfigFile.currentVersion
    public var hasTheme: Bool = false

    public init() {}

    public var isNewerVersion: Bool {
        fileVersion > XMBConfigFile.currentVersion
    }

    /// Short human-readable (Russian) result line for the configurator status bar.
    public func summary(source: String, themeApplied: Bool) -> String {
        var parts: [String] = []
        parts.append("Загружен конфиг «\(source)»: применено параметров — \(appliedKeys)")
        if missingKeys > 0 {
            parts.append("отсутствуют в файле — \(missingKeys) (взяты значения по умолчанию)")
        }
        if !legacyKeys.isEmpty {
            parts.append("движение/форма старой волны (v1) пропущены — \(legacyKeys.count): новая волна повторяет прошивку PS3")
        }
        if !clampedKeys.isEmpty {
            parts.append("ограничено диапазоном — \(clampedKeys.count)")
        }
        if !invalidKeys.isEmpty {
            parts.append("неверные значения пропущены — \(invalidKeys.count)")
        }
        if !unknownKeys.isEmpty {
            parts.append("неизвестные ключи пропущены — \(unknownKeys.count)")
        }
        if themeApplied {
            parts.append("тема фона применена")
        } else if hasTheme {
            parts.append("тема фона из файла не применялась (выключено «Тема фона»)")
        }
        if isNewerVersion {
            parts.append("файл создан более новой версией OSXMB")
        }
        return parts.joined(separator: "; ") + "."
    }
}

public enum XMBConfigFileError: LocalizedError {
    case unreadable(String)
    case tooLarge
    case notJSON(String)
    case notConfig
    case foreignFormat(String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let reason):
            return "не удалось прочитать файл (\(reason))"
        case .tooLarge:
            return "файл слишком большой для конфига OSXMB"
        case .notJSON(let reason):
            return "это не корректный JSON (\(reason))"
        case .notConfig:
            return "в файле нет параметров OSXMB"
        case .foreignFormat(let format):
            return "неизвестный формат «\(format)», ожидался «\(XMBConfigFile.formatID)»"
        }
    }
}

// MARK: - Codec

public enum XMBConfigFile {
    public static let formatID = "osxmb-config"
    public static let currentVersion = 2
    public static let fileExtension = "osxmb"
    public static let themeSection = "theme"
    static let maxFileSize = 4 * 1024 * 1024
    static let metadataKeys: Set<String> = ["format", "version", "name", "app", "createdAt", "comment", "$schema"]
    static let themeKeys: Set<String> = ["colorMode", "month", "timeOfDay", "preset", "customColor"]
    /// Keys of version 1 that no longer exist (the three synthetic layers); accepted silently.
    static let retiredKeys: Set<String> = ["waveShape.layers", "waveShape.layer1", "waveShape.layer2",
                                           "waveShape.layer3", "waveShape.spread"]
    /// Multipliers that drove the approximate wave of version 1; their values do not carry over to the firmware port.
    static let engineV1Keys: Set<String> = ["waveMotion.speed", "waveMotion.inertia", "waveMotion.turbulence",
                                            "waveShape.amplitude", "waveShape.folds", "waveShape.width"]

    /// Uniform type of `*.osxmb` (declared as `io.github.chelka0.osx-xmb.config` in the bundle Info.plist).
    public static var contentType: UTType {
        UTType(filenameExtension: fileExtension, conformingTo: .json) ?? .json
    }

    /// Top-level JSON sections in registry (UI) order.
    public static let sectionOrder: [String] = {
        var seen = Set<String>()
        var order: [String] = []
        for spec in XMBTuning.specs {
            let section = spec.fileSection
            if !seen.contains(section) {
                seen.insert(section)
                order.append(section)
            }
        }
        return order
    }()

    public static var appVersionString: String {
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "dev"
        return "OSXMB \(version)"
    }

    public static func sanitizedFileBaseName(_ name: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t")
        let pieces = name.components(separatedBy: forbidden)
        let cleaned = pieces.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            return "OSXMB-config"
        }
        return String(cleaned.prefix(80))
    }

    public static func suggestedFileName(for name: String) -> String {
        "\(sanitizedFileBaseName(name)).\(fileExtension)"
    }

    // MARK: Writing

    public static func encode(_ document: XMBConfigDocument) -> Data {
        var tuning = document.tuning
        tuning.sanitize()

        var blocks: [String] = []
        blocks.append("  \"format\": \(jsonString(formatID))")
        blocks.append("  \"version\": \(currentVersion)")
        blocks.append("  \"name\": \(jsonString(document.name))")
        blocks.append("  \"app\": \(jsonString(appVersionString))")
        blocks.append("  \"createdAt\": \(jsonString(timestampString()))")

        for section in sectionOrder {
            var entries: [String] = []
            for spec in XMBTuning.specs where spec.fileSection == section {
                let value = encodedValue(spec, in: tuning)
                entries.append("    \(jsonString(spec.fileKey)): \(value)")
            }
            let body = entries.joined(separator: ",\n")
            blocks.append("  \(jsonString(section)): {\n\(body)\n  }")
        }

        if let theme = document.theme {
            var entries: [String] = []
            entries.append("    \"colorMode\": \(jsonString(theme.colorMode.rawValue))")
            entries.append("    \"month\": \(min(max(theme.month, 1), 12))")
            entries.append("    \"timeOfDay\": \(jsonString(theme.timeOfDay.rawValue))")
            entries.append("    \"preset\": \(jsonString(theme.presetName))")
            entries.append("    \"customColor\": \(jsonString(theme.customColor.hexString))")
            let body = entries.joined(separator: ",\n")
            blocks.append("  \(jsonString(themeSection)): {\n\(body)\n  }")
        }

        let text = "{\n" + blocks.joined(separator: ",\n") + "\n}\n"
        return Data(text.utf8)
    }

    public static func write(_ document: XMBConfigDocument, to url: URL) throws {
        let data = encode(document)
        try data.write(to: url, options: .atomic)
    }

    static func encodedValue(_ spec: XMBTuningSpec, in tuning: XMBTuning) -> String {
        switch spec.control {
        case .slider(let kp, _, _, _):
            return jsonNumber(tuning[keyPath: kp])
        case .toggle(let kp):
            return tuning[keyPath: kp] ? "true" : "false"
        case .color(let kp):
            return jsonString(tuning[keyPath: kp].hexString)
        case .choice(let kp, let options):
            let value = tuning[keyPath: kp]
            if let option = options.first(where: { $0.value == value }) {
                return jsonString(option.id)
            }
            return String(value)
        }
    }

    static func jsonString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"":
                out += "\\\""
            case "\\":
                out += "\\\\"
            case "\n":
                out += "\\n"
            case "\r":
                out += "\\r"
            case "\t":
                out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }

    /// Compact locale-independent JSON number with at most 4 decimals (`1`, `0.035`, `-12.5`).
    static func jsonNumber(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        var text = String(format: "%.4f", value)
        if text.contains(".") {
            while text.hasSuffix("0") {
                text.removeLast()
            }
            if text.hasSuffix(".") {
                text.removeLast()
            }
        }
        if text == "-0" {
            text = "0"
        }
        return text
    }

    static func timestampString() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }

    // MARK: Reading

    public static func load(from url: URL) throws -> (XMBConfigDocument, XMBConfigImportReport) {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber,
           size.intValue > maxFileSize {
            throw XMBConfigFileError.tooLarge
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw XMBConfigFileError.unreadable(error.localizedDescription)
        }
        return try decode(data)
    }

    public static func decode(_ data: Data) throws -> (XMBConfigDocument, XMBConfigImportReport) {
        if data.count > maxFileSize {
            throw XMBConfigFileError.tooLarge
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw XMBConfigFileError.notJSON(error.localizedDescription)
        }
        guard let root = object as? [String: Any] else {
            throw XMBConfigFileError.notConfig
        }
        if let format = root["format"] as? String, format != formatID {
            throw XMBConfigFileError.foreignFormat(format)
        }

        var report = XMBConfigImportReport()
        if let versionNumber = root["version"] as? NSNumber, !isBoolean(versionNumber) {
            report.fileVersion = versionNumber.intValue
        }

        var tuning = XMBTuning()
        var recognized = 0
        for spec in XMBTuning.specs {
            guard let raw = lookup(spec, in: root) else {
                report.missingKeys += 1
                continue
            }
            recognized += 1
            if report.fileVersion < 2 && engineV1Keys.contains(spec.key) {
                report.legacyKeys.append(spec.key)
                continue
            }
            switch apply(raw, spec: spec, to: &tuning) {
            case .applied:
                report.appliedKeys += 1
            case .clamped:
                report.appliedKeys += 1
                report.clampedKeys.append(spec.key)
            case .invalid:
                report.invalidKeys.append(spec.key)
            }
        }

        collectUnknownKeys(in: root, report: &report)

        var theme: XMBThemeSnapshot?
        if let themeDict = root[themeSection] as? [String: Any] {
            theme = decodeTheme(themeDict, report: &report)
            report.hasTheme = true
        }

        if recognized == 0 && theme == nil {
            throw XMBConfigFileError.notConfig
        }

        tuning.sanitize()
        let rawName = (root["name"] as? String) ?? ""
        let name = String(rawName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        report.clampedKeys.sort()
        report.invalidKeys.sort()
        report.unknownKeys.sort()
        report.legacyKeys.sort()
        return (XMBConfigDocument(name: name, tuning: tuning, theme: theme), report)
    }

    enum ApplyOutcome {
        case applied
        case clamped
        case invalid
    }

    static func lookup(_ spec: XMBTuningSpec, in root: [String: Any]) -> Any? {
        var found: Any?
        if let section = root[spec.fileSection] as? [String: Any] {
            found = section[spec.fileKey]
        }
        if found == nil {
            found = root[spec.key]
        }
        if found is NSNull {
            return nil
        }
        return found
    }

    static func apply(_ raw: Any, spec: XMBTuningSpec, to tuning: inout XMBTuning) -> ApplyOutcome {
        switch spec.control {
        case .slider(let kp, let range, _, _):
            guard let parsed = parseDouble(raw), parsed.isFinite else { return .invalid }
            let number = snappedToFileGrid(parsed, reference: XMBTuning.defaults[keyPath: kp])
            let clamped = min(max(number, range.lowerBound), range.upperBound)
            tuning[keyPath: kp] = clamped
            return clamped == number ? .applied : .clamped
        case .toggle(let kp):
            guard let flag = parseBool(raw) else { return .invalid }
            tuning[keyPath: kp] = flag
            return .applied
        case .color(let kp):
            guard let color = parseColor(raw) else { return .invalid }
            // `#RRGGBB` rounds to 1/255: snap the PS3 default back to its exact value (e.g. black tint 0.75/0.81/1.0)
            let reference = XMBTuning.defaults[keyPath: kp]
            tuning[keyPath: kp] = color.hexString == reference.hexString ? reference : color.clamped
            return .applied
        case .choice(let kp, let options):
            guard let value = parseChoice(raw, options: options) else { return .invalid }
            tuning[keyPath: kp] = value
            return .applied
        }
    }

    static func collectUnknownKeys(in root: [String: Any], report: inout XMBConfigImportReport) {
        let knownSections = Set(sectionOrder)
        for (key, value) in root {
            if metadataKeys.contains(key) || key == themeSection {
                continue
            }
            if knownSections.contains(key) {
                guard let dict = value as? [String: Any] else {
                    report.unknownKeys.append(key)
                    continue
                }
                for sub in dict.keys {
                    let flatKey = "\(key).\(sub)"
                    if XMBTuning.spec(forKey: flatKey) == nil && !retiredKeys.contains(flatKey) {
                        report.unknownKeys.append(flatKey)
                    }
                }
                continue
            }
            if XMBTuning.spec(forKey: key) != nil || retiredKeys.contains(key) {
                continue // flat "section.key" entry
            }
            report.unknownKeys.append(key)
        }
    }

    static func decodeTheme(_ dict: [String: Any], report: inout XMBConfigImportReport) -> XMBThemeSnapshot {
        var theme = XMBThemeSnapshot.standard

        if let raw = dict["colorMode"], !(raw is NSNull) {
            if let text = raw as? String, let mode = XMBColorMode(rawValue: text) {
                theme.colorMode = mode
            } else {
                report.invalidKeys.append("theme.colorMode")
            }
        }
        if let raw = dict["month"], !(raw is NSNull) {
            if let value = parseDouble(raw), value.isFinite {
                let bounded = min(max(value, -100.0), 100.0)
                let month = Int(bounded.rounded())
                if (1...12).contains(month) {
                    theme.month = month
                } else {
                    theme.month = min(max(month, 1), 12)
                    report.clampedKeys.append("theme.month")
                }
            } else {
                report.invalidKeys.append("theme.month")
            }
        }
        if let raw = dict["timeOfDay"], !(raw is NSNull) {
            if let text = raw as? String, let tod = XMBTimeOfDayChoice(rawValue: text) {
                theme.timeOfDay = tod
            } else {
                report.invalidKeys.append("theme.timeOfDay")
            }
        }
        if let raw = dict["preset"], !(raw is NSNull) {
            if let text = raw as? String, XMBSettings.availablePresets.contains(where: { $0.id == text }) {
                theme.presetName = text
            } else {
                report.invalidKeys.append("theme.preset")
            }
        }
        if let raw = dict["customColor"], !(raw is NSNull) {
            if let color = parseColor(raw) {
                theme.customColor = color
            } else {
                report.invalidKeys.append("theme.customColor")
            }
        }
        for key in dict.keys where !themeKeys.contains(key) {
            report.unknownKeys.append("theme.\(key)")
        }
        return theme
    }

    // MARK: Tolerant Value Parsers

    static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    static func parseDouble(_ raw: Any) -> Double? {
        if let number = raw as? NSNumber {
            if isBoolean(number) {
                return nil
            }
            return number.doubleValue
        }
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = trimmed.replacingOccurrences(of: ",", with: ".")
            return Double(normalized)
        }
        return nil
    }

    /// Files store at most 4 decimals, but decimal → binary conversion (e.g. `NSDecimalNumber.doubleValue` behind
    /// `JSONSerialization`) may land 1 ulp off. Snap onto the exact 4-decimal grid (so `0.035` equals the Swift
    /// literal `0.035`) and onto the PS3 default when the file holds the default rounded to 4 decimals —
    /// the reference look then survives export → import bit-identically.
    static func snappedToFileGrid(_ value: Double, reference: Double) -> Double {
        if abs(value - reference) < 0.5e-4 {
            return reference
        }
        guard abs(value) < 1.0e9 else { return value }
        let grid = (value * 10_000.0).rounded() / 10_000.0
        return abs(grid - value) <= 1.0e-9 * max(1.0, abs(value)) ? grid : value
    }

    static func parseBool(_ raw: Any) -> Bool? {
        if let number = raw as? NSNumber {
            return number.doubleValue != 0.0
        }
        if let text = raw as? String {
            let key = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch key {
            case "true", "yes", "on", "1", "да", "вкл":
                return true
            case "false", "no", "off", "0", "нет", "выкл":
                return false
            default:
                return nil
            }
        }
        return nil
    }

    static func parseColor(_ raw: Any) -> XMBColorRGB? {
        if let text = raw as? String {
            return XMBColorRGB(hexString: text)
        }
        if let array = raw as? [Any] {
            guard array.count >= 3 else { return nil }
            var comps: [Double] = []
            for item in array.prefix(3) {
                guard let value = parseDouble(item), value.isFinite else { return nil }
                comps.append(value)
            }
            return makeColor(comps[0], comps[1], comps[2])
        }
        if let dict = raw as? [String: Any] {
            guard let rRaw = dict["r"], let gRaw = dict["g"], let bRaw = dict["b"],
                  let r = parseDouble(rRaw), let g = parseDouble(gRaw), let b = parseDouble(bRaw),
                  r.isFinite, g.isFinite, b.isFinite else {
                return nil
            }
            return makeColor(r, g, b)
        }
        return nil
    }

    /// Accepts both `0...1` and `0...255` component scales.
    static func makeColor(_ r: Double, _ g: Double, _ b: Double) -> XMBColorRGB {
        let peak = max(r, max(g, b))
        let scale: Double = peak > 1.0 ? (1.0 / 255.0) : 1.0
        return XMBColorRGB(r: r * scale, g: g * scale, b: b * scale).clamped
    }

    static func parseChoice(_ raw: Any, options: [XMBTuningChoice]) -> Int? {
        if let number = raw as? NSNumber {
            if isBoolean(number) {
                return nil
            }
            let value = number.intValue
            return options.contains(where: { $0.value == value }) ? value : nil
        }
        if let text = raw as? String {
            let key = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let option = options.first(where: { $0.id.lowercased() == key || $0.title.lowercased() == key }) {
                return option.value
            }
            if let value = Int(key), options.contains(where: { $0.value == value }) {
                return value
            }
        }
        return nil
    }
}
