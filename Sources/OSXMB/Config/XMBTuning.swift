import Foundation
import simd

// ============================================================================
// OSXMB Configurator — fine-grained visual tuning of the PS3 XMB waves & sparkles.
//
// `XMBTuning` holds every user-adjustable look parameter (all multipliers default to the
// reference PS3 look = 1.0). `XMBTuning.specs` is the single registry that drives:
//   - the auto-generated configurator UI (title, help, range, format, section),
//   - the `.osxmb` config file format (`"<section>.<key>"` -> JSON `{ "section": { "key": value } }`),
//   - reset-to-default & "modified" indicators.
// To add a parameter: add a stored property with its PS3 default below, register one spec line in
// the matching `*Specs` array, and consume the value in the renderer / shaders.
// ============================================================================

// MARK: - RGB color value used by the configurator (sRGB components in 0...1)

public struct XMBColorRGB: Equatable, Hashable {
    public var r: Double
    public var g: Double
    public var b: Double

    public init(r: Double, g: Double, b: Double) {
        self.r = r
        self.g = g
        self.b = b
    }

    public init?(hexString raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") {
            s.removeFirst()
        }
        if s.count == 3 {
            s = s.map { "\($0)\($0)" }.joined()
        }
        guard s.count == 6, let value = UInt32(s, radix: 16) else { return nil }
        self.r = Double((value >> 16) & 0xFF) / 255.0
        self.g = Double((value >> 8) & 0xFF) / 255.0
        self.b = Double(value & 0xFF) / 255.0
    }

    public var clamped: XMBColorRGB {
        XMBColorRGB(
            r: min(max(r, 0.0), 1.0),
            g: min(max(g, 0.0), 1.0),
            b: min(max(b, 0.0), 1.0)
        )
    }

    public var simdValue: SIMD3<Float> {
        SIMD3<Float>(Float(r), Float(g), Float(b))
    }

    public var hexString: String {
        let c = clamped
        let ri = UInt32((c.r * 255.0).rounded())
        let gi = UInt32((c.g * 255.0).rounded())
        let bi = UInt32((c.b * 255.0).rounded())
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }
}

// MARK: - Tuning Values

/// Every fine-grained look parameter of the configurator.
///
/// Defaults = the bundled **OG XMB** config (`configs/OG XMB.osxmb`), value for value: the user's calibration of the look
/// *and* of the wave (inertia 1.08, turbulence 0.58, folds 2.0). Never change a default without the config file — the
/// self-test (`--default-config`) and `scripts/gen_config_reference.py` check that both are identical.
/// `engineIdentity` («Движок 1:1») is the exact PS3 firmware: every multiplier at `1.0`, every offset at `0.0`.
public struct XMBTuning: Equatable {
    // Wave — motion
    public var waveSpeed: Double = 1.0
    public var ffdMode: Int = -1                 // -1 = as in PS3 preset, 0...3 = ffd_shader0..3.fpo
    public var clothInertia: Double = 1.08
    public var turbulence: Double = 0.58

    // Wave — shape & camera (one firmware sheet of 19 lines)
    public var amplitude: Double = 1.0
    public var foldDepth: Double = 2.0
    public var ribbonWidth: Double = 1.0
    public var offsetX: Double = 0.0
    public var offsetY: Double = 0.0
    public var zoom: Double = 1.0
    public var roll: Double = 0.0
    public var pitch: Double = 0.0

    // Wave — material & light
    public var waveIntensity: Double = 0.47
    public var rimGlow: Double = 1.17
    public var boundaryBrightness: Double = 0.63
    public var boundaryWidth: Double = 1.79
    public var depthFalloff: Double = 0.0
    public var gloss: Double = 3.0
    public var glossSharpness: Double = 0.3
    public var satinSheen: Double = 0.3
    public var bodyFill: Double = 7.75
    public var selvedge: Double = 2.81
    public var silkThreads: Double = 0.0
    public var threadDensity: Double = 0.25

    // Wave — edges, blur & halo
    public var edgeSoftness: Double = 3.0
    public var edgeAARadius: Double = 1.04
    public var edgeAAStrength: Double = 1.24
    public var waveBlur: Double = 0.0
    public var waveHalo: Double = 1.34
    public var waveHaloRadius: Double = 1.77

    // Wave — color
    public var waveColorMode: Int = 0            // 0 = adaptive PS3 tint, 1 = custom color
    public var waveColor: XMBColorRGB = XMBColorRGB(r: 0.55, g: 0.78, b: 1.0)
    public var waveColorStrength: Double = 1.0
    public var tintSaturation: Double = 1.0
    public var hueShift: Double = 0.0
    public var blackBgTint: XMBColorRGB = XMBColorRGB(r: 0.75, g: 0.81, b: 1.0)
    public var overlapCompression: Double = 1.0

    // Glow & HDR
    public var hdrGlare: Bool = true
    public var exposure: Double = 0.73
    public var glareLevel: Double = 1.45
    public var glareThreshold: Double = 1.38
    public var waveBloom: Double = 1.23
    public var waveBloomKnee: Double = 0.081
    public var bloomRadius: Double = 1.0
    public var chromaticSpread: Double = 1.0
    public var finalSmoothing: Double = 1.0
    public var dither: Double = 1.0

    // Sparkles — look
    public var particlesEnabled: Bool = true
    public var particleDensity: Double = 1.97
    public var particleSize: Double = 1.34
    public var particleBrightness: Double = 0.36
    public var glintStrength: Double = 0.92
    public var glintSharpness: Double = 0.61
    public var twinkleSpeed: Double = 0.19
    public var twinkleDepth: Double = 1.76
    public var particleGlow: Double = 0.83
    public var particleColorMode: Int = 0        // 0 = PS3 silver-pearl, 1 = follow waves, 2 = custom
    public var particleColor: XMBColorRGB = XMBColorRGB(r: 1.0, g: 0.86, b: 0.62)
    public var particleColorStrength: Double = 0.45
    public var iridescence: Double = 0.43
    public var pointSoftness: Double = 1.0
    public var bokehAmount: Double = 1.0
    public var bigParticleShare: Double = 1.0

