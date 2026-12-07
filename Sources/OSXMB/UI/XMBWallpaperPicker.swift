import AppKit
import SwiftUI

// ============================================================================
// The 24 original PS3 wallpapers as a 12 × 2 grid: columns = months 01…12, rows = day / night. A click shows that
// variant as is (`XMBSettings.selectWallpaper` → `XMBColorMode.wallpaper`). Thumbnails are the real textures
// (`XMBWallpaperThumbnails`), flipped exactly like on screen (night ones: light part at the bottom; day 08: at the top).
// Used by the menu-bar popover (small cells) and the configurator's background pane (large cells + month numbers).
// ============================================================================

struct XMBWallpaperGrid: View {
    @ObservedObject var settings: XMBSettings
    let cellSize: CGSize
    let spacing: CGFloat
    let labelWidth: CGFloat
    let showsMonthNumbers: Bool

    var body: some View {
        HStack(alignment: .top, spacing: spacing) {
            VStack(alignment: .leading, spacing: spacing) {
                if showsMonthNumbers {
                    Text(" ")
                        .font(.caption2)
                }
                rowLabel("День")
                rowLabel("Ночь")
            }
            .frame(width: labelWidth, alignment: .leading)

            ForEach(1...12, id: \.self) { month in
                VStack(spacing: spacing) {
                    if showsMonthNumbers {
                        Text(String(format: "%02d", month))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    swatch(XMBWallpaper(month: month, isNight: false))
                    swatch(XMBWallpaper(month: month, isNight: true))
                }
            }
        }
    }

    private func rowLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(height: cellSize.height)
    }

    private func swatch(_ wallpaper: XMBWallpaper) -> some View {
        XMBWallpaperSwatch(
            wallpaper: wallpaper,
            isSelected: settings.colorMode == .wallpaper && settings.selectedWallpaper == wallpaper,
            size: cellSize
        ) {
            settings.selectWallpaper(wallpaper)
        }
    }
}

struct XMBWallpaperSwatch: View {
    let wallpaper: XMBWallpaper
    let isSelected: Bool
    let size: CGSize
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            thumbnail
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .strokeBorder(
                            isSelected ? Color.accentColor : Color.primary.opacity(0.22),
                            lineWidth: isSelected ? 2 : 0.5
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(wallpaper.fullTitle)
        .accessibilityLabel(Text(wallpaper.fullTitle))
    }

    @ViewBuilder
    private var thumbnail: some View {
        if let image = XMBWallpaperThumbnails.shared.image(for: wallpaper) {
            // Stretched like on screen (the 64 × 32 texture fills the whole display)
            Image(decorative: image, scale: 1.0)
                .resizable()
                .interpolation(.high)
        } else {
            Rectangle()
                .fill(Color.secondary.opacity(0.3))
        }
    }
}
