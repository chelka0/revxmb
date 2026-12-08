#!/usr/bin/env python3
"""Generate synthetic stand-in textures so OSXMB builds and self-tests without Sony artwork.

The raster art of the PS3 firmware (the 24 `textures/month_bg` backgrounds, the `textures/TGA`
lookup tables and `particles/proc_iridescent.tga`) is Sony's copyrighted material and is **not**
distributed with this repository. `scripts/extract_xmb_resources.py` recreates the real files from a
dump of *your own* console.

This script fills the very same paths with obviously synthetic placeholders — smooth per-month
gradients, neutral lookup ramps, value noise, a radial dot — so that:

  * `swift build` / `scripts/build_app.sh` produce a runnable `dist/OSXMB.app`,
  * `OSXMB --selftest` can still verify the engine: cloth physics, the FFD lattice, the B-spline
    surface, the `wave_surface` GPU kernel, the particle system, the config codec and the uniform
    layouts do not depend on texture *content*,
  * nothing in the repository or in a CI-built bundle is Sony's pixels.

Existing files are never overwritten, so real extracted artwork always wins. The generated images
satisfy the two orientation invariants that the self-test checks for the wallpapers: night textures
are stored with their light part at the top (they are flipped on upload, so the screen shows the
light part at the bottom) and day 08 is stored with its light part at the bottom (flipped on upload,
so the screen shows it at the top).

Usage:
    python3 scripts/make_placeholder_assets.py            # create the missing ones
    python3 scripts/make_placeholder_assets.py --force    # recreate every placeholder
    python3 scripts/make_placeholder_assets.py --check    # only report what is missing
"""

from __future__ import annotations

import argparse
import math
import struct
import sys
import zlib
from pathlib import Path

RESOURCES = Path(__file__).resolve().parent.parent / "Sources" / "OSXMB" / "Resources"
TEXTURES = RESOURCES / "textures"

MONTH_WIDTH, MONTH_HEIGHT = 64, 32  # exactly what the firmware ships and the self-test asserts
LUT_WIDTH = 256
NOISE_SIZE = 256
SPRITE_SIZE = 64

# Relative paths of the Sony raster files, grouped by what stands in for them. `textures/glow/*` is
# deliberately absent: those two day glows are our own artwork and stay in the repository.
MONTHS = [f"textures/month_day/{m:02d}.png" for m in range(1, 13)] + [
    f"textures/month_night/{m:02d}.png" for m in range(1, 13)
]
LOOKUPS = [
    "textures/lut/freslut.png",
    "textures/lut/freslut0.png",
    "textures/lut/freslut1.png",
    "textures/lut/freslut2.png",
    "textures/lut/freslutstripes.png",
    "textures/lut/noise.png",
    "textures/lut/shafts.png",
]
SPRITES = ["textures/particles/point.png", "textures/particles/proc_iridescent.png"]
PLACEHOLDER_PATHS = MONTHS + LOOKUPS + SPRITES


# -------------------------------------------------------------------------------------------- PNG
def encode_png_rgba(width: int, height: int, rgba: bytes) -> bytes:
    """Encode raw RGBA8 pixels as a PNG (same lossless writer the extraction script uses)."""
    assert len(rgba) == width * height * 4

    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag)
        crc = zlib.crc32(data, crc) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    raw = bytearray()
    stride = width * 4
    for y in range(height):  # filter type 0 (None) on every scanline
        raw.append(0)
        raw += rgba[y * stride : (y + 1) * stride]
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw), 9))
        + chunk(b"IEND", b"")
    )


def clamp8(value: float) -> int:
    return max(0, min(255, int(round(value))))


def hsv_to_rgb(hue: float, saturation: float, value: float) -> tuple[float, float, float]:
    """Hue in 0..1 -> RGB in 0..1 (no colorsys dependency, keeps the script stdlib-only)."""
    if saturation <= 0.0:
        return (value, value, value)
    sector = (hue % 1.0) * 6.0
    index = int(sector)
    fraction = sector - index
    p = value * (1.0 - saturation)
    q = value * (1.0 - saturation * fraction)
    t = value * (1.0 - saturation * (1.0 - fraction))
    return [(value, t, p), (q, value, p), (p, value, t), (p, q, value), (t, p, value), (value, p, q)][index % 6]


def hash01(x: int, y: int, seed: int) -> float:
    """Deterministic value noise in 0..1 (the same spirit as the Hugo Elias hash in the shaders)."""
    n = (x * 15731 + y * 789221 + seed * 1376312589) & 0x7FFFFFFF
    n = (n * n * n * 60493) & 0x7FFFFFFF
    return (n & 0xFFFF) / 65535.0