    // Sparkles — motion
    public var particleTimeScale: Double = 0.32
    public var particleLifetime: Double = 0.69
    public var spinSpeed: Double = 2.16
    public var emitSpeed: Double = 0.68
    public var emitCone: Double = 1.0
    public var spawnSpread: Double = 3.85
    public var fallingShare: Double = 0.25
    public var brownian: Double = 0.89
    public var flowCurrent: Double = 1.0
    public var gravity: Double = 1.0
    public var airDrag: Double = 1.71

    // Background
    public var backgroundBrightness: Double = 0.7
    public var backgroundSaturation: Double = 0.66

    public init() {}
}

// MARK: - Registry Metadata

public enum XMBTuningGroup: String, CaseIterable, Identifiable {
    case waveMotion
    case waveShape
    case waveMaterial
    case waveEdges
    case waveColor
    case particlesLook
    case particlesMotion
    case glow
    case background

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .waveMotion: return "Движение волны"
        case .waveShape: return "Форма и положение"
        case .waveMaterial: return "Материал и блеск"
        case .waveEdges: return "Края и размытие"
        case .waveColor: return "Цвет волн"
        case .particlesLook: return "Блестки: вид"
        case .particlesMotion: return "Блестки: движение"
        case .glow: return "Свечение и HDR"
        case .background: return "Фон и тема"
        }
    }

    public var subtitle: String {
        switch self {
        case .waveMotion:
            return "Темп анимации, формула деформации FFD из lines.qrc, инерция и турбулентность шёлковой ткани."
        case .waveShape:
            return "Амплитуда изгибов, складки, ширина ленты, количество слоёв, положение, масштаб и наклон волны."
        case .waveMaterial:
            return "Сияние кромки, светящиеся границы складок, глянец, атласный отлив, плотность ткани и шёлковые нити."
        case .waveEdges:
            return "Мягкость силуэта, касательное сглаживание контуров, вуаль размытия и ореол вокруг гребней."
        case .waveColor:
            return "Подкраска под оттенок фона как в PS3 или свой цвет, насыщенность, сдвиг оттенка и цвет на чёрном фоне."
        case .particlesLook:
            return "Количество, размер, яркость, алмазные вспышки граней, мерцание, цвет, радужность и боке блесток."
        case .particlesMotion:
            return "Темп, время жизни, вращение граней, выброс с поверхности волны, дрейф, течение, гравитация и сопротивление."
        case .glow:
            return "HDR Glare, экспозиция, bloom от света волн, радиус и хроматическая дисперсия свечения, финальная обработка."
        case .background:
            return "Режим цвета фона PS3 (месяцы, время суток, пресеты, свой цвет), яркость и насыщенность неба."
        }
    }

    public var symbol: String {
        switch self {
        case .waveMotion: return "wind"
        case .waveShape: return "water.waves"
        case .waveMaterial: return "drop"
        case .waveEdges: return "circle.dashed"
        case .waveColor: return "paintpalette"
        case .particlesLook: return "sparkles"
        case .particlesMotion: return "tornado"
        case .glow: return "sun.max"
        case .background: return "photo"
        }
    }

    /// Sidebar block the group belongs to.
    public var category: String {
        switch self {
        case .waveMotion, .waveShape, .waveMaterial, .waveEdges, .waveColor:
            return "Волна"
        case .particlesLook, .particlesMotion:
            return "Блестки"
        case .glow, .background:
            return "Сцена"
        }
    }
}

public enum XMBValueFormat: Equatable {
    case multiplier
    case percent
    case degrees
    case decimal(Int)
    case signed(Int)

    public func string(_ value: Double) -> String {
        switch self {
        case .multiplier:
            return String(format: "%.2f×", value)
        case .percent:
            return String(format: "%.0f%%", value * 100.0)
        case .degrees:
            return String(format: "%.1f°", value)
        case .decimal(let digits):
            return String(format: "%.\(digits)f", value)
        case .signed(let digits):
            return String(format: "%+.\(digits)f", value)
        }
    }

    /// Scale between the stored value and the number shown / typed in the numeric field.
    public var displayScale: Double {
        switch self {
        case .percent: return 100.0
        default: return 1.0
        }
    }

    public var fractionDigits: Int {
        switch self {
        case .multiplier: return 2
        case .percent: return 0
        case .degrees: return 1
        case .decimal(let digits): return digits
        case .signed(let digits): return digits
        }
    }

    public var unitSuffix: String {
        switch self {
        case .multiplier: return "×"
        case .percent: return "%"
        case .degrees: return "°"
        case .decimal, .signed: return ""
        }
    }
}

public struct XMBTuningChoice: Hashable {
    public let value: Int
    public let id: String
    public let title: String

    public init(_ value: Int, _ id: String, _ title: String) {
        self.value = value
        self.id = id
        self.title = title
    }
}

public struct XMBTuningSpec: Identifiable {
    public enum Control {
        case slider(WritableKeyPath<XMBTuning, Double>, range: ClosedRange<Double>, step: Double, format: XMBValueFormat)
        case toggle(WritableKeyPath<XMBTuning, Bool>)
        case color(WritableKeyPath<XMBTuning, XMBColorRGB>)
        case choice(WritableKeyPath<XMBTuning, Int>, options: [XMBTuningChoice])
    }

    /// `"<file section>.<file key>"`, e.g. `"waveShape.amplitude"`
    public let key: String
    public let group: XMBTuningGroup
    /// Sub-heading inside the configurator pane
    public let section: String
    public let title: String
    public let help: String
    public let control: Control

