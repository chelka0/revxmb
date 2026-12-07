import AppKit
import Combine
import Foundation
import ServiceManagement
import simd

public enum XMBColorMode: String, CaseIterable, Identifiable {
    case ps3Auto = "ps3_auto"           // Sync with real macOS date & time of day (12 months + day/night/yoake/higure)
    case wallpaper = "wallpaper"        // One of the 24 original backgrounds (`month` + `timeOfDay` day / night), as is
    case fixedMonth = "fixed_month"     // Specific PS3 month (1...12) + chosen time of day
    case originalPreset = "preset"      // Raw PS3 override preset (day, night, yoake, higure, music_1, welcome_1, black, bright...)
    case customColor = "custom_color"   // User custom color with PS3 shading

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ps3Auto: return "Авто по дате и времени (PS3)"
        case .wallpaper: return "Оригинальные обои PS3 (24 варианта)"
        case .fixedMonth: return "Выбрать месяц и время суток"
        case .originalPreset: return "Оригинальные пресеты lines.qrc"
        case .customColor: return "Свой цвет"
        }
    }
}

public enum XMBTimeOfDayChoice: String, CaseIterable, Identifiable {
    case auto = "auto"
    case yoake = "yoake"   // Dawn (05:00)
    case day = "day"       // Noon (13:00)
    case higure = "higure" // Dusk (19:00)
    case night = "night"   // Midnight (00:30)

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .auto: return "По системному времени"
        case .yoake: return "Рассвет (Yoake)"
        case .day: return "День (Day)"
        case .higure: return "Закат (Higure)"
        case .night: return "Ночь (Night)"
        }
    }
}

public final class XMBSettings: ObservableObject {
    public static let shared = XMBSettings()

    private let defaults = UserDefaults.standard

    @Published public var isPaused: Bool {
        didSet { defaults.set(isPaused, forKey: "isPaused") }
    }

    @Published public var colorMode: XMBColorMode {
        didSet { defaults.set(colorMode.rawValue, forKey: "colorMode") }
    }

    /// 1...12 (PS3 monthly color table)
    @Published public var selectedMonth: Int {
        didSet { defaults.set(selectedMonth, forKey: "selectedMonth") }
    }

    @Published public var timeOfDayChoice: XMBTimeOfDayChoice {
        didSet { defaults.set(timeOfDayChoice.rawValue, forKey: "timeOfDayChoice") }
    }

    /// Name from `override/<name>` in `lines.qrc.ori`
    @Published public var selectedPresetName: String {
        didSet { defaults.set(selectedPresetName, forKey: "selectedPresetName") }
    }

    @Published public var customColorRed: Double {
        didSet { defaults.set(customColorRed, forKey: "customColorRed") }
    }
    @Published public var customColorGreen: Double {
        didSet { defaults.set(customColorGreen, forKey: "customColorGreen") }
    }
    @Published public var customColorBlue: Double {
        didSet { defaults.set(customColorBlue, forKey: "customColorBlue") }
    }

    /// Every fine-grained look parameter of the waves, sparkles, glow & background (configurator).
    /// Defaults = the bundled OG XMB look on the firmware-accurate wave; persisted (debounced) as an `*.osxmb` JSON
    /// document (a version-1 document from OSXMB 1.1 keeps its look; its old motion/shape multipliers are dropped).
    @Published public var tuning: XMBTuning {
        didSet { scheduleTuningSave() }
    }

    /// Display name of the current look (written into exported config files).
    @Published public var tuningName: String {
        didSet { defaults.set(tuningName, forKey: Self.tuningNameKey) }
    }

    /// Whether config export/import also carries the background theme (color mode, month, preset, custom color).
    @Published public var includeThemeInConfig: Bool {
        didSet { defaults.set(includeThemeInConfig, forKey: "includeThemeInConfig") }
    }

    /// Temporary A/B comparison against the reference PS3 look (configurator, not persisted).
    @Published public var isComparingToReference: Bool = false

    /// Random wave tempo drift (§3.10): every 2–5 min the waves speed up / slow down slightly for 5 s. An app setting,
    /// not a configurator parameter — a new `XMBTuning` key would break the byte-identical `configs/OG XMB.osxmb`.
    @Published public var waveDriftEnabled: Bool {
        didSet { defaults.set(waveDriftEnabled, forKey: "waveDriftEnabled") }
    }

    /// Strength of the drift in percent of the maximum (0…30; 15 = the shipped 5–15 %).
    @Published public var waveDriftStrengthPercent: Double {
        didSet { defaults.set(waveDriftStrengthPercent, forKey: "waveDriftStrengthPercent") }
    }

    @Published public var targetFPS: Int {
        didSet { defaults.set(targetFPS, forKey: "targetFPS") }
    }

