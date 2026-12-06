#!/usr/bin/env python3
"""Pure-stdlib (+ system ffmpeg/sips) multi-format media & creative asset synthesizer
for Trove Showcase Demo Libraries.

Strictly uses Python >= 3.10 standard library only (AGENTS.md compliant).
Produces authentic, rich, valid files across all 8 Trove Asset Domains (D1..D8):
  - D1: Procedural posters/patterns PNG (with optional A1111/Flux tEXt AI metadata),
        EXIF-tagged JPEG (camera/lens/ISO/aperture/focal/GPS), SVG vectors,
        animated GIF, synthetic Fujifilm RAF (RAW+JPG+XMP).
  - D2: Real MP4/MOV/WebM videos via ffmpeg (Ken Burns motion from hero art or
        cinematic test plates, 24/60fps, 16:9 / 21:9 / 9:16 / 1:1, Log vs Graded,
        VFX overlay, optional stereo audio, AI video metadata, Kodi/Jellyfin .nfo),
        Lottie JSON vector motion.
  - D3: Musical & UCS v8.2 SFX WAV/FLAC/M4A + 4-track Audio Stems + ambient noise.
  - D4: Valid binary glTF 2.0 (.glb) & Wavefront (.obj) 3D meshes, 5-map seamless
        PBR texture sets (Albedo/Normal/Roughness/Metallic/AO), 360° Radiance .hdr.
  - D5: 17x17x17 .cube 3D LUTs, ShaderSandboxGuard-compliant .metal/.glsl + .wgsl/.hlsl,
        binary Adobe .ase & .gpl swatches, valid-header .safetensors LoRAs, ComfyUI JSON.
  - D7: Multi-page PDF, CBZ artbook, EPUB ebook, Markdown/Code files.
  - D8: Offline sandboxed HTML microsites, inspectable ZIP deliverables.
"""

from __future__ import annotations

import json
import math
import os
import random
import shutil
import struct
import subprocess
import wave
import zipfile
import zlib
from pathlib import Path
from typing import Callable, Iterable, Sequence


# =============================================================================
# 1. PNG / JPEG (with EXIF) / GIF / RAF / XMP / SVG Synthesizers
# =============================================================================

def _png_chunk(ctype: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)


def write_png(
    path: Path,
    width: int,
    height: int,
    rgba_rows: Sequence[bytes],
    *,
    alpha: bool = False,
    text_chunks: dict[str, str] | None = None,
) -> Path:
    """Write an uncompressed-filter-0 RGB or RGBA PNG with optional tEXt metadata chunks."""
    path.parent.mkdir(parents=True, exist_ok=True)
    color_type = 6 if alpha else 2
    ihdr = struct.pack(">IIBBBBB", width, height, 8, color_type, 0, 0, 0)
    raw = bytearray()
    for row in rgba_rows:
        raw.append(0)  # filter type None
        raw.extend(row)
    idat = zlib.compress(bytes(raw), level=6)

    chunks = [b"\x89PNG\r\n\x1a\n", _png_chunk(b"IHDR", ihdr)]
    if text_chunks:
        for k, v in text_chunks.items():
            payload = k.encode("latin-1", "ignore") + b"\x00" + v.encode("utf-8", "replace")
            chunks.append(_png_chunk(b"tEXt", payload))
    chunks.append(_png_chunk(b"IDAT", idat))
    chunks.append(_png_chunk(b"IEND", b""))
    path.write_bytes(b"".join(chunks))
    return path


def inject_png_text_chunks(src_png: Path, dst_png: Path, text_chunks: dict[str, str]) -> Path:
    """Copy an existing PNG and insert tEXt chunks (e.g. A1111/Flux `parameters`) before IEND."""
    data = src_png.read_bytes()
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        raise ValueError(f"Not a PNG file: {src_png}")
    out = bytearray(data[:8])
    pos = 8
    inserted = False
    while pos + 8 <= len(data):
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        chunk_end = pos + 12 + length
        if ctype == b"IEND" and not inserted:
            for k, v in text_chunks.items():
                payload = k.encode("latin-1", "ignore") + b"\x00" + v.encode("utf-8", "replace")
                out.extend(_png_chunk(b"tEXt", payload))
            inserted = True
        out.extend(data[pos:chunk_end])
        pos = chunk_end
    dst_png.parent.mkdir(parents=True, exist_ok=True)
    dst_png.write_bytes(bytes(out))
    return dst_png


