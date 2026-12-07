# AGENTS.md — Руководство по архитектуре и разработке `OSXMB`

Этот документ фиксирует точную архитектуру, математику рендеринга PS3 XMB (`lines.qrc` / `lines.qrc.ori`), достигнутые визуальные инварианты (эталон оригинального качества PS3), а также правила сборки и важные ограничения компилятора для будущих доработок.

---

## 1. Обзор проекта

**`OSXMB`** (`OSXMB.app`, Universal2 `arm64` + `x86_64`, macOS 13.0+) — нативные живые обои рабочего стола macOS на **Swift + Metal + AppKit/SwiftUI**, портирующие оригинальную сцену волн PlayStation 3 XMB (*Moyou* / `lines.qrc.ori`).

- Приложение работает как фоновый агент строки меню (`NSStatusItem`, `LSUIElement = true`, без иконки в Dock) с русскоязычным интерфейсом настроек (`XMBSettingsView.swift`) и отдельным окном **«Конфигуратор вида»** (`XMBConfiguratorView.swift`): 81 параметр волн, блесток, свечения и фона, готовые стили, экспорт/импорт конфигов `*.osxmb` (см. §5).
- Обои отрисовываются на всех подключённых мониторах в безрамочных окнах уровня `CGWindowLevelForKey(.desktopWindow) + 1` (над стандартными обоями, но строго под иконками рабочего стола и всеми окнами) с единой синхронизированной физической симуляцией в `XMBSharedGPUCore`.

---

## 2. Структура репозитория