    public var id: String { key }

    public var fileSection: String {
        guard let dot = key.firstIndex(of: ".") else { return key }
        return String(key[key.startIndex..<dot])
    }

    public var fileKey: String {
        guard let dot = key.firstIndex(of: ".") else { return key }
        return String(key[key.index(after: dot)...])
    }

    public func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return true }
        if title.localizedCaseInsensitiveContains(q) { return true }
        if help.localizedCaseInsensitiveContains(q) { return true }
        if section.localizedCaseInsensitiveContains(q) { return true }
        return key.localizedCaseInsensitiveContains(q)
    }
}

// MARK: - Defaults, Reset, Sanitizing

extension XMBTuning {
    public static let defaults = XMBTuning()

    public func isDefault(_ spec: XMBTuningSpec) -> Bool {
        let d = XMBTuning.defaults
        switch spec.control {
        case .slider(let kp, _, let step, _):
            let tolerance: Double = max(step * 0.5, 1e-9)
            return abs(self[keyPath: kp] - d[keyPath: kp]) < tolerance
        case .toggle(let kp):
            return self[keyPath: kp] == d[keyPath: kp]
        case .color(let kp):
            return self[keyPath: kp].hexString == d[keyPath: kp].hexString
        case .choice(let kp, _):
            return self[keyPath: kp] == d[keyPath: kp]
        }
    }

    public mutating func reset(_ spec: XMBTuningSpec) {
        let d = XMBTuning.defaults
        switch spec.control {
        case .slider(let kp, _, _, _):
            self[keyPath: kp] = d[keyPath: kp]
        case .toggle(let kp):
            self[keyPath: kp] = d[keyPath: kp]
        case .color(let kp):
            self[keyPath: kp] = d[keyPath: kp]
        case .choice(let kp, _):
            self[keyPath: kp] = d[keyPath: kp]
        }
    }

    public mutating func reset(group: XMBTuningGroup) {
        for spec in XMBTuning.specs where spec.group == group {
            reset(spec)
        }
    }

    public func modifiedCount(in group: XMBTuningGroup? = nil) -> Int {
        var count = 0
        for spec in XMBTuning.specs {
            if let g = group, spec.group != g { continue }
            if !isDefault(spec) { count += 1 }
        }
        return count
    }

    /// Clamps every numeric value into its registered range, repairs non-finite numbers and invalid choices.
    public mutating func sanitize() {
        let d = XMBTuning.defaults
        for spec in XMBTuning.specs {
            switch spec.control {
            case .slider(let kp, let range, _, _):
                var v = self[keyPath: kp]
                if !v.isFinite { v = d[keyPath: kp] }
                self[keyPath: kp] = min(max(v, range.lowerBound), range.upperBound)
            case .toggle:
                break
            case .color(let kp):
                self[keyPath: kp] = self[keyPath: kp].clamped
            case .choice(let kp, let options):
                let current = self[keyPath: kp]
                if !options.contains(where: { $0.value == current }) {
                    self[keyPath: kp] = d[keyPath: kp]
                }
            }
        }
    }

    public static func spec(forKey key: String) -> XMBTuningSpec? {
        specs.first(where: { $0.key == key })
    }
}

// MARK: - Spec Registry

extension XMBTuning {
    private static func num(
        _ key: String,
        _ kp: WritableKeyPath<XMBTuning, Double>,
        _ group: XMBTuningGroup,
        _ section: String,
        _ title: String,
        _ help: String,
        _ range: ClosedRange<Double>,
        step: Double = 0.01,
        format: XMBValueFormat = .multiplier
    ) -> XMBTuningSpec {
        XMBTuningSpec(
            key: key,
            group: group,
            section: section,
            title: title,
            help: help,
            control: .slider(kp, range: range, step: step, format: format)
        )
    }

    private static func flag(
        _ key: String,
        _ kp: WritableKeyPath<XMBTuning, Bool>,
        _ group: XMBTuningGroup,
        _ section: String,
        _ title: String,
        _ help: String
    ) -> XMBTuningSpec {
        XMBTuningSpec(key: key, group: group, section: section, title: title, help: help, control: .toggle(kp))
    }

    private static func color(
        _ key: String,
        _ kp: WritableKeyPath<XMBTuning, XMBColorRGB>,
        _ group: XMBTuningGroup,
        _ section: String,
        _ title: String,
        _ help: String
    ) -> XMBTuningSpec {
        XMBTuningSpec(key: key, group: group, section: section, title: title, help: help, control: .color(kp))
    }

    private static func pick(
        _ key: String,
        _ kp: WritableKeyPath<XMBTuning, Int>,
        _ group: XMBTuningGroup,
        _ section: String,
        _ title: String,
        _ help: String,
        _ options: [XMBTuningChoice]
    ) -> XMBTuningSpec {
        XMBTuningSpec(key: key, group: group, section: section, title: title, help: help, control: .choice(kp, options: options))
    }