# ------------------------------------------------------------------------------------- generators
def month_pixels(month: int, night: bool) -> bytes:
    """A 64x32 gradient with a per-month hue and the orientation the self-test expects.

    Night textures are stored light-at-top (uploaded flipped: light at the bottom of the screen);
    day 08 is stored light-at-bottom (uploaded flipped: light at the top of the screen); the other
    day textures are stored light-at-top and uploaded unchanged.
    """
    light_at_bottom = (not night) and month == 8
    top_lum, bottom_lum = (46.0, 214.0) if light_at_bottom else (214.0, 46.0)
    hue = ((month - 1) / 12.0 + (0.5 if night else 0.0)) % 1.0
    tint = hsv_to_rgb(hue, 0.62 if night else 0.38, 1.0)
    out = bytearray(MONTH_WIDTH * MONTH_HEIGHT * 4)
    for y in range(MONTH_HEIGHT):
        t = y / (MONTH_HEIGHT - 1)
        lum = top_lum + (bottom_lum - top_lum) * t
        for x in range(MONTH_WIDTH):
            ripple = 5.0 * math.sin((x / MONTH_WIDTH) * math.tau * 3.0 + month * 0.7)
            v = lum + ripple
            i = (y * MONTH_WIDTH + x) * 4
            out[i] = clamp8(v * tint[0])
            out[i + 1] = clamp8(v * tint[1])
            out[i + 2] = clamp8(v * tint[2])
            out[i + 3] = 255
    # A small deterministic marker keeps all 24 files distinguishable in the wallpaper picker.
    mx, my = (month * 5) % (MONTH_WIDTH - 3), (month * 3) % (MONTH_HEIGHT - 3)
    for dy in range(3):
        for dx in range(3):
            i = ((my + dy) * MONTH_WIDTH + (mx + dx)) * 4
            out[i] = out[i + 1] = out[i + 2] = 255
    return bytes(out)


def ramp_pixels(tint: tuple[float, float, float], gamma: float, stripes: int = 0) -> bytes:
    """A 256x1 lookup ramp: `stripes` > 0 turns it into the silk-thread profile sampled by `.r`."""
    out = bytearray(LUT_WIDTH * 4)
    for x in range(LUT_WIDTH):
        u = x / (LUT_WIDTH - 1)
        level = (0.5 + 0.5 * math.cos(u * math.tau * stripes)) if stripes else u**gamma
        out[x * 4] = clamp8(255.0 * level * tint[0])
        out[x * 4 + 1] = clamp8(255.0 * level * tint[1])
        out[x * 4 + 2] = clamp8(255.0 * level * tint[2])
        out[x * 4 + 3] = 255
    return bytes(out)


def noise_pixels(seed: int, size: int = NOISE_SIZE) -> bytes:
    """Value noise centred on 0.5 — the composite pass subtracts 0.5 to dither the gradient."""
    out = bytearray(size * size * 4)
    for y in range(size):
        for x in range(size):
            v = clamp8(128.0 + (hash01(x, y, seed) - 0.5) * 96.0)
            i = (y * size + x) * 4
            out[i] = out[i + 1] = out[i + 2] = v
            out[i + 3] = 255
    return bytes(out)


def shaft_pixels(size: int = NOISE_SIZE) -> bytes:
    """Soft vertical light shafts (a neutral stand-in for the firmware's `shafts.tga`)."""
    out = bytearray(size * size * 4)
    for y in range(size):
        fall = 1.0 - (y / (size - 1)) ** 1.6
        for x in range(size):
            u = x / (size - 1)
            shaft = 0.35 + 0.65 * (0.5 + 0.5 * math.sin(u * math.tau * 7.0)) ** 3.0
            v = clamp8(255.0 * fall * shaft)
            i = (y * size + x) * 4
            out[i] = out[i + 1] = out[i + 2] = v
            out[i + 3] = 255
    return bytes(out)


def point_pixels(size: int = SPRITE_SIZE) -> bytes:
    """A radial falloff dot — the bokeh profile sampled through `.r`."""
    out = bytearray(size * size * 4)
    centre = (size - 1) / 2.0
    for y in range(size):
        for x in range(size):
            d = math.hypot(x - centre, y - centre) / centre
            v = clamp8(255.0 * max(0.0, 1.0 - d * d) ** 1.5)
            i = (y * size + x) * 4
            out[i] = out[i + 1] = out[i + 2] = v
            out[i + 3] = 255
    return bytes(out)


def iridescent_pixels(size: int = SPRITE_SIZE) -> bytes:
    """A hue sweep — a neutral stand-in for the iridescent bokeh texture."""
    out = bytearray(size * size * 4)
    for y in range(size):
        v = 0.72 + 0.28 * (y / (size - 1))
        for x in range(size):
            r, g, b = hsv_to_rgb(x / (size - 1), 0.55, v)
            i = (y * size + x) * 4
            out[i] = clamp8(255.0 * r)
            out[i + 1] = clamp8(255.0 * g)
            out[i + 2] = clamp8(255.0 * b)
            out[i + 3] = 255
    return bytes(out)


