#!/usr/bin/env python3
"""Generates docs/CONFIG_REFERENCE.md (the `*.osxmb` parameter reference) and `configs/OG XMB.osxmb` (the default
look as a config file) from the Swift registry.

The single source of truth is `Sources/OSXMB/Config/XMBTuning.swift` (`XMBTuning` defaults + `XMBTuning.specs`).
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
FORMAT_VERSION = 2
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
        f"Конфигуратор управляет **{len(specs)} параметрами**. Значения по умолчанию (столбец «По умолч.») — вид **OG XMB**",
        "(`configs/OG XMB.osxmb`). Множители движения и формы волны (`waveMotion`, `waveShape`) по умолчанию равны `1` / `0`",
        "и в точности повторяют прошивку PS3. Конфиг — обычный JSON (UTF-8); при импорте можно указывать только нужные ключи —",
        "остальные берутся из значений по умолчанию.",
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
        "- `theme` (необязательно): `colorMode` = `ps3_auto` | `fixed_month` | `preset` | `custom_color`, `month` = 1…12,",
        "  `timeOfDay` = `auto` | `yoake` | `day` | `higure` | `night`, `preset` = имя пресета `lines.qrc`, `customColor` = `#RRGGBB`.",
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
    write_default_config(defaults, specs, by_section)


def json_value(spec, default):
    if spec["kind"] == "num":
        return num(default)
    if spec["kind"] == "flag":
        return "true" if default else "false"
    if spec["kind"] == "color":
        return json.dumps(hex_color(default))
    for value, oid, _ in spec["options"]:
        if int(value) == default:
            return json.dumps(oid)
    return str(default)


def write_default_config(defaults, specs, by_section):
    """`configs/OG XMB.osxmb` in the exact layout `XMBConfigFile.encode` writes."""
    blocks = [
        '  "format": "osxmb-config"',
        f'  "version": {FORMAT_VERSION}',
        '  "name": "OG XMB"',
        '  "app": "OSXMB 1.2.0"',
        '  "createdAt": "2026-12-07T18:18:03Z"',
    ]
    for section, items in by_section.items():
        entries = [f'    "{spec["key"].split(".", 1)[1]}": {json_value(spec, defaults[spec["kp"]])}' for spec in items]
        blocks.append(f'  "{section}": {{\n' + ",\n".join(entries) + "\n  }")
    theme = [f'    "{k}": {json.dumps(v, ensure_ascii=False)}' for k, v in DEFAULT_THEME.items()]
    blocks.append('  "theme": {\n' + ",\n".join(theme) + "\n  }")
    DEFAULT_CONFIG.parent.mkdir(parents=True, exist_ok=True)
    DEFAULT_CONFIG.write_text("{\n" + ",\n".join(blocks) + "\n}\n", encoding="utf-8")
    print(f"wrote {DEFAULT_CONFIG.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