    @Published public var pauseOnBatteryPowerSave: Bool {
        didSet { defaults.set(pauseOnBatteryPowerSave, forKey: "pauseOnBatteryPowerSave") }
    }

    @Published public var launchAtLogin: Bool {
        didSet {
            defaults.set(launchAtLogin, forKey: "launchAtLogin")
            updateLaunchAtLogin(launchAtLogin)
        }
    }

    public static let monthNamesRU: [String] = [
        "01 — Январь (Серебристо-белый)",
        "02 — Февраль (Солнечно-желтый)",
        "03 — Март (Весенний лайм)",
        "04 — Апрель (Сакура розовый)",
        "05 — Май (Изумрудно-зеленый)",
        "06 — Июнь (Лавандово-сиреневый)",
        "07 — Июль (Бирюзовый циан)",
        "08 — Август (Глубокий синий)",
        "09 — Сентябрь (Пурпурно-фиолетовый)",
        "10 — Октябрь (Янтарно-золотой)",
        "11 — Ноябрь (Бронзово-охровый)",
        "12 — Декабрь (Алый рубин)"
    ]

    public static let availablePresets: [(id: String, label: String)] = [
        ("day", "Day — Дневной классический"),
        ("night", "Night — Ночной глубокий"),
        ("yoake", "Yoake — Утренний рассвет"),
        ("higure", "Higure — Вечерний закат"),
        ("music_1", "Music — Музыкальный плеер PS3"),
        ("welcome_1", "Welcome — Первый запуск PS3"),
        ("coldboot1", "Coldboot 1 — Загрузка системы"),
        ("coldboot2", "Coldboot 2 — Вход в XMB"),
        ("bright", "Bright — Яркий глянцевый"),
        ("black", "Black — Черный фон (синеватые волны PS3)")
    ]

    private init() {
        let d = UserDefaults.standard
        d.register(defaults: [
            "isPaused": false,
            // Default theme = the bundled OG XMB config's (`theme`: PS3 `yoake` preset)
            "colorMode": XMBColorMode.originalPreset.rawValue,
            "selectedMonth": 4,
            "timeOfDayChoice": XMBTimeOfDayChoice.day.rawValue,
            "selectedPresetName": "yoake",
            "customColorRed": 0.12,
            "customColorGreen": 0.36,
            "customColorBlue": 0.78,
            "includeThemeInConfig": true,
            "waveDriftEnabled": true,
            "waveDriftStrengthPercent": XMBWaveDrift.defaultSettingPercent,
            "targetFPS": 60,
            "pauseOnBatteryPowerSave": true,
            "launchAtLogin": false
        ])

        self.isPaused = d.bool(forKey: "isPaused")
        self.colorMode = XMBColorMode(rawValue: d.string(forKey: "colorMode") ?? "") ?? .originalPreset
        self.selectedMonth = max(1, min(12, d.integer(forKey: "selectedMonth")))
        self.timeOfDayChoice = XMBTimeOfDayChoice(rawValue: d.string(forKey: "timeOfDayChoice") ?? "") ?? .day
        self.selectedPresetName = d.string(forKey: "selectedPresetName") ?? "yoake"
        self.customColorRed = d.double(forKey: "customColorRed")
        self.customColorGreen = d.double(forKey: "customColorGreen")
        self.customColorBlue = d.double(forKey: "customColorBlue")
        self.tuning = XMBSettings.loadPersistedTuning(from: d)
        self.tuningName = d.string(forKey: Self.tuningNameKey) ?? "OG XMB"
        self.includeThemeInConfig = d.bool(forKey: "includeThemeInConfig")
        self.waveDriftEnabled = d.bool(forKey: "waveDriftEnabled")
        self.waveDriftStrengthPercent = min(
            max(d.double(forKey: "waveDriftStrengthPercent"), XMBWaveDrift.settingPercentRange.lowerBound),
            XMBWaveDrift.settingPercentRange.upperBound
        )
        self.targetFPS = [30, 60, 120].contains(d.integer(forKey: "targetFPS")) ? d.integer(forKey: "targetFPS") : 60
        self.pauseOnBatteryPowerSave = d.bool(forKey: "pauseOnBatteryPowerSave")
        self.launchAtLogin = d.bool(forKey: "launchAtLogin")
    }

    /// Scale on the drift deviation: 0 when the setting is off, 1.0 at the default 15 %, up to 2.0 at 30 % (§3.10).
    public var waveDriftStrengthScale: Float {
        waveDriftEnabled ? XMBWaveDrift.strengthScale(percent: waveDriftStrengthPercent) : 0.0
    }

