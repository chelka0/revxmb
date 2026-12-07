import Foundation
import simd

/// Headless self-test of the configurator registry and the `*.osxmb` codec.
/// Run with `OSXMB.app/Contents/MacOS/OSXMB --selftest [--default-config "configs/OG XMB.osxmb"]` (CI does) — exits with
/// status 1 on any failure.
public enum XMBConfigSelfTest {
    public static func run(defaultConfigPath: String? = nil) -> Bool {
        var failures: [String] = []
        var checks = 0

        func check(_ condition: Bool, _ message: @autoclosure () -> String) {
            checks += 1
            if !condition {
                failures.append(message())
            }
        }

        let specs = XMBTuning.specs
        let reference = XMBTuning.defaults

        // 1. Registry integrity: unique "section.key" ids, defaults inside their ranges.
        var seenKeys = Set<String>()
        for spec in specs {
            check(!seenKeys.contains(spec.key), "duplicate configurator key \(spec.key)")
            seenKeys.insert(spec.key)
            check(spec.key.contains("."), "key without section: \(spec.key)")
            check(!spec.title.isEmpty && !spec.help.isEmpty, "missing title/help for \(spec.key)")
        }
        var sanitizedReference = reference
        sanitizedReference.sanitize()
        check(sanitizedReference == reference, "PS3 defaults fall outside the registered ranges")
        check(reference.modifiedCount() == 0, "PS3 defaults report modified parameters")

        // 2. Every spec drives its own stored property (no two specs share a key path).
        for spec in specs {
            var probe = XMBTuning()
            mutate(&probe, spec)
            check(!probe.isDefault(spec), "\(spec.key) cannot be moved away from its default")
            check(probe.modifiedCount() == 1, "\(spec.key) changes \(probe.modifiedCount()) parameters (shared key path?)")
        }

        // 3. Full round trip of a fully modified look (+ theme) through the file format.
        var modified = XMBTuning()
        for spec in specs {
            mutate(&modified, spec)
        }
        let theme = XMBThemeSnapshot(
            colorMode: .originalPreset,
            month: 7,
            timeOfDay: .higure,
            presetName: "black",
            customColor: XMBColorRGB(r: 0.2, g: 0.4, b: 0.6)
        )
        let document = XMBConfigDocument(name: "Self-test \"шёлк\"\n#1", tuning: modified, theme: theme)
        let encoded = XMBConfigFile.encode(document)
        do {
            let (decoded, report) = try XMBConfigFile.decode(encoded)
            check(decoded.name == document.name, "name round trip failed: \(decoded.name)")
            check(report.appliedKeys == specs.count, "round trip applied \(report.appliedKeys) of \(specs.count) keys")
            check(report.missingKeys == 0, "round trip missing keys: \(report.missingKeys)")
            check(report.clampedKeys.isEmpty, "round trip clamped: \(report.clampedKeys)")
            check(report.invalidKeys.isEmpty, "round trip invalid: \(report.invalidKeys)")
            check(report.unknownKeys.isEmpty, "round trip unknown: \(report.unknownKeys)")
            check(decoded.theme == theme, "theme round trip failed")
            for spec in specs {
                check(sameValue(decoded.tuning, modified, spec), "round trip mismatch for \(spec.key)")
            }
        } catch {
            check(false, "round trip decode threw: \(error.localizedDescription)")
        }

        // 4. PS3 reference look survives a round trip unchanged (no theme written).
        do {
            let plain = XMBConfigDocument(name: "", tuning: reference, theme: nil)
            let (decoded, report) = try XMBConfigFile.decode(XMBConfigFile.encode(plain))
            check(decoded.tuning.modifiedCount() == 0, "PS3 defaults changed after a round trip")
            check(decoded.tuning == reference, "PS3 defaults are not bit-identical after a round trip (color snapping?)")
            check(decoded.theme == nil && !report.hasTheme, "theme appeared from nowhere")
        } catch {
            check(false, "default round trip threw: \(error.localizedDescription)")
        }

        // 5. Tolerant import of a partial / hand-written / out-of-range file.
        let messy = """
        {
          "format": "osxmb-config",
          "version": 99,
          "name": "  Messy  ",
          "waveShape": { "amplitude": 9999, "layers": "2", "bogus": 1 },
          "waveMotion": { "ffdMode": "2" },
          "particles": { "enabled": "off", "color": [255, 128, 0], "colorMode": "custom", "density": true },
          "glow": { "exposure": "1,25", "hdr": 1 },
          "waveColor": { "hueShift": null, "color": { "r": 0.1, "g": 0.2, "b": 0.3 } },
          "waveMotion.speed": 2.5,
          "mystery": { "x": 1 },
          "theme": { "colorMode": "preset", "preset": "black", "month": 42, "extra": true }
        }
        """
        do {
            let (decoded, report) = try XMBConfigFile.decode(Data(messy.utf8))
            let t = decoded.tuning
            check(decoded.name == "Messy", "name not trimmed: \(decoded.name)")
            check(t.amplitude == 2.5, "amplitude not clamped: \(t.amplitude)")
            check(report.clampedKeys.contains("waveShape.amplitude"), "clamp not reported")
            check(t.ffdMode == 2, "numeric string choice not parsed: \(t.ffdMode)")
            check(!report.unknownKeys.contains("waveShape.layers"), "retired layer key reported as unknown")
            check(!t.particlesEnabled, "string bool not parsed")
            check(t.particleColorMode == 2, "choice id not parsed")
            check(t.particleColor.hexString == "#FF8000", "0...255 color not parsed: \(t.particleColor.hexString)")
            check(t.particleDensity == reference.particleDensity, "bool accepted as number")
            check(report.invalidKeys.contains("particles.density"), "invalid number not reported")
            check(abs(t.exposure - 1.25) < 1e-9, "comma decimal not parsed: \(t.exposure)")
            check(t.hdrGlare, "numeric bool not parsed")
            check(t.hueShift == 0.0, "null not treated as missing")
            check(t.waveColor.hexString == "#1A334D", "object color not parsed: \(t.waveColor.hexString)")
            check(t.waveSpeed == 2.5, "flat section.key not parsed")
            check(report.unknownKeys.contains("waveShape.bogus"), "unknown nested key not reported")
            check(report.unknownKeys.contains("mystery"), "unknown section not reported")
            check(report.unknownKeys.contains("theme.extra"), "unknown theme key not reported")
            check(report.isNewerVersion, "newer version not detected")
            check(decoded.theme?.colorMode == .originalPreset, "theme color mode not parsed")
            check(decoded.theme?.presetName == "black", "theme preset not parsed")
            check(decoded.theme?.month == 12, "theme month not clamped")
            check(t.foldDepth == reference.foldDepth, "missing key did not fall back to PS3 default")
        } catch {
            check(false, "messy decode threw: \(error.localizedDescription)")
        }

        // 6. Garbage is rejected with a clear error instead of silently resetting the look.
        check(throwsError("{\"foo\": 1}"), "unrelated JSON accepted as config")
        check(throwsError("[1, 2, 3]"), "JSON array accepted as config")
        check(throwsError("not json at all"), "non-JSON accepted as config")
        check(throwsError("{\"format\": \"something-else\", \"waveShape\": {\"amplitude\": 1}}"), "foreign format accepted")

        // 7. NaN / out-of-range values are repaired by sanitize().
        var broken = XMBTuning()
        broken.amplitude = Double.nan
        broken.zoom = 99.0
        broken.ffdMode = 12
        broken.sanitize()
        check(broken.amplitude == reference.amplitude, "NaN not repaired")
        check(broken.zoom == 2.0, "out-of-range value not clamped")
        check(broken.ffdMode == reference.ffdMode, "invalid choices not repaired")

        // 8. Built-in presets stay inside the registered ranges and have unique ids.
        var presetIDs = Set<String>()
        for preset in XMBTuning.builtInPresets {
            check(!presetIDs.contains(preset.id), "duplicate preset id \(preset.id)")
            presetIDs.insert(preset.id)
            let look = preset.make()
            var sanitizedLook = look
            sanitizedLook.sanitize()
            check(sanitizedLook == look, "preset \(preset.id) has out-of-range values")
        }

        // 9. Swift-side GPU uniform strides match the documented / `static_assert`-ed MSL layouts.
        for entry in XMBMetalRenderer.uniformLayoutReport {
            check(entry.stride == entry.expected, "\(entry.name) stride \(entry.stride) B, expected \(entry.expected) B")
        }

        // 10. Legacy popover values are no longer separate settings: the tuning registry covers them.
        for key in ["waveMotion.speed", "waveMotion.ffdMode", "particles.enabled", "particles.density",
                    "particles.size", "glow.hdr", "glow.exposure"] {
            check(XMBTuning.spec(forKey: key) != nil, "missing configurator key \(key)")
        }

        // 11. Version-1 files (OSXMB 1.1, approximate wave) keep their look; their old motion/shape multipliers are skipped.
        let legacy = """
        {
          "format": "osxmb-config", "version": 1, "name": "Old",
          "waveMotion": { "speed": 0.8528, "turbulence": 2.76, "ffdMode": "ffd3" },
          "waveShape": { "amplitude": 1.27, "layers": "3", "layer1": 0.97, "spread": 1.17, "zoom": 1.2 },
          "waveMaterial": { "fill": 7.0 }
        }
        """
        do {
            let (decoded, report) = try XMBConfigFile.decode(Data(legacy.utf8))
            let t = decoded.tuning
            check(t.waveSpeed == reference.waveSpeed && t.turbulence == reference.turbulence, "v1 motion multipliers applied")
            check(t.amplitude == reference.amplitude, "v1 shape multiplier applied")
            check(t.ffdMode == 3 && abs(t.zoom - 1.2) < 1e-9 && abs(t.bodyFill - 7.0) < 1e-9, "v1 look keys not applied")
            check(report.legacyKeys == ["waveMotion.speed", "waveMotion.turbulence", "waveShape.amplitude"],
                  "v1 legacy keys not reported: \(report.legacyKeys)")
            check(report.unknownKeys.isEmpty, "retired v1 keys reported as unknown: \(report.unknownKeys)")
        } catch {
            check(false, "v1 decode threw: \(error.localizedDescription)")
        }

        // 12. Firmware wave: hashed noise and `ffd_shader0..3` closed forms against the emulated microcode,
        //     then 10 s of frames checked against the console's statistics (on screen 0.56..0.61, depth ~8.65,
        //     0.00064 NDC per frame).
        let hashRef: [(UInt32, Float)] = [(1, -0.226373076), (2, 0.293632865), (3, -0.257185221), (1083, 0.702616930)]
        for (n, expected) in hashRef {
            check(abs(XMBSplineSimulator.hashNoise(n) - expected) < 1e-6, "noise hash h(\(n)) wrong")
        }
        let ffdRef: [SIMD2<Float>] = [
            SIMD2<Float>(0.4275000, 0.2417569), SIMD2<Float>(0.2750000, 0.5457163),
            SIMD2<Float>(0.4250000, -0.7810461), SIMD2<Float>(0.3000000, 0.2170712)
        ]
        for n in 0..<4 {
            let got = XMBSplineSimulator.ffdShader(n, 0.5, 0.25, 0.75, 3.964)
            check(simd_length(got - ffdRef[n]) < 2e-4, "ffd_shader\(n) closed form wrong: \(got)")
        }
        let waveStats = XMBSplineSimulator.selfTestStatistics(seconds: 10.0)
        check(waveStats.finite, "firmware wave produced non-finite vertices")
        check(waveStats.onScreenShare > 0.3 && waveStats.onScreenShare < 0.9,
              "firmware wave on-screen share \(waveStats.onScreenShare) (console 0.56..0.61)")
        check(waveStats.medianDepth > 6.5 && waveStats.medianDepth < 11.0,
              "firmware wave median depth \(waveStats.medianDepth) (console 8.65)")
        check(waveStats.medianMotion > 0.0001 && waveStats.medianMotion < 0.004,
              "firmware wave motion \(waveStats.medianMotion) NDC/frame (console 0.00064)")

        // 13. The shipped default config decodes to exactly the built-in defaults: every key applied as written (nothing
        //     clamped, skipped or unknown), every value bit-identical, the theme and the name as in the file.
        var defaultConfigNote: String?
        if let path = defaultConfigPath {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                let (decoded, report) = try XMBConfigFile.decode(data)
                check(report.appliedKeys == specs.count && report.missingKeys == 0,
                      "default config applied \(report.appliedKeys) of \(specs.count) keys")
                check(report.clampedKeys.isEmpty && report.invalidKeys.isEmpty && report.unknownKeys.isEmpty
                        && report.legacyKeys.isEmpty && !report.isNewerVersion,
                      "default config not loaded as written: clamped \(report.clampedKeys), invalid \(report.invalidKeys), "
                        + "unknown \(report.unknownKeys), skipped \(report.legacyKeys)")
                check(decoded.tuning == reference,
                      "default config differs from the built-in defaults: \(differingKeys(decoded.tuning, reference))")
                check(decoded.name == "OG XMB", "default config name: \(decoded.name)")
                let standard = XMBThemeSnapshot.standard
                if let theme = decoded.theme {
                    check(theme.colorMode == standard.colorMode && theme.month == standard.month
                            && theme.timeOfDay == standard.timeOfDay && theme.presetName == standard.presetName
                            && theme.customColor.hexString == standard.customColor.hexString,
                          "default config theme differs from the default theme")
                } else {
                    check(false, "default config has no theme")
                }
                defaultConfigNote = "Default config: \(URL(fileURLWithPath: path).lastPathComponent) = built-in defaults "
                    + "(\(report.appliedKeys) of \(specs.count) keys as written, theme, name)."
            } catch {
                check(false, "default config \(path) unreadable: \(error.localizedDescription)")
            }
        }

