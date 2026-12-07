import AppKit
import SwiftUI

public struct XMBSettingsView: View {
    @ObservedObject var settings: XMBSettings = .shared
    let onTogglePreviewWindow: () -> Void
    let onOpenConfigurator: () -> Void
    let onQuit: () -> Void

    private var customColorBinding: Binding<Color> {
        Binding<Color>(
            get: {
                Color(
                    .sRGB,
                    red: settings.customColorRed,
                    green: settings.customColorGreen,
                    blue: settings.customColorBlue,
                    opacity: 1.0
                )
            },
            set: { newColor in
                if let nsColor = NSColor(newColor).usingColorSpace(.sRGB) {
                    settings.customColorRed = Double(nsColor.redComponent)
                    settings.customColorGreen = Double(nsColor.greenComponent)
                    settings.customColorBlue = Double(nsColor.blueComponent)
                }
            }
        )
    }

    public init(
        onTogglePreviewWindow: @escaping () -> Void,
        onOpenConfigurator: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.onTogglePreviewWindow = onTogglePreviewWindow
        self.onOpenConfigurator = onOpenConfigurator
        self.onQuit = onQuit
    }

    private var modifiedCount: Int {
        settings.tuning.modifiedCount()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack {
                Image(systemName: "water.waves")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text("OSXMB — PS3 XMB Waves")
                        .font(.headline)
                    Text("Нативный Metal-порт волн lines.qrc")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: { settings.isPaused.toggle() }) {
                    Label(
                        settings.isPaused ? "Старт" : "Пауза",
                        systemImage: settings.isPaused ? "play.fill" : "pause.fill"
                    )
                }
                .controlSize(.small)
            }

            Divider()

            // Color & Preset Section
            VStack(alignment: .leading, spacing: 8) {
                Text("Цветовая схема и тема")
                    .font(.subheadline.weight(.semibold))

                Picker("Режим", selection: $settings.colorMode) {
                    ForEach(XMBColorMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()

                switch settings.colorMode {
                case .ps3Auto:
                    Text("Автоматически меняет оригинальный фон PS3 по 12 месяцам и плавно переходит между дневной и ночной текстурой на рассвете и закате.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                case .wallpaper:
                    XMBWallpaperGrid(
                        settings: settings,
                        cellSize: CGSize(width: 21, height: 14),
                        spacing: 3,
                        labelWidth: 30,
                        showsMonthNumbers: false
                    )
                    Text(settings.selectedWallpaper.fullTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                case .fixedMonth:
                    Picker("Месяц", selection: $settings.selectedMonth) {
                        ForEach(1...12, id: \.self) { m in
                            Text(XMBSettings.monthNamesRU[m - 1]).tag(m)
                        }
                    }
                    Picker("Сутки", selection: $settings.timeOfDayChoice) {
                        ForEach(XMBTimeOfDayChoice.allCases) { tod in
                            Text(tod.title).tag(tod)
                        }
                    }

                case .originalPreset:
                    Picker("Пресет", selection: $settings.selectedPresetName) {
                        ForEach(XMBSettings.availablePresets, id: \.id) { item in
                            Text(item.label).tag(item.id)
                        }
                    }

                case .customColor:
                    HStack {
                        ColorPicker("Оттенок фона", selection: customColorBinding, supportsOpacity: false)
                        Spacer()
                        Picker("", selection: $settings.timeOfDayChoice) {
                            Text("День").tag(XMBTimeOfDayChoice.day)
                            Text("Ночь").tag(XMBTimeOfDayChoice.night)
                        }
                        .frame(width: 110)
                    }
                }
            }

            Divider()

            // Waves & Visual Pipeline Section (quick controls; the same values as in the configurator)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Параметры рендерера PS3")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if modifiedCount > 0 {
                        Text("изменено: \(modifiedCount)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle("Мерцающие блестки (PS3 Sparkles)", isOn: $settings.tuning.particlesEnabled)
                if settings.tuning.particlesEnabled {
                    HStack {
                        Text("Плотность блесток")
                            .font(.caption)
                        Slider(value: $settings.tuning.particleDensity, in: 0.0...2.0)
                        Text("\(Int((settings.tuning.particleDensity * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .frame(width: 38, alignment: .trailing)
                    }
                    HStack {
                        Text("Размер блесток")
                            .font(.caption)
                        Slider(value: $settings.tuning.particleSize, in: 0.2...3.0)
                        Text("\(Int((settings.tuning.particleSize * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .frame(width: 38, alignment: .trailing)
                    }
                }

                Toggle("HDR Glare & хроматическое свечение", isOn: $settings.tuning.hdrGlare)

                HStack {
                    Text("Скорость волн")
                        .font(.caption)
                    Slider(value: $settings.tuning.waveSpeed, in: 0.1...3.0)
                    Text(String(format: "%.1fx", settings.tuning.waveSpeed))
                        .font(.caption.monospacedDigit())
                        .frame(width: 38, alignment: .trailing)
                }

                // Настройка приложения, а не конфига: дрейф не попадает в `*.osxmb` (§3.10)
                Toggle("Случайное ускорение волн", isOn: $settings.waveDriftEnabled)
                    .help("Раз в 2–5 минут волны на 5 секунд чуть ускоряются или замедляются, а затем темп возвращается к обычному")
                if settings.waveDriftEnabled {
                    HStack {
                        Text("Сила ускорения")
                            .font(.caption)
                        Slider(value: $settings.waveDriftStrengthPercent, in: XMBWaveDrift.settingPercentRange)
                        Text("\(Int(settings.waveDriftStrengthPercent.rounded()))%")
                            .font(.caption.monospacedDigit())
                            .frame(width: 38, alignment: .trailing)
                    }
                }

                HStack {
                    Text("Яркость (Exposure)")
                        .font(.caption)
                    Slider(value: $settings.tuning.exposure, in: 0.4...1.8)
                    Text("\(Int((settings.tuning.exposure * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .frame(width: 38, alignment: .trailing)
                }

                Picker("Решётка FFD", selection: $settings.tuning.ffdMode) {
                    Text("Как в пресете PS3 (FFD 1)").tag(-1)
                    Text("FFD 0 — рябь и наклон по ширине").tag(0)
                    Text("FFD 1 — классическая волна XMB").tag(1)
                    Text("FFD 2 — только бегущая волна").tag(2)
                    Text("FFD 3 — крупные складки по ширине").tag(3)
                }
                .font(.caption)
                .controlSize(.small)

                Button(action: onOpenConfigurator) {
                    Label("Конфигуратор вида — волны, блестки, свечение…", systemImage: "slider.horizontal.3")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.regular)
                .help("Тонкая настройка 76 параметров, готовые стили, экспорт и импорт конфигов (.osxmb)")
            }

            Divider()

            // Performance & System Section
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Частота кадров")
                        .font(.caption)
                    Spacer()
                    Picker("", selection: $settings.targetFPS) {
                        Text("30 FPS").tag(30)
                        Text("60 FPS").tag(60)
                        Text("120 FPS").tag(120)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 195)
                }

                Toggle("Экономия энергии в режиме энергосбережения", isOn: $settings.pauseOnBatteryPowerSave)
                    .font(.caption)
                Toggle("Запускать при входе в macOS", isOn: $settings.launchAtLogin)
                    .font(.caption)
            }

            Divider()

            // Footer Actions
            HStack {
                Button("Окно предпросмотра") {
                    onTogglePreviewWindow()
                }
                .controlSize(.small)

                Spacer()

                Button("Выход") {
                    onQuit()
                }
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 360)
    }
}
