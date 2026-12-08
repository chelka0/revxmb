#!/usr/bin/env python3
"""
Extract authentic PS3 XMB wave assets from the split archive (ps3_xmb_res.7z.001 + .002)
directly from resource/qgl/lines.qrc.ori and resource/qgl/lines.qrc into
Sources/OSXMB/Resources/ for the native macOS Swift + Metal wallpaper app.

Supports extracting via `7z` CLI (p7zip / sevenzip on macOS) or Python `py7zr`.
Converts original TGA and uncompressed 32-bit DDS textures to lossless PNG, and exports
all .mnu presets into presets.json alongside raw .mnu files.
"""

from __future__ import annotations

import io
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import zipfile
import zlib
from pathlib import Path

try:
    from PIL import Image
except ImportError:
    Image = None  # We also include a pure-Python PNG encoder fallback so zero deps are needed on macOS!


def encode_png_rgba(width: int, height: int, rgba_bytes: bytes) -> bytes:
    """Pure-Python lossless PNG encoder (RGBA8) so macOS users don't even need Pillow installed."""
    assert len(rgba_bytes) == width * height * 4

    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag)
        crc = zlib.crc32(data, crc) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    raw_rows = bytearray()
    stride = width * 4
    for y in range(height):
        raw_rows.append(0)  # Filter type 0 (None)
        raw_rows.extend(rgba_bytes[y * stride : (y + 1) * stride])

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    compressed = zlib.compress(bytes(raw_rows), level=9)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", compressed)
        + chunk(b"IEND", b"")
    )


def decode_tga_to_rgba(data: bytes) -> tuple[int, int, bytes]:
    """Decode uncompressed true-color 24-bit/32-bit TGA (used by PS3 lines.qrc)."""
    id_len, cmap_type, img_type = data[0], data[1], data[2]
    if cmap_type != 0 or img_type != 2:
        if Image is not None:
            im = Image.open(io.BytesIO(data)).convert("RGBA")
            return im.width, im.height, im.tobytes()
        raise ValueError(f"Unsupported TGA type: cmap={cmap_type}, img_type={img_type}")

    width, height, bpp, desc = struct.unpack("<HHBB", data[12:18])
    bypp = bpp // 8
    top_origin = bool(desc & 0x20)
    offset = 18 + id_len
    pixels = data[offset : offset + width * height * bypp]

    out = bytearray(width * height * 4)
    for y in range(height):
        src_y = y if top_origin else (height - 1 - y)
        for x in range(width):
            si = (src_y * width + x) * bypp
            di = (y * width + x) * 4
            b = pixels[si]
            g = pixels[si + 1]
            r = pixels[si + 2]
            a = pixels[si + 3] if bypp == 4 else 255
            out[di : di + 4] = bytes((r, g, b, a))

    return width, height, bytes(out)


def decode_dds_argb_to_rgba(data: bytes) -> tuple[int, int, bytes]:
    """Decode uncompressed 32-bit A8R8G8B8 DDS (used in PS3 lines.qrc.ori month_bg)."""
    if data[:4] != b"DDS ":
        raise ValueError("Invalid DDS header")
    height, width = struct.unpack("<II", data[12:20])
    pf_flags, fourcc, rgb_bits, rmask, gmask, bmask, amask = struct.unpack("<I4s5I", data[80:108])
    if fourcc != b"\x00\x00\x00\x00" or rgb_bits != 32:
        raise ValueError(f"Expected uncompressed 32-bit DDS, got fourcc={fourcc!r}, bits={rgb_bits}")

    raw = data[128 : 128 + width * height * 4]
    out = bytearray(width * height * 4)
    # Little-endian 32-bit word with R=0x00FF0000, G=0x0000FF00, B=0x000000FF, A=0xFF000000 -> BGRA bytes
    for i in range(0, width * height * 4, 4):
        b, g, r, a = raw[i], raw[i + 1], raw[i + 2], raw[i + 3]
        out[i : i + 4] = bytes((r, g, b, a))
    return width, height, bytes(out)