    public var customColorSIMD: SIMD3<Float> {
        SIMD3<Float>(Float(customColorRed), Float(customColorGreen), Float(customColorBlue))
    }

    // MARK: - Configurator Look (tuning) Persistence

    private static let tuningDefaultsKey = "visualTuning.v1"
    private static let tuningNameKey = "visualTuningName"
    private var tuningSaveWorkItem: DispatchWorkItem?

    /// Look actually rendered right now (the PS3 reference while the configurator A/B comparison is held).
    public var effectiveTuning: XMBTuning {
        isComparingToReference ? XMBTuning.defaults : tuning
    }

    /// Current background theme as stored in config files.
    public var themeSnapshot: XMBThemeSnapshot {
        XMBThemeSnapshot(
            colorMode: colorMode,
            month: selectedMonth,
            timeOfDay: timeOfDayChoice,
            presetName: selectedPresetName,
            customColor: XMBColorRGB(r: customColorRed, g: customColorGreen, b: customColorBlue)
        )
    }

    /// Original wallpaper of the `wallpaper` color mode: `selectedMonth` + day / night (`timeOfDayChoice == .night`).
    public var selectedWallpaper: XMBWallpaper {
        XMBWallpaper(month: selectedMonth, isNight: timeOfDayChoice == .night)
    }

    /// Shows one of the 24 original wallpapers (switches to the `wallpaper` color mode).
    public func selectWallpaper(_ wallpaper: XMBWallpaper) {
        selectedMonth = wallpaper.month
        timeOfDayChoice = wallpaper.isNight ? .night : .day
        colorMode = .wallpaper
    }

    public func applyTheme(_ theme: XMBThemeSnapshot) {
        colorMode = theme.colorMode
        selectedMonth = max(1, min(12, theme.month))
        timeOfDayChoice = theme.timeOfDay
        selectedPresetName = theme.presetName
        let color = theme.customColor.clamped
        customColorRed = color.r
        customColorGreen = color.g
        customColorBlue = color.b
    }

    /// Config document of the current look (+ theme when `includeTheme`).
    public func makeConfigDocument(includeTheme: Bool) -> XMBConfigDocument {
        XMBConfigDocument(name: tuningName, tuning: tuning, theme: includeTheme ? themeSnapshot : nil)
    }

    private func scheduleTuningSave() {
        tuningSaveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.saveTuningNow()
        }
        tuningSaveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    /// Writes the look to `UserDefaults` immediately (also called on quit / configurator close).
    public func saveTuningNow() {
        tuningSaveWorkItem?.cancel()
        tuningSaveWorkItem = nil
        let document = XMBConfigDocument(name: tuningName, tuning: tuning, theme: nil)
        defaults.set(XMBConfigFile.encode(document), forKey: Self.tuningDefaultsKey)
    }

    private static func loadPersistedTuning(from d: UserDefaults) -> XMBTuning {
        if let data = d.data(forKey: tuningDefaultsKey),
           let decoded = try? XMBConfigFile.decode(data) {
            return decoded.0.tuning
        }

        // First launch with the configurator: migrate the former popover-only settings (pre-configurator builds).
        var t = XMBTuning()
        if d.object(forKey: "showParticles") != nil {
            t.particlesEnabled = d.bool(forKey: "showParticles")
        }
        if d.object(forKey: "particleDensity") != nil {
            // Old builds capped the active motes at 960 (= 100%), so higher legacy values looked like 100%.
            t.particleDensity = min(d.double(forKey: "particleDensity"), 1.0)
        }
        if d.object(forKey: "particleSizeMultiplier") != nil, d.double(forKey: "particleSizeMultiplier") > 0 {
            t.particleSize = d.double(forKey: "particleSizeMultiplier")
        }
        if d.object(forKey: "enableHDRGlare") != nil {
            t.hdrGlare = d.bool(forKey: "enableHDRGlare")
        }
        if d.object(forKey: "waveSpeedMultiplier") != nil, d.double(forKey: "waveSpeedMultiplier") > 0 {
            let legacySpeed = d.double(forKey: "waveSpeedMultiplier")
            t.waveSpeed = legacySpeed
            // Old builds also ran the sparkles at `max(waveSpeed, 0.25)`; keep that look after migration
            t.particleTimeScale = max(legacySpeed, 0.25)
        }
        if d.object(forKey: "brightnessMultiplier") != nil, d.double(forKey: "brightnessMultiplier") > 0 {
            t.exposure = d.double(forKey: "brightnessMultiplier")
        }
        if d.bool(forKey: "overrideFFDShader") {
            t.ffdMode = max(0, min(3, d.integer(forKey: "ffdShaderMode")))
        }
        t.sanitize()
        return t
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                // Ignore when running unbundled from command line (`swift run`)
            }
        }
    }
}