    private static let waveMotionSpecs: [XMBTuningSpec] = [
        num("waveMotion.speed", \.waveSpeed, .waveMotion, "Темп",
            "Скорость волн", "Темп часов прошивки: шаги ткани (60 в секунду) и время решётки FFD. 1.00× — точный темп PS3.",
            0.1...3.0),
        pick("waveMotion.ffdMode", \.ffdMode, .waveMotion, "Темп",
             "Решётка деформации (FFD)", "Программа ffd_shader из lines.qrc, которая двигает решётку 11×7×7. Все сцены PS3 используют FFD 1; FFD 0, 2 и 3 расшифрованы из микрокода как альтернативы.",
             [
                XMBTuningChoice(-1, "preset", "Как в пресете PS3 (FFD 1)"),
                XMBTuningChoice(0, "ffd0", "FFD 0 — рябь и наклон по ширине"),
                XMBTuningChoice(1, "ffd1", "FFD 1 — классическая волна XMB"),
                XMBTuningChoice(2, "ffd2", "FFD 2 — только бегущая волна"),
                XMBTuningChoice(3, "ffd3", "FFD 3 — крупные складки по ширине")
             ]),
        num("waveMotion.inertia", \.clothInertia, .waveMotion, "Ткань",
            "Инерция ткани", "Масса точек ткани (делит пружины, шум и натяжение): больше — тяжёлый шёлк движется медленнее и плавнее при той же форме. 1.00× — как в PS3.",
            0.4...2.5),
        num("waveMotion.turbulence", \.turbulence, .waveMotion, "Ткань",
            "Турбулентность", "Сила случайных толчков точек ткани (PERTURBATION из LINE1.mnu). 0 — без шума, 1.00× — как в PS3.",
            0.0...3.0)
    ]

    private static let waveShapeSpecs: [XMBTuningSpec] = [
        num("waveShape.amplitude", \.amplitude, .waveShape, "Форма",
            "Амплитуда волн", "Высота бегущей волны решётки FFD: вертикальные изгибы и покачивание ленты. 1.00× — как в PS3.",
            0.0...2.5),
        num("waveShape.folds", \.foldDepth, .waveShape, "Форма",
            "Глубина складок", "Размах закреплённого края ленты (END Y/Z): насколько сильно 19 линий закручиваются и складываются. 1.00× — как в PS3.",
            0.0...2.0),
        num("waveShape.width", \.ribbonWidth, .waveShape, "Форма",
            "Ширина ленты", "Разброс 19 линий ленты по высоте и глубине. 1.00× — как в PS3.",
            0.4...2.0),
        num("waveShape.offsetX", \.offsetX, .waveShape, "Положение и камера",
            "Сдвиг по горизонтали", "Смещает волну влево (−) или вправо (+).",
            -3.0...3.0, format: .signed(2)),
        num("waveShape.offsetY", \.offsetY, .waveShape, "Положение и камера",
            "Сдвиг по вертикали", "Смещает волну вниз (−) или вверх (+).",
            -2.0...2.0, format: .signed(2)),
        num("waveShape.zoom", \.zoom, .waveShape, "Положение и камера",
            "Масштаб (зум)", "Приближение камеры: больше — волна и блестки крупнее. 1.00× — камера PS3 (53°).",
            0.6...2.0),
        num("waveShape.roll", \.roll, .waveShape, "Положение и камера",
            "Поворот", "Поворачивает волну в плоскости экрана вокруг его центра.",
            -45.0...45.0, step: 0.5, format: .degrees),
        num("waveShape.pitch", \.pitch, .waveShape, "Положение и камера",
            "Наклон к зрителю", "Наклоняет плоскость волны к камере или от неё.",
            -25.0...25.0, step: 0.5, format: .degrees)
    ]

    private static let waveMaterialSpecs: [XMBTuningSpec] = [
        num("waveMaterial.intensity", \.waveIntensity, .waveMaterial, "Свет",
            "Общая яркость волны", "Множитель всей световой энергии волны.",
            0.0...3.0),
        num("waveMaterial.rim", \.rimGlow, .waveMaterial, "Свет",
            "Сияние кромки (Fresnel)", "Мягкая шёлковая вуаль, которая светится под скользящим углом.",
            0.0...3.0),
        num("waveMaterial.boundary", \.boundaryBrightness, .waveMaterial, "Свет",
            "Яркость границ складок", "Светящиеся линии на сгибах и краях волны — фирменные «границы волн» PS3.",
            0.0...3.0),
        num("waveMaterial.boundaryWidth", \.boundaryWidth, .waveMaterial, "Свет",
            "Толщина границ", "Ширина светящихся линий на сгибах.",
            0.3...3.0),
        num("waveMaterial.depthFalloff", \.depthFalloff, .waveMaterial, "Свет",
            "Затухание с глубиной", "Насколько дальние участки волны темнее ближних.",
            0.0...2.5),
        num("waveMaterial.gloss", \.gloss, .waveMaterial, "Глянец и ткань",
            "Глянец", "Сила зеркальных бликов на гребнях.",
            0.0...3.0),
        num("waveMaterial.glossSharpness", \.glossSharpness, .waveMaterial, "Глянец и ткань",
            "Резкость бликов", "Больше — блики уже и острее, меньше — шире и мягче.",
            0.3...3.0),
        num("waveMaterial.sheen", \.satinSheen, .waveMaterial, "Глянец и ткань",
            "Атласный отлив", "Широкое мягкое свечение возле сгибов ткани.",
            0.0...3.0),
        num("waveMaterial.fill", \.bodyFill, .waveMaterial, "Глянец и ткань",
            "Плотность ткани", "Заливка тела волны: 1× — прозрачная вуаль PS3, больше — плотнее и матовее, 0 — только контуры.",
            0.0...10.0, step: 0.05),
        num("waveMaterial.selvedge", \.selvedge, .waveMaterial, "Глянец и ткань",
            "Кромка ленты", "Подсветка верхнего и нижнего края шёлковой ленты.",
            0.0...3.0),
        num("waveMaterial.threads", \.silkThreads, .waveMaterial, "Глянец и ткань",
            "Шёлковые нити", "Заметность продольных микроволокон (408 нитей freslutstripes).",
            0.0...2.5),
        num("waveMaterial.threadDensity", \.threadDensity, .waveMaterial, "Глянец и ткань",
            "Плотность нитей", "Количество нитей поперёк ленты.",
            0.25...3.0)
    ]

