#!/usr/bin/env python3
"""Generates docs/CONFIG_REFERENCE.md (the `*.osxmb` parameter reference) from the Swift registry and checks that the
default config `configs/OG XMB.osxmb` (the user's file, kept verbatim — never regenerated) equals the `XMBTuning`
defaults value for value.

Parameters come from `Sources/OSXMB/Config/XMBTuning.swift` (`XMBTuning` defaults + `XMBTuning.specs`).
Re-run after adding / changing configurator parameters or defaults:

    python3 scripts/gen_config_reference.py
"""
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TUNING = ROOT / "Sources/OSXMB/Config/XMBTuning.swift"
OUTPUT = ROOT / "docs/CONFIG_REFERENCE.md"
DEFAULT_CONFIG = ROOT / "configs/OG XMB.osxmb"
DEFAULT_THEME = {"colorMode": "preset", "month": 4, "timeOfDay": "day", "preset": "yoake", "customColor": "#1F5CC7"}

SECTION_TITLES = {
    "waveMotion": "Движение волны",
    "waveShape": "Форма, слои и камера",
    "waveMaterial": "Материал и блеск",
    "waveEdges": "Края, размытие и ореол",
    "waveColor": "Цвет волн",
    "particles": "Блестки: вид",
    "particleMotion": "Блестки: движение",
    "glow": "Свечение и HDR",
    "background": "Фон",
}


def split_args(text):
    out, depth, cur, in_str, esc = [], 0, "", False, False
    for ch in text:
        if in_str:
            cur += ch
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == '"':
                in_str = False
            continue
        if ch == '"':
            in_str = True
            cur += ch
            continue
        if ch in "([{":
            depth += 1
        if ch in ")]}":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
        else:
            cur += ch
    if cur.strip():
        out.append(cur.strip())
    return out


def parse():
    src = TUNING.read_text(encoding="utf-8")
    start = src.index("public struct XMBTuning: Equatable {")
    end = src.index("public init() {}", start)
    defaults = {}
    for m in re.finditer(r"public var (\w+): (Double|Int|Bool|XMBColorRGB) = ([^\n/]+)", src[start:end]):
        name, typ, val = m.group(1), m.group(2), m.group(3).strip()
        if typ == "Double":
            defaults[name] = float(val)
        elif typ == "Int":
            defaults[name] = int(val)
        elif typ == "Bool":
            defaults[name] = val == "true"
        else:
            mm = re.match(r"XMBColorRGB\(r: ([\d.]+), g: ([\d.]+), b: ([\d.]+)\)", val)
            defaults[name] = tuple(float(x) for x in mm.groups())

    reg_start = src.index("private static let waveMotionSpecs")
    reg_end = src.index("public static let specs", reg_start)
    body = src[reg_start:reg_end]
    specs = []
    pattern = re.compile(r"\b(num|flag|color|pick)\(")
    pos = 0
    while True:
        m = pattern.search(body, pos)
        if not m:
            break
        j, depth, in_str, esc = m.end(), 1, False, False
        while depth:
            ch = body[j]
            if in_str:
                if esc:
                    esc = False
                elif ch == "\\":
                    esc = True
                elif ch == '"':
                    in_str = False
            elif ch == '"':
                in_str = True
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
            j += 1
        args = split_args(body[m.end():j - 1])
        pos = j
        spec = {
            "kind": m.group(1),
            "key": json.loads(args[0]),
            "kp": args[1].lstrip("\\."),
            "title": json.loads(args[4]),
            "help": json.loads(args[5]),
        }
        if spec["kind"] == "num":
            lo, hi = args[6].split("...")
            spec["range"] = (float(lo), float(hi))
            spec["format"] = "multiplier"
            for extra in args[7:]:
                if extra.startswith("format:"):
                    spec["format"] = extra.split(":", 1)[1].strip().lstrip(".")
        if spec["kind"] == "pick":
            spec["options"] = re.findall(r'XMBTuningChoice\((-?\d+), "([^"]*)", "([^"]*)"\)', args[6])
        specs.append(spec)
    return defaults, specs


def num(v):
    text = f"{v:.4f}".rstrip("0").rstrip(".")
    return "0" if text == "-0" else text