def make_gradient_poster_png(
    path: Path,
    width: int,
    height: int,
    c1: tuple[int, int, int],
    c2: tuple[int, int, int],
    accent: tuple[int, int, int],
    style: str = "bauhaus",
    seed: int = 1,
    text_chunks: dict[str, str] | None = None,
) -> Path:
    """Render a crisp, gallery-grade geometric/editorial PNG artwork."""
    rng = random.Random(seed)
    cx = width * (0.35 + 0.3 * rng.random())
    cy = height * (0.30 + 0.35 * rng.random())
    rad = min(width, height) * (0.24 + 0.12 * rng.random())
    rad2 = rad * 0.58
    cx2 = width - cx * 0.85
    cy2 = height - cy * 0.80
    rows: list[bytes] = []

    for y in range(height):
        ny = y / max(1, height - 1)
        row = bytearray(width * 3)
        for x in range(width):
            nx = x / max(1, width - 1)
            t = 0.65 * ny + 0.35 * nx
            r = c1[0] * (1 - t) + c2[0] * t
            g = c1[1] * (1 - t) + c2[1] * t
            b = c1[2] * (1 - t) + c2[2] * t

            if style == "bauhaus":
                d1 = math.hypot(x - cx, y - cy)
                d2 = math.hypot(x - cx2, y - cy2)
                if d1 < rad:
                    blend = 0.92
                    r = r * (1 - blend) + accent[0] * blend
                    g = g * (1 - blend) + accent[1] * blend
                    b = b * (1 - blend) + accent[2] * blend
                elif abs(d2 - rad2) < max(3.0, width * 0.015):
                    r, g, b = 245, 242, 236
                if abs(nx - 0.14) < 0.004 or abs(ny - 0.82) < 0.004:
                    r, g, b = r * 0.35, g * 0.35, b * 0.35
            elif style == "waves":
                w = math.sin(nx * 10.0 + ny * 4.0 + seed) * 0.5 + 0.5
                band = math.sin((ny * 14.0 + w * 2.4) * math.pi)
                if band > 0.25:
                    k = min(1.0, (band - 0.25) * 1.1)
                    r = r * (1 - k * 0.65) + accent[0] * (k * 0.65)
                    g = g * (1 - k * 0.65) + accent[1] * (k * 0.65)
                    b = b * (1 - k * 0.65) + accent[2] * (k * 0.65)
            elif style == "grid_swiss":
                gx = (x % max(16, width // 8)) < 2
                gy = (y % max(16, height // 10)) < 2
                if gx or gy:
                    r, g, b = r * 0.78 + 38, g * 0.78 + 38, b * 0.78 + 38
                if 0.12 <= nx <= 0.62 and 0.18 <= ny <= 0.42:
                    r, g, b = accent[0], accent[1], accent[2]
                elif 0.42 <= nx <= 0.88 and 0.54 <= ny <= 0.78:
                    r, g, b = 24, 26, 30
            elif style == "aurora":
                v = (
                    math.sin(nx * 5.2 + seed)
                    + math.cos(ny * 4.1 - nx * 2.5)
                    + math.sin((nx + ny) * 6.0)
                ) / 3.0
                k = max(0.0, min(1.0, v * 0.5 + 0.5))
                r = r * (1 - k * 0.7) + accent[0] * (k * 0.7)
                g = g * (1 - k * 0.7) + accent[1] * (k * 0.7)
                b = b * (1 - k * 0.7) + accent[2] * (k * 0.7)
            elif style == "tileable":
                # Seamless periodic pattern (period = width, height)
                u = nx * 2.0 * math.pi
                v = ny * 2.0 * math.pi
                val = (
                    math.sin(u * 4.0) * math.cos(v * 4.0)
                    + 0.5 * math.sin((u + v) * 6.0)
                ) * 0.5 + 0.5
                r = c1[0] * (1 - val) + accent[0] * val
                g = c1[1] * (1 - val) + accent[1] * val
                b = c1[2] * (1 - val) + accent[2] * val

            # Subtle film grain
            grain = ((x * 37 + y * 91 + seed * 13) & 7) - 3
            idx = x * 3
            row[idx] = max(0, min(255, int(r + grain)))
            row[idx + 1] = max(0, min(255, int(g + grain)))
            row[idx + 2] = max(0, min(255, int(b + grain)))
        rows.append(bytes(row))
    return write_png(path, width, height, rows, alpha=False, text_chunks=text_chunks)


def make_transparent_logo_png(
    path: Path,
    size: int = 512,
    fg: tuple[int, int, int] = (240, 82, 42),
    ring: tuple[int, int, int] = (24, 28, 36),
    variant: int = 0,
) -> Path:
    """Create a crisp RGBA transparent-background geometric brand emblem PNG."""
    cx = cy = size / 2.0
    r_outer = size * 0.40
    r_inner = size * 0.25
    rows: list[bytes] = []
    for y in range(size):
        row = bytearray(size * 4)
        for x in range(size):
            dx = x - cx
            dy = y - cy
            d = math.hypot(dx, dy)
            a = 0
            r = g = b = 0
            if variant % 3 == 0:
                if r_inner <= d <= r_outer:
                    r, g, b, a = ring[0], ring[1], ring[2], 255
                if math.hypot(dx - size * 0.08, dy + size * 0.06) <= size * 0.14:
                    r, g, b, a = fg[0], fg[1], fg[2], 255
            elif variant % 3 == 1:
                # Rounded diamond + core
                md = abs(dx) + abs(dy)
                if md <= size * 0.38 and md >= size * 0.24:
                    r, g, b, a = ring[0], ring[1], ring[2], 255
                elif d <= size * 0.15:
                    r, g, b, a = fg[0], fg[1], fg[2], 255
            else:
                # Overlapping twin circles
                d1 = math.hypot(dx + size * 0.12, dy)
                d2 = math.hypot(dx - size * 0.12, dy)
                if d1 <= size * 0.22 and d2 <= size * 0.22:
                    r, g, b, a = 250, 248, 244, 255
                elif d1 <= size * 0.22:
                    r, g, b, a = fg[0], fg[1], fg[2], 235
                elif d2 <= size * 0.22:
                    r, g, b, a = ring[0], ring[1], ring[2], 235
            idx = x * 4
            row[idx] = r
            row[idx + 1] = g
            row[idx + 2] = b
            row[idx + 3] = a
        rows.append(bytes(row))
    return write_png(path, size, size, rows, alpha=True)


def png_to_jpeg_with_exif(
    src_png: Path,
    dst_jpg: Path,
    *,
    camera_make: str = "Leica Camera AG",
    camera_model: str = "LEICA Q3",
    lens_model: str = "SUMMILUX 1:1.7/28 ASPH.",
    iso: int = 200,
    aperture: float = 2.0,
    focal_mm: float = 28.0,
    shutter_den: int = 250,
    date_str: str = "2026:11:18 17:42:10",
    gps_lat: float | None = 35.0116,
    gps_lon: float | None = 135.7681,
    max_dim: int | None = None,
) -> Path:
    """Convert PNG to JPEG using macOS sips and inject a standards-compliant EXIF APP1 segment."""
    dst_jpg.parent.mkdir(parents=True, exist_ok=True)
    cmd = ["sips", "-s", "format", "jpeg", "-s", "formatOptions", "90"]
    if max_dim:
        cmd.extend(["-Z", str(max_dim)])
    cmd.extend([str(src_png), "--out", str(dst_jpg)])
    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    jpg = dst_jpg.read_bytes()
    if not jpg.startswith(b"\xff\xd8"):
        raise ValueError("Invalid JPEG output from sips")

    exif_app1 = _build_exif_app1(
        camera_make=camera_make,
        camera_model=camera_model,
        lens_model=lens_model,
        iso=iso,
        aperture=aperture,
        focal_mm=focal_mm,
        shutter_den=shutter_den,
        date_str=date_str,
        gps_lat=gps_lat,
        gps_lon=gps_lon,
    )
    # Strip any existing APP1 segments and inject ours right after SOI
    pos = 2
    tail = bytearray()
    while pos < len(jpg):
        if jpg[pos] == 0xFF and pos + 1 < len(jpg):
            marker = jpg[pos + 1]
            if marker == 0xDA:  # SOS -> rest is scan data
                tail.extend(jpg[pos:])
                break
            if marker in (0xD8, 0xD9, 0x01) or 0xD0 <= marker <= 0xD7:
                tail.extend(jpg[pos : pos + 2])
                pos += 2
                continue
            seg_len = struct.unpack(">H", jpg[pos + 2 : pos + 4])[0]
            if marker == 0xE1:
                pos += 2 + seg_len
                continue
            tail.extend(jpg[pos : pos + 2 + seg_len])
            pos += 2 + seg_len
        else:
            tail.extend(jpg[pos:])
            break
    dst_jpg.write_bytes(b"\xff\xd8" + exif_app1 + bytes(tail))
    return dst_jpg


def _build_exif_app1(
    *,
    camera_make: str,
    camera_model: str,
    lens_model: str,
    iso: int,
    aperture: float,
    focal_mm: float,
    shutter_den: int,
    date_str: str,
    gps_lat: float | None,
    gps_lon: float | None,
) -> bytes:
    """Build a valid Big-Endian TIFF/EXIF APP1 block readable by trove-core exif_tiff.rs."""
    # Helper to encode an IFD
    def pack_ifd(entries: list[tuple[int, int, int, bytes]], base_offset: int, next_ifd: int = 0) -> bytes:
        entries_sorted = sorted(entries, key=lambda e: e[0])
        ifd_len = 2 + len(entries_sorted) * 12 + 4
        data_offset = base_offset + ifd_len
        header = bytearray(struct.pack(">H", len(entries_sorted)))
        extra = bytearray()
        for tag, typ, count, raw_val in entries_sorted:
            if len(raw_val) <= 4:
                val_field = raw_val.ljust(4, b"\x00")
            else:
                val_field = struct.pack(">I", data_offset + len(extra))
                extra.extend(raw_val)
                if len(extra) % 2 == 1:
                    extra.append(0)
            header.extend(struct.pack(">HHI", tag, typ, count) + val_field)
        header.extend(struct.pack(">I", next_ifd))
        return bytes(header) + bytes(extra)

    def ascii_bytes(s: str) -> bytes:
        return s.encode("ascii", "ignore") + b"\x00"

    def rat(num: int, den: int) -> bytes:
        return struct.pack(">II", max(0, num), max(1, den))

    # Build ExifIFD entries
    dt_b = ascii_bytes(date_str)
    lens_b = ascii_bytes(lens_model)
    exif_entries = [
        (0x829A, 5, 1, rat(1, max(1, shutter_den))),               # ExposureTime
        (0x829D, 5, 1, rat(int(round(aperture * 10)), 10)),        # FNumber
        (0x8827, 3, 1, struct.pack(">H", max(50, min(65000, iso)))),  # ISOSpeedRatings
        (0x9003, 2, len(dt_b), dt_b),                              # DateTimeOriginal
        (0x920A, 5, 1, rat(int(round(focal_mm * 10)), 10)),        # FocalLength
        (0xA434, 2, len(lens_b), lens_b),                          # LensModel
    ]

    # Build GPS IFD if requested
    gps_entries = []
    if gps_lat is not None and gps_lon is not None:
        def dms(val: float) -> bytes:
            av = abs(val)
            deg = int(av)
            rem = (av - deg) * 60.0
            mins = int(rem)
            secs = int(round((rem - mins) * 60.0 * 100))
            return rat(deg, 1) + rat(mins, 1) + rat(secs, 100)

        lat_ref = b"N\x00" if gps_lat >= 0 else b"S\x00"
        lon_ref = b"E\x00" if gps_lon >= 0 else b"W\x00"
        gps_entries = [
            (0x0001, 2, 2, lat_ref),
            (0x0002, 5, 3, dms(gps_lat)),
            (0x0003, 2, 2, lon_ref),
            (0x0004, 5, 3, dms(gps_lon)),
        ]

    make_b = ascii_bytes(camera_make)
    model_b = ascii_bytes(camera_model)

    # First pass to measure IFD0 size (with placeholder offsets for ExifIFD and GPSIFD)
    ifd0_base = 8
    placeholder_ifd0 = [
        (0x010F, 2, len(make_b), make_b),
        (0x0110, 2, len(model_b), model_b),
        (0x0112, 3, 1, struct.pack(">H", 1)),  # Orientation = 1
        (0x8769, 4, 1, struct.pack(">I", 0)),  # ExifOffset
    ]
    if gps_entries:
        placeholder_ifd0.append((0x8825, 4, 1, struct.pack(">I", 0)))  # GPSInfo

    ifd0_len = len(pack_ifd(placeholder_ifd0, ifd0_base))
    exif_offset = ifd0_base + ifd0_len
    exif_bytes = pack_ifd(exif_entries, exif_offset)
    gps_offset = exif_offset + len(exif_bytes)
    gps_bytes = pack_ifd(gps_entries, gps_offset) if gps_entries else b""

    final_ifd0_entries = [
        (0x010F, 2, len(make_b), make_b),
        (0x0110, 2, len(model_b), model_b),
        (0x0112, 3, 1, struct.pack(">H", 1)),
        (0x8769, 4, 1, struct.pack(">I", exif_offset)),
    ]
    if gps_entries:
        final_ifd0_entries.append((0x8825, 4, 1, struct.pack(">I", gps_offset)))
    ifd0_bytes = pack_ifd(final_ifd0_entries, ifd0_base)

    tiff = b"MM" + struct.pack(">HI", 42, 8) + ifd0_bytes + exif_bytes + gps_bytes
    payload = b"Exif\x00\x00" + tiff
    return b"\xff\xe1" + struct.pack(">H", len(payload) + 2) + payload


def write_synthetic_raf(dst_raf: Path, preview_jpg: Path) -> Path:
    """Create a valid Fujifilm .raf RAW container embedding the given JPEG preview
    (identical header contract to Trove's V09VisualFontProbe & meta_probe RAW parser)."""
    jpg_bytes = preview_jpg.read_bytes()
    header = bytearray(160)
    header[0:16] = b"FUJIFILMCCD-RAW "
    header[16:20] = b"0201"
    header[28:36] = b"GFX100II"
    jpg_offset = len(header)
    struct.pack_into(">I", header, 84, jpg_offset)
    struct.pack_into(">I", header, 88, len(jpg_bytes))
    dst_raf.parent.mkdir(parents=True, exist_ok=True)
    dst_raf.write_bytes(bytes(header) + jpg_bytes)
    return dst_raf


def write_xmp_sidecar(
    dst_xmp: Path,
    *,
    rating: int = 4,
    label: str = "Select",
    tags: Sequence[str] = (),
    description: str = "",
) -> Path:
    """Write a clean Adobe XMP sidecar file."""
    subj_xml = ""
    if tags:
        items = "\n".join(f"          <rdf:li>{_xml_esc(t)}</rdf:li>" for t in tags)
        subj_xml = f"""
        <dc:subject>
          <rdf:Bag>
{items}
          </rdf:Bag>
        </dc:subject>"""
    desc_xml = ""
    if description:
        desc_xml = f"""
        <dc:description>
          <rdf:Alt>
            <rdf:li xml:lang="x-default">{_xml_esc(description)}</rdf:li>
          </rdf:Alt>
        </dc:description>"""
    xmp = f'''<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/">
  <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
    <rdf:Description rdf:about=""
        xmlns:xmp="http://ns.adobe.com/xap/1.0/"
        xmlns:dc="http://purl.org/dc/elements/1.1/"
        xmp:Rating="{rating}"
        xmp:Label="{_xml_esc(label)}">{subj_xml}{desc_xml}
    </rdf:Description>
  </rdf:RDF>
</x:xmpmeta>
<?xpacket end="w"?>
'''
    dst_xmp.parent.mkdir(parents=True, exist_ok=True)
    dst_xmp.write_text(xmp, encoding="utf-8")
    return dst_xmp


def make_animated_gif(
    dst_gif: Path,
    *,
    width: int = 360,
    height: int = 360,
    frames: int = 18,
    fps: int = 15,
    palette_hex: tuple[str, str, str] = ("#0F172A", "#FF5A36", "#38BDF8"),
    pattern: str = "orbit",
) -> Path:
    """Generate a smooth animated GIF using ffmpeg lavfi (crisp, fast, multi-frame)."""
    dst_gif.parent.mkdir(parents=True, exist_ok=True)
    bg = palette_hex[0].lstrip("#")
    dur = max(1.2, frames / max(1, fps))
    if pattern == "orbit":
        expr_r = "128+110*sin(2*PI*(T/1.5)+(X-W/2)/90)"
        expr_g = "100+105*cos(2*PI*(T/1.5)-(Y-H/2)/90)"
        expr_b = "165+85*sin(2*PI*(T/1.5)+hypot(X-W/2,Y-H/2)/55)"
    elif pattern == "pulse":
        expr_r = "220*abs(sin(hypot(X-W/2,Y-H/2)/22 - T*5))"
        expr_g = "90+120*abs(cos(hypot(X-W/2,Y-H/2)/28 - T*4))"
        expr_b = "180+70*sin(T*3+X/80)"
    else:
        expr_r = "40+200*pow(0.5+0.5*sin((X+Y)/35-T*4.5),2)"
        expr_g = "140+100*sin((X-Y)/40+T*3.5)"
        expr_b = "210+40*cos(Y/30-T*3)"
    vf = (
        f"geq=r='{expr_r}':g='{expr_g}':b='{expr_b}',"
        f"split[s0][s1];[s0]palettegen=max_colors=96[p];[s1][p]paletteuse=dither=bayer"
    )
    cmd = [
        "ffmpeg", "-y", "-v", "error",
        "-f", "lavfi", "-i", f"color=c=0x{bg}:s={width}x{height}:r={fps}:d={dur:.2f}",
        "-vf", vf,
        str(dst_gif),
    ]
    subprocess.run(cmd, check=True)
    return dst_gif


def _xml_esc(s: str) -> str:
    return (
        s.replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace('"', "&quot;")
    )


# =============================================================================
# 2. Video (MP4 / MOV / WebM) + .nfo Sidecar + Lottie JSON
# =============================================================================

def make_kenburns_video(
    dst_video: Path,
    src_image: Path,
    *,
    width: int = 1280,
    height: int = 720,
    fps: int = 24,
    duration: float = 4.0,
    with_audio: bool = True,
    audio_freq: float = 220.0,
    log_flat: bool = False,
    grade_tint: str | None = None,
    pan_dir: str = "zoom_in",
    comment_metadata: str | None = None,
    codec: str = "h264",
) -> Path:
    """Create a smooth cinematic Ken Burns motion clip from a high-res hero image using ffmpeg."""
    dst_video.parent.mkdir(parents=True, exist_ok=True)
    total_frames = max(24, int(round(fps * duration)))

    # Scale up first so zoompan has crisp headroom
    if pan_dir == "zoom_in":
        zp = f"zoompan=z='min(zoom+0.0018,1.22)':x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)':d={total_frames}:s={width}x{height}:fps={fps}"
    elif pan_dir == "pan_right":
        zp = f"zoompan=z='1.16':x='(iw-iw/zoom)*on/{total_frames}':y='ih/2-(ih/zoom/2)':d={total_frames}:s={width}x{height}:fps={fps}"
    else:
        zp = f"zoompan=z='max(1.20-0.0018*on,1.0)':x='iw/2-(iw/zoom/2)':y='(ih-ih/zoom)*0.45':d={total_frames}:s={width}x{height}:fps={fps}"

    filters = [f"scale={int(width*1.4)}:{int(height*1.4)}:force_original_aspect_ratio=increase", f"crop={int(width*1.4)}:{int(height*1.4)}", zp]
    if log_flat:
        # Simulate flat S-Log3 / V-Log low-contrast, low-saturation camera log curve
        filters.append("eq=contrast=0.62:brightness=0.08:saturation=0.45:gamma=1.18")
    elif grade_tint == "teal_orange":
        filters.append("colorbalance=rs=0.10:gs=-0.02:bs=-0.12:rh=0.14:gh=0.03:bh=-0.10,eq=contrast=1.12:saturation=1.18")
    elif grade_tint == "noir":
        filters.append("hue=s=0,eq=contrast=1.35:brightness=-0.03")
    elif grade_tint == "cyber":
        filters.append("colorbalance=rs=-0.06:gs=0.04:bs=0.16:rh=0.14:gh=-0.05:bh=0.12,eq=contrast=1.14:saturation=1.25")
    filters.append("format=yuv420p")
    vf = ",".join(filters)

    cmd = ["ffmpeg", "-y", "-v", "error", "-loop", "1", "-i", str(src_image)]
    if with_audio:
        # Warm harmonic pad audio track
        f2 = audio_freq * 1.5
        a_expr = f"0.18*sin(2*PI*{audio_freq}*t)+0.11*sin(2*PI*{f2}*t)+0.06*sin(2*PI*{audio_freq*2}*t)"
        cmd.extend(["-f", "lavfi", "-i", f"aevalsrc='{a_expr}':s=48000:d={duration:.2f}"])

    cmd.extend(["-vf", vf, "-t", f"{duration:.2f}", "-r", str(fps)])
    if codec == "vp9" or dst_video.suffix.lower() == ".webm":
        cmd.extend(["-c:v", "libvpx-vp9", "-b:v", "1400k", "-deadline", "realtime", "-cpu-used", "6"])
        if with_audio:
            cmd.extend(["-c:a", "libopus", "-b:a", "96k"])
    else:
        cmd.extend(["-c:v", "libx264", "-preset", "veryfast", "-crf", "22", "-pix_fmt", "yuv420p"])
        if with_audio:
            cmd.extend(["-c:a", "aac", "-b:a", "128k"])
        if dst_video.suffix.lower() in (".mp4", ".mov"):
            cmd.extend(["-movflags", "+faststart"])

    if not with_audio:
        cmd.append("-an")
    if comment_metadata:
        cmd.extend(["-metadata", f"comment={comment_metadata}"])

    cmd.append(str(dst_video))
    subprocess.run(cmd, check=True)
    return dst_video


def make_vfx_overlay_video(
    dst_video: Path,
    *,
    width: int = 1280,
    height: int = 720,
    fps: int = 30,
    duration: float = 3.5,
    kind: str = "anamorphic_flare",
) -> Path:
    """Create a procedural VFX overlay clip (light leak / scanline / film grain) via ffmpeg."""
    dst_video.parent.mkdir(parents=True, exist_ok=True)
    if kind == "anamorphic_flare":
        vf = (
            "geq="
            "r='min(255, 230*exp(-pow((Y-H*0.5)/24,2))*pow(0.5+0.5*sin(T*2.2+X/220),1.5))':"
            "g='min(255, 130*exp(-pow((Y-H*0.5)/32,2))*pow(0.5+0.5*sin(T*2.2+X/240),1.5))':"
            "b='min(255, 255*exp(-pow((Y-H*0.5)/42,2))*pow(0.5+0.5*cos(T*1.8-X/190),1.3))',"
            "format=yuv420p"
        )
    elif kind == "warm_light_leak":
        vf = (
            "geq="
            "r='min(255, 255*exp(-pow((X-W*(0.2+0.6*abs(sin(T*0.7))))/(W*0.32),2)))':"
            "g='min(255, 145*exp(-pow((X-W*(0.3+0.5*abs(sin(T*0.7))))/(W*0.38),2)))':"
            "b='min(255, 45*exp(-pow((Y-H*0.6)/(H*0.4),2)))',"
            "format=yuv420p"
        )
    else:
        vf = (
            "geq="
            "r='if(lt(mod(Y,6),2), 95+80*sin(T*4+X/110), 18)':"
            "g='if(lt(mod(Y,6),2), 210+40*cos(T*3+X/90), 28)':"
            "b='if(lt(mod(Y,6),2), 235, 42)',"
            "format=yuv420p"
        )
    cmd = [
        "ffmpeg", "-y", "-v", "error",
        "-f", "lavfi", "-i", f"color=c=black:s={width}x{height}:r={fps}:d={duration:.2f}",
        "-vf", vf,
        "-c:v", "libx264", "-preset", "veryfast", "-crf", "21", "-an",
        "-movflags", "+faststart",
        str(dst_video),
    ]
    subprocess.run(cmd, check=True)
    return dst_video


def write_nfo_sidecar(
    dst_nfo: Path,
    *,
    title: str,
    original_title: str,
    year: int,
    studio: str,
    director: str,
    actors: Sequence[str],
    genres: Sequence[str],
    plot: str,
    rating: float = 8.9,
) -> Path:
    """Write a Kodi/Jellyfin/Emby-compatible XXE-free .nfo sidecar for Trove's nfo_probe.rs."""
    actor_xml = "\n".join(f"  <actor><name>{_xml_esc(a)}</name></actor>" for a in actors)
    genre_xml = "\n".join(f"  <genre>{_xml_esc(g)}</genre>" for g in genres)
    xml = f"""<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<movie>
  <title>{_xml_esc(title)}</title>
  <originaltitle>{_xml_esc(original_title)}</originaltitle>
  <year>{year}</year>
  <studio>{_xml_esc(studio)}</studio>
  <director>{_xml_esc(director)}</director>
  <rating>{rating:.1f}</rating>
{genre_xml}
{actor_xml}
  <plot>{_xml_esc(plot)}</plot>
</movie>
"""
    dst_nfo.parent.mkdir(parents=True, exist_ok=True)
    dst_nfo.write_text(xml, encoding="utf-8")
    return dst_nfo


def write_lottie_json(dst_json: Path, name: str, accent_rgb: tuple[float, float, float] = (0.98, 0.36, 0.22)) -> Path:
    """Write a clean, valid Lottie Bodymovin 5.10 vector animation JSON."""
    r, g, b = accent_rgb
    doc = {
        "v": "5.10.2",
        "fr": 60,
        "ip": 0,
        "op": 120,
        "w": 512,
        "h": 512,
        "nm": name,
        "ddd": 0,
        "assets": [],
        "layers": [
            {
                "ddd": 0,
                "ind": 1,
                "ty": 4,
                "nm": "PulseRing",
                "sr": 1,
                "ks": {
                    "o": {"a": 1, "k": [{"t": 0, "s": [100]}, {"t": 60, "s": [35]}, {"t": 120, "s": [100]}]},
                    "r": {"a": 1, "k": [{"t": 0, "s": [0]}, {"t": 120, "s": [360]}]},
                    "p": {"a": 0, "k": [256, 256, 0]},
                    "a": {"a": 0, "k": [0, 0, 0]},
                    "s": {"a": 1, "k": [{"t": 0, "s": [85, 85, 100]}, {"t": 60, "s": [118, 118, 100]}, {"t": 120, "s": [85, 85, 100]}]},
                },
                "shapes": [
                    {
                        "ty": "el",
                        "p": {"a": 0, "k": [0, 0]},
                        "s": {"a": 0, "k": [260, 260]},
                        "nm": "Ellipse",
                    },
                    {
                        "ty": "st",
                        "c": {"a": 0, "k": [r, g, b, 1]},
                        "o": {"a": 0, "k": 100},
                        "w": {"a": 0, "k": 18},
                        "lc": 2,
                        "lj": 2,
                        "d": [{"n": "d", "nm": "dash", "v": {"a": 0, "k": 48}}, {"n": "g", "nm": "gap", "v": {"a": 0, "k": 24}}],
                        "nm": "Stroke",
                    },
                ],
                "ip": 0,
                "op": 120,
                "st": 0,
            },
            {
                "ddd": 0,
                "ind": 2,
                "ty": 4,
                "nm": "CoreOrb",
                "sr": 1,
                "ks": {
                    "o": {"a": 0, "k": 100},
                    "r": {"a": 0, "k": 0},
                    "p": {"a": 0, "k": [256, 256, 0]},
                    "a": {"a": 0, "k": [0, 0, 0]},
                    "s": {"a": 1, "k": [{"t": 0, "s": [100, 100, 100]}, {"t": 60, "s": [76, 76, 100]}, {"t": 120, "s": [100, 100, 100]}]},
                },
                "shapes": [
                    {"ty": "el", "p": {"a": 0, "k": [0, 0]}, "s": {"a": 0, "k": [110, 110]}, "nm": "Core"},
                    {"ty": "fl", "c": {"a": 0, "k": [r, g, b, 1]}, "o": {"a": 0, "k": 100}, "nm": "Fill"},
                ],
                "ip": 0,
                "op": 120,
                "st": 0,
            },
        ],
    }
    dst_json.parent.mkdir(parents=True, exist_ok=True)
    dst_json.write_text(json.dumps(doc, indent=2), encoding="utf-8")
    return dst_json


# =============================================================================
# 3. Audio (WAV / FLAC / M4A) — Musical, UCS SFX, Stems, Ambient
# =============================================================================

def synthesize_wav(
    dst_wav: Path,
    *,
    duration_sec: float = 5.0,
    sample_rate: int = 44100,
    style: str = "chord_pad",
    bpm: float = 120.0,
    base_freq: float = 220.0,
    seed: int = 1,
) -> Path:
    """Synthesize genuinely pleasant musical loops, SFX, stems, or ambient noise into stereo 16-bit WAV."""
    dst_wav.parent.mkdir(parents=True, exist_ok=True)
    n_samples = int(sample_rate * duration_sec)
    rng = random.Random(seed)
    frames = bytearray(n_samples * 4)  # stereo 16-bit LE

    # Pre-build simple pink-ish noise filter state
    b0 = b1 = b2 = 0.0
    beat_sec = 60.0 / max(40.0, bpm)

    for i in range(n_samples):
        t = i / sample_rate
        # Smooth fade in / fade out
        env = 1.0
        if t < 0.04:
            env = t / 0.04
        elif t > duration_sec - 0.12:
            env = max(0.0, (duration_sec - t) / 0.12)

        left = right = 0.0
        if style == "chord_pad":
            # Lush minor-9th evolving synth chord
            ratios = (1.0, 1.1892, 1.4983, 1.7818, 2.2449)
            lfo = 0.65 + 0.35 * math.sin(2 * math.pi * 0.35 * t)
            for idx, r in enumerate(ratios):
                f = base_freq * r
                left += math.sin(2 * math.pi * f * t + idx * 0.4) * (0.16 / (1 + idx * 0.25))
                right += math.sin(2 * math.pi * (f * 1.003) * t + idx * 0.7) * (0.16 / (1 + idx * 0.25))
            left *= lfo
            right *= lfo
        elif style == "arpeggio":
            notes = (1.0, 1.25, 1.5, 1.875, 2.0, 1.5, 1.25, 1.125)
            step = int(t / (beat_sec * 0.5))
            local = (t % (beat_sec * 0.5)) / (beat_sec * 0.5)
            pluck = math.exp(-local * 5.2)
            f = base_freq * notes[step % len(notes)]
            s = (math.sin(2 * math.pi * f * t) + 0.35 * math.sin(4 * math.pi * f * t)) * pluck * 0.55
            pan = 0.5 + 0.35 * math.sin(step * 0.9)
            left, right = s * (1 - pan * 0.5), s * (0.5 + pan * 0.5)
        elif style == "drums_stem":
            pos = t % beat_sec
            sub_pos = t % (beat_sec * 0.5)
            # Kick on beat
            kick_f = 135.0 * math.exp(-pos * 26.0) + 46.0
            kick = math.sin(2 * math.pi * kick_f * pos) * math.exp(-pos * 10.5) * 0.75
            # Crisp hi-hat on 8ths
            hat = (rng.random() * 2 - 1) * math.exp(-sub_pos * 48.0) * 0.22
            # Snare on off-beat
            bar_pos = t % (beat_sec * 2.0)
            snare = 0.0
            if bar_pos >= beat_sec:
                sp = bar_pos - beat_sec
                snare = ((rng.random() * 2 - 1) * 0.45 + math.sin(2 * math.pi * 190 * sp) * 0.3) * math.exp(-sp * 18.0)
            left = kick + snare + hat * 0.85
            right = kick + snare + hat * 1.15
        elif style == "bass_stem":
            bass_notes = (1.0, 1.0, 1.1892, 0.8909)
            step = int(t / beat_sec) % len(bass_notes)
            local = (t % beat_sec) / beat_sec
            f = (base_freq * 0.5) * bass_notes[step]
            sub = math.sin(2 * math.pi * f * t) * 0.55 + math.sin(4 * math.pi * f * t) * 0.22
            s = sub * (0.4 + 0.6 * math.exp(-local * 3.0))
            left = right = s
        elif style == "riser":
            prog = t / max(0.01, duration_sec)
            f = 80.0 + 760.0 * (prog ** 2.2)
            noise = (rng.random() * 2 - 1) * (prog ** 1.6) * 0.35
            tone = math.sin(2 * math.pi * f * t) * (0.15 + 0.55 * prog)
            left = (tone + noise) * (0.85 + 0.15 * math.sin(t * 9))
            right = (tone + noise) * (0.85 + 0.15 * math.cos(t * 9))
        elif style == "impact":
            boom_f = 110.0 * math.exp(-t * 4.5) + 34.0
            boom = math.sin(2 * math.pi * boom_f * t) * math.exp(-t * 2.2) * 0.85
            crack = (rng.random() * 2 - 1) * math.exp(-t * 24.0) * 0.45
            left = boom + crack * 0.9
            right = boom + crack * 1.1
        elif style == "ui_click":
            # Clean tactile glass click + subtle harmonic chime
            click = math.sin(2 * math.pi * 1420.0 * t) * math.exp(-t * 55.0) * 0.55
            chime = math.sin(2 * math.pi * 2130.0 * t) * math.exp(-t * 22.0) * 0.30
            left = right = click + chime
        elif style == "ambient_rain":
            white = rng.random() * 2 - 1
            b0 = 0.997 * b0 + white * 0.029
            b1 = 0.985 * b1 + white * 0.032
            b2 = 0.950 * b2 + white * 0.048
            pink = (b0 + b1 + b2 + white * 0.018) * 1.4
            swell = 0.72 + 0.28 * math.sin(2 * math.pi * 0.18 * t)
            left = pink * swell
            right = (pink * 0.85 + (rng.random() * 2 - 1) * 0.05) * swell
        else:  # drone
            f1 = base_freq * 0.5
            s = (
                0.40 * math.sin(2 * math.pi * f1 * t)
                + 0.25 * math.sin(2 * math.pi * (f1 * 1.5) * t + 0.3 * math.sin(t * 0.7))
                + 0.15 * math.sin(2 * math.pi * (f1 * 2.01) * t)
            )
            left, right = s * 0.95, s * 1.02

        li = max(-32767, min(32767, int(left * env * 28000)))
        ri = max(-32767, min(32767, int(right * env * 28000)))
        struct.pack_into("<hh", frames, i * 4, li, ri)

    with wave.open(str(dst_wav), "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(bytes(frames))
    return dst_wav


def transcode_audio(src_wav: Path, dst_audio: Path, *, title: str = "", bpm: int | None = None, key: str = "") -> Path:
    """Convert WAV to FLAC/M4A/MP3 with clean tags via ffmpeg."""
    dst_audio.parent.mkdir(parents=True, exist_ok=True)
    cmd = ["ffmpeg", "-y", "-v", "error", "-i", str(src_wav)]
    if title:
        cmd.extend(["-metadata", f"title={title}"])
    if bpm:
        cmd.extend(["-metadata", f"TBPM={bpm}", "-metadata", f"BPM={bpm}"])
    if key:
        cmd.extend(["-metadata", f"TKEY={key}", "-metadata", f"INITIALKEY={key}"])
    ext = dst_audio.suffix.lower()
    if ext == ".flac":
        cmd.extend(["-c:a", "flac"])
    elif ext == ".m4a":
        cmd.extend(["-c:a", "aac", "-b:a", "192k"])
    elif ext == ".mp3":
        cmd.extend(["-c:a", "libmp3lame", "-b:a", "192k"])
    cmd.append(str(dst_audio))
    subprocess.run(cmd, check=True)
    return dst_audio


# =============================================================================
# 4. 3D Models (.glb / .obj), 5-Map PBR Sets, and 360° Radiance .hdr HDRIs
# =============================================================================

def _pack_glb(
    dst_glb: Path,
    positions: list[tuple[float, float, float]],
    normals: list[tuple[float, float, float]],
    indices: list[int],
    *,
    base_color: tuple[float, float, float, float] = (0.85, 0.38, 0.22, 1.0),
    metallic: float = 0.65,
    roughness: float = 0.28,
    name: str = "TroveSculpture",
) -> Path:
    """Build a standards-compliant binary glTF 2.0 (.glb) file with positions, normals, indices, and PBR material."""
    dst_glb.parent.mkdir(parents=True, exist_ok=True)
    pos_bytes = bytearray()
    min_p = [1e9, 1e9, 1e9]
    max_p = [-1e9, -1e9, -1e9]
    for x, y, z in positions:
        pos_bytes.extend(struct.pack("<fff", x, y, z))
        for k, v in enumerate((x, y, z)):
            if v < min_p[k]:
                min_p[k] = v
            if v > max_p[k]:
                max_p[k] = v
    norm_bytes = bytearray()
    for nx, ny, nz in normals:
        norm_bytes.extend(struct.pack("<fff", nx, ny, nz))
    idx_bytes = bytearray()
    for idx in indices:
        idx_bytes.extend(struct.pack("<I", idx))

    # Align chunks to 4 bytes
    def pad4(b: bytearray, fill: bytes = b"\x00") -> bytearray:
        while len(b) % 4 != 0:
            b.extend(fill)
        return b

    pad4(pos_bytes)
    pad4(norm_bytes)
    pad4(idx_bytes)
    bin_blob = bytes(pos_bytes) + bytes(norm_bytes) + bytes(idx_bytes)

    gltf = {
        "asset": {"version": "2.0", "generator": "Trove Showcase Builder"},
        "scene": 0,
        "scenes": [{"name": name, "nodes": [0]}],
        "nodes": [{"mesh": 0, "name": name}],
        "materials": [
            {
                "name": f"{name}_PBR",
                "pbrMetallicRoughness": {
                    "baseColorFactor": list(base_color),
                    "metallicFactor": metallic,
                    "roughnessFactor": roughness,
                },
            }
        ],
        "meshes": [
            {
                "name": name,
                "primitives": [
                    {
                        "attributes": {"POSITION": 0, "NORMAL": 1},
                        "indices": 2,
                        "material": 0,
                        "mode": 4,
                    }
                ],
            }
        ],
        "buffers": [{"byteLength": len(bin_blob)}],
        "bufferViews": [
            {"buffer": 0, "byteOffset": 0, "byteLength": len(pos_bytes), "target": 34962},
            {"buffer": 0, "byteOffset": len(pos_bytes), "byteLength": len(norm_bytes), "target": 34962},
            {"buffer": 0, "byteOffset": len(pos_bytes) + len(norm_bytes), "byteLength": len(idx_bytes), "target": 34963},
        ],
        "accessors": [
            {
                "bufferView": 0,
                "componentType": 5126,
                "count": len(positions),
                "type": "VEC3",
                "min": min_p,
                "max": max_p,
            },
            {
                "bufferView": 1,
                "componentType": 5126,
                "count": len(normals),
                "type": "VEC3",
            },
            {
                "bufferView": 2,
                "componentType": 5125,
                "count": len(indices),
                "type": "SCALAR",
            },
        ],
    }

    json_bytes = bytearray(json.dumps(gltf, separators=(",", ":")).encode("utf-8"))
    pad4(json_bytes, b" ")
    total_len = 12 + 8 + len(json_bytes) + 8 + len(bin_blob)
    out = bytearray()
    out.extend(struct.pack("<III", 0x46546C67, 2, total_len))
    out.extend(struct.pack("<II", len(json_bytes), 0x4E4F534A))
    out.extend(json_bytes)
    out.extend(struct.pack("<II", len(bin_blob), 0x004E4942))
    out.extend(bin_blob)
    dst_glb.write_bytes(bytes(out))
    return dst_glb


def make_torus_knot_glb(
    dst_glb: Path,
    *,
    p: int = 2,
    q: int = 3,
    major: float = 1.0,
    tube: float = 0.28,
    seg_u: int = 96,
    seg_v: int = 24,
    base_color: tuple[float, float, float, float] = (0.90, 0.42, 0.20, 1.0),
    metallic: float = 0.85,
    roughness: float = 0.20,
    name: str = "TorusKnotSculpture",
) -> Path:
    """Generate a sculptural 3D Torus Knot .glb mesh with smooth vertex normals."""
    def knot_pt(u: float) -> tuple[float, float, float]:
        cu, su = math.cos(p * u), math.sin(p * u)
        cq, sq = math.cos(q * u), math.sin(q * u)
        r = major + 0.42 * cq
        return (r * cu, 0.42 * sq, r * su)

    def norm3(v: tuple[float, float, float]) -> tuple[float, float, float]:
        l = math.sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]) or 1.0
        return (v[0] / l, v[1] / l, v[2] / l)

    def cross(a: tuple[float, float, float], b: tuple[float, float, float]) -> tuple[float, float, float]:
        return (a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0])

    positions: list[tuple[float, float, float]] = []
    normals: list[tuple[float, float, float]] = []
    indices: list[int] = []

    for i in range(seg_u + 1):
        u = (i / seg_u) * 2.0 * math.pi
        c = knot_pt(u)
        c_next = knot_pt(u + 0.002)
        T = norm3((c_next[0] - c[0], c_next[1] - c[1], c_next[2] - c[2]))
        up = (0.0, 1.0, 0.0) if abs(T[1]) < 0.92 else (1.0, 0.0, 0.0)
        B = norm3(cross(T, up))
        N = norm3(cross(B, T))
        for j in range(seg_v + 1):
            v = (j / seg_v) * 2.0 * math.pi
            cv, sv = math.cos(v), math.sin(v)
            nx = N[0] * cv + B[0] * sv
            ny = N[1] * cv + B[1] * sv
            nz = N[2] * cv + B[2] * sv
            positions.append((c[0] + tube * nx, c[1] + tube * ny, c[2] + tube * nz))
            normals.append(norm3((nx, ny, nz)))

    stride = seg_v + 1
    for i in range(seg_u):
        for j in range(seg_v):
            a = i * stride + j
            b = (i + 1) * stride + j
            c = (i + 1) * stride + (j + 1)
            d = i * stride + (j + 1)
            indices.extend([a, b, d, b, c, d])

    return _pack_glb(
        dst_glb, positions, normals, indices,
        base_color=base_color, metallic=metallic, roughness=roughness, name=name,
    )


def make_faceted_crystal_glb(
    dst_glb: Path,
    *,
    sides: int = 8,
    height: float = 2.4,
    radius: float = 0.72,
    base_color: tuple[float, float, float, float] = (0.35, 0.75, 0.96, 1.0),
    metallic: float = 0.25,
    roughness: float = 0.12,
    name: str = "CrystalMonolith",
) -> Path:
    """Generate a faceted architectural crystal monolith .glb."""
    positions: list[tuple[float, float, float]] = []
    normals: list[tuple[float, float, float]] = []
    indices: list[int] = []

    top = (0.0, height * 0.55, 0.0)
    bot = (0.0, -height * 0.55, 0.0)
    ring_hi = [(radius * math.cos(2 * math.pi * i / sides), height * 0.24, radius * math.sin(2 * math.pi * i / sides)) for i in range(sides)]
    ring_lo = [(radius * 0.88 * math.cos(2 * math.pi * (i + 0.3) / sides), -height * 0.24, radius * 0.88 * math.sin(2 * math.pi * (i + 0.3) / sides)) for i in range(sides)]

    def add_tri(p0, p1, p2):
        e1 = (p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2])
        e2 = (p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2])
        nx = e1[1] * e2[2] - e1[2] * e2[1]
        ny = e1[2] * e2[0] - e1[0] * e2[2]
        nz = e1[0] * e2[1] - e1[1] * e2[0]
        l = math.sqrt(nx * nx + ny * ny + nz * nz) or 1.0
        n = (nx / l, ny / l, nz / l)
        base = len(positions)
        positions.extend([p0, p1, p2])
        normals.extend([n, n, n])
        indices.extend([base, base + 1, base + 2])

    for i in range(sides):
        j = (i + 1) % sides
        add_tri(top, ring_hi[j], ring_hi[i])
        add_tri(ring_hi[i], ring_hi[j], ring_lo[i])
        add_tri(ring_hi[j], ring_lo[j], ring_lo[i])
        add_tri(bot, ring_lo[i], ring_lo[j])

    return _pack_glb(
        dst_glb, positions, normals, indices,
        base_color=base_color, metallic=metallic, roughness=roughness, name=name,
    )