    private static let waveEdgesSpecs: [XMBTuningSpec] = [
        num("waveEdges.softness", \.edgeSoftness, .waveEdges, "Силуэт",
            "Мягкость силуэта", "Ширина растушёвки на краях волны. Меньше — резче край.",
            0.25...3.0),
        num("waveEdges.aaRadius", \.edgeAARadius, .waveEdges, "Силуэт",
            "Радиус сглаживания", "Радиус касательного сглаживания контуров вдоль изгиба волны.",
            0.25...2.5),
        num("waveEdges.aaStrength", \.edgeAAStrength, .waveEdges, "Силуэт",
            "Сила сглаживания", "Насколько сильно сглаживаются контуры волны.",
            0.0...1.5),
        num("waveEdges.blur", \.waveBlur, .waveEdges, "Размытие и ореол",
            "Размытие волн", "Мягкая вуаль размытия поверх волны (1× ≈ 12% внутри и 20% на контурах).",
            0.0...3.0),
        num("waveEdges.halo", \.waveHalo, .waveEdges, "Размытие и ореол",
            "Ореол вокруг волн", "Лёгкое свечение вокруг ярких гребней прямо в слое волны.",
            0.0...4.0),
        num("waveEdges.haloRadius", \.waveHaloRadius, .waveEdges, "Размытие и ореол",
            "Радиус ореола", "Ширина ореола вокруг гребней.",
            0.5...2.5)
    ]

    private static let waveColorSpecs: [XMBTuningSpec] = [
        pick("waveColor.mode", \.waveColorMode, .waveColor, "Режим",
             "Цвет волн", "«Под фон» — пастельная подкраска под оттенок неба, как в PS3. «Свой цвет» — выбранный оттенок.",
             [
                XMBTuningChoice(0, "adaptive", "Под фон (PS3)"),
                XMBTuningChoice(1, "custom", "Свой цвет")
             ]),
        color("waveColor.color", \.waveColor, .waveColor, "Режим",
              "Свой цвет волн", "Оттенок и насыщенность для режима «Свой цвет» (яркость задаёт «Общая яркость волны»)."),
        num("waveColor.strength", \.waveColorStrength, .waveColor, "Режим",
            "Сила своего цвета", "Смешивание своего цвета с подкраской под фон.",
            0.0...1.0, format: .percent),
        num("waveColor.saturation", \.tintSaturation, .waveColor, "Оттенок",
            "Насыщенность подкраски", "1× — средне-пастельный оттенок фона (красный фон → розоватые волны). Больше — насыщеннее.",
            0.0...2.2),
        num("waveColor.hueShift", \.hueShift, .waveColor, "Оттенок",
            "Сдвиг оттенка", "Поворот цветового тона волн по цветовому кругу.",
            -180.0...180.0, step: 1.0, format: .degrees),
        color("waveColor.blackTint", \.blackBgTint, .waveColor, "Оттенок",
              "Цвет на чёрном фоне", "Оттенок волн на полностью чёрном фоне (в оригинале PS3 — стально-синеватый)."),
        num("waveColor.overlap", \.overlapCompression, .waveColor, "Оттенок",
            "Сжатие пересечений", "Защита от пересветов там, где слои накладываются. Меньше — ярче пересечения.",
            0.0...2.0)
    ]

    private static let particlesLookSpecs: [XMBTuningSpec] = [
        flag("particles.enabled", \.particlesEnabled, .particlesLook, "Основное",
             "Показывать блестки", "Мерцающие зеркальные чешуйки particles.elf."),
        num("particles.density", \.particleDensity, .particlesLook, "Основное",
            "Количество", "Число блесток: 100% = 960 частиц PS3, максимум 200%.",
            0.0...2.0, format: .percent),
        num("particles.size", \.particleSize, .particlesLook, "Основное",
            "Размер", "Размер всех блесток.",
            0.2...3.0, format: .percent),
        num("particles.brightness", \.particleBrightness, .particlesLook, "Основное",
            "Яркость", "Общая яркость блесток.",
            0.0...4.0),
        num("particles.glint", \.glintStrength, .particlesLook, "Вспышки и мерцание",
            "Сила вспышек", "Яркость алмазной вспышки, когда грань блестки ловит свет.",
            0.0...3.0),
        num("particles.glintSharpness", \.glintSharpness, .particlesLook, "Вспышки и мерцание",
            "Резкость вспышек", "Больше — вспышки короче и острее.",
            0.3...3.0),
        num("particles.twinkleSpeed", \.twinkleSpeed, .particlesLook, "Вспышки и мерцание",
            "Скорость мерцания", "Частота «дыхания» яркости блесток.",
            0.0...4.0),
        num("particles.twinkleDepth", \.twinkleDepth, .particlesLook, "Вспышки и мерцание",
            "Глубина мерцания", "0 — ровный свет без мерцания, больше — контрастнее мерцание.",
            0.0...2.0),
        num("particles.glow", \.particleGlow, .particlesLook, "Вспышки и мерцание",
            "HDR-сияние блесток", "Усиление вспышек сверх белого — именно оно рождает ореол glare вокруг блесток.",
            0.0...3.0),
        pick("particles.colorMode", \.particleColorMode, .particlesLook, "Цвет",
             "Цвет блесток", "Серебро PS3 — оригинальный жемчужный блеск. «Под цвет волн» берёт оттенок волны под блесткой.",
             [
                XMBTuningChoice(0, "silver", "Серебро (PS3)"),
                XMBTuningChoice(1, "waves", "Под цвет волн"),
                XMBTuningChoice(2, "custom", "Свой цвет")
             ]),
        color("particles.color", \.particleColor, .particlesLook, "Цвет",
              "Свой цвет блесток", "Оттенок для режима «Свой цвет» (яркость задаёт ползунок «Яркость»)."),
        num("particles.colorStrength", \.particleColorStrength, .particlesLook, "Цвет",
            "Сила цвета", "Насколько сильно окрашиваются блестки.",
            0.0...1.0, format: .percent),
        num("particles.iridescence", \.iridescence, .particlesLook, "Цвет",
            "Радужность", "Радужные переливы по текстуре proc_iridescent.",
            0.0...3.0),
        num("particles.softness", \.pointSoftness, .particlesLook, "Форма и глубина",
            "Мягкость точки", "Больше — мягкое пятнышко, меньше — острая звёздочка.",
            0.3...3.0),
        num("particles.bokeh", \.bokehAmount, .particlesLook, "Форма и глубина",
            "Боке (глубина резкости)", "Размытие блесток вне фокуса — вблизи и вдали.",
            0.0...2.5),
        num("particles.bigShare", \.bigParticleShare, .particlesLook, "Форма и глубина",
            "Доля крупных блесток", "Больше — чаще встречаются крупные частицы.",
            0.2...3.0)
    ]