def shown(v, fmt):
    if fmt == "percent":
        return f"{v * 100:.0f} %"
    if fmt == "degrees":
        return f"{v:.1f}°"
    if fmt == "multiplier":
        return f"{v:.2f}×"
    return num(v)


def hex_color(c):
    return "#" + "".join(f"{int(min(max(x, 0.0), 1.0) * 255.0 + 0.5):02X}" for x in c)


def main():
    defaults, specs = parse()
    lines = [
        "# Справочник параметров конфигов OSXMB (`*.osxmb`)",
        "",
        "> Файл сгенерирован `scripts/gen_config_reference.py` из реестра `Sources/OSXMB/Config/XMBTuning.swift` — не правьте вручную.",
        "",
        f"Конфигуратор управляет **{len(specs)} параметрами**. Значения по умолчанию (столбец «По умолч.») — конфиг **OG XMB**",
        "(`configs/OG XMB.osxmb`) один в один, включая настройку волны (инерция, турбулентность, складки). Точную прошивку PS3",
        "(все множители `1`, сдвиги `0`) даёт стиль «Движок 1:1». Конфиг — обычный JSON (UTF-8); при импорте можно указывать",
        "только нужные ключи — остальные берутся из значений по умолчанию.",
        "",
        "## Структура файла",
        "",
        "```json",
        "{",
        '  "format": "osxmb-config",',
        '  "version": 2,',
        '  "name": "Мой вид OSXMB",',
        '  "waveShape": { "amplitude": 1.25, "folds": 1.2 },',
        '  "particles": { "density": 1.5, "colorMode": "custom", "color": "#FFDB9E" },',
        '  "glow": { "waveBloom": 1.4 },',
        '  "theme": { "colorMode": "fixed_month", "month": 7, "timeOfDay": "higure", "preset": "day", "customColor": "#1F5CC7" }',
        "}",
        "```",
        "",
        "- `format` / `version` / `name` / `app` / `createdAt` — метаданные (`format` должен быть `osxmb-config`, если указан).",
        "- `version` 2 — OSXMB 1.2+ (волна — порт прошивки PS3). В файлах версии 1 (OSXMB 1.1) ключи `waveMotion.speed`,",
        "  `waveMotion.inertia`, `waveMotion.turbulence`, `waveShape.amplitude`, `waveShape.folds`, `waveShape.width` относились",
        "  к старой приближённой волне и при импорте пропускаются (об этом сообщается); ключи `waveShape.layers`, `layer1..3`,",
        "  `spread` (три синтетических слоя) больше не существуют и молча игнорируются.",
        "- Числа записываются с точностью до 4 знаков; при импорте принимаются также строки с запятой (`\"1,25\"`).",
        "- Проценты хранятся долями: `0.5` = 50 %. Углы — в градусах.",
        "- Флаги: `true/false` (при импорте также `1/0`, `yes/no`, `on/off`, `да/нет`).",
        "- Цвета: `\"#RRGGBB\"` (при импорте также `[r, g, b]` в `0…1` или `0…255` и `{ \"r\": …, \"g\": …, \"b\": … }`).",
        "- Варианты: строковый id из таблицы (при импорте также название или числовое значение).",
        "- Допустим плоский вид ключа: `\"waveShape.amplitude\": 1.25` на верхнем уровне.",
        "- Значения вне диапазона ограничиваются, неизвестные ключи пропускаются — конфигуратор сообщает о каждом таком случае.",
        "- `theme` (необязательно): `colorMode` = `ps3_auto` | `wallpaper` | `fixed_month` | `preset` | `custom_color`, `month` = 1…12,",
        "  `timeOfDay` = `auto` | `yoake` | `day` | `higure` | `night`, `preset` = имя пресета `lines.qrc`, `customColor` = `#RRGGBB`.",
        "- `\"colorMode\": \"wallpaper\"` — один из 24 оригинальных фонов PS3 как есть: `month` = месяц текстуры, `timeOfDay` = `night` —",
        "  ночная текстура (перевёрнута, светлая часть внизу), любое другое значение — дневная (08 тоже перевёрнута —",
        "  светлая часть вверху; у всех дневных — свечения `light_up.png` у верхнего края и `light_down.png` у нижнего,",
        "  растянутые на всю ширину экрана). Все текстуры сглажены кубическим B-сплайном. Пример:",
        "  `\"theme\": { \"colorMode\": \"wallpaper\", \"month\": 9, \"timeOfDay\": \"night\" }`.",
        "- Тема применяется плавно: фон, оттенок волн и блесток, яркость и свечение переходят к новой теме примерно за 1 с;",
        "  волны и блестки при этом не сдвигаются (их форма, положение и темп одни для всех тем).",
        "",
    ]
    by_section = {}
    for spec in specs:
        section = spec["key"].split(".", 1)[0]
        by_section.setdefault(section, []).append(spec)
    for section, items in by_section.items():
        lines.append(f"## `{section}` — {SECTION_TITLES.get(section, section)}")
        lines.append("")
        lines.append("| Ключ | Параметр | Диапазон / значения | По умолч. | Описание |")
        lines.append("|---|---|---|---|---|")
        for spec in items:
            key = spec["key"].split(".", 1)[1]
            default = defaults[spec["kp"]]
            if spec["kind"] == "num":
                lo, hi = spec["range"]
                fmt = spec["format"]
                rng = f"`{num(lo)}` … `{num(hi)}`"
                if fmt in ("percent", "degrees"):
                    rng += f" ({shown(lo, fmt)} … {shown(hi, fmt)})"
                dflt = f"`{num(default)}`"
            elif spec["kind"] == "flag":
                rng = "`true` / `false`"
                dflt = f"`{'true' if default else 'false'}`"
            elif spec["kind"] == "color":
                rng = "`#RRGGBB`"
                dflt = f"`{hex_color(default)}`"
            else:
                rng = "<br>".join(f"`{oid}` — {title}" for _, oid, title in spec["options"])
                dflt = next((f"`{oid}`" for value, oid, _ in spec["options"] if int(value) == default), str(default))
            help_text = spec["help"].replace("|", "\\|")
            lines.append(f"| `{key}` | {spec['title']} | {rng} | {dflt} | {help_text} |")
        lines.append("")
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    OUTPUT.write_text("\n".join(lines), encoding="utf-8")
    print(f"wrote {OUTPUT.relative_to(ROOT)}: {len(specs)} parameters in {len(by_section)} sections")
    check_default_config(defaults, specs)


