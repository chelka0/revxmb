import Foundation
import Metal
import simd
#if canImport(Darwin)
import Darwin
#endif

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
        //     textures are uploaded exactly as stored except day 08, which is flipped (light part at the top, user
        //     request), night textures are flipped (light part at the bottom of the screen); every variant survives the
        //     theme round trip and puts only its own texture on screen.
        var wallpaperNote: String?
        if let resources = XMBResourceLocator.resourcesDirectory() {
            var loaded = 0
            var lightAtBottom = 0
            var flippedDays: [Int] = []
            var day08LightAtTop = false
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
                if wallpaper.flipsVertically {
                    check(uploaded == stored.flippedVertically(), "wallpaper \(wallpaper.id) is not flipped on upload")
                } else {
                    check(uploaded == stored, "wallpaper \(wallpaper.id) changed on upload")
                }
                let shares = "(top " + String(format: "%.3f", top) + ", bottom " + String(format: "%.3f", bottom) + ")"
                if wallpaper.isNight {
                    check(wallpaper.flipsVertically, "night wallpaper \(wallpaper.id) is not flipped")
                    check(bottom > top, "night wallpaper \(wallpaper.id): light part not at the bottom \(shares)")
                    if bottom > top {
                        lightAtBottom += 1
                    }
                } else {
                    if wallpaper.flipsVertically {
                        flippedDays.append(wallpaper.month)
                    }
                    if wallpaper.month == 8 {
                        // «переверни month_day: 08»: stored dark at the top, shown with the light part at the top
                        check(top > bottom, "day wallpaper 08: light part not at the top after the flip \(shares)")
                        day08LightAtTop = top > bottom
                    }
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

            // The two glows of the light (day) wallpapers (`XMBDayGlow`): white with a faint alpha, bright along the
            // top edge (`light_up`) / the bottom edge (`light_down`) and fading out toward the middle of the screen,
            // where their shares of the height meet.
            var glowNote = "day glows missing"
            if let glows = XMBDayGlow.load(resources: resources) {
                let top = Self.glowStats(glows.top)
                let bottom = Self.glowStats(glows.bottom)
                check(top.white && bottom.white, "day glows are not white with alpha (top \(top.white), bottom \(bottom.white))")
                check(top.maxAlpha > 0 && top.maxAlpha < 128 && bottom.maxAlpha > 0 && bottom.maxAlpha < 128,
                      "day glows are not faint: alpha up to \(top.maxAlpha) / \(bottom.maxAlpha) of 255")
                check(top.firstRowMax > 0 && top.lastRowMax <= 2,
                      "light_up is not bright along its top edge (rows \(top.firstRowMax) → \(top.lastRowMax))")
                check(bottom.lastRowMax > 0 && bottom.firstRowMax <= 2,
                      "light_down is not bright along its bottom edge (rows \(bottom.firstRowMax) → \(bottom.lastRowMax))")
                let shares = XMBDayGlow.shares(topHeight: glows.top.height, bottomHeight: glows.bottom.height)
                check(abs(shares.top + shares.bottom - 1.0) < 1e-12 && shares.top > 0.0 && shares.bottom > 0.0,
                      "day glows do not tile the screen height: \(shares)")
                glowNote = "day glows: light_up \(glows.top.width)×\(glows.top.height) over the top "
                    + String(format: "%.0f %%", shares.top * 100.0)
                    + ", light_down \(glows.bottom.width)×\(glows.bottom.height) over the bottom "
                    + String(format: "%.0f %%", shares.bottom * 100.0)
                    + " (full width), white, alpha ≤ \(max(top.maxAlpha, bottom.maxAlpha))/255"
            } else {
                check(false, "day glows missing: \(XMBDayGlow.topResourcePath), \(XMBDayGlow.bottomResourcePath)")
            }
            check(flippedDays == [8], "flipped day wallpapers \(flippedDays), expected only 08")
            let dayFlipNote = flippedDays == [8] && day08LightAtTop
                ? "day 08 flipped (light part at the top), the other 11 day ones as stored" : "day 08 NOT flipped"
            wallpaperNote = "Wallpapers: \(loaded) of 24 original textures loaded (64×32), night ones flipped "
                + "with the light part at the bottom: \(lightAtBottom) of 12; \(dayFlipNote); \(glowNote)."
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

        // 15. Theme changes (`XMBThemeTransition`): the waves and the sparkles never move with the theme — every theme
        //     drives the simulation with the default theme's scene, so a wave simulated through a run of theme switches
        //     stays bit-identical to one that never switched — and the look eases into the new theme over ~1 s
        //     (background cross-fade, wave / sparkle / HDR look), ending exactly on it.
        var themeNote: String?
        if let presets = XMBResourceLocator.loadPresetBundle(),
           let noon = utc.date(from: DateComponents(year: 2026, month: 9, day: 5, hour: 13, minute: 30)),
           let dusk = utc.date(from: DateComponents(year: 2026, month: 9, day: 5, hour: 18, minute: 0)),
           let laterDusk = utc.date(from: DateComponents(year: 2026, month: 9, day: 5, hour: 18, minute: 40)),
           let monthEnd = utc.date(from: DateComponents(year: 2026, month: 9, day: 30, hour: 23, minute: 59, second: 59)),
           let monthStart = utc.date(from: DateComponents(year: 2026, month: 10, day: 1, hour: 0, minute: 0, second: 1)) {
            // Every kind of theme: the default, all raw presets, PS3 auto, fixed months, custom colours, all 24 wallpapers
            var themes: [XMBThemeSnapshot] = [.standard]
            for name in presets.overrides.keys.sorted() {
                var preset = XMBThemeSnapshot.standard
                preset.presetName = name
                themes.append(preset)
            }
            var autoTheme = XMBThemeSnapshot.standard
            autoTheme.colorMode = .ps3Auto
            themes.append(autoTheme)
            for choice in [XMBTimeOfDayChoice.yoake, .day, .higure, .night] {
                var fixed = XMBThemeSnapshot.standard
                fixed.colorMode = .fixedMonth
                fixed.month = 7
                fixed.timeOfDay = choice
                themes.append(fixed)
                var custom = fixed
                custom.colorMode = .customColor
                custom.customColor = XMBColorRGB(r: 0.9, g: 0.2, b: 0.3)
                themes.append(custom)
            }
            themes += XMBWallpaper.all.map { $0.theme() }

            // The scene of the waves is the default theme's, so the default look did not change
            let scene = XMBResolvedParams.from(base: presets.default, override: presets.overrides[XMBThemeSnapshot.standard.presetName])
            var switcher = XMBThemeTransition(bundle: presets)
            var holder = XMBThemeTransition(bundle: presets)
            check(switcher.simulation == scene, "wave scene is not the default theme's (\(XMBThemeTransition.waveScenePreset))")
            let resting = switcher.restingFrame(theme: .standard, date: noon, calendar: utc)
            check(resting.look == scene && resting.target == scene && resting.previousBackgroundWeight == 0.0,
                  "the default theme no longer shows its own scene as is")

            // A wave through a theme switch every 0.1 s vs a wave that never switched (+ control: the themes' own scenes)
            let steady = XMBSplineSimulator(numU: 128, numV: 64)
            let switching = XMBSplineSimulator(numU: 128, numV: 64)
            let control = XMBSplineSimulator(numU: 128, numV: 64)
            var switches = 0
            var lastSerial = 0
            var sameSimulation = true
            for frame in 0..<(themes.count * 6) {
                let now = 100.0 + Double(frame) / 60.0
                let held = holder.frame(theme: .standard, date: noon, now: now, calendar: utc)
                let switched = switcher.frame(theme: themes[frame / 6], date: noon, now: now, calendar: utc)
                if switched.serial != lastSerial {
                    switches += 1
                    lastSerial = switched.serial
                }
                sameSimulation = sameSimulation && held.simulation == scene && switched.simulation == scene
                steady.update(time: Float(now), dt: 1.0 / 60.0, aspect: 16.0 / 9.0, params: held.simulation)
                switching.update(time: Float(now), dt: 1.0 / 60.0, aspect: 16.0 / 9.0, params: switched.simulation)
                control.update(time: Float(now), dt: 1.0 / 60.0, aspect: 16.0 / 9.0, params: switched.target)
            }
            check(switches == themes.count - 1, "\(switches) theme fades started for \(themes.count - 1) theme changes")
            check(sameSimulation, "a theme drove the wave / sparkle simulation with its own scene")
            check(Self.sameBytes(steady.vertices, switching.vertices), "the waves moved when the theme changed")
            check(!Self.sameBytes(steady.vertices, control.vertices),
                  "control failed: the themes' own scenes do not move the wave, so the check above proves nothing")

            // A change fades over ~1 s (smoothstep) from exactly what was on screen and ends exactly on the new theme
            var fade = XMBThemeTransition(bundle: presets)
            var nightPreset = XMBThemeSnapshot.standard
            nightPreset.presetName = "night"
            let nightLook = fade.restingFrame(theme: nightPreset, date: noon, calendar: utc).target
            check(nightLook.exposure != scene.exposure && nightLook.brightness != scene.brightness,
                  "control failed: the night and default looks are equal")
            _ = fade.frame(theme: .standard, date: noon, now: 10.0, calendar: utc)
            let start = fade.frame(theme: nightPreset, date: noon, now: 20.0, calendar: utc)
            let half = fade.frame(theme: nightPreset, date: noon, now: 20.5, calendar: utc)
            let late = fade.frame(theme: nightPreset, date: noon, now: 20.95, calendar: utc)
            let end = fade.frame(theme: nightPreset, date: noon, now: 21.0, calendar: utc)
            let after = fade.frame(theme: nightPreset, date: noon, now: 25.0, calendar: utc)
            check(start.serial == 1 && start.previousBackgroundWeight == 1.0 && start.look == scene,
                  "a theme change jumped instead of starting a fade (previous background \(start.previousBackgroundWeight))")
            check(abs(half.previousBackgroundWeight - 0.5) < 1e-6
                    && abs(half.look.exposure - (scene.exposure + nightLook.exposure) * 0.5) < 1e-5
                    && abs(half.look.brightness - (scene.brightness + nightLook.brightness) * 0.5) < 1e-5,
                  "theme fade midpoint wrong: previous background \(half.previousBackgroundWeight), exposure \(half.look.exposure)")
            check(late.previousBackgroundWeight > 0.0 && late.previousBackgroundWeight < 0.01,
                  "theme fade is not ~1 s long: \(late.previousBackgroundWeight) of the previous background left at 0.95 s")
            check(end.previousBackgroundWeight == 0.0 && end.look == nightLook && end.target == nightLook,
                  "theme fade does not end exactly on the new theme")
            check(after.serial == 1 && after.previousBackgroundWeight == 0.0 && after.look == nightLook,
                  "theme fade restarted on its own")

            // A change in the middle of a fade continues from what is on screen (no jump back)
            var dayPreset = XMBThemeSnapshot.standard
            dayPreset.presetName = "day"
            _ = fade.frame(theme: dayPreset, date: noon, now: 30.0, calendar: utc)
            let midway = fade.frame(theme: dayPreset, date: noon, now: 30.4, calendar: utc)
            let swapped = fade.frame(theme: nightPreset, date: noon, now: 30.4 + 1.0 / 60.0, calendar: utc)
            check(swapped.serial == midway.serial + 1 && swapped.look == midway.look && swapped.previousBackgroundWeight == 1.0,
                  "a theme change during a fade jumped")

            // The PS3 clock is no theme change: it follows directly, without a fade
            var clock = XMBThemeTransition(bundle: presets)
            let duskFrame = clock.frame(theme: autoTheme, date: dusk, now: 1.0, calendar: utc)
            let laterFrame = clock.frame(theme: autoTheme, date: laterDusk, now: 1.0 + 1.0 / 60.0, calendar: utc)
            check(laterFrame.serial == duskFrame.serial && laterFrame.previousBackgroundWeight == 0.0
                    && laterFrame.look == laterFrame.target && laterFrame.target != duskFrame.target,
                  "the PS3 clock started a theme fade instead of following directly")

            // A new calendar month cross-fades too (PS3 auto, raw presets, custom colour show the calendar month)
            var rollover = XMBThemeTransition(bundle: presets)
            let lastDay = rollover.frame(theme: autoTheme, date: monthEnd, now: 3.0, calendar: utc)
            let firstDay = rollover.frame(theme: autoTheme, date: monthStart, now: 3.0 + 1.0 / 60.0, calendar: utc)
            check(lastDay.background.month1 == 9 && firstDay.background.month1 == 10
                    && firstDay.serial == lastDay.serial + 1 && firstDay.previousBackgroundWeight == 1.0,
                  "the calendar month rollover is not cross-faded")

            // The custom colour follows the picker (drags included) and settles on a new colour within ~1 s
            var tint = XMBThemeTransition(bundle: presets)
            var red = XMBThemeSnapshot.standard
            red.colorMode = .customColor
            red.customColor = XMBColorRGB(r: 1.0, g: 0.0, b: 0.0)
            var blue = red
            blue.customColor = XMBColorRGB(r: 0.0, g: 0.0, b: 1.0)
            let atRest = tint.frame(theme: red, date: noon, now: 0.0, calendar: utc)
            var firstStep = atRest
            var oneSecond = atRest
            var settled = atRest
            for frame in 1...180 {
                let shown = tint.frame(theme: blue, date: noon, now: Double(frame) / 60.0, calendar: utc)
                if frame == 1 {
                    firstStep = shown
                }
                if frame == 60 {
                    oneSecond = shown
                }
                settled = shown
            }
            let blueRGB = SIMD3<Float>(0.0, 0.0, 1.0)
            check(atRest.customColor == SIMD3<Float>(1.0, 0.0, 0.0), "custom colour not shown as is at rest")
            check(settled.serial == atRest.serial, "custom colour edits restart the cross-fade (the picker would freeze)")
            check(firstStep.customColor.z > 0.0 && firstStep.customColor.z < 0.2,
                  "custom colour jumped instead of easing: \(firstStep.customColor)")
            check(simd_length(oneSecond.customColor - blueRGB) < 0.035,
                  "custom colour still far from the new one after 1 s: \(oneSecond.customColor)")
            check(settled.customColor == blueRGB, "custom colour does not settle exactly: \(settled.customColor)")

            themeNote = "Theme changes: waves bit-identical through \(switches) theme switches (\(themes.count) themes), "
                + String(format: "look and background fade %.1f s (%.2f at 0.5 s), ending exactly on the new theme.",
                         XMBThemeTransition.duration, 1.0 - half.previousBackgroundWeight)
        } else {
            check(false, "presets.json or the self-test dates unavailable: theme changes cannot be checked")
        }

        // 16. Startup animation (`XMBStartupAnimation`, user request): black for 1 s, the waves fade in over 2 s, 1 s of
        //     waves alone, then the background fades in over 1 s; one clock, started by the first frame.
        var startupNote: String?
        do {
            typealias Startup = XMBStartupAnimation
            func near(_ a: Float, _ b: Float) -> Bool {
                abs(a - b) < 1e-6
            }
            let keyTimes: [(time: Double, waves: Float, background: Float)] = [
                (-1.0, 0.0, 0.0), (0.0, 0.0, 0.0), (0.5, 0.0, 0.0), (1.0, 0.0, 0.0),  // black
                (2.0, 0.5, 0.0), (3.0, 1.0, 0.0), (3.5, 1.0, 0.0), (4.0, 1.0, 0.0),  // waves fade in, then alone
                (4.5, 1.0, 0.5), (5.0, 1.0, 1.0), (60.0, 1.0, 1.0)                   // background fades in
            ]
            for key in keyTimes {
                let levels = Startup.levels(elapsed: key.time)
                check(near(levels.waves, key.waves) && near(levels.background, key.background),
                      "startup at \(key.time) s: waves \(levels.waves), background \(levels.background) "
                        + "(expected \(key.waves), \(key.background))")
            }
            check(Startup.levels(elapsed: .nan) == .hidden, "startup at NaN s is not hidden")
            check(Startup.wavesStart == 1.0 && Startup.backgroundStart == 4.0 && Startup.duration == 5.0,
                  "startup timeline is not 1 / 4 / 5 s")
            // 1 ms steps over 0…6 s: never going back, black for the first second, the background only after the hold
            // and only once the waves are fully shown
            var previous = XMBStartupLevels.hidden
            var monotonic = true
            var blackFirst = true
            var backgroundAfterHold = true
            var wavesBeforeBackground = true
            for step in 0...6000 {
                let time = Double(step) / 1000.0
                let levels = Startup.levels(elapsed: time)
                if levels.waves < previous.waves || levels.background < previous.background {
                    monotonic = false
                }
                if time <= 1.0 && levels != .hidden {
                    blackFirst = false
                }
                if time <= 4.0 && levels.background != 0.0 {
                    backgroundAfterHold = false
                }
                if levels.background > 0.0 && levels.waves != 1.0 {
                    wavesBeforeBackground = false
                }
                previous = levels
            }
            check(monotonic, "startup levels go down somewhere")
            check(blackFirst, "startup: something shows during the first second")
            check(backgroundAfterHold, "startup: the background shows before 4 s")
            check(wavesBeforeBackground, "startup: the background fades in before the waves are fully shown")
            // The clock starts with the first frame; later frames (any display) are timed from it
            let clock = XMBStartupClock()
            check(clock.startTime == nil, "startup clock started before the first frame")
            let first = clock.levels(now: 1000.0)
            let middle = clock.levels(now: 1002.0)
            let late = clock.levels(now: 1005.0)
            check(first == .hidden && near(middle.waves, 0.5) && middle.background == 0.0 && late == .shown
                    && clock.startTime == 1000.0,
                  "startup clock: \(first), \(middle), \(late), start \(String(describing: clock.startTime))")
            startupNote = "Startup: black 0–1 s, waves fade in 1–3 s (0.50 at 2 s), waves alone 3–4 s, "
                + "background fades in 4–5 s (0.50 at 4.5 s), then fully shown; one clock from the first frame."
        }

        // 17. Shutdown animation (`XMBShutdownAnimation`, user request): the picture fades to black in 2 s, then the
        //     black windows fade out in 1 s and the app quits; a logout / restart / shutdown quits at once.
        var shutdownNote: String?
        do {
            typealias Shutdown = XMBShutdownAnimation
            func near(_ a: Float, _ b: Float) -> Bool {
                abs(a - b) < 1e-6
            }
            let keyTimes: [(time: Double, scene: Float, window: Float, finished: Bool)] = [
                (-1.0, 1.0, 1.0, false), (0.0, 1.0, 1.0, false),                          // not started yet
                (1.0, 0.5, 1.0, false), (2.0, 0.0, 1.0, false),                           // fade to black
                (2.5, 0.0, 0.5, false), (2.999, 0.0, 0.0, false),                         // the black window fades out
                (3.0, 0.0, 0.0, true), (10.0, 0.0, 0.0, true)                             // quit
            ]
            for key in keyTimes {
                let levels = Shutdown.levels(elapsed: key.time)
                let windowOK = key.time == 2.999 ? levels.window < 1e-4 : near(levels.window, key.window)
                check(near(levels.scene, key.scene) && windowOK && levels.finished == key.finished,
                      "shutdown at \(key.time) s: \(levels) (expected scene \(key.scene), window \(key.window), "
                        + "finished \(key.finished))")
            }
            check(Shutdown.levels(elapsed: .nan) == .normal, "shutdown at NaN s is not the normal state")
            check(Shutdown.fadeToBlackDuration == 2.0 && Shutdown.windowFadeDuration == 1.0 && Shutdown.duration == 3.0,
                  "shutdown timeline is not 2 + 1 s")
            // 1 ms steps over 0…3.5 s: never brightening, the window fades only once the picture is black, quit at 3 s
            var previous = XMBShutdownLevels.normal
            var monotonic = true
            var windowAfterBlack = true
            var quitAtEnd = true
            for step in 0...3500 {
                let time = Double(step) / 1000.0
                let levels = Shutdown.levels(elapsed: time)
                if levels.scene > previous.scene || levels.window > previous.window {
                    monotonic = false
                }
                if levels.window < 1.0 && levels.scene != 0.0 {
                    windowAfterBlack = false
                }
                if levels.finished != (time >= 3.0) {
                    quitAtEnd = false
                }
                previous = levels
            }
            check(monotonic, "shutdown levels go up somewhere")
            check(windowAfterBlack, "shutdown: the window fades before the picture is black")
            check(quitAtEnd, "shutdown: the app would not quit exactly at 3 s")
            // Quit policy: a second request is ignored; the system (logout / restart / shutdown) and an app without a
            // wallpaper on screen quit at once; otherwise the animation plays
            var policyOK = true
            for running in [false, true] {
                for system in [false, true] {
                    for onScreen in [false, true] {
                        let decision = Shutdown.decision(alreadyRunning: running, systemQuit: system, wallpaperOnScreen: onScreen)
                        let expected: XMBShutdownAnimation.QuitDecision =
                            running ? .ignore : ((system || !onScreen) ? .quitNow : .animate)
                        if decision != expected {
                            policyOK = false
                        }
                    }
                }
            }
            check(policyOK && Shutdown.decision(alreadyRunning: false, systemQuit: true, wallpaperOnScreen: true) == .quitNow,
                  "shutdown quit policy is wrong")
            // The clock: normal until a quit request; a second request keeps the first start
            let clock = XMBShutdownClock()
            let before = clock.levels(now: 50.0)
            clock.begin(now: 100.0)
            let middle = clock.levels(now: 101.0)
            clock.begin(now: 101.5)
            let end = clock.levels(now: 103.0)
            check(before == .normal && clock.isRunning && near(middle.scene, 0.5) && middle.window == 1.0
                    && end == .done && clock.startTime == 100.0,
                  "shutdown clock: \(before), \(middle), \(end), start \(String(describing: clock.startTime))")
            shutdownNote = "Shutdown: picture fades to black 0–2 s (0.50 at 1 s), black windows fade out 2–3 s "
                + "(0.50 at 2.5 s), quit at 3 s; logout / restart / shutdown and a second request never wait."
        }

        // 18. Single instance (§3.9): a second copy gets an error instead of drawing a second wallpaper. The lock is
        //     `flock` on a file, so the kernel drops it when the owner dies; `--selftest` never takes the real one.
        var singleInstanceNote: String?
        do {
            let lockName = XMBSingleInstanceLock.fileName
            check(lockName == "osxmb.lock", "lock file name is \(lockName)")
            let defaultLock = XMBSingleInstanceLock.defaultLockURL
            check(defaultLock.lastPathComponent == lockName
                    && defaultLock.deletingLastPathComponent().lastPathComponent == "OSXMB"
                    && defaultLock.path.contains("Application Support"),
                  "default lock path is \(defaultLock.path)")
            // The same directory as the config library (`~/Library/Application Support/OSXMB/Configs`)
            let lockDirectory = defaultLock.deletingLastPathComponent()
            let libraryDirectory = XMBConfiguratorModel.libraryDirectory.deletingLastPathComponent()
            check(lockDirectory.lastPathComponent == "OSXMB"
                    && lockDirectory.lastPathComponent == libraryDirectory.lastPathComponent
                    && defaultLock.path.hasSuffix("/OSXMB/\(lockName)"),
                  "lock lives in \(lockDirectory.path), the config library in \(libraryDirectory.path)")

            let directory = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("osxmb-selftest-\(getpid())", isDirectory: true)
            let path = directory.appendingPathComponent(lockName)
            let first = XMBSingleInstanceLock()
            let second = XMBSingleInstanceLock()
            defer {
                first.release()
                second.release()
                try? FileManager.default.removeItem(at: directory)
            }
            let taken = first.acquire(at: path)
            check(taken == .acquired && first.isHeld, "first acquire gave \(taken)")
            // The owner's PID is published in the file for the error text of the next copy
            check(XMBSingleInstanceLock.pidOfHolder(at: path) == getpid(),
                  "lock file does not hold our pid (\(String(describing: try? String(contentsOf: path, encoding: .utf8))))")
            let blocked = second.acquire(at: path)
            check(blocked == .alreadyRunning(pid: getpid(), lockPath: path.path) && !second.isHeld,
                  "second acquire gave \(blocked) instead of alreadyRunning(pid \(getpid()))")
            // Acquiring twice on one lock object keeps the first lock (no self-conflict)
            check(first.acquire(at: path) == .acquired && first.isHeld, "re-acquiring our own lock failed")
            first.release()
            check(!first.isHeld && second.acquire(at: path) == .acquired && second.isHeld,
                  "the lock did not pass to the next copy after release")
            second.release()

            // An unusable lock (a regular file where the directory should be) must not stop the app: fail open
            let blocking = directory.appendingPathComponent("blocking-file")
            try? Data("x".utf8).write(to: blocking)
            let broken = XMBSingleInstanceLock()
            let brokenOutcome = broken.acquire(at: blocking.appendingPathComponent(lockName))
            if case .unavailable(let reason, let reportedPath) = brokenOutcome {
                check(!broken.isHeld && reportedPath == blocking.appendingPathComponent(lockName).path
                        && !reason.isEmpty, "unusable lock reported \(brokenOutcome)")
            } else {
                check(false, "unusable lock gave \(brokenOutcome) instead of unavailable")
            }

            // A stale PID (owner gone) is not reported as a running client; garbage is not a PID at all
            let stale = directory.appendingPathComponent("stale.lock")
            try? Data("not-a-pid\n".utf8).write(to: stale)
            check(XMBSingleInstanceLock.pidOfHolder(at: stale) == nil, "garbage in the lock file reads as a pid")
            try? Data("99999\n".utf8).write(to: stale)
            check(XMBSingleInstanceLock.pidOfHolder(at: stale) == nil || kill(99_999, 0) == 0,
                  "a dead pid is reported as the running client")

            // The error text names the running client and the lock, so the user knows what to close
            let withPID = XMBSingleInstanceLock.report(pid: 4242, lockPath: "/tmp/osxmb.lock")
            let withoutPID = XMBSingleInstanceLock.report(pid: nil, lockPath: "/tmp/osxmb.lock")
            check(withPID.title == "OSXMB уже запущен"
                    && withPID.message.contains("4242") && withPID.message.contains("/tmp/osxmb.lock")
                    && withPID.message.contains("Выход") && withPID.consoleLine.contains("4242")
                    && withPID != withoutPID && !withoutPID.message.contains("PID"),
                  "already-running error text: \(withPID.title) / \(withPID.message)")
            singleInstanceNote = "Single instance: flock on ~/Library/Application Support/OSXMB/osxmb.lock — the second "
                + "copy gets a critical error (PID of the running client named) and exits with a failure status, "
                + "drawing nothing and saving nothing; the lock is dropped by the kernel on crash; --selftest skips it."
        }

        // 19. Wave tempo drift (§3.10, user request): every 2–5 min the waves speed up or slow down slightly for 5 s.
        //     The tempo is the number of fixed 60 Hz steps, so the firmware step itself stays untouched.
        var waveDriftNote: String?
        do {
            typealias Drift = XMBWaveDrift
            func near(_ a: Float, _ b: Float, _ tolerance: Float = 1e-6) -> Bool {
                abs(a - b) <= tolerance
            }
            // Constants of the request: 2–5 min apart, 5 s long, "slightly" = 5–15 %
            check(Drift.minGap == 120.0 && Drift.maxGap == 300.0, "drift gap is \(Drift.minGap)…\(Drift.maxGap) s")
            check(Drift.eventDuration == 5.0 && Drift.rampDuration == 0.8,
                  "drift event is \(Drift.eventDuration) s with \(Drift.rampDuration) s ramps")
            check(Drift.minStrength == 0.05 && Drift.maxStrength == 0.15 && Drift.envelopeArea == 4.2,
                  "drift strength is \(Drift.minStrength)…\(Drift.maxStrength), area \(Drift.envelopeArea)")

            // Envelope: 0 outside, smoothstep 0.5 halfway up and down, 1.0 on the plateau
            for (elapsed, expected) in [(-0.1, 0.0), (0.0, 0.0), (0.4, 0.5), (0.8, 1.0), (2.5, 1.0),
                                        (4.2, 1.0), (4.6, 0.5), (5.0, 0.0), (5.1, 0.0)] {
                let value = Drift.envelope(elapsed: elapsed)
                check(near(value, Float(expected)), "drift envelope at \(elapsed) s is \(value), expected \(expected)")
            }
            check(Drift.factor(direction: 1.0, strength: 0.15, elapsed: 2.5) == 1.15
                    && Drift.factor(direction: -1.0, strength: 0.15, elapsed: 2.5) == 0.85
                    && Drift.factor(direction: 1.0, strength: 0.15, elapsed: 6.0) == 1.0
                    && Drift.factor(direction: 1.0, strength: 9.0, elapsed: 2.5) == 1.15,
                  "drift factor is wrong at the plateau, outside an event, or with an out-of-range strength")

            // Schedule: 500 events from one seed — gaps, directions, strengths, determinism
            let seed: UInt64 = 0x584D_4257_4452_4946
            var schedule = Drift.Schedule(seed: seed)
            var events: [XMBWaveDriftEvent] = []
            for _ in 0..<500 {
                events.append(schedule.nextEvent())
            }
            var gaps: [TimeInterval] = [events[0].start]
            gaps += (1..<events.count).map { events[$0].start - events[$0 - 1].end }
            let fastest = events.filter { $0.direction > 0 }.count
            let strengths = Set(events.map { $0.strength })
            let gapsInRange = gaps.allSatisfy { $0 >= Drift.minGap - 1e-9 && $0 <= Drift.maxGap + 1e-9 }
            let ordered = (1..<events.count).allSatisfy { events[$0].start > events[$0 - 1].end }
            let durations = events.allSatisfy { $0.duration == Drift.eventDuration }
            let shareOK = Double(fastest) / Double(events.count) > 0.4 && Double(fastest) / Double(events.count) < 0.6
            check(gapsInRange && ordered && durations && events[0].start >= Drift.minGap,
                  "drift schedule: gaps \(gaps.min() ?? -1)…\(gaps.max() ?? -1) s, ordered \(ordered), "
                    + "durations \(durations), first event at \(events[0].start) s")
            check(shareOK && strengths.count > 100
                    && (events.map { $0.strength }.min() ?? 0) >= Drift.minStrength
                    && (events.map { $0.strength }.max() ?? 1) <= Drift.maxStrength,
                  "drift schedule: faster \(fastest) / slower \(events.count - fastest), "
                    + "\(strengths.count) distinct strengths")
            var sameSeed = Drift.Schedule(seed: seed)
            let deterministic = events.allSatisfy { $0 == sameSeed.nextEvent() }
            var otherSeed = Drift.Schedule(seed: seed + 1)
            check(deterministic && events[0] != otherSeed.nextEvent(),
                  "drift schedule is not deterministic per seed (same seed \(deterministic))")

            // Net tempo: the drift only wobbles the waves, it does not speed the wallpaper up overall.
            // ∫ factor dt over one event = duration + direction × strength × envelopeArea.
            let twoHours = events.filter { $0.start < 7_200.0 }
            let phase = twoHours.reduce(0.0) { $0 + Double($1.direction * $1.strength) * Drift.envelopeArea }
            check(abs(phase) < 10.0, "drift shifts the wave clock by \(String(format: "%.2f", phase)) s over 2 h")

            // Clock: 1.0 before and after an event, the event's own factor in between, idempotent, one shared schedule
            let clock = XMBWaveDriftClock(seed: seed)
            let first = events[0]
            check(clock.factor(at: 0.0) == 1.0 && clock.factor(at: first.start - 0.001) == 1.0
                    && clock.eventCount == 0 && clock.currentEvent == nil,
                  "drift clock is not idle before the first event")
            let plateau = clock.factor(at: first.start + 2.5)
            let again = clock.factor(at: first.start + 2.5)
            check(plateau == again && near(plateau, first.factor(at: first.start + 2.5)) && plateau != 1.0
                    && clock.eventCount == 1 && clock.currentEvent == first,
                  "drift clock at the plateau: \(plateau) (event \(first)), count \(clock.eventCount)")
            check(clock.factor(at: first.end) == 1.0 && clock.currentEvent == nil,
                  "drift clock does not return to 1.0 at the end of the event")

            // Frame-by-frame sweep over 20 min of wave time: the factor stays inside 0.85…1.15, changes by less than
            // 0.01 per frame (no jerk), and the clock starts exactly the events the schedule promises
            let frame: TimeInterval = 1.0 / 60.0
            var previous = 1.0 as Float
            var largestStep: Float = 0
            var insideBounds = true
            var time: TimeInterval = 0
            var lastSample: TimeInterval = 0
            while time <= 1_200.0 {
                let factor = clock.factor(at: time)
                if factor < 1.0 - Drift.maxStrength || factor > 1.0 + Drift.maxStrength {
                    insideBounds = false
                }
                largestStep = max(largestStep, abs(factor - previous))
                previous = factor
                lastSample = time
                time += frame
            }
            let smooth = largestStep < 0.01
            let expectedEvents = events.filter { $0.start <= lastSample }.count
            check(insideBounds && smooth && clock.eventCount == expectedEvents,
                  "drift sweep over \(lastSample) s: bounds \(insideBounds), max step per frame \(largestStep), "
                    + "\(clock.eventCount) events instead of \(expectedEvents)")
            waveDriftNote = String(
                format: "Wave drift: waves speed up / slow down %.0f–%.0f %% for 5 s every %.0f–%.0f s of wave time "
                    + "(500 events: gaps %.1f–%.1f s, faster %d / slower %d, factor %.3f–%.3f, max %.4f per frame, "
                    + "net tempo shift over 2 h %+.2f s); sparkles, background and themes unaffected.",
                Drift.minStrength * 100, Drift.maxStrength * 100, Drift.minGap, Drift.maxGap,
                gaps.min() ?? 0, gaps.max() ?? 0, fastest, events.count - fastest,
                events.compactMap { $0.direction < 0 ? 1.0 - $0.strength : nil }.min() ?? 0,
                events.compactMap { $0.direction > 0 ? 1.0 + $0.strength : nil }.max() ?? 0,
                largestStep, phase
            )
        }

        // 20. The drift setting (§3.10): a popover toggle + strength 0…30 %. Off must be bit-identical to no drift,
        //     the default 15 % must be bit-identical to the shipped behaviour, and the schedule must not depend on it.
        var waveDriftSettingNote: String?
        do {
            typealias Drift = XMBWaveDrift
            func near(_ a: Float, _ b: Float, _ tolerance: Float = 1e-6) -> Bool {
                abs(a - b) <= tolerance
            }
            let seed: UInt64 = 0x584D_4257_4452_4946
            check(Drift.settingPercentRange == 0.0...30.0 && Drift.defaultSettingPercent == 15.0,
                  "drift setting is \(Drift.settingPercentRange), default \(Drift.defaultSettingPercent) %")
            check(Drift.minStrength == 0.05 && Drift.maxStrength == 0.15,
                  "shipped drift strength changed: \(Drift.minStrength)…\(Drift.maxStrength)")
            // Setting → scale, clamped at both ends, NaN falls back to the default
            for (percent, expected) in [(0.0, 0.0), (7.5, 0.5), (15.0, 1.0), (22.5, 1.5), (30.0, 2.0),
                                        (-5.0, 0.0), (100.0, 2.0)] {
                let scale = Drift.strengthScale(percent: percent)
                check(near(scale, Float(expected)), "drift scale at \(percent) % is \(scale), expected \(expected)")
            }
            check(Drift.strengthScale(percent: .nan) == 1.0 && Drift.strengthScale(percent: .infinity) == 2.0,
                  "a NaN / infinite drift setting is not clamped")

            // One event sampled at its plateau: off = exactly 1.0, the deviation scales with the setting, monotonic
            var schedule = Drift.Schedule(seed: seed)
            let event = schedule.nextEvent()
            let plateau = event.start + Drift.eventDuration / 2.0
            let base = event.factor(at: plateau)
            let off = event.factor(at: plateau, strengthScale: 0.0)
            let half = event.factor(at: plateau, strengthScale: 0.5)
            let twice = event.factor(at: plateau, strengthScale: 2.0)
            check(off == 1.0, "drift off gives \(off) instead of exactly 1.0")
            check(near(half - 1.0, (base - 1.0) * 0.5) && near(twice - 1.0, (base - 1.0) * 2.0),
                  "drift strength does not scale: 15 % \(base), 7.5 % \(half), 30 % \(twice)")
            let monotonic = event.direction > 0
                ? (off < half && half < base && base < twice)
                : (off > half && half > base && base > twice)
            check(monotonic, "drift strength is not monotonic (\(off), \(half), \(base), \(twice))")

            // Frame by frame around the event: the default is unchanged, off is 1.0 everywhere, 30 % stays in 0.7…1.3
            let clock = XMBWaveDriftClock(seed: seed)
            let clockOff = XMBWaveDriftClock(seed: seed)
            var defaultUnchanged = true
            var offIsOne = true
            var smallest: Float = 2.0
            var largest: Float = 0.0
            var time = event.start - 1.0
            while time <= event.end + 1.0 {
                if clock.factor(at: time) != clock.factor(at: time, strengthScale: 1.0) {
                    defaultUnchanged = false
                }
                if clockOff.factor(at: time, strengthScale: 0.0) != 1.0 {
                    offIsOne = false
                }
                let strong = clock.factor(at: time, strengthScale: 2.0)
                smallest = min(smallest, strong)
                largest = max(largest, strong)
                time += 1.0 / 60.0
            }
            check(defaultUnchanged && offIsOne,
                  "drift default changed (\(defaultUnchanged)) or off is not 1.0 (\(offIsOne))")
            check(clock.eventCount == clockOff.eventCount && clock.currentEvent == clockOff.currentEvent
                    && clock.eventCount == 1,
                  "the strength setting changes the drift schedule (\(clock.eventCount) vs \(clockOff.eventCount))")
            let deviation = max(abs(largest - 1.0), abs(smallest - 1.0))
            check(smallest >= 1.0 - 2.0 * Drift.maxStrength && largest <= 1.0 + 2.0 * Drift.maxStrength
                    && near(deviation, 2.0 * event.strength, 1e-5),
                  "drift at 30 % spans \(smallest)…\(largest) (deviation \(deviation), "
                    + "expected \(2.0 * event.strength))")
            waveDriftSettingNote = "Wave drift setting: popover toggle + strength 0–30 % (default 15 % = the shipped "
                + "5–15 %); off is bit-identical to no drift, the default is bit-identical to the factor without the "
                + "setting, 30 % doubles the deviation to \(String(format: "%.3f", 1.0 - 2.0 * Drift.maxStrength))…"
                + "\(String(format: "%.3f", 1.0 + 2.0 * Drift.maxStrength)), and the schedule ignores the setting."
        }

        // 21. Measured per-frame CPU cost of the wave pipeline on both paths + a checksum of the geometry it
        //     produces. Timings are printed, never asserted (a shared CI runner varies); the checksum is what proves
        //     that an optimization left the waves bit-identical between two runs of the same runner, and the
        //     determinism check below proves the checksum does not depend on anything but the code.
        var wavePerfNote: String?
        do {
            /// Average wall time of `body` over `iterations`, in milliseconds.
            func measure(_ iterations: Int, _ body: () -> Void) -> Double {
                let start = CFAbsoluteTimeGetCurrent()
                for _ in 0..<iterations {
                    body()
                }
                return (CFAbsoluteTimeGetCurrent() - start) * 1_000.0 / Double(iterations)
            }
            /// FNV-1a over the raw bytes of the produced vertices.
            func checksum(of sim: XMBSplineSimulator) -> UInt64 {
                sim.vertices.withUnsafeBytes { Self.fnv1a($0) }
            }
            /// A production-mesh simulator advanced by `frames` fixed 60 Hz frames under the default parameters.
            func runProductionSim(frames: Int) -> XMBSplineSimulator {
                let sim = XMBSplineSimulator()   // 512 × 192, the shipped mesh
                let params = XMBResolvedParams()
                for _ in 0..<frames {
                    sim.update(time: 0.0, dt: 1.0 / 60.0, aspect: 16.0 / 9.0, params: params)
                }
                return sim
            }

            let warmUp = 30
            let measured = 60
            let sim = runProductionSim(frames: warmUp)
            let params = XMBResolvedParams()
            let vertexCount = sim.vertices.count
            // The CPU fallback: cloth physics + the dense 99 009-vertex sheet in one call
            let cpuSurfaceMs = measure(measured) {
                sim.update(time: 0.0, dt: 1.0 / 60.0, aspect: 16.0 / 9.0, params: params)
            }
            let digest = checksum(of: sim)

            // The GPU path: the CPU stops after the physics and hands the kernel 361 control points (5776 bytes)
            let physicsMs = measure(measured) {
                sim.updatePhysics(time: 0.0, dt: 1.0 / 60.0, aspect: 16.0 / 9.0, params: params)
            }
            let ctrlCount = sim.surfaceControlPoints.count
            let ctrlBytes = ctrlCount * MemoryLayout<SIMD4<Float>>.stride
            let ctrlDestination = UnsafeMutableRawPointer.allocate(byteCount: ctrlBytes, alignment: 16)
            defer { ctrlDestination.deallocate() }
            var ctrlUpload = Array(repeating: SIMD4<Float>.zero, count: ctrlCount)
            let uploadMs = measure(measured) {
                let points = sim.surfaceControlPoints
                for i in 0..<points.count {
                    ctrlUpload[i] = SIMD4<Float>(points[i], 0.0)
                }
                ctrlUpload.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        ctrlDestination.copyMemory(from: base, byteCount: ctrlBytes)
                    }
                }
            }
            // Sparkles while the sheet lives on the GPU: ~30 spawns per frame, up to 7 surface points each
            let spawnMs = measure(measured) {
                for i in 0..<200 {
                    _ = sim.surfaceVertex(index: (i * 7919) % vertexCount)
                }
            }

            // The upload copy of the whole vertex buffer, once per frame
            let bytes = vertexCount * MemoryLayout<XMBSplineSimulator.PackedWaveVertex>.stride
            let destination = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
            defer { destination.deallocate() }
            let copyMs = measure(measured) {
                sim.vertices.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        destination.copyMemory(from: base, byteCount: bytes)
                    }
                }
            }

            // The other per-frame CPU work: the theme frame (calendar resolve + the preset look-up behind it)
            var themeFrameMs = 0.0
            var resolveMs = 0.0
            if let presets = XMBResourceLocator.loadPresetBundle() {
                var transition = XMBThemeTransition(bundle: presets)
                let theme = XMBThemeSnapshot.standard
                let date = Date(timeIntervalSince1970: 1_600_000_000)
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
                var sceneClock = 0.0
                themeFrameMs = measure(measured) {
                    sceneClock += 1.0 / 60.0
                    _ = transition.frame(theme: theme, date: date, now: sceneClock, calendar: calendar)
                }
                resolveMs = measure(measured) {
                    _ = XMBBackgroundState.resolve(theme: theme, date: date, calendar: calendar)
                }
            }

            // The sparkle step, which the CPU keeps on both paths: up to 1920 motes advanced per frame (harmonic
            // turbulence, quaternion spin, birth on the surface one vertex at a time)
            var particleMs = 0.0
            do {
                let sparkles = XMBParticleSystem(maxParticles: XMBParticleSystem.referenceCount * 2)
                let sparkleTuning = XMBParticleSystem.SparkleTuning()
                particleMs = measure(measured) {
                    sparkles.step(dt: 1.0 / 60.0, params: params, tuning: sparkleTuning, surface: sim)
                }
            }

            // The geometry is a pure function of the code and the number of steps: the same digest twice
            let again = checksum(of: runProductionSim(frames: warmUp + measured))
            check(again == digest, "the wave geometry is not deterministic: 0x\(String(digest, radix: 16)) "
                + "vs 0x\(String(again, radix: 16)) after the same \(warmUp + measured) frames")

            wavePerfNote = String(
                format: "Wave perf: %d×%d mesh (%d vertices) per 60 Hz frame — GPU surface path %.2f ms (physics "
                    + "%.2f + control points %.2f + sparkle points %.2f), CPU fallback %.2f ms (dense surface %.2f "
                    + "+ vertex copy %.2f of %d KB); both paths also pay sparkles %.2f ms, theme frame %.3f ms "
                    + "(calendar resolve %.3f ms); budget 16.67 ms, geometry digest 0x%016llx.",
                sim.numU, sim.numV, vertexCount,
                physicsMs + uploadMs + spawnMs, physicsMs, uploadMs, spawnMs,
                cpuSurfaceMs + copyMs, cpuSurfaceMs, copyMs, bytes / 1024,
                particleMs, themeFrameMs, resolveMs, digest
            )
        }

        // 22. GPU surface evaluation: the `wave_surface` kernel must build the same sheet as the CPU, and the
        //     analytic point evaluation the sparkle emitter uses must match the dense mesh bit for bit. Asserted
        //     only where a Metal device and the kernel exist — a runner without a GPU must not fail the build, it
        //     prints what it could not check.
        var gpuSurfaceNote: String?
        do {
            typealias Vertex = XMBSplineSimulator.PackedWaveVertex
            let sim = XMBSplineSimulator()
            let params = XMBResolvedParams()
            for _ in 0..<30 {
                sim.update(time: 0.0, dt: 1.0 / 60.0, aspect: 16.0 / 9.0, params: params)
            }
            let cpu = sim.vertices
            let cpuDigest = cpu.withUnsafeBytes { Self.fnv1a($0) }

            /// Relative difference of one float; the denominator never drops below 1, so zeros are covered too.
            func rel(_ a: Float, _ b: Float) -> Float {
                abs(a - b) / max(max(abs(a), abs(b)), 1.0)
            }
            /// Largest relative difference over the 12 floats of a packed vertex.
            func worstRelative(_ a: Vertex, _ b: Vertex) -> Float {
                let position = max(max(rel(a.px, b.px), rel(a.py, b.py)), max(rel(a.pz, b.pz), rel(a.pw, b.pw)))
                let normal = max(max(rel(a.nx, b.nx), rel(a.ny, b.ny)), max(rel(a.nz, b.nz), rel(a.nw, b.nw)))
                let coords = max(max(rel(a.u, b.u), rel(a.v, b.v)), max(rel(a.vx, b.vx), rel(a.vy, b.vy)))
                return max(max(position, normal), coords)
            }
            /// Bit-for-bit equality: a packed vertex is 12 floats with no padding (48 bytes, `static_assert` in
            /// `XMBShaders.msl`), so comparing the bytes compares every field exactly.
            func bitIdentical(_ a: Vertex, _ b: Vertex) -> Bool {
                var x = a
                var y = b
                return withUnsafeBytes(of: &x) { rx in
                    withUnsafeBytes(of: &y) { ry in rx.elementsEqual(ry) }
                }
            }

            // (a) The sparkle emitter's path: one vertex at a time, straight from the control points
            let samples = 2000
            var exact = 0
            var worstAnalytic: Float = 0
            var rng: UInt64 = 0x584D_4253_5552_4647    // "XMBSURFG"
            for _ in 0..<samples {
                rng ^= rng << 13
                rng ^= rng >> 7
                rng ^= rng << 17
                let idx = Int(rng % UInt64(cpu.count))
                let v = sim.surfaceVertex(index: idx)
                if bitIdentical(v, cpu[idx]) { exact += 1 }
                worstAnalytic = max(worstAnalytic, worstRelative(v, cpu[idx]))
            }
            check(exact == samples,
                  "the analytic wave surface point is not the dense mesh vertex: \(exact)/\(samples) bit-identical, "
                + "worst relative difference \(worstAnalytic)")
            check(MemoryLayout<XMBSurfaceGPU.Args>.stride == 48,
                  "XMBSurfaceGPU.Args is \(MemoryLayout<XMBSurfaceGPU.Args>.stride) bytes, the shader's SurfaceArgs "
                + "must be 48")

            // (b) The kernel over every vertex of the same frame, against the CPU mesh
            var note = "GPU surface: no Metal device here — the CPU keeps evaluating the sheet."
            if let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() {
                let bytes = cpu.count * MemoryLayout<Vertex>.stride
                do {
                    guard let url = XMBResourceLocator.shaderSourceURL(),
                          let source = try? String(contentsOf: url, encoding: .utf8) else {
                        throw NSError(domain: "osxmb", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "no shader source in the bundle"])
                    }
                    // `makeLibrary` / `makeComputePipelineState` throw instead of returning nil, so they stay out
                    // of the guard; only the truly optional calls are bound there
                    let library = try device.makeLibrary(source: source, options: nil)
                    guard let surface = XMBSurfaceGPU(device: device, library: library, simulator: sim,
                                                      framesInFlight: 1),
                          let out = device.makeBuffer(length: bytes, options: .storageModeShared),
                          let command = queue.makeCommandBuffer(),
                          surface.encode(commandBuffer: command, slot: 0, simulator: sim, output: out) else {
                        throw NSError(domain: "osxmb", code: 2,
                                      userInfo: [NSLocalizedDescriptionKey: "no wave_surface pipeline or buffer"])
                    }
                    command.commit()
                    command.waitUntilCompleted()
                    guard command.status == .completed else {
                        throw NSError(domain: "osxmb", code: 3,
                                      userInfo: [NSLocalizedDescriptionKey: "the kernel did not complete"])
                    }
                    // `contents()` is non-Optional for a buffer of non-zero length; the guard used to
                    // read as a conditional binding and failed to type-check on the CI toolchain.
                    let contents = out.contents()
                    let gpu = contents.bindMemory(to: Vertex.self, capacity: cpu.count)
                    // Per-component tolerances. Positions and texture coordinates: relative 1e-5 (the denominator
                    // of `rel` floors at 1, so this bounds the absolute difference too); a re-paired term would show
                    // 1e-3 and worse. The normal is special: `normalScale` = 112 multiplies the cross product, so the
                    // multiply-add contraction difference between the MSL and the Swift compilers (a few ulps of O(10)
                    // pre-scale products, worsened where the cross cancels) arrives as up to ~6e-4 absolute — measured
                    // 3.46e-4 in run 48134442960 and 5.65e-4 in run 48136376107 (at |ny| ≈ 111.6, i.e. 5e-6
                    // relative: invisible in the lighting). A re-paired derivative term would move the normal by
                    // 1e-1 and more, so 2e-3 still fails on a real bug with room to spare.
                    let normalAbsTolerance: Float = 2e-3
                    func fields(_ g: Vertex, _ c: Vertex) -> [(name: String, gpu: Float, cpu: Float, normal: Bool)] {
                        [("px", g.px, c.px, false), ("py", g.py, c.py, false), ("pz", g.pz, c.pz, false),
                         ("pw", g.pw, c.pw, false), ("nx", g.nx, c.nx, true), ("ny", g.ny, c.ny, true),
                         ("nz", g.nz, c.nz, true), ("nw", g.nw, c.nw, true), ("u", g.u, c.u, false),
                         ("v", g.v, c.v, false), ("vx", g.vx, c.vx, false), ("vy", g.vy, c.vy, false)]
                    }
                    var bitExact = 0
                    var worstRatio: Float = 0
                    var worstPosRatio: Float = 0
                    var worstField = ""
                    var worstAt = 0
                    var worstGpu: Float = 0
                    var worstCpu: Float = 0
                    var worstNormalAbs: Float = 0
                    for i in 0..<cpu.count {
                        let g = gpu[i]
                        let c = cpu[i]
                        if bitIdentical(g, c) { bitExact += 1 }
                        for f in fields(g, c) {
                            if f.normal { worstNormalAbs = max(worstNormalAbs, abs(f.gpu - f.cpu)) }
                            let metric = f.normal ? abs(f.gpu - f.cpu) : rel(f.gpu, f.cpu)
                            let ratio = metric / (f.normal ? normalAbsTolerance : 1e-5)
                            if !f.normal { worstPosRatio = max(worstPosRatio, ratio) }
                            if ratio > worstRatio {
                                worstRatio = ratio
                                worstField = f.name
                                worstAt = i
                                worstGpu = f.gpu
                                worstCpu = f.cpu
                            }
                        }
                    }
                    let gpuDigest = Self.fnv1a(UnsafeRawBufferPointer(start: contents, count: bytes))
                    check(worstRatio <= 1.0,
                          "the GPU wave surface is not the CPU wave surface: worst \(String(format: "%.3g", worstRatio))× "
                        + "tolerance over \(cpu.count) vertices, at vertex \(worstAt) field \(worstField) "
                        + "(gpu \(worstGpu) vs cpu \(worstCpu)); positions/coords worst \(String(format: "%.3g", worstPosRatio))× "
                        + "of 1e-5 relative, normal absolute ≤ \(normalAbsTolerance) (worst \(worstNormalAbs))")
                    note = String(
                        format: "GPU surface: %@ evaluates all %d vertices per frame — worst %.3g× tolerance vs the "
                            + "CPU mesh (positions/coords worst %.3g× of 1e-5 relative, normal absolute ≤ 2e-3: "
                            + "worst %.2e), %d/%d bit-identical, digest 0x%016llx vs CPU 0x%016llx; the analytic "
                            + "sparkle points are %d/%d bit-identical.",
                        device.name, cpu.count, worstRatio, worstPosRatio, worstNormalAbs, bitExact, cpu.count,
                        gpuDigest, cpuDigest, exact, samples
                    )
                } catch {
                    note = "GPU surface: \(device.name) is there but the kernel could not run "
                        + "(\(error.localizedDescription)) — the CPU keeps evaluating the sheet."
                }
            }
            gpuSurfaceNote = note
        }

        if failures.isEmpty {
            print("OSXMB config self-test passed: \(checks) checks, \(specs.count) configurator parameters, \(XMBTuning.builtInPresets.count) presets.")
            if let note = defaultConfigNote {
                print(note)
            }
            if let note = wallpaperNote {
                print(note)
            }
            if let note = themeNote {
                print(note)
            }
            if let note = startupNote {
                print(note)
            }
            if let note = shutdownNote {
                print(note)
            }
            if let note = singleInstanceNote {
                print(note)
            }
            // GitHub keeps only about a dozen annotations per check run, so related lines are joined into one:
            // otherwise the oldest notices (Firmware wave) and the newest (GPU surface) silently disappear.
            for group in [[waveDriftNote, waveDriftSettingNote], [wavePerfNote, gpuSurfaceNote]] {
                let lines = group.compactMap { $0 }
                if !lines.isEmpty {
                    print(lines.joined(separator: " "))
                }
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

    /// Alpha of a glow image (premultiplied RGBA8): its maximum, the maxima of the first and the last row, and whether
    /// every pixel is white (`r = g = b = a`, ±1 for rounding).
    private static func glowStats(_ image: XMBPixelImage) -> (maxAlpha: Int, firstRowMax: Int, lastRowMax: Int, white: Bool) {
        var maxAlpha = 0
        var firstRowMax = 0
        var lastRowMax = 0
        var white = true
        let stride = image.bytesPerRow
        image.rgba.withUnsafeBufferPointer { px in
            for y in 0..<image.height {
                var rowMax = 0
                for x in 0..<image.width {
                    let i = y * stride + x * 4
                    let a = Int(px[i + 3])
                    if abs(Int(px[i]) - a) > 1 || abs(Int(px[i + 1]) - a) > 1 || abs(Int(px[i + 2]) - a) > 1 {
                        white = false
                    }
                    rowMax = max(rowMax, a)
                }
                maxAlpha = max(maxAlpha, rowMax)
                if y == 0 {
                    firstRowMax = rowMax
                }
                if y == image.height - 1 {
                    lastRowMax = rowMax
                }
            }
        }
        return (maxAlpha, firstRowMax, lastRowMax, white)
    }

    /// Byte-exact comparison of two arrays of plain floats (e.g. `PackedWaveVertex`: 12 floats, no padding).
    private static func sameBytes<T>(_ a: [T], _ b: [T]) -> Bool {
        guard a.count == b.count else { return false }
        return a.withUnsafeBytes { pa in
            b.withUnsafeBytes { pb in pa.elementsEqual(pb) }
        }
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

    // MARK: - Geometry Digest

    /// FNV-1a over raw bytes: the digest the `Wave perf` and `GPU surface` notices print. Printed, never asserted
    /// across machines (libm and the GPU's fused multiply-add differ per architecture) — it identifies a run of the
    /// same runner, and here it tells the CPU mesh and the GPU mesh of one machine apart.
    private static func fnv1a(_ raw: UnsafeRawBufferPointer) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in raw {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return hash
    }
}