    private static let particlesMotionSpecs: [XMBTuningSpec] = [
        num("particleMotion.timeScale", \.particleTimeScale, .particlesMotion, "Темп",
            "Темп анимации блесток", "Общая скорость жизни блесток: полёт, старение и вращение.",
            0.1...3.0),
        num("particleMotion.lifetime", \.particleLifetime, .particlesMotion, "Темп",
            "Время жизни", "Сколько живёт каждая блестка (1× ≈ 6 секунд).",
            0.25...4.0),
        num("particleMotion.spin", \.spinSpeed, .particlesMotion, "Темп",
            "Вращение граней", "Как быстро кувыркаются зеркальные чешуйки.",
            0.0...4.0),
        num("particleMotion.emitSpeed", \.emitSpeed, .particlesMotion, "Выброс",
            "Сила выброса", "Начальная скорость вылета с поверхности волны.",
            0.0...3.0),
        num("particleMotion.cone", \.emitCone, .particlesMotion, "Выброс",
            "Угол разлёта", "Ширина конуса вылета (1× = 51.9° как в PARTICLES.mnu).",
            0.0...1.7),
        num("particleMotion.spread", \.spawnSpread, .particlesMotion, "Выброс",
            "Разброс от волны", "Как далеко от ткани рождаются блестки.",
            0.0...4.0),
        num("particleMotion.falling", \.fallingShare, .particlesMotion, "Выброс",
            "Доля падающих", "Доля блесток, вылетающих вниз и внутрь (в PS3 — 17%).",
            0.0...1.0, format: .percent),
        num("particleMotion.brownian", \.brownian, .particlesMotion, "Силы",
            "Хаотичный дрейф", "Броуновское блуждание частиц.",
            0.0...4.0),
        num("particleMotion.current", \.flowCurrent, .particlesMotion, "Силы",
            "Течение вдоль волны", "Снос блесток вдоль волны вправо (отрицательное — влево).",
            -2.0...4.0),
        num("particleMotion.gravity", \.gravity, .particlesMotion, "Силы",
            "Гравитация", "1× — лёгкое оседание вниз, отрицательное — блестки всплывают вверх.",
            -4.0...4.0),
        num("particleMotion.drag", \.airDrag, .particlesMotion, "Силы",
            "Сопротивление воздуха", "Больше — блестки быстрее тормозят и зависают в воздухе.",
            0.25...4.0)
    ]

    private static let glowSpecs: [XMBTuningSpec] = [
        flag("glow.hdr", \.hdrGlare, .glow, "HDR Glare",
             "HDR Glare и свечение", "Хроматический bloom PS3 (GlareSourceMRT + Gaussian)."),
        num("glow.exposure", \.exposure, .glow, "HDR Glare",
            "Экспозиция", "Общая яркость всей сцены: фона, волн и блесток.",
            0.4...1.8, format: .percent),
        num("glow.level", \.glareLevel, .glow, "HDR Glare",
            "Сила glare", "Интенсивность HDR-свечения ярких областей.",
            0.0...3.0),
        num("glow.threshold", \.glareThreshold, .glow, "HDR Glare",
            "Порог glare", "Меньше — светятся даже умеренно яркие области (начинает светиться и фон).",
            0.3...1.6),
        num("glow.waveBloom", \.waveBloom, .glow, "Bloom волн",
            "Bloom волн", "Свечение, которое рождается именно от света волн и блесток, а не от фона.",
            0.0...3.0),
        num("glow.waveBloomKnee", \.waveBloomKnee, .glow, "Bloom волн",
            "Порог bloom волн", "Ниже — светятся даже тусклые участки волны.",
            0.0...0.3, step: 0.001, format: .decimal(3)),
        num("glow.radius", \.bloomRadius, .glow, "Форма свечения",
            "Радиус свечения", "Ширина ореола HDR-свечения.",
            0.4...1.8),
        num("glow.chroma", \.chromaticSpread, .glow, "Форма свечения",
            "Хроматическая дисперсия", "Разница радиусов R/G/B — синеватая кайма свечения PS3. 0 — без каймы.",
            0.0...2.5),
        num("glow.smoothing", \.finalSmoothing, .glow, "Форма свечения",
            "Финальное сглаживание", "Tent-фильтр LinesEdge.fpo по контрастным краям всего кадра.",
            0.0...1.6),
        num("glow.dither", \.dither, .glow, "Форма свечения",
            "Дизеринг", "Шум против полос (бандинга) на плавных градиентах.",
            0.0...3.0)
    ]

    private static let backgroundSpecs: [XMBTuningSpec] = [
        num("background.brightness", \.backgroundBrightness, .background, "Небо",
            "Яркость фона", "Яркость неба PS3. Подкраска волн «под фон» подстраивается автоматически.",
            0.0...2.0, format: .percent),
        num("background.saturation", \.backgroundSaturation, .background, "Небо",
            "Насыщенность фона", "0 — чёрно-белое небо, больше 100% — сочнее.",
            0.0...2.0, format: .percent)
    ]