- `Package.swift` — манифест SwiftPM (`macOS .v13`, таргет `OSXMB`, встроенные ресурсы `Sources/OSXMB/Resources` и `Sources/OSXMB/Shaders/XMBShaders.msl`).
- `ps3_xmb_res.7z.001`, `ps3_xmb_res.7z.002` — исходный архив дампов `lines.qrc` и `lines.qrc.ori` с PS3.
- `scripts/extract_xmb_resources.py` — распаковывает `lines.qrc` / `lines.qrc.ori` (контейнер `QRCF` + zlib), декодирует DDS/TGA текстуры в PNG и собирает все `.mnu`-конфиги (17 пресетов `override/*`) в `Sources/OSXMB/Resources/presets.json`.
- `scripts/build_app.sh` — собирает `dist/OSXMB.app` (`--universal` для `arm64 + x86_64`), при наличии Metal CLI предкомпилирует `default.metallib`, а также кладёт `XMBShaders.msl` в бандл для рантайм-компиляции через `MTLDevice.makeLibrary(source:)`.
- `.github/workflows/macos-build.yml` — CI на `macos-15-intel`: проверяет распаковку ресурсов, компилирует Universal2 `OSXMB.app`, запускает `OSXMB --selftest` (реестр конфигуратора, кодек `*.osxmb`, размеры uniform-структур), валидирует компиляцию всех шейдеров Metal и автоматически коммитит свежий `release/OSXMB-macOS-universal.zip` (и `.sha256`) обратно в активную ветку.
- `scripts/gen_config_reference.py` — генерирует `docs/CONFIG_REFERENCE.md` (справочник всех ключей `*.osxmb`) из реестра `XMBTuning.swift`; перезапускайте после изменения параметров конфигуратора.
- `Sources/OSXMB/`:
  - `App/OSXMBApp.swift` — точка входа (`--selftest`, `--configurator`, `--window`), `NSStatusItem` в меню-баре, popover настроек, окно конфигуратора, открытие `*.osxmb` из Finder (`application(_:open:)`), меню Edit для ⌘C/⌘V/⌘Z в текстовых полях.
  - `App/XMBDesktopWindowManager.swift` — управление desktop-level `MTKView`-окнами по всем `NSScreen` и реакция на смену экранов / сна.
  - `Config/XMBPresets.swift` — загрузка и интерполяция оригинальных параметров `BACKGROUND.mnu`, `HDR.mnu`, `LINE1.mnu`, `PARTICLES.mnu`, `PARTICLES_SPE.mnu`.
  - `Config/XMBSettings.swift` — `ObservableObject`-настройки (`UserDefaults`): режим цвета (Авто по дате/времени PS3, месяц `01..12` и время суток `yoake/day/higure/night`, 10 оригинальных пресетов `lines.qrc`, свой цвет), **`tuning: XMBTuning`** (все параметры вида, debounce-сохранение как JSON `*.osxmb` в ключ `visualTuning.v1`, миграция старых ключей popover), `tuningName`, `includeThemeInConfig`, A/B-сравнение `isComparingToReference` / `effectiveTuning`, FPS (`30/60/120`), автозапуск.
  - `Config/XMBTuning.swift` — модель конфигуратора: 81 поле (значения по умолчанию = эталон PS3), реестр `XMBTuning.specs` (ключ файла, группа, раздел, диапазон, шаг, формат), `sanitize()`, сброс, 11 готовых стилей `builtInPresets`.
  - `Config/XMBConfigFile.swift` — кодек `*.osxmb` (JSON): запись (4 знака, `#RRGGBB`, id вариантов), толерантное чтение с отчётом `XMBConfigImportReport` (ограниченные / неверные / неизвестные ключи), тема фона `XMBThemeSnapshot`.
  - `Config/XMBConfigSelfTest.swift` — `OSXMB --selftest` (CI): целостность реестра, round-trip файла, толерантный импорт, стили, размеры uniform-структур.
  - `Renderer/XMBSplineSimulator.swift` — CPU/SIMD-порт PS3 SPU `spline.elf`: 3 переплетённых слоя бикубического B-сплайна (`19×19` контрольных точек → сетка `448×192` на каждый слой) + трикубическая 3D-решётка деформации FFD `11×7×7` с 4 режимами `ffd_shader0..3.fpo`.
  - `Renderer/XMBParticleSystem.swift` — точный порт `particles.elf` (`0x06ed0..0x0724c`) + `PARTICLES.mnu`: 960 (эталон PS3, пул 1920 для плотности до 200 %) 3D-вращающихся зеркальных чешуек-блесток с эмиссией прямо с поверхности B-сплайна, 3-частотной гармонической броуновской турбулентностью (`0.37 / 0.17 / 0.31`), асимметричной кривой жизни и 3-зонным Depth-of-Field (`near` / `middle` / `far`).
  - `Renderer/XMBMetalRenderer.swift` — многопроходный HDR (`rgba16Float`) конвейер Metal.
  - `UI/XMBSettingsView.swift` — popover меню-бара (быстрые настройки, привязанные к тем же `settings.tuning.*`, счётчик изменённых параметров, кнопка конфигуратора).
  - `UI/XMBConfiguratorModel.swift` — окно конфигуратора (`XMBConfiguratorWindowController`) и его модель: импорт/экспорт (`NSOpenPanel` / `NSSavePanel`), буфер обмена, библиотека `~/Library/Application Support/OSXMB/Configs`, стили, сброс, одношаговая отмена.
  - `UI/XMBConfiguratorView.swift` — SwiftUI-интерфейс конфигуратора: боковая панель групп с поиском, строки параметров, автоматически построенные по реестру (слайдер + числовое поле + сброс), галерея стилей, панель темы фона, строка статуса.
  - `Shaders/XMBShaders.msl` — все шейдеры Metal: небо PS3 (`back_colours0/1.fpo`), скользящие шёлковые волны (`lines1.vpo/fpo` с отчётливыми границами лент), адаптивная подкраска и касательное сглаживание контуров (`wave_only_composite_fragment`), иридисцентные блестки (`particles_quads`), хроматический HDR Glare (`GlareSourceMRT` + `Gaussian`) и финальный тонмаппинг (`ToneApplyDisplayMRT` + `LinesEdge.fpo`).

---

