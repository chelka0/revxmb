import AppKit
import Combine
import Foundation
import ServiceManagement
import simd

public enum XMBColorMode: String, CaseIterable, Identifiable {
    case ps3Auto = "ps3_auto"           // Sync with real macOS date & time of day (12 months + day/night/yoake/higure)
    case fixedMonth = "fixed_month"     // Specific PS3 month (1...12) + chosen time of day
    case originalPreset = "preset"      // Raw PS3 override preset (day, night, yoake, higure, music_1, welcome_1, black, bright...)
    case customColor = "custom_color"   // User custom color with PS3 shading

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ps3Auto: return "Авто по дате и времени (PS3)"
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

    /// PS3 FFD deformation shader index (`0...3` from `ffd_shader0..3.fpo`)
    @Published public var ffdShaderMode: Int {
        didSet { defaults.set(ffdShaderMode, forKey: "ffdShaderMode") }
    }

    /// -1 = use preset's FFD shader, 0..3 = override FFD shader
    @Published public var overrideFFDShader: Bool {
        didSet { defaults.set(overrideFFDShader, forKey: "overrideFFDShader") }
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

    @Published public var showParticles: Bool {
        didSet { defaults.set(showParticles, forKey: "showParticles") }
    }

    @Published public var particleDensity: Double {
        didSet { defaults.set(particleDensity, forKey: "particleDensity") }
    }

    @Published public var particleSizeMultiplier: Double {
        didSet { defaults.set(particleSizeMultiplier, forKey: "particleSizeMultiplier") }
    }

    @Published public var enableHDRGlare: Bool {
        didSet { defaults.set(enableHDRGlare, forKey: "enableHDRGlare") }
    }

    @Published public var waveSpeedMultiplier: Double {
        didSet { defaults.set(waveSpeedMultiplier, forKey: "waveSpeedMultiplier") }
    }

    @Published public var brightnessMultiplier: Double {
        didSet { defaults.set(brightnessMultiplier, forKey: "brightnessMultiplier") }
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
            "colorMode": XMBColorMode.ps3Auto.rawValue,
            "selectedMonth": Calendar.current.component(.month, from: Date()),
            "timeOfDayChoice": XMBTimeOfDayChoice.auto.rawValue,
            "selectedPresetName": "day",
            "ffdShaderMode": 1,
            "overrideFFDShader": false,
            "customColorRed": 0.12,
            "customColorGreen": 0.36,
            "customColorBlue": 0.78,
            "showParticles": true,
            "particleDensity": 1.0,
            "particleSizeMultiplier": 1.0,
            "enableHDRGlare": true,
            "waveSpeedMultiplier": 1.0,
            "brightnessMultiplier": 1.0,
            "targetFPS": 60,
            "pauseOnBatteryPowerSave": true,
            "launchAtLogin": false
        ])

        self.isPaused = d.bool(forKey: "isPaused")
        self.colorMode = XMBColorMode(rawValue: d.string(forKey: "colorMode") ?? "") ?? .ps3Auto
        self.selectedMonth = max(1, min(12, d.integer(forKey: "selectedMonth")))
        self.timeOfDayChoice = XMBTimeOfDayChoice(rawValue: d.string(forKey: "timeOfDayChoice") ?? "") ?? .auto
        self.selectedPresetName = d.string(forKey: "selectedPresetName") ?? "day"
        self.ffdShaderMode = max(0, min(3, d.integer(forKey: "ffdShaderMode")))
        self.overrideFFDShader = d.bool(forKey: "overrideFFDShader")
        self.customColorRed = d.double(forKey: "customColorRed")
        self.customColorGreen = d.double(forKey: "customColorGreen")
        self.customColorBlue = d.double(forKey: "customColorBlue")
        self.showParticles = d.bool(forKey: "showParticles")
        self.particleDensity = d.double(forKey: "particleDensity")
        self.particleSizeMultiplier = d.double(forKey: "particleSizeMultiplier") > 0 ? d.double(forKey: "particleSizeMultiplier") : 1.0
        self.enableHDRGlare = d.bool(forKey: "enableHDRGlare")
        self.waveSpeedMultiplier = d.double(forKey: "waveSpeedMultiplier")
        self.brightnessMultiplier = d.double(forKey: "brightnessMultiplier")
        self.targetFPS = [30, 60, 120].contains(d.integer(forKey: "targetFPS")) ? d.integer(forKey: "targetFPS") : 60
        self.pauseOnBatteryPowerSave = d.bool(forKey: "pauseOnBatteryPowerSave")
        self.launchAtLogin = d.bool(forKey: "launchAtLogin")
    }

    public var customColorSIMD: SIMD3<Float> {
        SIMD3<Float>(Float(customColorRed), Float(customColorGreen), Float(customColorBlue))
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