    /// Every configurator parameter in UI / file order.
    public static let specs: [XMBTuningSpec] = {
        var all: [XMBTuningSpec] = []
        all.append(contentsOf: waveMotionSpecs)
        all.append(contentsOf: waveShapeSpecs)
        all.append(contentsOf: waveMaterialSpecs)
        all.append(contentsOf: waveEdgesSpecs)
        all.append(contentsOf: waveColorSpecs)
        all.append(contentsOf: particlesLookSpecs)
        all.append(contentsOf: particlesMotionSpecs)
        all.append(contentsOf: glowSpecs)
        all.append(contentsOf: backgroundSpecs)
        return all
    }()
}

// MARK: - Built-in Presets

public struct XMBTuningPreset: Identifiable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let symbol: String
    public let make: () -> XMBTuning
}

extension XMBTuning {
    /// The neutral look: every shader / glow / sparkle multiplier at `1.0` (the configurator's pre-OG-XMB defaults).
    /// The wave itself is the firmware port either way.
    public static let engineIdentity: XMBTuning = {
        // Every field is set explicitly: the defaults (OG XMB) change the wave multipliers too, this must not follow them.
        var t = XMBTuning()
        t.waveSpeed = 1.0
        t.ffdMode = -1
        t.clothInertia = 1.0
        t.turbulence = 1.0
        t.amplitude = 1.0
        t.foldDepth = 1.0
        t.ribbonWidth = 1.0
        t.offsetX = 0.0
        t.offsetY = 0.0
        t.zoom = 1.0
        t.roll = 0.0
        t.pitch = 0.0
        t.waveColorMode = 0
        t.waveColor = XMBColorRGB(r: 0.55, g: 0.78, b: 1.0)
        t.waveColorStrength = 1.0
        t.tintSaturation = 1.0
        t.hueShift = 0.0
        t.blackBgTint = XMBColorRGB(r: 0.75, g: 0.81, b: 1.0)
        t.overlapCompression = 1.0
        t.hdrGlare = true
        t.bloomRadius = 1.0
        t.chromaticSpread = 1.0
        t.finalSmoothing = 1.0
        t.dither = 1.0
        t.particlesEnabled = true
        t.particleColorMode = 0
        t.particleColor = XMBColorRGB(r: 1.0, g: 0.86, b: 0.62)
        t.pointSoftness = 1.0
        t.bokehAmount = 1.0
        t.bigParticleShare = 1.0
        t.emitCone = 1.0
        t.flowCurrent = 1.0
        t.gravity = 1.0
        t.waveIntensity = 1.0
        t.rimGlow = 1.0
        t.boundaryBrightness = 1.0
        t.boundaryWidth = 1.0
        t.depthFalloff = 1.0
        t.gloss = 1.0
        t.glossSharpness = 1.0
        t.satinSheen = 1.0
        t.bodyFill = 1.0
        t.selvedge = 1.0
        t.silkThreads = 1.0
        t.threadDensity = 1.0
        t.edgeSoftness = 1.0
        t.edgeAARadius = 1.0
        t.edgeAAStrength = 1.0
        t.waveBlur = 1.0
        t.waveHalo = 1.0
        t.waveHaloRadius = 1.0
        t.exposure = 1.0
        t.glareLevel = 1.0
        t.glareThreshold = 1.0
        t.waveBloom = 1.0
        t.waveBloomKnee = 0.035
        t.particleDensity = 1.0
        t.particleSize = 1.0
        t.particleBrightness = 1.0
        t.glintStrength = 1.0
        t.glintSharpness = 1.0
        t.twinkleSpeed = 1.0
        t.twinkleDepth = 1.0
        t.particleGlow = 1.0
        t.particleColorStrength = 1.0
        t.iridescence = 1.0
        t.particleTimeScale = 1.0
        t.particleLifetime = 1.0
        t.spinSpeed = 1.0
        t.emitSpeed = 1.0
        t.spawnSpread = 1.0
        t.fallingShare = 0.1739
        t.brownian = 1.0
        t.airDrag = 1.0
        t.backgroundBrightness = 1.0
        t.backgroundSaturation = 1.0
        return t
    }()
}