## 3. Архитектура рендеринга и эталонные визуальные инварианты (НЕ ЛОМАТЬ!)

Текущий визуальный результат выверен бок-о-бок с видео-референсами реальной PS3 (`NDxCEV2fj-g`, `V3RgRMIkKRU`, `eLHweLgZkL0`, `Cp4VxKCFXaI`) и поинструкционным дизассемблированием `spline.elf`, `particles.elf`, `ffd_shader1.fpo`, `lines1.fpo` и `LinesEdge.fpo`. **Важно**: никогда не используйте картинки/реконструкции из поисковиков — ориентируйтесь исключительно на оригинальные файлы `lines.qrc.ori` и подлинные видеозаписи с PS3/RPCS3!

### 3.1. Геометрия и физика волн (`XMBSplineSimulator.swift`)
1. **Строго 3 переплетённых шёлковых слоя (`sheetCount = 3`)**:
   - Все 3 слоя идут вдоль единого плавного горизонтального S-силуэта, но имеют выверенный сдвиг фаз (`speedScale = 1.00 / 0.94 / 0.89`, `ffdPhaseShift = 0.0 / 0.28 / 0.52`), благодаря чему **4–6 тонких шёлковых границ лент плавно скользят и перекрещиваются** друг сквозь друга без вертикального расползания по экрану.
2. **Медитативная оригинальная кинематика `ffd_shader1.fpo` (`speedFactor = max(timestep * 0.14, 0.16)`)**:
   - Длинноволновые плавные складки (`u * 2.65`, `u * 3.85`), закруглённый профиль краёв ленты (`sin(sv * 0.58 * pi)`) и точная формула `ffd_shader1.fpo` с глубинным сдвигом фазы `sin(t - 6.28 * w)` создают гипнотическое медленное скольжение шёлка (~10.5 с на проход гребня).
3. **Ультра-высокая плотность тесселяции (`512 × 208` на слой)**:
   - В сочетании с монотонным `dX/du > 0` исключает любую угловатость силуэтов и самопересечения треугольников на 4K/5K Retina-экранах.

### 3.2. Скользящая шёлковость, повышенная гладкость и мягкий Bloom (`wave_fragment` + HDR Glare)
1. **Точный баланс `lines1.fpo` (`freslut1.png` + 408 микроволокон `freslutstripes.png`)**:
   - В `freslut1.png` синий канал (`B=255` при `u=0`) отвечает за мягкую шёлковую вуаль, а красный канал (`R=251` на пике при `u ≈ 0.055..0.063`) даёт фирменную **отчётливую, но плавную светящуюся границу складки/края волны** (`V3RgRMIkKRU`).
   - Продольные 408 нитей `freslutstripes.png` (`0.36`) создают деликатный сатиновый перелив скользящего шёлка без зернистости, а мягкий акцент кромки `ribbonBorderAccent` делает видимыми верхнюю и нижнюю границы шёлковых лент без грубого обрыва сетки (`borderFeather` на `0.0..0.22`).