        // 14. The 24 original wallpapers (`textures/month_day|month_night/01..12.png`): every texture loads (64 × 32), day
        //     textures are uploaded exactly as stored, night textures flipped (light part at the bottom of the screen);
        //     every variant survives the theme round trip and puts only its own texture on screen.
        var wallpaperNote: String?
        if let resources = XMBResourceLocator.resourcesDirectory() {
            var loaded = 0
            var lightAtBottom = 0
            for wallpaper in XMBWallpaper.all {
                let url = resources.appendingPathComponent(wallpaper.resourcePath)
                guard let stored = XMBWallpaperLoader.decodePNG(url: url),
                      let uploaded = XMBWallpaperLoader.pixels(for: wallpaper, resources: resources) else {
                    check(false, "wallpaper \(wallpaper.id) missing: \(wallpaper.resourcePath)")
                    continue
                }
                loaded += 1
                check(stored.width == 64 && stored.height == 32,
                      "wallpaper \(wallpaper.id) is \(stored.width)×\(stored.height), expected 64×32")
                let half = uploaded.height / 2
                let top = uploaded.meanLuminance(rows: 0..<half)
                let bottom = uploaded.meanLuminance(rows: half..<uploaded.height)
                if wallpaper.isNight {
                    check(uploaded == stored.flippedVertically(), "night wallpaper \(wallpaper.id) is not flipped on upload")
                    check(bottom > top, "night wallpaper \(wallpaper.id): light part not at the bottom (top "
                            + String(format: "%.3f", top) + ", bottom " + String(format: "%.3f", bottom) + ")")
                    if bottom > top {
                        lightAtBottom += 1
                    }
                } else {
                    check(uploaded == stored, "day wallpaper \(wallpaper.id) changed on upload")
                }

                let theme = wallpaper.theme()
                check(XMBWallpaper(theme: theme) == wallpaper, "wallpaper \(wallpaper.id) does not map back from its theme")
                let state = XMBBackgroundState.resolve(theme: theme)
                let expectedBlend: Float = wallpaper.isNight ? 0.0 : 1.0
                let sameMonth = state.month1 == wallpaper.month && state.month2 == wallpaper.month
                check(sameMonth && state.monthBlend == 0.0 && state.nightDayBlend == expectedBlend,
                      "wallpaper \(wallpaper.id) shows other textures: \(state)")
                do {
                    // The custom color travels as `#RRGGBB` (8-bit), so it is compared as hex like in check 13.
                    let wallpaperDocument = XMBConfigDocument(name: "Wallpaper", tuning: reference, theme: theme)
                    let (decoded, report) = try XMBConfigFile.decode(XMBConfigFile.encode(wallpaperDocument))
                    let cleanImport = report.clampedKeys.isEmpty && report.invalidKeys.isEmpty && report.unknownKeys.isEmpty
                    if let back = decoded.theme {
                        let sameVariant = back.colorMode == .wallpaper && XMBWallpaper(theme: back) == wallpaper
                        let sameRest = back.timeOfDay == theme.timeOfDay && back.presetName == theme.presetName
                            && back.customColor.hexString == theme.customColor.hexString
                        check(sameVariant && sameRest && cleanImport, "wallpaper \(wallpaper.id) theme round trip failed")
                    } else {
                        check(false, "wallpaper \(wallpaper.id) theme not written")
                    }
                } catch {
                    check(false, "wallpaper \(wallpaper.id) theme decode threw: \(error.localizedDescription)")
                }
            }
            wallpaperNote = "Wallpapers: \(loaded) of 24 original textures loaded (64×32), night ones flipped "
                + "with the light part at the bottom: \(lightAtBottom) of 12."
        } else {
            check(false, "resources directory not found: the 24 wallpapers cannot be checked")
        }
        // The clock-driven modes keep their schedule: the default theme (`yoake` preset) shows the day texture, the
        // `night` preset the night texture, PS3 auto follows the hour.
        check(XMBBackgroundState.resolve(theme: .standard).nightDayBlend == 1.0,
              "default theme (yoake preset) does not show the day texture")
        var nightPresetTheme = XMBThemeSnapshot.standard
        nightPresetTheme.presetName = "night"
        check(XMBBackgroundState.resolve(theme: nightPresetTheme).nightDayBlend == 0.0,
              "night preset does not show the night texture")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? utc.timeZone
        if let midnight = utc.date(from: DateComponents(year: 2026, month: 9, day: 5, hour: 0, minute: 30)),
           let afternoon = utc.date(from: DateComponents(year: 2026, month: 9, day: 5, hour: 13, minute: 30)) {
            var autoTheme = XMBThemeSnapshot.standard
            autoTheme.colorMode = .ps3Auto
            let night = XMBBackgroundState.resolve(theme: autoTheme, date: midnight, calendar: utc)
            let day = XMBBackgroundState.resolve(theme: autoTheme, date: afternoon, calendar: utc)
            check(night.month1 == 9 && night.month2 == 10 && night.monthBlend == 0.0
                    && night.nightDayBlend == 0.0 && day.nightDayBlend == 1.0,
                  "PS3 auto background schedule wrong: \(night), \(day)")
        } else {
            check(false, "self-test dates could not be built")
        }