def file_value(spec, default):
    """The `XMBTuning` default as it appears in a config file."""
    if spec["kind"] == "num":
        return float(default)
    if spec["kind"] == "flag":
        return bool(default)
    if spec["kind"] == "color":
        return hex_color(default)
    for value, oid, _ in spec["options"]:
        if int(value) == default:
            return oid
    return default


def check_default_config(defaults, specs):
    """`configs/OG XMB.osxmb` is the user's file kept verbatim; the Swift defaults must equal it exactly."""
    config = json.loads(DEFAULT_CONFIG.read_text(encoding="utf-8"))
    problems = []
    seen = set()
    for spec in specs:
        section, key = spec["key"].split(".", 1)
        if key not in config.get(section, {}):
            problems.append(f"{spec['key']}: missing in the file")
            continue
        seen.add(spec["key"])
        raw = config[section][key]
        want = raw.upper() if spec["kind"] == "color" else (float(raw) if spec["kind"] == "num" else raw)
        have = file_value(spec, defaults[spec["kp"]])
        if want != have:
            problems.append(f"{spec['key']}: file {raw!r}, XMBTuning default {have!r}")
    for section, values in config.items():
        if isinstance(values, dict) and section != "theme":
            problems += [f"{section}.{k}: not a configurator key" for k in values if f"{section}.{k}" not in seen]
    if config.get("theme") != DEFAULT_THEME:
        problems.append(f"theme: file {config.get('theme')}, default theme {DEFAULT_THEME}")
    if config.get("name") != "OG XMB":
        problems.append(f"name: {config.get('name')!r}")
    if problems:
        raise SystemExit(f"{DEFAULT_CONFIG.relative_to(ROOT)} does not match the XMBTuning defaults:\n  " + "\n  ".join(problems))
    print(f"checked {DEFAULT_CONFIG.relative_to(ROOT)}: all {len(seen)} values, theme and name equal the defaults")


if __name__ == "__main__":
    main()