2. **Повышенная гладкость контуров, лёгкое размытие и мягкий Bloom**:
   - Смягчённый гиперболический порог `smoothAbsEdotN` (`0.00032`), двойная субпиксельная растушёвка `silhouetteFeather` и касательный фильтр `wave_only_composite_fragment` (`r1 = 1.30 px`, `r2 = 2.70 px` с изотропным 8-точечным кольцом, касательные шаги `1.50 / 3.05 px`, всё × `resScale`) делают изгибы и границы волн кремово-гладкими.
   - **Шёлковая вуаль размытия `silkSoftBlur`** (нормированное 4-кольцевое ядро `c0 0.20 / r1 0.36 / r2 0.28 / r3 0.16`, sigma ≈ `1.7 px × resScale`) подмешивается на `12%` внутри волны и до `20%` на контурах (`softBlurMix = 0.12 + 0.08 * edgeFactor`), `crispBase = mix(c0, smoothTent, 0.76)`.
   - В композите волн — ореол `softWaveBloom` (`r3 = 4.50 px`, колено `(0.036, 0.018)`, усиление `(0.135, 0.175)`).
   - **Хроматический HDR Glare** (`XMBMetalRenderer.swift`): фоновый bright-pass сохраняет порог `glareThresh * 0.80` (cap `0.58`), чтобы светлый фон не замыливался; поверх добавлено **волновое шёлковое свечение** `glare_extract_fragment` (`hdrScene - bgScene`, мягкое колено `0.035`, усиление `0.55`, параметр `PostUniforms.waveGlow`); итоговый уровень `glareLevel * 0.76`.
   - **Размытие glare без «гребёнки»**: `gaussian_blur_fragment` — плотное 17-точечное раздельное гауссово ядро (`BlurKernelUniforms`, веса считает `makeChromaticGlareKernel` на CPU): пары текселей `(2k+1, 2k+2)` читаются одним билинейным отсчётом на `±(2k + 1.5)`, sigma = `3.5 × GAUSSIAN RAD R/G/B` (clamp `0.75..6.2`). Старое разреженное 9-точечное ядро (`rad * 1.14`) пропускало тексели и давало призрачные параллельные линии/цветную рябь вокруг тонких ярких краёв волн — не возвращать его.

### 3.3. Поведение блесток (`XMBParticleSystem.swift` + `particle_vertex/fragment`)
1. **Точный порт `particles.elf` (`0x06ed0..0x0724c`)**:
   - Эмиссия непосредственно с поверхности деформированного B-сплайна волны в конусе `51.87°` (`emit neg prob = 17.4%`), 3-частотный гармонический броуновский дрейф (`0.37 / 0.17 / 0.31` × `2π`), затухание `friction = 0.03055` на кадр и медленный снос вдоль течения волны.
   - 3D-вращение зеркальных чешуек на кватернионах (`spin time scale = 2.74`): в полёте пылинки мягко парят и дают короткие яркие алмазные вспышки (`pow(facetAlign, 5.0)` + `point.png` + `proc_iridescent.png`), когда грань ловит прожектор, с честным 3-зонным DoF-размытием в микро-боке вблизи/вдали.

### 3.4. Многоуровневое сглаживание (AA), защита от пересветов и адаптивная подкраска
Конвейер рендеринга кадра в `XMBMetalRenderer.swift` разделён на изолированные проходы:
1. **Pass 1A (`waveAccumTex` через 8×/4× MSAA + `[[sample_perspective]]`)**:
   - Волны рисуются в отдельный буфер `waveAccumTex` с **8× аппаратным MSAA** и по-субпиксельной интерполяцией `viewPos3` / `viewNrm3` (`[[sample_perspective]]` = полноценный SSAA на гранях и бликах).
2. **Pass 1B (`bgSceneTex`)**:
   - Динамическое небо PS3 рисуется в `bgSceneTex` и копируется блитом в `hdrSceneTex`.
3. **Pass 1C (`wave_only_composite_fragment` → `hdrSceneTex`)**:
   - **Касательное сглаживание контуров (Tangent Edge-AA) с радиусами `LinesEdge.fpo` (`r1 = 1.30 px`, `r2 = 2.70 px`) + шёлковая вуаль размытия `silkSoftBlur`**: 5-точечная фильтрация вдоль касательной к контуру сглаживает дугу, а лёгкая изотропная вуаль (12% внутри / 20% на контурах) мягко размывает границы волн (см. §3.2).
   - **Адаптивная подкраска волн под оттенок фона**:
     - По `bgSceneTex` считывается цвет неба под волной; насыщенность ограничивается в пастельный диапазон (`S_body = S_bg * 0.46`, `S_spec = S_bg * 0.20`). На красном фоне волны средне-розоватые, на полностью чёрном фоне (`black` / `#000000`) — стально-синеватые PS3 (`(0.75, 0.81, 1.00)`).
   - **Soft-knee компрессия пересечений слоёв**: `tintedWave / (1.0 + 0.65 * peak + 0.25 * tintedWave)` исключает пересветы в местах наложения 2–3 шёлковых лент.