        if failures.isEmpty {
            print("OSXMB config self-test passed: \(checks) checks, \(specs.count) configurator parameters, \(XMBTuning.builtInPresets.count) presets.")
            if let note = defaultConfigNote {
                print(note)
            }
            if let note = wallpaperNote {
                print(note)
            }
            print(String(format: "Firmware wave: %.2f of the mesh on screen, median depth %.2f, %.5f NDC per frame.",
                         waveStats.onScreenShare, waveStats.medianDepth, waveStats.medianMotion))
            return true
        }
        print("OSXMB config self-test FAILED (\(failures.count) of \(checks) checks):")
        for failure in failures {
            print("  - \(failure)")
        }
        return false
    }

    /// Moves one parameter to a clearly different, JSON-exact value inside its range.
    private static func mutate(_ tuning: inout XMBTuning, _ spec: XMBTuningSpec) {
        let reference = XMBTuning.defaults
        switch spec.control {
        case .slider(let kp, let range, let step, _):
            let base = reference[keyPath: kp]
            let span = range.upperBound - range.lowerBound
            let delta = max(span * 0.37, step * 2.0)
            var target = base + delta
            if target > range.upperBound {
                target = base - delta
            }
            target = min(max(target, range.lowerBound), range.upperBound)
            tuning[keyPath: kp] = (target * 10_000.0).rounded() / 10_000.0
        case .toggle(let kp):
            tuning[keyPath: kp] = !reference[keyPath: kp]
        case .color(let kp):
            let base = reference[keyPath: kp]
            let alternative = XMBColorRGB(r: 0.2, g: 0.6, b: 0.4)
            tuning[keyPath: kp] = (base.hexString == alternative.hexString) ? XMBColorRGB(r: 0.9, g: 0.1, b: 0.3) : alternative
        case .choice(let kp, let options):
            let base = reference[keyPath: kp]
            if let other = options.first(where: { $0.value != base }) {
                tuning[keyPath: kp] = other.value
            }
        }
    }

    /// Keys whose values are not bit-identical.
    private static func differingKeys(_ a: XMBTuning, _ b: XMBTuning) -> [String] {
        XMBTuning.specs.filter { spec in
            switch spec.control {
            case .slider(let kp, _, _, _):
                return a[keyPath: kp] != b[keyPath: kp]
            case .toggle(let kp):
                return a[keyPath: kp] != b[keyPath: kp]
            case .color(let kp):
                return a[keyPath: kp] != b[keyPath: kp]
            case .choice(let kp, _):
                return a[keyPath: kp] != b[keyPath: kp]
            }
        }.map { $0.key }
    }

    private static func sameValue(_ a: XMBTuning, _ b: XMBTuning, _ spec: XMBTuningSpec) -> Bool {
        switch spec.control {
        case .slider(let kp, _, _, _):
            return abs(a[keyPath: kp] - b[keyPath: kp]) < 6e-5
        case .toggle(let kp):
            return a[keyPath: kp] == b[keyPath: kp]
        case .color(let kp):
            return a[keyPath: kp].hexString == b[keyPath: kp].hexString
        case .choice(let kp, _):
            return a[keyPath: kp] == b[keyPath: kp]
        }
    }

    private static func throwsError(_ text: String) -> Bool {
        do {
            _ = try XMBConfigFile.decode(Data(text.utf8))
            return false
        } catch {
            return true
        }
    }
}
