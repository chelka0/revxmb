# OSXMB — PS3 XMB Waves Wallpaper for macOS

Нативный порт культовых анимированных волн («Moyou» / `lines.qrc`) из интерфейса **PlayStation 3 XMB** для **macOS 13.0+ (Ventura / Sonoma / Sequoia)** на базе **Swift + Metal + AppKit/SwiftUI**.

Приложение рендерит волны на рабочем столе позади иконок Finder на всех подключенных мониторах (включая все виртуальные рабочие столы Spaces) и управляется через компактную иконку в строке меню (Menu Bar).

---

## Что портировано из оригинальных ресурсов PS3 (`ps3_xmb_res.7z.001` + `.002`)

Из архива `resource/qgl/lines.qrc.ori` и `resource/qgl/lines.qrc` распакованы и дизассемблированы микрокоды RSX-шейдеров (`NV40 VP/FP`), SPU-модули (`spline.elf`, `particles.elf`) и таблицы параметров `.mnu`:

1. **Двойная шелковая лента B-Spline + FFD (`spline.elf` + `ffd_shader0..3.fpo` + `lines1.vpo/.fpo`)**
   - Равномерная бикубическая B-spline поверхность с аналитическими касательными и нормалями.
   - Четыре оригинальных режима деформации Free-Form Deformation (`ffd_shader0..3`), включая классический шелковый изгиб XMB (`FFD SHADER 1`).
   - Оригинальные текстуры каустики и микро-волокон Френеля (`freslut.tga`, `freslut1.tga`, `freslutstripes.tga`) с аддитивным накоплением света на складках ленты.
2. **Динамический цвет по 12 месяцам и времени суток (`back_colours0.fpo` + `back_colours1.fpo`)**
   - Все **24 оригинальные текстуры месяцев** (`textures/month_bg/rgb/01..12.dds` и `night/01..12.dds`) с квинтик-интерполяцией текселей, сдвигом солнечного блика по часам суток и плавными переходами `Night` ↔ `Yoake` (рассвет) ↔ `Day` ↔ `Higure` (закат).
   - Поддержка процедурного шейдера музыкального плеера PS3 (`music_1` / `welcome_1` — `COLOUR SHADER 1`) и пользовательского цвета (`ColorPicker`).
3. **Мерцающие радужные частицы с боке (`particles_quads.vpo/.fpo` + `proc_iridescent.tga`)**
   - 3D-вращение частиц на кватернионах, броуновский дрейф, затухание и блики от точечного источника света.
   - Трехзонный Depth-of-Field (ближний/средний/дальний фокус): расфокусированные частицы плавно превращаются в мягкие кружки боке с переливами по оригинальной текстуре `proc_iridescent.tga`.
4. **HDR Glare / хром-дисперсионный Bloom и Reinhard Tone Mapping (`GlareSourceMRT.fpo` + `Gaussian.fpo` + `ToneApplyDisplayMRT.fpo`)**
   - Рендеринг в `RGBA16Float` с раздельными радиусами размытия по каналам `R/G/B` (`GAUSSIAN RAD R/G/B` из `HDR.mnu`) и устранением бандинга градиента текстурой `Noise.tga`.

---

## Быстрая сборка и запуск на macOS

Требуется **macOS 13.0+** и установленные **Xcode Command Line Tools** (`xcode-select --install`) или Xcode.
Оригинальные текстуры и `presets.json`, извлеченные из `ps3_xmb_res.7z.*`, уже включены в `Sources/OSXMB/Resources`, поэтому сборка работает сразу из коробки:

```bash
# Собрать готовый бандл dist/OSXMB.app (Release)
./scripts/build_app.sh

# Запустить живые обои (появится иконка волн в Menu Bar)
open dist/OSXMB.app
```

Установка в `/Applications`:

```bash
cp -R dist/OSXMB.app /Applications/
```

Запуск напрямую через Swift Package Manager (например, с окном предпросмотра для отладки):

```bash
swift run -c release OSXMB --window
```

---

## Повторная распаковка ресурсов из архива PS3 (опционально)

Если нужно заново извлечь ресурсы из `ps3_xmb_res.7z.001` / `ps3_xmb_res.7z.002`:

```bash
# Через Homebrew sevenzip (или pip3 install py7zr)
brew install sevenzip
python3 scripts/extract_xmb_resources.py
```

Скрипт декомпрессирует `QRCC`/`QRCF` контейнеры `lines.qrc.ori` и `lines.qrc`, конвертирует оригинальные `TGA` и 32-битные `DDS` текстуры без потерь в `PNG` и собирает все `override/*/*.mnu` пресеты в `Sources/OSXMB/Resources/presets.json`.

---

## Возможности приложения (Menu Bar)

- **Режимы цвета**:
  - *Авто по дате и времени (PS3)* — синхронизация с системным календарем и часами macOS;
  - *Выбрать месяц и время суток* — ручной выбор любого из 12 месяцев PS3 и фазы суток (`Рассвет`, `День`, `Закат`, `Ночь`);
  - *Оригинальные пресеты `lines.qrc`* — `day`, `night`, `yoake`, `higure`, `music_1`, `welcome_1`, `coldboot1`, `coldboot2`, `bright`, `black`;
  - *Свой цвет* — произвольный оттенок с сохранением фирменного освещения и виньетки XMB.
- **Тонкая настройка рендера**: включение/плотность частиц, HDR Glare, скорость волн, яркость (`Exposure`), выбор формулы деформации (`FFD 0..3`).
- **Энергоэффективность и мультимониторность**:
  - единый общий расчет геометрии B-spline и частиц в `XMBSharedGPUCore` сразу для всех мониторов;
  - выбор `30 / 60 / 120 FPS` (поддержка ProMotion);
  - автоматическая пауза рендеринга при сне экрана, блокировке мака или смене сессии, а также снижение частоты кадров в режиме энергосбережения;
  - автозапуск при входе в систему (`SMAppService`).

---

## Структура проекта

```text
├── Package.swift                              # SwiftPM-манифест (macOS 13+, AppKit + Metal)
├── Sources/OSXMB/
│   ├── App/
│   │   ├── OSXMBApp.swift                     # Точка входа + Menu Bar (NSStatusItem + NSPopover)
│   │   └── XMBDesktopWindowManager.swift      # Окна уровня kCGDesktopWindowLevel на всех экранах
│   ├── Config/
│   │   ├── XMBPresets.swift                   # Загрузчик и интерполятор оригинальных .mnu параметров PS3
│   │   └── XMBSettings.swift                  # Настройки пользователя + автозапуск SMAppService
│   ├── Renderer/
│   │   ├── XMBMetalRenderer.swift             # Metal-пайплайн (HDR RGBA16F + Glare Bloom + ToneMap)
│   │   ├── XMBSplineSimulator.swift           # Бикубический B-Spline + порты ffd_shader0..3
│   │   └── XMBParticleSystem.swift            # Физика и кватернионы частиц из particles.elf / PARTICLES.mnu
│   ├── Shaders/
│   │   └── XMBShaders.metal                   # Metal-шейдеры фона, шелковых волн, боке-частиц и HDR
│   ├── UI/
│   │   └── XMBSettingsView.swift              # Панель настроек на SwiftUI
│   └── Resources/                             # Извлеченные текстуры и presets.json из lines.qrc
└── scripts/
    ├── extract_xmb_resources.py               # Распаковщик QRCC/QRCF, TGA, DDS и .mnu из ps3_xmb_res.7z.*
    └── build_app.sh                           # Сборка нативного бандла dist/OSXMB.app
```