4. **Pass 2 & Pass 3 (Particles + Хроматический HDR Glare + `LinesEdge.fpo` Tonemap)**:
   - Поверх накладываются блестки, считается хроматический блум (bright-pass фона + волновое шёлковое свечение `hdrScene - bgScene`, плотное 17-точечное гауссово ядро с дисперсией R/G/B радиусов из `HDR.mnu`, half-res ping-pong), и применяется тонмаппинг Рейнхарда с `3×3` tent-фильтром `LinesEdge.fpo` и дизерингом по `noise.png`.

---

## 4. Технические ловушки и правила сборки

1. **Таймаут тайп-чекера Swift (`Xcode 26.x`) на длинных SIMD-выражениях**:
   - Компилятор Swift зависает при проверке типов длинных цепочек арифметики `SIMD3<Float>` / `SIMD4<Float>` (например, `a * w0 + b * w1 + c * w2 + d * w3`).
   - **Правило**: всегда разбивайте векторные выражения `SIMD` на короткие промежуточные `let`-переменные по 2 слагаемых с явной аннотацией типа (`let v01: SIMD3<Float> = ...`).
2. **Сборка в Linux-песочнице vs macOS CI**:
   - В Linux-окружении нет macOS SDK (`AppKit`, `Metal`, `ServiceManagement`), поэтому финальная компиляция Universal2 (`arm64` + `x86_64`) и проверка шейдеров Metal выполняются автоматически через GitHub Actions (`.github/workflows/macos-build.yml`) при `git push origin <текущая_ветка>`.
   - В CI включён `OSXMB_STRICT_METAL=1`: ошибка компиляции `XMBShaders.msl` через `xcrun metal` валит сборку (а не тихо откатывается на runtime-компиляцию сломанного шейдера). Успешная компиляция видна в аннотациях `gh run view <id>` (`::notice title=Metal shaders::`) и по наличию `Contents/Resources/default.metallib` в `release/OSXMB-macOS-universal.zip`.
   - Структуры uniform-буферов Swift ↔ MSL должны совпадать байт-в-байт; размеры закреплены `static_assert` в MSL и проверкой `uniformLayoutReport` в `OSXMB --selftest`:
     | Swift | MSL | Байт |
     |---|---|---|
     | `MetalBackgroundUniforms` | `BackgroundUniforms` | 128 (последнее поле `tune`) |
     | `MetalWaveUniforms` | `WaveUniforms` | 112 (`material`, `material2`, `material3`) |
     | `MetalWaveTintUniforms` | `WaveTintUniforms` | 80 (композит волн: buffer 0; `particle_fragment`: buffer 1) |
     | `MetalParticleUniforms` | `ParticleUniforms` | 288 (`look`, `tintColor`, `look2`) |
     | `MetalPostUniforms` | `PostUniforms` | 80 (`waveGlow`, `extra`) |
     | `MetalBlurKernel` | `BlurKernelUniforms` | 272 (`float4` + `float4[16]`, `centerWeight.w` = число активных пар) |
     | `PackedWaveVertex` / `PackedParticleInstance` | `WaveVertex` / `ParticleInstance` | 48 / 48 |
   - При изменении любой структуры обновляйте одновременно Swift-поле, MSL-поле, `static_assert` и ожидаемый размер в `uniformLayoutReport`.
   - После успешного завершения workflow (`gh run watch <id> --exit-status`) обязательно выполните `git pull --ff-only`, чтобы подтянуть свежий скомпилированный архив `release/OSXMB-macOS-universal.zip` и `release/OSXMB-macOS-universal.zip.sha256`.
3. **Локальная сборка на Mac**:
   ```bash
   ./scripts/build_app.sh --universal
   open dist/OSXMB.app
   ```