def unpack_qrc_bytes(qrc_data: bytes) -> dict[str, bytes]:
    """Decompress QRCC container and parse QRCF resource table into {path: bytes}."""
    if qrc_data[:4] == b"QRCC":
        dec = zlib.decompress(qrc_data[8:])
    elif qrc_data[:4] == b"QRCF":
        dec = qrc_data
    else:
        raise ValueError(f"Unknown QRC magic: {qrc_data[:4]!r}")

    (
        magic,
        _ver,
        tree_off,
        tree_len,
        id_off,
        id_len,
        tag_off,
        tag_len,
        _int_off,
        _int_len,
        _flt_off,
        _flt_len,
        file_off,
        file_len,
    ) = struct.unpack(">14I", dec[:56])
    if magic != 0x51524346:
        raise ValueError(f"Invalid QRCF header: 0x{magic:08x}")

    tree = dec[tree_off : tree_off + tree_len]
    ids = dec[id_off : id_off + id_len]
    tags = dec[tag_off : tag_off + tag_len]
    files = dec[file_off : file_off + file_len]

    def get_cstr(buf: bytes, off: int) -> str:
        end = buf.find(b"\x00", off)
        return buf[off:end].decode("utf-8", errors="replace")

    extracted: dict[str, bytes] = {}

    def walk(node_off: int) -> None:
        if node_off == 0xFFFFFFFF or node_off >= len(tree):
            return
        name_off, num_attrs, _parent, _prev_sib, _next_sib, first_child, _last_child = struct.unpack(
            ">7I", tree[node_off : node_off + 28]
        )
        tag_name = get_cstr(tags, name_off)
        attrs: dict[str, object] = {}
        attr_pos = node_off + 28
        for _ in range(num_attrs):
            a_name_off, a_type = struct.unpack(">2I", tree[attr_pos : attr_pos + 8])
            a_name = get_cstr(tags, a_name_off)
            if a_type == 6:
                f_off, f_size = struct.unpack(">2I", tree[attr_pos + 8 : attr_pos + 16])
                attrs[a_name] = (f_off, f_size)
                attr_pos += 16
            elif a_type == 7:
                s_off, _ = struct.unpack(">2I", tree[attr_pos + 8 : attr_pos + 16])
                attrs[a_name] = get_cstr(ids, s_off + 4)
                attr_pos += 16
            else:
                v1 = struct.unpack(">I", tree[attr_pos + 8 : attr_pos + 12])[0]
                attrs[a_name] = v1
                attr_pos += 12

        if tag_name == "file" and "id" in attrs and "src" in attrs:
            rel_path = str(attrs["id"])
            f_off, f_size = attrs["src"]  # type: ignore[misc]
            extracted[rel_path] = files[f_off : f_off + f_size]

        child = first_child
        while child != 0xFFFFFFFF:
            walk(child)
            _, _, _, _, child, _, _ = struct.unpack(">7I", tree[child : child + 28])

    walk(0)
    return extracted


def parse_mnu(data: bytes) -> dict[str, float | int]:
    """Parse PS3 #MNU_1.0 key:type:value text file."""
    text = data.decode("utf-8", errors="replace")
    result: dict[str, float | int] = {}
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split(":")
        if len(parts) != 3:
            continue
        key, typ, val = parts[0].strip(), parts[1].strip(), parts[2].strip()
        if typ == "int":
            result[key] = int(float(val))
        elif typ == "float":
            result[key] = float(val)
    return result


def extract_resource_zip(repo_root: Path, tmp_dir: Path) -> Path:
    """Concatenate ps3_xmb_res.7z.001 + .002 and extract resource.zip."""
    part1 = repo_root / "ps3_xmb_res.7z.001"
    part2 = repo_root / "ps3_xmb_res.7z.002"
    if not part1.exists() or not part2.exists():
        raise FileNotFoundError(
            f"Missing archive parts {part1} / {part2}.\n"
            "The original PS3 split archive is not distributed with this repository (Sony's resources): put both "
            "parts into the repository root to re-extract. The already-extracted assets are committed in "
            "Sources/OSXMB/Resources, so building and running OSXMB does not need them."
        )

    combined_7z = tmp_dir / "ps3_xmb_res.7z"
    with open(combined_7z, "wb") as out_f:
        for p in (part1, part2):
            with open(p, "rb") as in_f:
                shutil.copyfileobj(in_f, out_f)

    # Try 7z / 7za / 7zz CLI first (fast on macOS if p7zip or sevenzip is installed), else py7zr
    seven_zip = shutil.which("7z") or shutil.which("7zz") or shutil.which("7za")
    if seven_zip:
        subprocess.run([seven_zip, "x", "-y", f"-o{tmp_dir}", str(combined_7z)], check=True)
    else:
        try:
            import py7zr  # type: ignore

            with py7zr.SevenZipFile(combined_7z, mode="r") as z:
                z.extractall(path=tmp_dir)
        except ImportError as exc:
            raise RuntimeError(
                "Neither `7z`/`7zz` CLI nor Python `py7zr` is installed. "
                "Install `brew install sevenzip` or `pip3 install py7zr`."
            ) from exc

    res_zip = tmp_dir / "resource.zip"
    if not res_zip.exists():
        raise FileNotFoundError("resource.zip not found inside ps3_xmb_res.7z")
    return res_zip


