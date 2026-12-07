import CoreGraphics
import Foundation

// ============================================================================
// The 24 original PS3 backgrounds — `lines.qrc.ori` `textures/month_bg/rgb/01..12.dds` (day) and
// `textures/month_bg/night/01..12.dds` (night), bundled as `textures/month_day|month_night/01..12.png` (64 × 32 RGBA,
// written by `scripts/extract_xmb_resources.py`).
//
// The background pass (`ps3_background_color`, mode 0, `XMBShaders.msl`) shows them as they are: stretched over the
// screen and smoothed with a cubic B-spline (`wallpaper_bspline`; the firmware's quintic texel trick left a visible grid
// of terraces), no relighting. Night textures are stored with their light part at the top; they are flipped on load so
// the light part is at the bottom of the screen (as the user asked). Day 08 is flipped too (light part at the top, as
// the user asked); the other day textures are uploaded unchanged.
//
// Every one of the 24 is a wallpaper variant of its own (`XMBColorMode.wallpaper`); the theme stores it in the existing
// `month` + `timeOfDay` keys (`night` = night texture), so `.osxmb` files stay version 2.
// ============================================================================

// MARK: - Wallpaper Variant

/// One of the 24 original backgrounds: a month (1...12), by day or by night.
public struct XMBWallpaper: Hashable, Identifiable {
    public let month: Int
    public let isNight: Bool

    public init(month: Int, isNight: Bool) {
        self.month = min(max(month, 1), 12)
        self.isNight = isNight
    }

    /// Variant of a theme in the `wallpaper` color mode: `theme.month` + `theme.timeOfDay` (`night` = night texture).
    public init(theme: XMBThemeSnapshot) {
        self.init(month: theme.month, isNight: theme.timeOfDay == .night)
    }

    /// All 24 variants: January…December by day, then January…December by night.
    public static let all: [XMBWallpaper] =
        (1...12).map { XMBWallpaper(month: $0, isNight: false) } + (1...12).map { XMBWallpaper(month: $0, isNight: true) }

    /// `day01` … `day12`, `night01` … `night12`.
    public var id: String {
        (isNight ? "night" : "day") + String(format: "%02d", month)
    }

    /// Bundled texture, relative to `XMBResourceLocator.resourcesDirectory()`.
    public var resourcePath: String {
        "textures/" + (isNight ? "month_night" : "month_day") + "/" + String(format: "%02d", month) + ".png"
    }

    /// Night textures are stored with the light part at the top: flipped on load (light part at the bottom).
    /// Day 08 is flipped too, at the user's request («переверни month_day: 08»): stored with its light part at the bottom,
    /// it is shown with the light part at the top. The other day textures are shown as stored.
    public var flipsVertically: Bool {
        isNight || month == 8
    }

    public static let monthNames: [String] = [
        "Январь", "Февраль", "Март", "Апрель", "Май", "Июнь",
        "Июль", "Август", "Сентябрь", "Октябрь", "Ноябрь", "Декабрь"
    ]

    /// «Сентябрь · ночь»
    public var title: String {
        Self.monthNames[month - 1] + " · " + (isNight ? "ночь" : "день")
    }

    /// «09 — Сентябрь (Пурпурно-фиолетовый) · ночь»
    public var fullTitle: String {
        XMBSettings.monthNamesRU[month - 1] + " · " + (isNight ? "ночь" : "день")
    }

    /// Theme selecting this variant; the other theme fields (preset, custom color) are kept from `base`.
    public func theme(basedOn base: XMBThemeSnapshot = .standard) -> XMBThemeSnapshot {
        var theme = base
        theme.colorMode = .wallpaper
        theme.month = month
        theme.timeOfDay = isNight ? .night : .day
        return theme
    }
}

// MARK: - Decoded Pixels

/// Decoded 8-bit RGBA image (premultiplied, sRGB), row 0 at the top — the order uploaded to the GPU, where texture
/// row 0 is sampled at the top of the screen (`fs_quad_vertex`: `uv = (0, 0)` at the top-left).
public struct XMBPixelImage: Equatable {
    public let width: Int
    public let height: Int
    public var rgba: [UInt8]

    public init(width: Int, height: Int, rgba: [UInt8]) {
        self.width = width
        self.height = height
        self.rgba = rgba
    }

    public var bytesPerRow: Int {
        width * 4
    }