extension XMBTuning {
    public static let builtInPresets: [XMBTuningPreset] = [
        XMBTuningPreset(
            id: "ogxmb",
            title: "OG XMB",
            subtitle: "Вид по умолчанию — конфиг OG XMB один в один: материалы, свечение, блестки и настройка волны прошивки PS3.",
            symbol: "gamecontroller",
            make: { XMBTuning() }
        ),
        XMBTuningPreset(
            id: "engine",
            title: "Движок 1:1",
            subtitle: "Шейдеры OSXMB без калибровки: все множители вида 1.00×, волна — как в прошивке PS3.",
            symbol: "slider.horizontal.3",
            make: { XMBTuning.engineIdentity }
        ),
        XMBTuningPreset(
            id: "softSilk",
            title: "Мягкий шёлк",
            subtitle: "Больше размытия, ореола и bloom, мягкие широкие блики.",
            symbol: "cloud",
            make: {
                var t = XMBTuning.engineIdentity
                t.waveBlur = 1.9
                t.edgeSoftness = 1.5
                t.waveHalo = 1.7
                t.waveBloom = 1.6
                t.glossSharpness = 0.75
                t.silkThreads = 0.6
                t.boundaryWidth = 1.3
                return t
            }
        ),
        XMBTuningPreset(
            id: "crisp",
            title: "Чёткие границы",
            subtitle: "Минимум размытия, яркие тонкие линии сгибов и острые блики.",
            symbol: "scribble.variable",
            make: {
                var t = XMBTuning.engineIdentity
                t.waveBlur = 0.25
                t.edgeSoftness = 0.7
                t.waveHalo = 0.5
                t.waveBloom = 0.7
                t.boundaryBrightness = 1.45
                t.boundaryWidth = 0.75
                t.glossSharpness = 1.35
                return t
            }
        ),
        XMBTuningPreset(
            id: "liquidGlass",
            title: "Жидкое стекло",
            subtitle: "Сильный глянец, атласный отлив и сияние кромки.",
            symbol: "drop.fill",
            make: {
                var t = XMBTuning.engineIdentity
                t.gloss = 2.2
                t.glossSharpness = 1.6
                t.satinSheen = 1.4
                t.rimGlow = 1.3
                t.waveBloom = 1.4
                t.glareLevel = 1.2
                t.silkThreads = 0.4
                return t
            }
        ),
        XMBTuningPreset(
            id: "stardust",
            title: "Звёздная пыль",
            subtitle: "Вдвое больше блесток, яркие вспышки граней и радужные переливы.",
            symbol: "sparkles",
            make: {
                var t = XMBTuning.engineIdentity
                t.particleDensity = 1.9
                t.particleSize = 1.15
                t.particleBrightness = 1.35
                t.glintStrength = 1.8
                t.twinkleDepth = 1.5
                t.iridescence = 1.8
                t.bigParticleShare = 1.4
                t.particleGlow = 1.5
                return t
            }
        ),
        XMBTuningPreset(
            id: "calm",
            title: "Спокойный океан",
            subtitle: "Медленные пологие волны и редкие неспешные блестки.",
            symbol: "moon.zzz",
            make: {
                var t = XMBTuning.engineIdentity
                t.waveSpeed = 0.55
                t.amplitude = 0.7
                t.foldDepth = 0.85
                t.turbulence = 0.4
                t.particleDensity = 0.6
                t.particleTimeScale = 0.6
                t.twinkleSpeed = 0.6
                return t
            }
        ),
        XMBTuningPreset(
            id: "storm",
            title: "Буря",
            subtitle: "Быстрые высокие волны, глубокие складки и вихрь блесток.",
            symbol: "hurricane",
            make: {
                var t = XMBTuning.engineIdentity
                t.waveSpeed = 1.8
                t.amplitude = 1.7
                t.foldDepth = 1.4
                t.turbulence = 2.6
                t.particleDensity = 1.4
                t.emitSpeed = 1.6
                t.brownian = 2.2
                t.flowCurrent = 2.0
                return t
            }
        ),
        XMBTuningPreset(
            id: "neon",
            title: "Неон",
            subtitle: "Розово-фиолетовые волны с сильным свечением на приглушённом фоне.",
            symbol: "bolt.fill",
            make: {
                var t = XMBTuning.engineIdentity
                t.waveColorMode = 1
                t.waveColor = XMBColorRGB(r: 1.0, g: 0.25, b: 0.85)
                t.waveIntensity = 1.35
                t.waveBloom = 2.2
                t.glareLevel = 1.45
                t.particleColorMode = 1
                t.iridescence = 0.6
                t.backgroundBrightness = 0.55
                return t
            }
        ),
        XMBTuningPreset(
            id: "gold",
            title: "Золото",
            subtitle: "Тёплые золотистые волны и янтарные блестки.",
            symbol: "crown",
            make: {
                var t = XMBTuning.engineIdentity
                t.waveColorMode = 1
                t.waveColor = XMBColorRGB(r: 1.0, g: 0.78, b: 0.38)
                t.waveColorStrength = 0.9
                t.gloss = 1.6
                t.waveBloom = 1.4
                t.particleColorMode = 2
                t.particleColor = XMBColorRGB(r: 1.0, g: 0.85, b: 0.5)
                t.iridescence = 0.5
                return t
            }
        ),
        XMBTuningPreset(
            id: "midnight",
            title: "Ночное небо",
            subtitle: "Тёмный приглушённый фон и россыпь мерцающих звёзд-блесток.",
            symbol: "moon.stars",
            make: {
                var t = XMBTuning.engineIdentity
                t.backgroundBrightness = 0.35
                t.backgroundSaturation = 0.7
                t.waveIntensity = 0.9
                t.particleDensity = 1.5
                t.glintStrength = 1.6
                t.twinkleDepth = 1.4
                t.bokehAmount = 1.3
                return t
            }
        ),
        XMBTuningPreset(
            id: "minimal",
            title: "Минимализм",
            subtitle: "Чистая лента без блесток, почти без нитей и ореола.",
            symbol: "minus",
            make: {
                var t = XMBTuning.engineIdentity
                t.particlesEnabled = false
                t.silkThreads = 0.3
                t.waveHalo = 0.6
                t.waveBloom = 0.8
                return t
            }
        )
    ]
}

// MARK: - Grouping Helpers (configurator panes)

public struct XMBTuningSection: Identifiable {
    public let title: String
    public let specs: [XMBTuningSpec]

    public var id: String { title }
}

extension XMBTuning {
    /// Specs of one configurator pane in registry order.
    public static func specList(in group: XMBTuningGroup) -> [XMBTuningSpec] {
        specs.filter { $0.group == group }
    }

    /// Specs of one configurator pane split into its titled sub-sections (registry order preserved).
    public static func sectionList(in group: XMBTuningGroup) -> [XMBTuningSection] {
        var order: [String] = []
        var buckets: [String: [XMBTuningSpec]] = [:]
        for spec in specList(in: group) {
            if buckets[spec.section] == nil {
                order.append(spec.section)
                buckets[spec.section] = []
            }
            buckets[spec.section]?.append(spec)
        }
        var result: [XMBTuningSection] = []
        for title in order {
            result.append(XMBTuningSection(title: title, specs: buckets[title] ?? []))
        }
        return result
    }
}