def main() -> int:
    repo_root = Path(__file__).resolve().parent.parent
    out_dir = repo_root / "Sources" / "OSXMB" / "Resources"
    out_dir.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="osx_xmb_extract_") as tmp_str:
        tmp_dir = Path(tmp_str)
        print("[1/4] Extracting split 7z archive...")
        res_zip = extract_resource_zip(repo_root, tmp_dir)

        print("[2/4] Reading resource/qgl/lines.qrc.ori and resource/qgl/lines.qrc...")
        with zipfile.ZipFile(res_zip, "r") as zf:
            qrc_ori_bytes = zf.read("resource/qgl/lines.qrc.ori")
            qrc_mod_bytes = zf.read("resource/qgl/lines.qrc")

        files_ori = unpack_qrc_bytes(qrc_ori_bytes)
        files_mod = unpack_qrc_bytes(qrc_mod_bytes)

        print(f"      Unpacked {len(files_ori)} files from lines.qrc.ori and {len(files_mod)} from lines.qrc")

        print("[3/4] Converting PS3 textures (LUTs, monthly backgrounds, iridescent & noise maps) to PNG...")
        tex_out = out_dir / "textures"
        (tex_out / "lut").mkdir(parents=True, exist_ok=True)
        (tex_out / "month_day").mkdir(parents=True, exist_ok=True)
        (tex_out / "month_night").mkdir(parents=True, exist_ok=True)
        (tex_out / "particles").mkdir(parents=True, exist_ok=True)

        # Extract all TGA LUTs & textures (merge both archives so freslutstripes/point/shafts are included too)
        tga_sources = {
            "freslut.png": files_ori["textures/TGA/freslut.tga"],
            "freslut0.png": files_ori["textures/TGA/freslut0.tga"],
            "freslut1.png": files_ori["textures/TGA/freslut1.tga"],
            "freslut2.png": files_ori["textures/TGA/freslut2.tga"],
            "freslutstripes.png": files_mod["textures/TGA/freslutstripes.tga"],
            "shafts.png": files_mod["textures/TGA/shafts.tga"],
            "noise.png": files_ori["textures/TGA/Noise.tga"],
        }
        for out_name, tga_bytes in tga_sources.items():
            w, h, rgba = decode_tga_to_rgba(tga_bytes)
            (tex_out / "lut" / out_name).write_bytes(encode_png_rgba(w, h, rgba))

        # Particle textures
        w, h, rgba = decode_tga_to_rgba(files_ori["particles/proc_iridescent.tga"])
        (tex_out / "particles" / "proc_iridescent.png").write_bytes(encode_png_rgba(w, h, rgba))
        w, h, rgba = decode_tga_to_rgba(files_mod["textures/TGA/point.tga"])
        (tex_out / "particles" / "point.png").write_bytes(encode_png_rgba(w, h, rgba))

        # Uncompressed 32-bit monthly background textures from lines.qrc.ori (12 day + 12 night)
        for m in range(1, 13):
            day_dds = files_ori[f"textures/month_bg/rgb/{m:02d}.dds"]
            w, h, rgba = decode_dds_argb_to_rgba(day_dds)
            (tex_out / "month_day" / f"{m:02d}.png").write_bytes(encode_png_rgba(w, h, rgba))

            night_dds = files_ori[f"textures/month_bg/night/{m:02d}.dds"]
            w, h, rgba = decode_dds_argb_to_rgba(night_dds)
            (tex_out / "month_night" / f"{m:02d}.png").write_bytes(encode_png_rgba(w, h, rgba))

        print("[4/4] Exporting PS3 .mnu presets to presets.json...")
        base_preset = {
            "background": parse_mnu(files_ori["BACKGROUND.mnu"]),
            "hdr": parse_mnu(files_ori["HDR.mnu"]),
            "line1": parse_mnu(files_ori["LINE1.mnu"]),
            "particles": parse_mnu(files_ori["PARTICLES.mnu"]),
            "particles_spe": parse_mnu(files_ori["PARTICLES_SPE.mnu"]),
            "particles_ui": parse_mnu(files_ori["PARTICLES_UI.mnu"]),
        }

        overrides: dict[str, dict[str, dict[str, float | int]]] = {}
        for path, raw in sorted(files_ori.items()):
            if path.startswith("override/") and path.endswith(".mnu"):
                _, preset_name, file_name = path.split("/")
                section = file_name[:-4].lower()  # background, hdr, line1, particles
                overrides.setdefault(preset_name, {})[section] = parse_mnu(raw)

        presets_payload = {
            "source": "PS3 XMB resource/qgl/lines.qrc.ori",
            "default": base_preset,
            "overrides": overrides,
        }
        presets_path = out_dir / "presets.json"
        presets_path.write_text(json.dumps(presets_payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    print(f"Done! Extracted PS3 XMB resources to {out_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