    /// Rows in reverse order (the top row becomes the bottom row).
    public func flippedVertically() -> XMBPixelImage {
        let rowBytes = bytesPerRow
        var flipped: [UInt8] = []
        flipped.reserveCapacity(rgba.count)
        var y = height - 1
        while y >= 0 {
            flipped.append(contentsOf: rgba[(y * rowBytes)..<((y + 1) * rowBytes)])
            y -= 1
        }
        return XMBPixelImage(width: width, height: height, rgba: flipped)
    }

    /// Mean Rec. 709 luminance (0...1) of the given rows (row 0 = top).
    public func meanLuminance(rows: Range<Int>) -> Double {
        var sum = 0.0
        var count = 0
        for y in rows where y >= 0 && y < height {
            for x in 0..<width {
                let i = y * bytesPerRow + x * 4
                sum += 0.2126 * Double(rgba[i]) + 0.7152 * Double(rgba[i + 1]) + 0.0722 * Double(rgba[i + 2])
                count += 1
            }
        }
        return count > 0 ? sum / (255.0 * Double(count)) : 0.0
    }
}

// MARK: - Loading

public enum XMBWallpaperLoader {
    /// Decodes a bundled PNG (every texture of the renderer goes through here) to premultiplied RGBA8, row 0 = the
    /// image's top row.
    public static func decodePNG(url: URL) -> XMBPixelImage? {
        guard let dataProvider = CGDataProvider(url: url as CFURL),
              let cgImage = CGImage(
                  pngDataProviderSource: dataProvider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else {
            return nil
        }
        let bytesPerRow = width * 4
        var rawData = [UInt8](repeating: 0, count: height * bytesPerRow)
        let drawn = rawData.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else {
                return false
            }
            // A bitmap context keeps the image's top row first in memory.
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? XMBPixelImage(width: width, height: height, rgba: rawData) : nil
    }

    /// Pixels of a wallpaper exactly as uploaded: night textures flipped (light part at the bottom), day unchanged.
    public static func pixels(for wallpaper: XMBWallpaper, resources: URL?) -> XMBPixelImage? {
        guard let directory = resources,
              let image = decodePNG(url: directory.appendingPathComponent(wallpaper.resourcePath)) else {
            return nil
        }
        return wallpaper.flipsVertically ? image.flippedVertically() : image
    }

    /// `CGImage` of decoded pixels (thumbnails of the theme pickers).
    public static func makeCGImage(_ image: XMBPixelImage) -> CGImage? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(image.rgba) as CFData) else {
            return nil
        }
        return CGImage(
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: image.bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

/// Thumbnails of the 24 wallpapers for the theme pickers (decoded once; flipped like on screen: night ones, day 08).
public final class XMBWallpaperThumbnails {
    public static let shared = XMBWallpaperThumbnails()

    private var cache: [XMBWallpaper: CGImage] = [:]
    private lazy var resources: URL? = XMBResourceLocator.resourcesDirectory()

    private init() {}

    public func image(for wallpaper: XMBWallpaper) -> CGImage? {
        if let cached = cache[wallpaper] {
            return cached
        }
        guard let pixels = XMBWallpaperLoader.pixels(for: wallpaper, resources: resources),
              let image = XMBWallpaperLoader.makeCGImage(pixels) else {
            return nil
        }
        cache[wallpaper] = image
        return image
    }
}

// MARK: - Glows of the Light (Day) Wallpapers

/// Two glows over the light (day) textures, supplied by the user: `light_up.png` along the top edge of the screen and
/// `light_down.png` along the bottom edge. Both are white with alpha (≤ 56 / 255) and lie "over" the day texture
/// (`glow.rgb + day · (1 − glow.a)`, premultiplied), so they fade in and out with it (`nightDayBlend`) and never touch
/// the night textures, black presets (`vgrad` = 0) or the custom colour.
/// Both span the full screen width — stretched horizontally to any resolution. Vertically each keeps its share of the
/// frame the two strips were drawn for (1920 × 434 + 1920 × 770 ≈ 1920 × 1200, 16:10): the top one covers
/// `434 / 1204` of the height, the bottom one the rest, so the composition is the same on every screen
/// (`day_wallpaper_glow` in the shader computes the same shares from the texture heights).
public enum XMBDayGlow {
    public static let topResourcePath = "textures/glow/light_up.png"
    public static let bottomResourcePath = "textures/glow/light_down.png"

    /// Shares of the screen height covered by the top and the bottom glow (they tile the height exactly).
    public static func shares(topHeight: Int, bottomHeight: Int) -> (top: Double, bottom: Double) {
        let total = Double(max(topHeight + bottomHeight, 1))
        return (Double(max(topHeight, 0)) / total, Double(max(bottomHeight, 0)) / total)
    }

    /// Decoded glows (premultiplied RGBA8, row 0 at the top), or `nil` if a file is missing.
    public static func load(resources: URL?) -> (top: XMBPixelImage, bottom: XMBPixelImage)? {
        guard let dir = resources,
              let top = XMBWallpaperLoader.decodePNG(url: dir.appendingPathComponent(topResourcePath)),
              let bottom = XMBWallpaperLoader.decodePNG(url: dir.appendingPathComponent(bottomResourcePath)) else {
            return nil
        }
        return (top, bottom)
    }
}

// MARK: - Which Textures Are On Screen

/// What the background pass shows for a theme at a given moment (a pure function of the theme and the clock, so the
/// self-test can check it without a GPU).
public struct XMBBackgroundState: Equatable {
    /// Month textures (1...12); `monthBlend` is the share of `month2` (the next month, toward the end of a month).
    public var month1: Int
    public var month2: Int
    public var monthBlend: Float
    /// Hour of the scene in minutes (0...1440): picks the PS3 `night` / `yoake` / `day` / `higure` wave and HDR set.
    public var dayMinutes: Float
    /// 0 = the night texture, 1 = the day texture.
    public var nightDayBlend: Float

    public init(month1: Int, month2: Int, monthBlend: Float, dayMinutes: Float, nightDayBlend: Float) {
        self.month1 = month1
        self.month2 = month2
        self.monthBlend = monthBlend
        self.dayMinutes = dayMinutes
        self.nightDayBlend = nightDayBlend
    }

    public static func resolve(
        theme: XMBThemeSnapshot,
        date: Date = Date(),
        calendar: Calendar = .current
    ) -> XMBBackgroundState {
        let comps = calendar.dateComponents([.month, .day, .hour, .minute, .second], from: date)

        // Month: fixed by the theme, or the calendar month blending into the next one from the 18th on.
        let month1: Int
        let month2: Int
        let monthBlend: Float
        switch theme.colorMode {
        case .wallpaper, .fixedMonth:
            month1 = min(max(theme.month, 1), 12)
            month2 = month1
            monthBlend = 0.0
        case .ps3Auto, .originalPreset, .customColor:
            let m = min(max(comps.month ?? 1, 1), 12)
            month1 = m
            month2 = (m % 12) + 1
            monthBlend = smoothstep(18.0, 31.0, Float(comps.day ?? 15)) * 0.45
        }

        // Hour of the scene.
        let choice: XMBTimeOfDayChoice
        switch theme.colorMode {
        case .ps3Auto:
            choice = .auto
        case .wallpaper:
            choice = (theme.timeOfDay == .night) ? .night : .day
        case .fixedMonth, .originalPreset, .customColor:
            choice = theme.timeOfDay
        }
        let hour: Float
        switch choice {
        case .auto:
            hour = Float(comps.hour ?? 12) + Float(comps.minute ?? 0) / 60.0 + Float(comps.second ?? 0) / 3600.0
        case .yoake:
            hour = 5.2
        case .day:
            hour = 13.5
        case .higure:
            hour = 19.2
        case .night:
            hour = 0.5
        }

        // Day ↔ night texture: one variant as is, a raw preset (all day except `night` / `black`), or the PS3
        // `BACKGROUND.mnu` curve (NIGHT2DAY ~ 4.0…5.16, DAY2NIGHT ~ 18.5…20.33) for the clock-driven modes.
        let nightDayBlend: Float
        switch theme.colorMode {
        case .wallpaper:
            nightDayBlend = (choice == .night) ? 0.0 : 1.0
        case .originalPreset:
            nightDayBlend = (theme.presetName == "night" || theme.presetName == "black") ? 0.0 : 1.0
        case .ps3Auto, .fixedMonth, .customColor:
            nightDayBlend = smoothstep(4.2, 6.8, hour) * (1.0 - smoothstep(18.2, 21.0, hour))
        }

        return XMBBackgroundState(
            month1: month1,
            month2: month2,
            monthBlend: monthBlend,
            dayMinutes: hour * 60.0,
            nightDayBlend: nightDayBlend
        )
    }

    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = min(max((x - edge0) / (edge1 - edge0), 0.0), 1.0)
        return t * t * (3.0 - 2.0 * t)
    }
}