def make_obj_mesh(dst_obj: Path, name: str = "ArchitecturalPavilion") -> Path:
    """Write a clean Wavefront .obj 3D mesh (ribbed sculptural sphere)."""
    dst_obj.parent.mkdir(parents=True, exist_ok=True)
    lines = [f"# Trove Showcase 3D Asset: {name}", f"o {name}"]
    stacks, slices = 20, 32
    for i in range(stacks + 1):
        phi = math.pi * i / stacks
        for j in range(slices):
            theta = 2 * math.pi * j / slices
            r = 1.0 + 0.14 * math.sin(6 * theta) * math.sin(phi)
            x = r * math.sin(phi) * math.cos(theta)
            y = r * math.cos(phi)
            z = r * math.sin(phi) * math.sin(theta)
            lines.append(f"v {x:.5f} {y:.5f} {z:.5f}")
    for i in range(stacks):
        for j in range(slices):
            jn = (j + 1) % slices
            v1 = i * slices + j + 1
            v2 = (i + 1) * slices + j + 1
            v3 = (i + 1) * slices + jn + 1
            v4 = i * slices + jn + 1
            lines.append(f"f {v1} {v2} {v3}")
            lines.append(f"f {v1} {v3} {v4}")
    dst_obj.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return dst_obj


def make_pbr_texture_set(
    out_dir: Path,
    stem: str,
    *,
    kind: str = "brushed_titanium",
    size: int = 256,
) -> dict[str, Path]:
    """Synthesize a seamless 5-map PBR texture set (Albedo, Normal, Roughness, Metallic, AO)."""
    out_dir.mkdir(parents=True, exist_ok=True)
    alb_rows: list[bytes] = []
    nrm_rows: list[bytes] = []
    rgh_rows: list[bytes] = []
    met_rows: list[bytes] = []
    ao_rows: list[bytes] = []

    # Build scalar heightfield first for physically consistent tangent-space normal map
    height = [[0.0] * size for _ in range(size)]
    for y in range(size):
        v = (y / size) * 2.0 * math.pi
        for x in range(size):
            u = (x / size) * 2.0 * math.pi
            if kind == "brushed_titanium":
                h = 0.5 + 0.25 * math.sin(v * 28.0 + math.sin(u * 3.0)) + 0.15 * math.sin(v * 64.0)
            elif kind == "carbon_weave":
                cell = ((x // 16) + (y // 16)) % 2
                h = 0.5 + 0.35 * (math.sin(u * 16.0) if cell == 0 else math.sin(v * 16.0))
            elif kind == "terracotta_concrete":
                h = 0.5 + 0.22 * math.sin(u * 5.0) * math.cos(v * 5.0) + 0.18 * math.sin((u + v) * 11.0)
            elif kind == "gold_circuit":
                gx = abs(((x % 32) - 16)) < 3
                gy = abs(((y % 32) - 16)) < 3
                pad = math.hypot((x % 32) - 16, (y % 32) - 16) < 6
                h = 0.85 if (gx or gy or pad) else 0.2
            else:  # veined_marble
                vein = math.sin(u * 3.0 + 1.8 * math.sin(v * 4.0 + math.cos(u * 2.0)))
                h = 0.5 + 0.25 * abs(vein)
            height[y][x] = max(0.0, min(1.0, h))

    for y in range(size):
        ar = bytearray(size * 3)
        nr = bytearray(size * 3)
        rr = bytearray(size * 3)
        mr = bytearray(size * 3)
        orow = bytearray(size * 3)
        for x in range(size):
            h = height[y][x]
            hx = height[y][(x + 1) % size] - height[y][(x - 1) % size]
            hy = height[(y + 1) % size][x] - height[(y - 1) % size][x]
            nx_f, ny_f, nz_f = -hx * 2.8, -hy * 2.8, 1.0
            nl = math.sqrt(nx_f * nx_f + ny_f * ny_f + nz_f * nz_f)
            nx_u = int((nx_f / nl * 0.5 + 0.5) * 255)
            ny_u = int((ny_f / nl * 0.5 + 0.5) * 255)
            nz_u = int((nz_f / nl * 0.5 + 0.5) * 255)

            if kind == "brushed_titanium":
                base = (int(180 + h * 36), int(186 + h * 34), int(196 + h * 30))
                rough, metal = int(58 + (1 - h) * 48), 235
            elif kind == "carbon_weave":
                base = (int(28 + h * 38), int(30 + h * 40), int(35 + h * 42))
                rough, metal = int(75 + (1 - h) * 65), 60
            elif kind == "terracotta_concrete":
                base = (int(176 + h * 32), int(112 + h * 26), int(86 + h * 22))
                rough, metal = int(175 + (1 - h) * 55), 8
            elif kind == "gold_circuit":
                if h > 0.6:
                    base = (224, 178, 72)
                    rough, metal = 48, 245
                else:
                    base = (16, 48, 42)
                    rough, metal = 140, 15
            else:  # veined_marble
                c = int(236 - (1 - h) * 95)
                base = (c, c - 4, min(255, c + 6))
                rough, metal = int(42 + (1 - h) * 45), 5

            ao = int(165 + h * 90)
            idx = x * 3
            ar[idx : idx + 3] = bytes(base)
            nr[idx : idx + 3] = bytes((nx_u, ny_u, nz_u))
            rr[idx : idx + 3] = bytes((rough, rough, rough))
            mr[idx : idx + 3] = bytes((metal, metal, metal))
            orow[idx : idx + 3] = bytes((ao, ao, ao))

        alb_rows.append(bytes(ar))
        nrm_rows.append(bytes(nr))
        rgh_rows.append(bytes(rr))
        met_rows.append(bytes(mr))
        ao_rows.append(bytes(orow))

    paths = {
        "albedo": write_png(out_dir / f"{stem}_Albedo.png", size, size, alb_rows),
        "normal": write_png(out_dir / f"{stem}_Normal.png", size, size, nrm_rows),
        "roughness": write_png(out_dir / f"{stem}_Roughness.png", size, size, rgh_rows),
        "metallic": write_png(out_dir / f"{stem}_Metallic.png", size, size, met_rows),
        "ao": write_png(out_dir / f"{stem}_AO.png", size, size, ao_rows),
    }
    return paths


def write_radiance_hdr(
    dst_hdr: Path,
    *,
    width: int = 512,
    height: int = 256,
    preset: str = "studio_softbox",
) -> Path:
    """Write an uncompressed 360° equirectangular Radiance RGBE (.hdr) HDRI environment map."""
    dst_hdr.parent.mkdir(parents=True, exist_ok=True)
    header = f"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\nEXPOSURE=1.0\n\n-Y {height} +X {width}\n".encode("ascii")
    body = bytearray(width * height * 4)

    def to_rgbe(r: float, g: float, b: float) -> tuple[int, int, int, int]:
        v = max(r, g, b)
        if v < 1e-32:
            return (0, 0, 0, 0)
        m, e = math.frexp(v)
        scale = m * 256.0 / v
        return (
            max(0, min(255, int(r * scale))),
            max(0, min(255, int(g * scale))),
            max(0, min(255, int(b * scale))),
            max(0, min(255, e + 128)),
        )

    pos = 0
    for y in range(height):
        theta = (y / height) * math.pi  # 0 = zenith, pi = nadir
        elev = math.cos(theta)
        for x in range(width):
            phi = (x / width) * 2.0 * math.pi
            if preset == "studio_softbox":
                r = g = b = 0.08 + 0.14 * max(0.0, elev)
                # Key softbox & rim softbox (high HDR luminance > 4.0)
                if 0.45 < theta < 1.15 and 0.6 < phi < 1.65:
                    r, g, b = 7.5, 6.8, 5.9
                elif 0.55 < theta < 1.25 and 3.8 < phi < 4.7:
                    r, g, b = 4.2, 5.4, 7.2
                elif theta < 0.35:
                    r, g, b = 3.2, 3.2, 3.3
            elif preset == "sunset_mojave":
                horizon = math.exp(-abs(elev) * 4.5)
                sky = max(0.0, elev)
                r = 0.06 + 0.9 * horizon + 0.12 * sky
                g = 0.05 + 0.42 * horizon + 0.22 * sky
                b = 0.08 + 0.18 * horizon + 0.55 * sky
                sun_d = math.hypot(theta - 1.32, phi - 1.2)
                if sun_d < 0.14:
                    boost = 14.0 * math.exp(-(sun_d / 0.07) ** 2)
                    r += boost * 1.1
                    g += boost * 0.78
                    b += boost * 0.45
            elif preset == "cyber_neon":
                r = 0.04 + 0.10 * max(0.0, -elev)
                g = 0.05 + 0.12 * max(0.0, elev)
                b = 0.14 + 0.20 * max(0.0, elev)
                if 1.0 < theta < 1.75 and 1.1 < phi < 1.55:
                    r, g, b = 0.6, 5.8, 7.5
                elif 0.9 < theta < 1.65 and 4.0 < phi < 4.55:
                    r, g, b = 7.2, 0.9, 4.4
            else:  # nordic_overcast
                sky = max(0.0, elev)
                r = 0.12 + 1.15 * sky
                g = 0.15 + 1.28 * sky
                b = 0.20 + 1.55 * sky
            rgbe = to_rgbe(r, g, b)
            body[pos : pos + 4] = bytes(rgbe)
            pos += 4

    dst_hdr.write_bytes(header + bytes(body))
    return dst_hdr


# =============================================================================
# 5. 3D LUT (.cube), Shaders (.metal/.glsl/.wgsl/.hlsl), .ase/.gpl, .safetensors
# =============================================================================

def write_cube_lut(
    dst_cube: Path,
    *,
    title: str,
    size: int = 17,
    transform: Callable[[float, float, float], tuple[float, float, float]],
) -> Path:
    """Write a standards-compliant 17x17x17 .cube 3D LUT (red fastest, blue slowest)."""
    dst_cube.parent.mkdir(parents=True, exist_ok=True)
    lines = [
        f'TITLE "{title}"',
        f"LUT_3D_SIZE {size}",
        "DOMAIN_MIN 0.0 0.0 0.0",
        "DOMAIN_MAX 1.0 1.0 1.0",
    ]
    denom = float(size - 1)
    for bi in range(size):
        b = bi / denom
        for gi in range(size):
            g = gi / denom
            for ri in range(size):
                r = ri / denom
                rr, gg, bb = transform(r, g, b)
                rr = max(0.0, min(1.0, rr))
                gg = max(0.0, min(1.0, gg))
                bb = max(0.0, min(1.0, bb))
                lines.append(f"{rr:.6f} {gg:.6f} {bb:.6f}")
    dst_cube.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return dst_cube


def write_ase_swatch(dst_ase: Path, group_name: str, swatches: Sequence[tuple[str, str]]) -> Path:
    """Write a valid Big-Endian Adobe Swatch Exchange (.ase) binary file."""
    dst_ase.parent.mkdir(parents=True, exist_ok=True)
    blocks: list[bytes] = []

    def u16_str(s: str) -> bytes:
        u16 = (s + "\x00").encode("utf-16-be")
        return struct.pack(">H", len(u16) // 2) + u16

    # Group start
    g_body = u16_str(group_name)
    blocks.append(struct.pack(">HI", 0xC001, len(g_body)) + g_body)

    for name, hex_str in swatches:
        h = hex_str.lstrip("#")
        r = int(h[0:2], 16) / 255.0
        g = int(h[2:4], 16) / 255.0
        b = int(h[4:6], 16) / 255.0
        body = u16_str(name) + b"RGB " + struct.pack(">fffH", r, g, b, 2)
        blocks.append(struct.pack(">HI", 0x0001, len(body)) + body)

    # Group end
    blocks.append(struct.pack(">HI", 0xC002, 0))
    header = b"ASEF" + struct.pack(">HHI", 1, 0, len(blocks))
    dst_ase.write_bytes(header + b"".join(blocks))
    return dst_ase


def write_gpl_swatch(dst_gpl: Path, palette_name: str, swatches: Sequence[tuple[str, str]]) -> Path:
    """Write a clean GIMP Palette (.gpl) text file."""
    dst_gpl.parent.mkdir(parents=True, exist_ok=True)
    lines = ["GIMP Palette", f"Name: {palette_name}", "Columns: 4", "#"]
    for name, hex_str in swatches:
        h = hex_str.lstrip("#")
        r, g, b = int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16)
        lines.append(f"{r:3d} {g:3d} {b:3d}\t{name}")
    dst_gpl.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return dst_gpl


def write_safetensors_specimen(
    dst_path: Path,
    *,
    title: str,
    author: str,
    architecture: str,
    trigger_phrase: str,
    network_dim: int = 32,
    network_alpha: int = 16,
    resolution: str = "1024,1024",
    tensor_prefix: str = "lora_unet_double_blocks_0",
) -> Path:
    """Write a compact, 100% header-valid .safetensors LoRA specimen for zero-weight-load inspection."""
    dst_path.parent.mkdir(parents=True, exist_ok=True)
    header_obj = {
        "__metadata__": {
            "modelspec.title": title,
            "modelspec.author": author,
            "modelspec.architecture": architecture,
            "modelspec.trigger_phrase": trigger_phrase,
            "ss_network_dim": str(network_dim),
            "ss_network_alpha": str(network_alpha),
            "ss_resolution": resolution,
        },
        f"{tensor_prefix}.lora_down.weight": {"dtype": "BF16", "shape": [4, 4], "data_offsets": [0, 32]},
        f"{tensor_prefix}.lora_up.weight": {"dtype": "BF16", "shape": [4, 4], "data_offsets": [32, 64]},
        f"{tensor_prefix}.alpha": {"dtype": "F32", "shape": [], "data_offsets": [64, 68]},
    }
    hb = json.dumps(header_obj, separators=(",", ":")).encode("utf-8")
    payload = struct.pack("<Q", len(hb)) + hb + (b"\x00" * 68)
    dst_path.write_bytes(payload)
    return dst_path


# =============================================================================
# 6. Multi-Page PDF, CBZ Artbook, EPUB Ebook, Offline HTML, ZIP Pack
# =============================================================================

def write_multipage_pdf(
    dst_pdf: Path,
    *,
    title: str,
    pages: Sequence[tuple[str, str, tuple[float, float, float]]],
) -> Path:
    """Write a clean, multi-page vector PDF (with distinct colored brand spreads & typography)."""
    dst_pdf.parent.mkdir(parents=True, exist_ok=True)
    objs: list[bytes] = []

    def add_obj(body: bytes) -> int:
        objs.append(body)
        return len(objs)

    # 1: Catalog, 2: Pages, 3: Font
    cat_id = add_obj(b"")  # placeholder
    pages_id = add_obj(b"")  # placeholder
    font_id = add_obj(b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >>")
    font_reg_id = add_obj(b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")

    def pdf_esc(s: str) -> str:
        return s.encode("ascii", "replace").decode("ascii").replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")

    page_ids: list[int] = []
    for idx, (heading, subtitle, rgb) in enumerate(pages, start=1):
        r, g, b = rgb
        stream = f"""
q
0.96 0.95 0.93 rg
0 0 595 842 re f
{r:.3f} {g:.3f} {b:.3f} rg
48 480 499 300 re f
0.12 0.13 0.16 rg
48 420 180 8 re f
BT /F1 28 Tf 48 360 Td ({pdf_esc(heading)}) Tj ET
0.35 0.37 0.42 rg
BT /F2 14 Tf 48 320 Td ({pdf_esc(subtitle)}) Tj ET
BT /F2 11 Tf 48 64 Td (TROVE SHOWCASE SPECIMEN  |  PAGE {idx:02d} OF {len(pages):02d}) Tj ET
Q
""".strip().encode("ascii")
        content_id = add_obj(
            f"<< /Length {len(stream)} >>\nstream\n".encode("ascii") + stream + b"\nendstream"
        )
        p_id = add_obj(
            f"<< /Type /Page /Parent {pages_id} 0 R /MediaBox [0 0 595 842] "
            f"/Resources << /Font << /F1 {font_id} 0 R /F2 {font_reg_id} 0 R >> >> "
            f"/Contents {content_id} 0 R >>".encode("ascii")
        )
        page_ids.append(p_id)

    kids = " ".join(f"{pid} 0 R" for pid in page_ids)
    objs[cat_id - 1] = f"<< /Type /Catalog /Pages {pages_id} 0 R >>".encode("ascii")
    objs[pages_id - 1] = f"<< /Type /Pages /Kids [{kids}] /Count {len(page_ids)} >>".encode("ascii")

    buf = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets = [0]
    for idx, body in enumerate(objs, start=1):
        offsets.append(len(buf))
        buf.extend(f"{idx} 0 obj\n".encode("ascii"))
        buf.extend(body)
        buf.extend(b"\nendobj\n")

    xref_pos = len(buf)
    buf.extend(f"xref\n0 {len(objs) + 1}\n0000000000 65535 f \n".encode("ascii"))
    for off in offsets[1:]:
        buf.extend(f"{off:010d} 00000 n \n".encode("ascii"))
    buf.extend(
        f"trailer\n<< /Size {len(objs) + 1} /Root {cat_id} 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n".encode("ascii")
    )
    dst_pdf.write_bytes(bytes(buf))
    return dst_pdf


def write_cbz_artbook(dst_cbz: Path, page_pngs: Sequence[Path]) -> Path:
    """Pack a sequence of PNG images into a Comic/Artbook CBZ archive for BookSpreadStageView."""
    dst_cbz.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(dst_cbz, "w", compression=zipfile.ZIP_STORED) as zf:
        for idx, p in enumerate(page_pngs, start=1):
            zf.write(p, f"page_{idx:03d}{p.suffix.lower()}")
    return dst_cbz


def write_epub_book(dst_epub: Path, *, title: str, author: str, chapters: Sequence[tuple[str, str]]) -> Path:
    """Create a standards-compliant EPUB 3 ebook readable by BookSpreadStageView."""
    dst_epub.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(dst_epub, "w") as zf:
        zf.writestr("mimetype", "application/epub+zip", compress_type=zipfile.ZIP_STORED)
        zf.writestr(
            "META-INF/container.xml",
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
            '<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>'
            "</container>",
            compress_type=zipfile.ZIP_DEFLATED,
        )
        manifest_items = []
        spine_items = []
        nav_lis = []
        for idx, (ctitle, cbody) in enumerate(chapters, start=1):
            fname = f"ch{idx:02d}.xhtml"
            manifest_items.append(f'<item id="ch{idx}" href="{fname}" media-type="application/xhtml+xml"/>')
            spine_items.append(f'<itemref idref="ch{idx}"/>')
            nav_lis.append(f'<li><a href="{fname}">{_xml_esc(ctitle)}</a></li>')
            xhtml = (
                '<?xml version="1.0" encoding="UTF-8"?>'
                '<html xmlns="http://www.w3.org/1999/xhtml"><head>'
                f"<title>{_xml_esc(ctitle)}</title>"
                "<style>body{font-family:-apple-system,sans-serif;line-height:1.7;padding:24px;}</style>"
                f"</head><body><h1>{_xml_esc(ctitle)}</h1>{cbody}</body></html>"
            )
            zf.writestr(f"OEBPS/{fname}", xhtml, compress_type=zipfile.ZIP_DEFLATED)

        nav = (
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">'
            f"<head><title>{_xml_esc(title)}</title></head><body>"
            f'<nav epub:type="toc"><h1>Contents</h1><ol>{"".join(nav_lis)}</ol></nav>'
            "</body></html>"
        )
        zf.writestr("OEBPS/nav.xhtml", nav, compress_type=zipfile.ZIP_DEFLATED)
        opf = (
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">'
            '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
            f"<dc:identifier id=\"uid\">urn:uuid:trove-{abs(hash(title))}</dc:identifier>"
            f"<dc:title>{_xml_esc(title)}</dc:title>"
            f"<dc:creator>{_xml_esc(author)}</dc:creator>"
            "<dc:language>zh-CN</dc:language>"
            "</metadata><manifest>"
            '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>'
            + "".join(manifest_items)
            + "</manifest><spine>"
            + "".join(spine_items)
            + "</spine></package>"
        )
        zf.writestr("OEBPS/content.opf", opf, compress_type=zipfile.ZIP_DEFLATED)
    return dst_epub


def write_zip_pack(dst_zip: Path, entries: dict[str, bytes | str]) -> Path:
    """Create a clean, flat/structured inspectable ZIP archive for ArchiveBrowserStageView."""
    dst_zip.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(dst_zip, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for rel_name, content in entries.items():
            if isinstance(content, str):
                zf.writestr(rel_name, content.encode("utf-8"))
            else:
                zf.writestr(rel_name, content)
    return dst_zip