def placeholder_for(rel_path: str) -> tuple[int, int, bytes]:
    """Width, height and RGBA pixels of the stand-in that belongs at `rel_path`."""
    name = Path(rel_path).name
    if rel_path.startswith("textures/month_day/"):
        return MONTH_WIDTH, MONTH_HEIGHT, month_pixels(int(Path(rel_path).stem), night=False)
    if rel_path.startswith("textures/month_night/"):
        return MONTH_WIDTH, MONTH_HEIGHT, month_pixels(int(Path(rel_path).stem), night=True)
    if name == "freslutstripes.png":
        return LUT_WIDTH, 1, ramp_pixels((1.0, 1.0, 1.0), 1.0, stripes=64)
    if name.startswith("freslut"):
        # Slightly different tints so the four Fresnel ramps stay distinguishable while debugging.
        tint = {
            "freslut.png": (0.85, 0.92, 1.0),
            "freslut0.png": (1.0, 0.95, 0.85),
            "freslut1.png": (0.9, 1.0, 0.95),
            "freslut2.png": (0.95, 0.9, 1.0),
        }[name]
        gamma = {"freslut.png": 1.5, "freslut0.png": 1.2, "freslut1.png": 1.8, "freslut2.png": 2.2}[name]
        return LUT_WIDTH, 1, ramp_pixels(tint, gamma)
    if name == "noise.png":
        return NOISE_SIZE, NOISE_SIZE, noise_pixels(seed=1)
    if name == "shafts.png":
        return NOISE_SIZE, NOISE_SIZE, shaft_pixels()
    if name == "point.png":
        return SPRITE_SIZE, SPRITE_SIZE, point_pixels()
    if name == "proc_iridescent.png":
        return SPRITE_SIZE, SPRITE_SIZE, iridescent_pixels()
    raise KeyError(f"no placeholder defined for {rel_path}")


def verify_orientation() -> None:
    """Assert the two invariants the self-test checks, on the pixels we are about to write."""
    def mean_luma_top_bottom(pixels: bytes) -> tuple[float, float]:
        half = MONTH_HEIGHT // 2
        sums = [0.0, 0.0]
        for y in range(MONTH_HEIGHT):
            row = 0.0
            for x in range(MONTH_WIDTH):
                i = (y * MONTH_WIDTH + x) * 4
                row += 0.2126 * pixels[i] + 0.7152 * pixels[i + 1] + 0.0722 * pixels[i + 2]
            sums[0 if y < half else 1] += row / MONTH_WIDTH
        return sums[0] / half, sums[1] / half

    for month in range(1, 13):
        top, bottom = mean_luma_top_bottom(month_pixels(month, night=True))
        assert top > bottom, f"night {month:02d} must be stored light-at-top ({top} vs {bottom})"
    top, bottom = mean_luma_top_bottom(month_pixels(8, night=False))
    assert bottom > top, f"day 08 must be stored light-at-bottom ({bottom} vs {top})"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--force", action="store_true", help="recreate every placeholder")
    parser.add_argument("--check", action="store_true", help="only report which files are missing")
    args = parser.parse_args(argv)

    missing = [rel for rel in PLACEHOLDER_PATHS if not (RESOURCES / rel).is_file()]
    if args.check:
        for rel in missing:
            print(f"missing: {rel}")
        print(f"{len(missing)} of {len(PLACEHOLDER_PATHS)} Sony artwork files are absent.")
        return 0

    if not missing and not args.force:
        print("All Sony artwork paths are already populated — nothing to placeholder.")
        return 0

    verify_orientation()
    targets = PLACEHOLDER_PATHS if args.force else missing
    written = 0
    for rel in targets:
        width, height, pixels = placeholder_for(rel)
        path = RESOURCES / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(encode_png_rgba(width, height, pixels))
        written += 1
    print(
        f"Wrote {written} SYNTHETIC placeholder textures under {TEXTURES.relative_to(RESOURCES.parent.parent)}"
        f" ({MONTH_WIDTH}x{MONTH_HEIGHT} month gradients, {LUT_WIDTH}px lookup ramps,"
        f" {NOISE_SIZE}px noise/shafts, {SPRITE_SIZE}px sprites)."
    )
    print(
        "These are generated stand-ins, NOT Sony artwork: the look is approximate by design. For the"
        " original PS3 backgrounds and lookup tables put ps3_xmb_res.7z.001 + .002 into the"
        " repository root and run scripts/extract_xmb_resources.py (a dump of your own console)."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