4. **Инкрементальность изменений**:
   - При любых дальнейших визуальных корректировках правьте коэффициенты точечно поверх существующей модели `XMBSplineSimulator.swift` и `XMBShaders.msl`, не переписывая шейдер волн и геометрию сплайнов с нуля.

---

## 5. Конфигуратор вида (`XMBTuning`) — правила

1. **Единый источник истины — `XMBSettings.shared.tuning`**. Рендерер читает `settings.effectiveTuning` (во время удержания «Сравнить с PS3» — `XMBTuning.defaults`). Popover и окно конфигуратора привязаны к одним и тем же полям; отдельных «легаси»-настроек вида больше нет (`showParticles`, `waveSpeedMultiplier`, `brightnessMultiplier`, `ffdShaderMode` и т. п. остались только как ключи миграции в `loadPersistedTuning`).
2. **Каждое значение по умолчанию — точная тождественность эталона PS3**: множители `1.0`, сдвиги `0.0`, цвета/доли — исходные константы (`fallingShare = 0.1739`, `waveBloomKnee = 0.035`, цвет на чёрном фоне `(0.75, 0.81, 1.00)`). При значениях по умолчанию картинка обязана быть бит-в-бит прежней: новые ветки в шейдерах/симуляции включайте только при отличии от умолчания (как камера в `XMBSplineSimulator` или `twinkleDepth != 1.0`), а множители ставьте так, чтобы `× 1.0` / `+ 0.0` не меняли результат.
3. **Добавление параметра**: поле в `XMBTuning` → спецификация в реестре (`num` / `flag` / `color` / `pick`: ключ `section.key`, группа, раздел, диапазон, содержащий значение по умолчанию, шаг, формат) → передача в рендерер/шейдер (uniform или `WaveShapeTuning` / `SparkleTuning`) → при необходимости новые поля uniform-структур (см. §4) → `python3 scripts/gen_config_reference.py`. Интерфейс конфигуратора, сброс, поиск, счётчики и файловый формат подхватят параметр автоматически; `--selftest` сам проверит его диапазон, независимость и round-trip.
4. **Совместимость файлов**: никогда не переименовывайте и не переиспользуйте ключи `section.key` и id вариантов — старые конфиги должны открываться. Устаревший ключ удаляйте только вместе с переносом значения; при несовместимом изменении увеличивайте `XMBConfigFile.currentVersion` (файлы из будущих версий открываются с предупреждением).
5. **Формат `*.osxmb`** (UTI `io.github.chelka0.osx-xmb.config`, соответствует `public.json`, объявлен в `Info.plist` скриптом `build_app.sh`): метаданные `format = "osxmb-config"`, `version`, `name`, `app`, `createdAt`; разделы `waveMotion`, `waveShape`, `waveMaterial`, `waveEdges`, `waveColor`, `particles`, `particleMotion`, `glow`, `background`; необязательный `theme`. Импорт толерантен (недостающие ключи = PS3, ограничение диапазонов, неизвестные ключи пропускаются с отчётом; при совпадении с умолчанием числа и цвета возвращаются к точной константе), отвергает не-JSON, чужие форматы и файлы > 4 МБ. Полный справочник ключей — `docs/CONFIG_REFERENCE.md`.
6. **Блестки**: пул `XMBParticleSystem` = 1920 (`referenceCount 960 × 2`), активны первые `activeCount` (плотность 100 % = 960 как в PS3); вновь активированные пылинки рождаются с небольшой задержкой на поверхности волны. У блесток собственные часы (`particleMotion.timeScale`, мерцание — `particles.twinkleSpeed`), они не зависят от скорости волн; пауза полностью замораживает пылинки.
7. **Слои волн**: листы хранятся подряд, поэтому `activeVertexCount` / `activeIndexCount` симулятора задают частичную загрузку и отрисовку видимых слоёв; все 3 слоя продолжают симулироваться, чтобы повторное включение слоя было бесшовным.

