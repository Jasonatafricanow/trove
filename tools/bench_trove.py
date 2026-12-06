#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Trove macOS 回归测试与性能基准（纯 Python >= 3.10 标准库）。

用途：
  1. --test   ：全链路回归测试（核心库 / 写安全 / 条件与分组 / 文件操作 / HTTP 服务 / MCP stdio）。
  2. --bench  ：生成合成 Eagle 图库（默认 5,000 条）并采集核心引擎 + HTTP 服务性能指标。
  3. --out    ：把指标 JSON 写到指定路径（例如 work/bench/baseline.json）。
  4. --compare：与基线 JSON 逐项对比；任何指标超出容差即打印退化详情并以非零退出。

安全边界：
  - 仅在 work/bench_tmp/ 下创建合成测试库，结束后彻底清理，绝不触碰用户真实图库。
  - 仅使用 Python >= 3.10 标准库（可选仅在当前环境具备 Pillow 时额外验证像素旋转与 dHash）。
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import date, datetime
import http.client
import json
import os
import platform
import shutil
import socket
import statistics
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
import urllib.parse
import zipfile
import zlib
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SRC = REPO / "src"
SERVER_PY = SRC / "m1-viewer" / "server.py"
MCP_PY = SRC / "eagle_mcp.py"
TMP_PARENT = REPO / "work" / "bench_tmp"

if str(SRC) not in sys.path:
    sys.path.insert(0, str(SRC))

import eagle_action_engine as eae  # noqa: E402
import eagle_asset as ea  # noqa: E402
import eagle_conditions_match as ecm  # noqa: E402
import eagle_exif as eex  # noqa: E402
import eagle_export as ex  # noqa: E402
import eagle_files as ef  # noqa: E402
import eagle_files_dup as efd  # noqa: E402
import eagle_files_rename as efr  # noqa: E402
import eagle_files_trash as eft  # noqa: E402
import eagle_group as eg  # noqa: E402
import eagle_library as el  # noqa: E402
import eagle_missing as em  # noqa: E402
import eagle_pack as epk  # noqa: E402
import eagle_phash as eph  # noqa: E402
import eagle_platform as epl  # noqa: E402
import eagle_types as et  # noqa: E402
import eagle_video as ev  # noqa: E402
import eagle_write as ew  # noqa: E402

try:
    from PIL import Image as _PILImage  # noqa: F401
    HAS_PIL = True
except Exception:
    HAS_PIL = False

METRIC_DIRECTION = {
    "cold_load_ms": "lower",
    "warm_load_ms": "lower",
    "apply_meta_p50_ms": "lower",
    "apply_meta_p95_ms": "lower",
    "query_default_ms": "lower",
    "query_text_ms": "lower",
    "query_filter_ms": "lower",
    "group_counts_ms": "lower",
    "group_date_ms": "lower",
    "dup_scan_ms": "lower",
    "rename_batch_ms": "lower",
    "http_library_ms": "lower",
    "http_items_ms": "lower",
    "http_items_bytes": "lower",
    "http_assets_warm_ms": "lower",
    "http_thumb_rps": "higher",
    "http_concurrent_p95_ms": "lower",
    "rss_mb": "lower",
}


# --------------------------------------------------------------------------
# 纯标准库测试夹具构造器
# --------------------------------------------------------------------------

def _png_chunk(ctype: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(ctype)
    crc = zlib.crc32(data, crc) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)


def make_png(w: int = 16, h: int = 12, rgb: tuple[int, int, int] = (180, 90, 40),
             pad_bytes: int = 0, exif_tiff: bytes | None = None) -> bytes:
    """用纯标准库 zlib/struct 生成合法 PNG（可选填充块与标准 eXIf 块）。"""
    row = b"\x00" + bytes(rgb) * w
    raw = zlib.compress(row * h, level=1)
    chunks = [
        b"\x89PNG\r\n\x1a\n",
        _png_chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)),
    ]
    if exif_tiff:
        chunks.append(_png_chunk(b"eXIf", exif_tiff))
    if pad_bytes > 0:
        chunks.append(_png_chunk(b"tEXt", b"Comment\x00" + (b"x" * pad_bytes)))
    chunks.append(_png_chunk(b"IDAT", raw))
    chunks.append(_png_chunk(b"IEND", b""))
    return b"".join(chunks)


def make_tiff(make: str = "Apple", model: str = "iPhone 16 Pro",
              orientation: int | None = None, iso: int = 200) -> bytes:
    """生成最小合法小端 TIFF 头（Make / Model / Orientation / ExifIFD+ISO）。"""
    out = bytearray(b"II*\x00" + struct.pack("<I", 8))
    entries: list[tuple[int, int, int, bytes]] = []
    if make:
        b = make.encode("ascii") + b"\x00"
        entries.append((0x010F, 2, len(b), b))
    if model:
        b = model.encode("ascii") + b"\x00"
        entries.append((0x0110, 2, len(b), b))
    if orientation is not None:
        entries.append((0x0112, 3, 1, struct.pack("<HH", int(orientation), 0)))
    # Reserve IFD0 slots (+1 for ExifIFD pointer)
    n_ifd0 = len(entries) + 1
    ifd0_start = len(out)
    data_off = ifd0_start + 2 + n_ifd0 * 12 + 4
    out.extend(b"\x00" * (2 + n_ifd0 * 12 + 4))
    struct.pack_into("<H", out, ifd0_start, n_ifd0)
    cursor = ifd0_start + 2
    for tag, typ, cnt, raw in sorted(entries, key=lambda x: x[0]):
        if typ == 3 and cnt == 1:
            val_or_off = raw
        else:
            off = data_off
            data_off += len(raw)
            out.extend(raw)
            val_or_off = struct.pack("<I", off)
        struct.pack_into("<HHII", out, cursor, tag, typ, cnt, struct.unpack("<I", val_or_off)[0])
        cursor += 12
    # ExifIFD right after current data_off
    exif_ifd_off = data_off
    struct.pack_into("<HHII", out, cursor, 0x8769, 4, 1, exif_ifd_off)
    out.extend(struct.pack("<H", 1))
    out.extend(struct.pack("<HHII", 0x8827, 3, 1, int(iso)))
    out.extend(struct.pack("<I", 0))
    return bytes(out)


def make_jpeg_app1_sof0(w: int = 120, h: int = 80, tiff: bytes | None = None) -> bytes:
    """生成带 APP1 EXIF 与 SOF0 尺寸的最小 JPEG 头（供纯标准库解析测试）。"""
    parts = [b"\xff\xd8"]
    if tiff:
        payload = b"Exif\x00\x00" + tiff
        parts.append(b"\xff\xe1" + struct.pack(">H", len(payload) + 2) + payload)
    sof = struct.pack(">BHHB", 8, h, w, 3) + b"\x01\x11\x00\x02\x11\x01\x03\x11\x01"
    parts.append(b"\xff\xc0" + struct.pack(">H", len(sof) + 2) + sof)
    parts.append(b"\xff\xd9")
    return b"".join(parts)


def make_mkv_over_3h() -> bytes:
    """生成含未知大小 Segment VINT 与 >2h46m (10800s) 时长的最小 MKV/EBML 夹具。"""
    def elem(eid: bytes, body: bytes, vint_bytes: int = 2) -> bytes:
        n = len(body)
        if vint_bytes == 2 and n < 0x3FFF:
            sz = struct.pack(">H", 0x4000 | n)
        else:
            sz = struct.pack(">I", 0x10000000 | n)
        return eid + sz + body

    ebml_hdr = elem(b"\x1a\x45\xdf\xa3", elem(b"\x42\x86", b"\x01") + elem(b"\x42\x82", b"matroska"))
    info = elem(
        b"\x15\x49\xa9\x66",
        elem(b"\x2a\xd7\xb1", struct.pack(">I", 1_000_000))
        + elem(b"\x44\x89", struct.pack(">d", 10_800_000.0)),  # 3 hours in ms ticks
    )
    video = elem(b"\xe0", elem(b"\xb0", struct.pack(">H", 1920)) + elem(b"\xba", struct.pack(">H", 1080)))
    tracks = elem(b"\x16\x54\xae\x6b", elem(b"\xae", video))
    seg_unknown = b"\x18\x53\x80\x67" + b"\x01\xff\xff\xff\xff\xff\xff\xff" + info + tracks
    return ebml_hdr + seg_unknown


def make_heic_ispe(w: int = 800, h: int = 600, irot_val: int = 1) -> bytes:
    """生成带 meta -> iprp -> ipco -> (ispe + irot) 的最小 HEIC 夹具。"""
    def box(btype: bytes, body: bytes) -> bytes:
        return struct.pack(">I", 8 + len(body)) + btype + body

    ftyp = box(b"ftyp", b"heic\x00\x00\x00\x00heicmif1")
    ispe = box(b"ispe", struct.pack(">III", 0, w, h))
    irot = box(b"irot", bytes([irot_val & 0x03]))
    ipco = box(b"ipco", ispe + irot)
    iprp = box(b"iprp", ipco)
    meta = box(b"meta", b"\x00\x00\x00\x00" + iprp)
    return ftyp + meta


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _http_req(conn: http.client.HTTPConnection, method: str, path: str,
              body: bytes | None = None, headers: dict | None = None) -> tuple[int, dict, bytes]:
    hdrs = dict(headers or {})
    if body is not None and "Content-Type" not in hdrs:
        hdrs["Content-Type"] = "application/json"
    conn.request(method, path, body=body, headers=hdrs)
    resp = conn.getresponse()
    raw = resp.read()
    resp_hdrs = {k.lower(): v for k, v in resp.getheaders()}
    return resp.status, resp_hdrs, raw


# --------------------------------------------------------------------------
# 合成图库构造
# --------------------------------------------------------------------------

def build_synthetic_library(lib_dir: Path, n_items: int, now_ms_val: int | None = None) -> dict:
    """在 lib_dir 创建真实格式但极速落盘的合成 Eagle 图库。"""
    if lib_dir.exists():
        shutil.rmtree(lib_dir)
    img_root = lib_dir / "images"
    img_root.mkdir(parents=True, exist_ok=True)
    base_ms = int(now_ms_val or time.time() * 1000)

    folders = [
        {
            "id": f"FLD{i:04d}",
            "name": f"Folder_{i:02d}" + ("" if i % 3 else "_灵感"),
            "description": "",
            "children": (
                [{"id": f"FLD{i:04d}C1", "name": f"Sub_{i:02d}", "description": "", "children": []}]
                if i < 4 else []
            ),
            "modificationTime": base_ms - i * 1000,
        }
        for i in range(12)
    ]
    all_fids = [f["id"] for f in folders] + [c["id"] for f in folders for c in f.get("children", [])]

    root_meta = {
        "folders": folders,
        "smartFolders": [
            {
                "id": "SF001",
                "name": "HighRatedImages",
                "conditions": [{"rules": [{"property": "rating", "method": "contain", "value": 3}], "match": "AND"}],
            }
        ],
        "quickAccess": [],
        "tagsGroups": [{"id": "TG001", "name": "Core", "tags": ["tag01", "tag02"]}],
        "modificationTime": base_ms,
        "applicationVersion": "4.0.0",
    }
    (lib_dir / "metadata.json").write_text(json.dumps(root_meta, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")

    # 预制几种小载荷，避免万次重复 deflate
    png_small = make_png(32, 24, (160, 100, 50))
    png_tall = make_png(16, 48, (50, 140, 200))
    png_thumb = make_png(32, 24, (160, 100, 50))
    png_pad_a = make_png(20, 20, (220, 40, 40), pad_bytes=1200)
    png_pad_b = make_png(20, 20, (220, 40, 40), pad_bytes=1200)  # duplicate candidate
    jpg_hdr = make_jpeg_app1_sof0(1920, 1080, make_tiff("Sony", "A7M4", iso=400))

    pal_choices = [
        [{"color": [220, 40, 40], "ratio": 75}, {"color": [128, 128, 128], "ratio": 25}],
        [{"color": [40, 120, 220], "ratio": 70}, {"color": [240, 240, 240], "ratio": 30}],
        [{"color": [120, 120, 120], "ratio": 80}, {"color": [30, 30, 30], "ratio": 20}],
        [{"color": [40, 180, 90], "ratio": 65}, {"color": [240, 200, 40], "ratio": 35}],
    ]
    age_days_pool = [0, 1, 3, 12, 45, 180, 500, 900]
    tags_pool = [f"tag{k:02d}" for k in range(24)]
    exts_pool = ["png", "png", "jpg", "webp", "mp4"]

    mtime_map: dict[str, int] = {"all": base_ms}
    sample_ids: list[str] = []
    thumb_ids: list[str] = []

    def make_one(idx: int) -> tuple[str, Path, bytes, str, bytes | None, int]:
        iid = f"ITM{idx:08d}"
        ext = exts_pool[idx % len(exts_pool)]
        name = f"asset_{idx:05d}" + ("_landscape" if idx % 3 == 0 else "")
        w, h = ((1920, 1080) if idx % 3 == 0 else (600, 1200) if idx % 5 == 0 else (800, 800))
        star = idx % 6
        tags = [] if idx % 10 == 0 else [tags_pool[idx % 24], tags_pool[(idx * 7 + 3) % 24]]
        fids = [] if idx % 8 == 0 else [all_fids[idx % len(all_fids)]]
        age_days = age_days_pool[idx % len(age_days_pool)]
        btime = base_ms - age_days * 86_400_000 - (idx % 3600) * 1000
        is_del = (idx % 50 == 49)
        is_dup = idx < 100 and (idx % 2 == 0 or idx % 2 == 1) and idx >= 20
        is_missing = (idx == n_items - 2)
        if is_missing:
            raw = b""
            size = 4096
        elif idx < 80 and idx >= 20:
            ext = "png"
            raw = png_pad_a if (idx // 2) % 2 == 0 else png_pad_b
            size = len(raw)
        elif ext == "jpg":
            raw = jpg_hdr + (b"\x00" * 960)
            size = len(raw)
        elif idx % 5 == 0:
            raw = png_tall
            size = len(raw)
        else:
            raw = png_small
            size = len(raw)
        meta = {
            "id": iid,
            "name": name,
            "size": size,
            "btime": btime,
            "mtime": btime + 1000,
            "ext": ext,
            "tags": tags,
            "folders": fids,
            "isDeleted": is_del,
            "deletedTime": btime + 5000 if is_del else None,
            "url": f"https://example.com/item/{idx}",
            "annotation": f"note for item {idx}",
            "modificationTime": btime + 1000,
            "width": w,
            "height": h,
            "star": star,
            "noThumbnail": True if idx >= 250 else False,
            "palettes": pal_choices[idx % len(pal_choices)],
        }
        if meta["deletedTime"] is None:
            del meta["deletedTime"]
        if idx % 20 == 0 and idx >= 250:
            meta["size"] = max(size, 1500)
        d = img_root / f"{iid}.info"
        meta_bytes = json.dumps(meta, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        t_bytes = png_thumb if idx < 250 else None
        return iid, d, meta_bytes, f"{name}.{ext}", raw, t_bytes, meta["mtime"]

    specs = [make_one(i) for i in range(n_items)]

    def write_batch(chunk: list[tuple]) -> None:
        for iid, d, meta_bytes, fname, raw, t_bytes, mt in chunk:
            d.mkdir(exist_ok=True)
            (d / "metadata.json").write_bytes(meta_bytes)
            if raw:
                (d / fname).write_bytes(raw)
            if t_bytes:
                stem = fname.rsplit(".", 1)[0]
                (d / f"{stem}_thumbnail.png").write_bytes(t_bytes)

    batch_sz = max(64, n_items // 8)
    chunks = [specs[i:i + batch_sz] for i in range(0, len(specs), batch_sz)]
    with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 4)) as pool:
        list(pool.map(write_batch, chunks))

    for idx, sp in enumerate(specs):
        iid = sp[0]
        mtime_map[iid] = sp[6]
        if idx < 60:
            sample_ids.append(iid)
        if idx < 220:
            thumb_ids.append(iid)

    (lib_dir / "mtime.json").write_text(json.dumps(mtime_map, separators=(",", ":")), encoding="utf-8")
    return {
        "lib": lib_dir,
        "count": n_items,
        "sample_ids": sample_ids,
        "thumb_ids": thumb_ids,
        "first_folder": "FLD0000",
        "missing_id": f"ITM{n_items - 2:08d}",
    }


# --------------------------------------------------------------------------
# 回归测试套件（--test）
# --------------------------------------------------------------------------

def run_tests(tmp_root: Path) -> None:
    print("[test] running macOS regression suite...")
    test_dir = tmp_root / "tests_workspace"
    test_dir.mkdir(parents=True, exist_ok=True)
    jdir = test_dir / "journal"
    jdir.mkdir(parents=True, exist_ok=True)

    # 1. eagle_platform
    assert epl.is_junk_name(".DS_Store")
    assert epl.is_junk_name("._preview.png")
    assert epl.is_junk_name("Thumbs.db")
    assert not epl.is_junk_name("photo.jpg")
    nfc = "测试が"
    nfd = unicodedata.normalize("NFD", nfc)
    assert epl.norm_path(test_dir / f"{nfc}.library") == epl.norm_path(test_dir / f"{nfd}.library")
    assert epl.library_key(test_dir / f"{nfc}.library") == epl.library_key(test_dir / f"{nfd}.library")
    ci = epl.is_case_insensitive_fs(test_dir)
    assert isinstance(ci, bool)
    if platform.system() == "Darwin":
        assert epl.same_path(test_dir / "CaseProbe.txt", test_dir / "caseprobe.txt") == ci
    print("  [ok] eagle_platform (NFC/NFD, junk filter, case sensitivity probe)")

    # 2. eagle_library (uppercase .JPG, NFD CJK, createTime/DST query, folder rebuild, index cache)
    lib_dir = test_dir / "SampleMac.library"
    build_synthetic_library(lib_dir, 40)
    special_id = "ITMSPECIAL1"
    special_dir = lib_dir / "images" / f"{special_id}.info"
    special_dir.mkdir(parents=True, exist_ok=True)
    nfd_name = unicodedata.normalize("NFD", "风景が")
    (special_dir / f"{nfd_name}.JPG").write_bytes(make_jpeg_app1_sof0(640, 480))
    now_ms_v = int(time.time() * 1000)
    (special_dir / "metadata.json").write_text(json.dumps({
        "id": special_id, "name": "风景が", "size": 512,
        "btime": now_ms_v, "mtime": now_ms_v, "ext": "jpg",
        "tags": ["macOS", "测试标签"], "folders": ["FLD0000"],
        "isDeleted": False, "width": 640, "height": 480, "star": 5,
    }, ensure_ascii=False), encoding="utf-8")
    loaded_special = el.load_item(lib_dir, special_id)
    assert loaded_special is not None and loaded_special["_original"] is not None, "should resolve NFD + uppercase .JPG"

    idx_cache = test_dir / "idx_cache"
    L = el.Library(lib_dir, index_cache_dir=idx_cache)
    assert L.cache_hit is False
    L.write_index_cache()
    L2 = el.Library(lib_dir, index_cache_dir=idx_cache)
    assert L2.cache_hit is True and len(L2.order) == len(L.order)
    rows_ct, tot_ct = L2.query(q="createTime:today star>=5 ext:jpg")
    assert tot_ct >= 1 and any(r["id"] == special_id for r in rows_ct)
    dst_rng = el.parse_date_value("2026-03-08")
    assert dst_rng is not None and (dst_rng[1] - dst_rng[0]) >= 20 * 3600 * 1000
    # load_meta folder cache rebuild
    rmeta = json.loads((lib_dir / "metadata.json").read_text(encoding="utf-8"))
    rmeta["folders"][0]["name"] = "RenamedRootFolder"
    (lib_dir / "metadata.json").write_text(json.dumps(rmeta, ensure_ascii=False), encoding="utf-8")
    L2.load_meta()
    assert any(f["name"] == "RenamedRootFolder" for f in L2.flat_folders())
    print("  [ok] eagle_library (uppercase .JPG, NFD CJK, createTime/DST, index cache, load_meta rebuild)")

    # 3. eagle_conditions_match & eagle_group
    sample_item = L2.items[special_id]
    conds = [
        {"rules": [{"property": "name", "method": "regex", "value": "^风景"},
                   {"property": "rating", "method": "contain", "value": 4},
                   {"property": "btime", "method": "on", "value": [now_ms_v]}],
         "match": "AND"},
    ]
    ctx = L2.condition_ctx()
    assert ecm.matches(conds, sample_item, ctx) is True
    assert ecm.compile_conditions(conds, ctx)(sample_item) is True
    # ReDoS guard: overly long regex pattern returns False safely
    assert ecm.match_rule({"property": "name", "method": "regex", "value": "a" * 600}, sample_item, ctx) is False
    alive_items = [m for m in L2.items.values() if not m.get("isDeleted")]
    for gkey in eg.GROUP_KEYS:
        gi = eg.group_items(alive_items, gkey, ctx)
        gc = eg.group_counts(alive_items, gkey, ctx)
        assert gc == {g["key"]: g["count"] for g in gi}, f"group mismatch on {gkey}"
        assert all(g["count"] == len(g["ids"]) for g in gi)
    print("  [ok] eagle_conditions_match & eagle_group (all 10 group keys & compiled parity)")

    # 4. eagle_write (ensure_writable, apply+undo, case-only rename+undo, rename_batch+undo)
    orig_open = ew.eagle_open_library
    orig_port = ew._eagle_port_state
    orig_proc = ew._eagle_process_running
    try:
        ew._eagle_port_state = lambda timeout=0.05: "open"
        ew.eagle_open_library = lambda timeout=0.05: str(lib_dir)
        refused_open = False
        try:
            ew.ensure_writable(lib_dir, force=False)
        except ew.WriteRefused:
            refused_open = True
        assert refused_open, "ensure_writable must raise WriteRefused when Eagle has same library open"

        if platform.system() == "Darwin":
            ew._eagle_port_state = lambda timeout=0.05: "closed"
            ew._eagle_process_running = lambda: True
            refused_proc = False
            try:
                ew.ensure_writable(lib_dir, force=False)
            except ew.WriteRefused:
                refused_proc = True
            assert refused_proc, "ensure_writable must fail-closed on macOS when Eagle process is running"
    finally:
        ew.eagle_open_library = orig_open
        ew._eagle_port_state = orig_port
        ew._eagle_process_running = orig_proc

    ew.ensure_writable(lib_dir, force=False)
    m_before = el.load_item(lib_dir, "ITM00000001")
    ch1, _ = ew.build_changes(m_before, {"star": 4, "addTags": ["addedTag"]})
    ew.apply(lib_dir, [("ITM00000001", ch1)], op="update", journal_dir=jdir, force=True)
    m_after = el.load_item(lib_dir, "ITM00000001")
    assert m_after["star"] == 4 and "addedTag" in (m_after.get("tags") or [])
    ew.undo(lib_dir, journal_dir=jdir, force=True)
    m_undone = el.load_item(lib_dir, "ITM00000001")
    assert "addedTag" not in (m_undone.get("tags") or [])

    # APFS case-only rename + undo
    efr.rename_item(lib_dir, "ITM00000000", "ASSET_00000_landscape", journal_dir=jdir, force=True)
    m_rn = el.load_item(lib_dir, "ITM00000000")
    assert m_rn["name"] == "ASSET_00000_landscape"
    actual_names = [p.name for p in m_rn["_dir"].iterdir()]
    assert any(n.startswith("ASSET_00000_landscape.") for n in actual_names)
    ew.undo(lib_dir, journal_dir=jdir, force=True)
    m_rn_back = el.load_item(lib_dir, "ITM00000000")
    assert m_rn_back["name"] == "asset_00000_landscape"

    # batch rename + undo
    efr.rename_batch(lib_dir, [("ITM00000001", "batch_one"), ("ITM00000002", "batch_two")],
                     journal_dir=jdir, force=True)
    assert el.load_item(lib_dir, "ITM00000001")["name"] == "batch_one"
    ew.undo(lib_dir, journal_dir=jdir, force=True)
    assert el.load_item(lib_dir, "ITM00000001")["name"] == "asset_00001"
    print("  [ok] eagle_write (WriteRefused, apply+undo, case-only rename+undo, rename_batch+undo)")

    # 5. import_files, import_tree (junk skip), find_duplicates, phash, trash, export, relink, pack, video, exif, asset
    tree_src = test_dir / "import_src"
    (tree_src / "SubA").mkdir(parents=True, exist_ok=True)
    (tree_src / ".DS_Store").write_bytes(b"junk")
    (tree_src / "._shadow.png").write_bytes(b"junk2")
    (tree_src / "top.png").write_bytes(make_png(24, 24, (10, 200, 120)))
    (tree_src / "SubA" / "child.png").write_bytes(make_png(24, 24, (20, 100, 220)))
    imp_res = ef.import_tree(lib_dir, tree_src, tags=["imported"], journal_dir=jdir, force=True)
    assert imp_res["imported"] == 2
    ew.undo(lib_dir, journal_dir=jdir, force=True)

    L3 = el.Library(lib_dir)
    dups = efd.find_duplicates(lib_dir, min_size=1024, L=L3)
    assert len(dups.get("groups") or []) >= 1

    if HAS_PIL:
        p1 = test_dir / "sim1.png"
        p2 = test_dir / "sim2.png"
        img_a = _PILImage.new("RGB", (64, 64))
        for yy in range(64):
            for xx in range(64):
                img_a.putpixel((xx, yy), (xx * 3, yy * 3, (xx + yy) % 255))
        img_a.save(p1, "PNG")
        img_a.resize((48, 48)).save(p2, "PNG")
        h1, h2 = eph.dhash(p1), eph.dhash(p2)
        assert h1 is not None and h2 is not None and eph.hamming(h1, h2) <= 3

        # export_transform EXIF orientation=6 (24x12 -> 12x24)
        rot_jpg = test_dir / "rot_test.jpg"
        _pil_ex = _PILImage.Exif()
        _pil_ex[0x0112] = 6
        _PILImage.new("RGB", (24, 12), (200, 40, 40)).save(rot_jpg, "JPEG", exif=_pil_ex.tobytes())
        imp_rot = ef.import_files(lib_dir, [rot_jpg], journal_dir=jdir, force=True)
        rot_iid = imp_rot["ids"][0]
        exp_dir = test_dir / "exp_out"
        exp_dir.mkdir(parents=True, exist_ok=True)
        ex.export_transform(lib_dir, ids=[rot_iid], out_dir=exp_dir, format="png",
                            journal_dir=jdir, force=True)
        exported_files = list(exp_dir.glob("*.png"))
        assert len(exported_files) == 1
        with _PILImage.open(exported_files[0]) as ex_im:
            assert ex_im.size == (12, 24), f"expected rotated (12, 24), got {ex_im.size}"
        ew.undo(lib_dir, journal_dir=jdir, force=True)

    # trash_empty & undo
    L_tr = el.Library(lib_dir)
    tr_before = eft.list_trash(lib_dir, L=L_tr)
    if tr_before:
        te = eft.trash_empty(lib_dir, ids=[tr_before[0]["id"]], journal_dir=jdir, force=True, L=L_tr)
        assert te["removed"] == 1
        ew.undo(lib_dir, journal_dir=jdir, force=True)

    # relink & undo
    relink_src = test_dir / "relink_file.png"
    relink_src.write_bytes(make_png(40, 30, (90, 90, 210), pad_bytes=50))
    miss_id = "ITM00000038"
    assert el.load_item(lib_dir, miss_id)["_original"] is None
    rl_res = em.relink(lib_dir, miss_id, relink_src, journal_dir=jdir, force=True)
    assert rl_res["result"]["id"] == miss_id and el.load_item(lib_dir, miss_id)["_original"] is not None
    ew.undo(lib_dir, journal_dir=jdir, force=True)
    assert el.load_item(lib_dir, miss_id)["_original"] is None

    # eagle_pack scan + import (macOS junk skipped + folder_id honored)
    pack_zip = test_dir / "sample.eaglepack"
    nfd_pack_name = unicodedata.normalize("NFD", "包图が")
    with zipfile.ZipFile(pack_zip, "w") as z:
        z.writestr("DemoPack/.DS_Store", b"x")
        z.writestr("DemoPack/._meta.json", b"y")
        z.writestr("DemoPack/metadata.json", json.dumps({
            "folders": [{
                "id": "PF1", "name": "RootPackFolder",
                "children": [{"id": "PF2", "name": "TargetSub", "children": []}],
            }]
        }))
        z.writestr("DemoPack/ITMPK000001.info/metadata.json", json.dumps({
            "id": "ITMPK000001", "name": "包图が", "ext": "png",
            "folders": ["PF2"], "tags": ["pk"], "width": 16, "height": 12,
        }))
        z.writestr(f"DemoPack/ITMPK000001.info/{nfd_pack_name}.png", make_png(16, 12))
    scanned = epk.scan_pack(pack_zip)
    assert len(scanned["items"]) == 1 and scanned["items"][0]["asset"] is not None
    pk_res = epk.import_pack(lib_dir, pack_zip, folder_id="FLD0000", journal_dir=jdir, force=True)
    assert pk_res["imported"] == 1 and pk_res.get("folders_created")
    L_pk = el.Library(lib_dir)
    fld0 = next((n for n in L_pk.folders if n.get("id") == "FLD0000"), None)
    assert fld0 and any(c.get("name") == "RootPackFolder" for c in (fld0.get("children") or []))
    ew.undo(lib_dir, journal_dir=jdir, force=True)

    # video >2h46m + exif PNG eXIf + asset HEIC ispe+irot
    mkv_p = test_dir / "long_3h.mkv"
    mkv_p.write_bytes(make_mkv_over_3h())
    vp = ev.probe(mkv_p)
    assert vp.get("width") == 1920 and vp.get("height") == 1080
    assert abs(float(vp.get("duration") or 0) - 10800.0) < 0.1

    png_ex_p = test_dir / "with_exif.png"
    png_ex_p.write_bytes(make_png(16, 12, exif_tiff=make_tiff("Fujifilm", "X-T5", iso=160)))
    exd = eex.read_exif(png_ex_p)
    assert "Fujifilm" in (exd.get("camera") or "") and exd.get("iso") == 160

    heic_p = test_dir / "rot.heic"
    heic_p.write_bytes(make_heic_ispe(800, 600, irot_val=1))
    assert ea.image_dims_stdlib(heic_p) == (600, 800)
    print("  [ok] files, dup, phash, trash, export, relink, pack, video, exif, asset")

    # 6. Ephemeral HTTP server
    port = _free_port()
    state_dir = test_dir / "http_state"
    proc = subprocess.Popen(
        [sys.executable, "-X", "utf8", str(SERVER_PY), str(lib_dir),
         "--host", "127.0.0.1", "--port", str(port),
         "--state-dir", str(state_dir), "--no-open"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8",
    )
    try:
        deadline = time.monotonic() + 10.0
        ready = False
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                err = proc.stderr.read()
                raise RuntimeError(f"server exited prematurely: {err}")
            try:
                c = http.client.HTTPConnection("127.0.0.1", port, timeout=1.0)
                c.request("GET", "/api/library")
                r = c.getresponse()
                r.read()
                c.close()
                if r.status == 200:
                    ready = True
                    break
            except OSError:
                time.sleep(0.05)
        assert ready, "HTTP server failed to become ready in 10s"

        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5.0)
        try:
            for ep in ("/", "/assets/grid.js", "/api/library", "/api/items?limit=20",
                       "/api/capabilities", "/api/actions"):
                st, _, body = _http_req(conn, "GET", ep)
                assert st == 200, f"{ep} returned {st}"
            st_hd, hdr_hd, b_hd = _http_req(conn, "HEAD", "/api/library")
            assert st_hd == 200 and len(b_hd) == 0, f"HEAD /api/library failed: {st_hd} len={len(b_hd)}"
            for ep_etag in ("/assets/grid.js", "/api/library", "/api/items?limit=20"):
                st1, h1, _ = _http_req(conn, "GET", ep_etag)
                et = h1.get("etag")
                assert st1 == 200 and et, f"{ep_etag} missing ETag: {h1}"
                st304, _, b304 = _http_req(conn, "GET", ep_etag, headers={"If-None-Match": et})
                assert st304 == 304 and len(b304) == 0, f"{ep_etag} expected 304, got {st304} len={len(b304)}"
            st_fs_ok, _, _ = _http_req(conn, "GET", "/api/fs?path=" + urllib.parse.quote(str(test_dir)))
            assert st_fs_ok == 200
            st_fs_deny, _, _ = _http_req(conn, "GET", "/api/fs?path=" + urllib.parse.quote("/etc"))
            assert st_fs_deny == 403, f"expected 403 for /etc, got {st_fs_deny}"

            st_rng, _, b_rng = _http_req(conn, "GET", "/file/ITM00000000", headers={"Range": "bytes=0-15"})
            assert st_rng == 206 and len(b_rng) == 16
            st_416, _, _ = _http_req(conn, "GET", "/file/ITM00000000", headers={"Range": "bytes=9999999-"})
            assert st_416 == 416

            st_th, _, b_th = _http_req(conn, "GET", "/thumb/ITM00000000?w=160")
            assert st_th == 200 and len(b_th) > 20

            # POST /api/action dryRun + write + undo
            st_a1, _, ba1 = _http_req(conn, "POST", "/api/action", json.dumps({
                "action": "folder.create", "params": {"name": "HttpTestFolder"}, "dryRun": True,
            }).encode("utf-8"))
            assert st_a1 == 200 and json.loads(ba1)["data"]["dry_run"] is True
            st_a2, _, ba2 = _http_req(conn, "POST", "/api/action", json.dumps({
                "action": "folder.create", "params": {"name": "HttpTestFolder"}, "dryRun": False,
            }).encode("utf-8"))
            assert st_a2 == 200
            st_un, _, bun = _http_req(conn, "POST", "/api/undo", b"{}")
            assert st_un == 200, f"undo failed {st_un}: {bun}"

            st_sd, _, _ = _http_req(conn, "POST", "/api/shutdown", b"{}")
            assert st_sd == 200
        finally:
            conn.close()
        rc = proc.wait(timeout=5.0)
        assert rc == 0, f"server shutdown exit code {rc}"
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                proc.kill()
    print("  [ok] HTTP server (static/API/fs-guard/Range-206-416/thumb/action/undo/shutdown)")

    # 7. MCP stdio JSON-RPC smoke test
    reqs = [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
        {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "library_info", "arguments": {}}},
        {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "search_items", "arguments": {"q": "tag:tag01", "limit": 5}}},
    ]
    mcp_in = "\n".join(json.dumps(r) for r in reqs) + "\n"
    mcp_res = subprocess.run(
        [sys.executable, "-X", "utf8", str(MCP_PY), "--lib", str(lib_dir)],
        input=mcp_in, capture_output=True, text=True, encoding="utf-8", timeout=15,
    )
    assert mcp_res.returncode == 0, f"mcp exit {mcp_res.returncode}: {mcp_res.stderr}"
    lines = [json.loads(ln) for ln in mcp_res.stdout.strip().splitlines() if ln.strip()]
    assert len(lines) == 4 and all("result" in x for x in lines)
    assert any(t["name"] == "search_items" for t in lines[1]["result"]["tools"])
    print("  [ok] eagle_mcp stdio JSON-RPC smoke test")
    print("[test] ALL REGRESSION CHECKS PASSED")


# --------------------------------------------------------------------------
# 性能基准套件（--bench）
# --------------------------------------------------------------------------

def _median_ms(fn, rounds: int = 5) -> float:
    vals = []
    for _ in range(rounds):
        t0 = time.perf_counter()
        fn()
        vals.append((time.perf_counter() - t0) * 1000.0)
    return round(statistics.median(vals), 3)


def _pct(vals: list[float], p: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = min(len(s) - 1, max(0, int((len(s) - 1) * p)))
    return round(s[idx], 3)


def _proc_rss_mb(pid: int) -> float:
    res = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True)
    if res.returncode == 0 and res.stdout.strip().isdigit():
        return round(int(res.stdout.strip()) / 1024.0, 2)
    return 0.0


def run_bench(tmp_root: Path, n_items: int) -> dict:
    print(f"[bench] building synthetic library ({n_items} items)...")
    bench_dir = tmp_root / f"bench_{n_items}"
    bench_dir.mkdir(parents=True, exist_ok=True)
    lib_dir = bench_dir / "Bench.library"
    idx_cache = bench_dir / "index_cache"
    jdir = bench_dir / "journal"
    jdir.mkdir(parents=True, exist_ok=True)
    info = build_synthetic_library(lib_dir, n_items)

    # 1. Cold & Warm Load
    cold_ms = _median_ms(lambda: el.Library(lib_dir, index_cache_dir=None), rounds=3)
    L_seed = el.Library(lib_dir, index_cache_dir=idx_cache)
    L_seed.write_index_cache()

    def warm_once():
        Lw = el.Library(lib_dir, index_cache_dir=idx_cache)
        assert Lw.cache_hit
        return Lw

    warm_ms = _median_ms(warm_once, rounds=3)
    L = el.Library(lib_dir, index_cache_dir=idx_cache)

    # 2. apply_meta (50 iterations)
    apply_samples = []
    for i in range(50):
        iid = info["sample_ids"][i % len(info["sample_ids"])]
        t0 = time.perf_counter()
        L.apply_meta(iid, reindex=True)
        apply_samples.append((time.perf_counter() - t0) * 1000.0)
    apply_p50_ms = _pct(apply_samples, 0.50)
    apply_p95_ms = _pct(apply_samples, 0.95)

    # 3. Query DSL benchmarks (median of 15)
    L.query_ex(sort="btime_desc", offset=0, limit=120)
    query_default_ms = _median_ms(lambda: L.query_ex(sort="btime_desc", offset=0, limit=120), rounds=15)
    query_text_ms = _median_ms(lambda: L.query_ex(q="tag:tag02 landscape", sort="btime_desc", offset=0, limit=120), rounds=15)
    cond_filter = [{"rules": [{"property": "rating", "method": "contain", "value": 3},
                              {"property": "type", "method": "equal", "value": "image"}], "match": "AND"}]
    query_filter_ms = _median_ms(lambda: L.query_ex(conditions=cond_filter, offset=0, limit=120), rounds=15)

    # 4. Group counts & date
    alive, _ = L.query(offset=0, limit=n_items + 10)
    ctx = L.condition_ctx()
    group_counts_ms = _median_ms(lambda: (
        eg.group_counts(alive, "date", ctx),
        eg.group_counts(alive, "tag", ctx),
        eg.group_counts(alive, "folder", ctx),
    ), rounds=5)
    group_date_ms = _median_ms(lambda: eg.group_items(alive, "date", ctx), rounds=5)

    # 5. Dup scan
    dup_scan_ms = _median_ms(lambda: efd.find_duplicates(lib_dir, min_size=1024, L=L), rounds=3)

    # 6. Rename batch (50 items)
    rn_pairs = [(iid, f"bench_renamed_{k:03d}") for k, iid in enumerate(info["sample_ids"][:50])]
    t0 = time.perf_counter()
    efr.rename_batch(lib_dir, rn_pairs, journal_dir=jdir, force=True)
    rename_batch_ms = round((time.perf_counter() - t0) * 1000.0, 3)
    ew.undo(lib_dir, journal_dir=jdir, force=True)

    # 7. HTTP server benchmarks
    port = _free_port()
    http_state = bench_dir / "http_state"
    proc = subprocess.Popen(
        [sys.executable, "-X", "utf8", str(SERVER_PY), str(lib_dir),
         "--host", "127.0.0.1", "--port", str(port),
         "--state-dir", str(http_state), "--no-open"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8",
    )
    try:
        deadline = time.monotonic() + 15.0
        ready = False
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                raise RuntimeError(f"http bench server died: {proc.stderr.read()}")
            try:
                c = http.client.HTTPConnection("127.0.0.1", port, timeout=1.0)
                c.request("GET", "/api/library")
                r = c.getresponse()
                r.read()
                c.close()
                if r.status == 200:
                    ready = True
                    break
            except OSError:
                time.sleep(0.05)
        assert ready, "HTTP bench server not ready"

        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10.0)
        try:
            # Warmup
            _http_req(conn, "GET", "/api/library")
            http_library_ms = _median_ms(lambda: _http_req(conn, "GET", "/api/library"), rounds=10)

            _http_req(conn, "GET", "/api/items?limit=20000")
            items_bytes = 0
            items_times = []
            for _ in range(10):
                t0 = time.perf_counter()
                st, _, body = _http_req(conn, "GET", "/api/items?limit=20000")
                assert st == 200
                items_bytes = len(body)
                items_times.append((time.perf_counter() - t0) * 1000.0)
            http_items_ms = round(statistics.median(items_times), 3)

            asset_paths = ["/assets/main.js", "/assets/grid.js", "/assets/atlas.js", "/assets/panels.css"]
            etags: dict[str, str] = {}
            for ap in asset_paths:
                st, h, _ = _http_req(conn, "GET", ap)
                assert st == 200
                if "etag" in h:
                    etags[ap] = h["etag"]
            asset_rounds = []
            for _ in range(10):
                t0 = time.perf_counter()
                for ap in asset_paths:
                    hdr = {"If-None-Match": etags[ap]} if ap in etags else {}
                    st, _, _ = _http_req(conn, "GET", ap, headers=hdr)
                    assert st in (200, 304)
                asset_rounds.append((time.perf_counter() - t0) * 1000.0)
            http_assets_warm_ms = round(statistics.median(asset_rounds), 3)

            # Thumb RPS (200 fetches over keep-alive after warming)
            tids = info["thumb_ids"][:200]
            for tid in tids:
                _http_req(conn, "GET", f"/thumb/{tid}?w=160")
            t0 = time.perf_counter()
            for tid in tids:
                st, _, _ = _http_req(conn, "GET", f"/thumb/{tid}?w=160")
                assert st == 200
            elapsed_th = time.perf_counter() - t0
            http_thumb_rps = round(len(tids) / max(elapsed_th, 1e-6), 1)
        finally:
            conn.close()

        # Concurrent mixed requests: 8 threads x 25 requests
        all_lat: list[float] = []
        lat_lock = threading.Lock()
        mix_urls = (
            "/api/library",
            "/api/items?limit=120",
            f"/thumb/{info['thumb_ids'][0]}?w=160",
            f"/api/item/{info['sample_ids'][0]}",
        )

        def worker(tid_idx: int) -> None:
            local = []
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=10.0)
            try:
                for step in range(25):
                    u = mix_urls[(tid_idx + step) % len(mix_urls)]
                    t0 = time.perf_counter()
                    st, _, _ = _http_req(c, "GET", u)
                    assert st == 200
                    local.append((time.perf_counter() - t0) * 1000.0)
            finally:
                c.close()
            with lat_lock:
                all_lat.extend(local)

        threads = [threading.Thread(target=worker, args=(i,)) for i in range(8)]
        for th in threads:
            th.start()
        for th in threads:
            th.join()
        http_concurrent_p95_ms = _pct(all_lat, 0.95)
        rss_mb = _proc_rss_mb(proc.pid)

        c_sd = http.client.HTTPConnection("127.0.0.1", port, timeout=5.0)
        try:
            _http_req(c_sd, "POST", "/api/shutdown", b"{}")
        finally:
            c_sd.close()
        proc.wait(timeout=5.0)
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                proc.kill()

    metrics = {
        "cold_load_ms": cold_ms,
        "warm_load_ms": warm_ms,
        "apply_meta_p50_ms": apply_p50_ms,
        "apply_meta_p95_ms": apply_p95_ms,
        "query_default_ms": query_default_ms,
        "query_text_ms": query_text_ms,
        "query_filter_ms": query_filter_ms,
        "group_counts_ms": group_counts_ms,
        "group_date_ms": group_date_ms,
        "dup_scan_ms": dup_scan_ms,
        "rename_batch_ms": rename_batch_ms,
        "http_library_ms": http_library_ms,
        "http_items_ms": http_items_ms,
        "http_items_bytes": items_bytes,
        "http_assets_warm_ms": http_assets_warm_ms,
        "http_thumb_rps": http_thumb_rps,
        "http_concurrent_p95_ms": http_concurrent_p95_ms,
        "rss_mb": rss_mb,
    }
    return {
        "meta": {
            "items": n_items,
            "platform": platform.platform(),
            "machine": platform.machine(),
            "python": platform.python_version(),
            "timestamp": datetime.now().isoformat(timespec="seconds"),
        },
        "metrics": metrics,
    }


def compare_results(cur: dict, base: dict, tol: float) -> bool:
    cm = cur.get("metrics") or {}
    bm = base.get("metrics") or {}
    ok = True
    print("\n=== Benchmark Comparison vs Baseline ===")
    print(f"{'Metric':<25} {'Baseline':>12} {'Current':>12} {'Delta':>11} {'Status':>10}")
    print("-" * 74)
    for k, direction in METRIC_DIRECTION.items():
        if k not in cm or k not in bm:
            continue
        bv, cv = float(bm[k]), float(cm[k])
        if bv == 0:
            pct = 0.0
        else:
            pct = (cv - bv) / bv
        # 小耗时微基准（<10ms 且非字节/吞吐）允许稍大调度抖动容差
        eff_tol = max(tol, 0.25) if (k.endswith("_ms") and bv < 5.0) else (max(tol, 0.12) if (k.endswith("_ms") and bv < 15.0) else tol)
        if direction == "lower":
            regressed = pct > eff_tol
            sign_label = f"{pct * 100:+.1f}%"
            status = "REGRESS" if regressed else ("FASTER" if pct < -0.05 else "OK")
        else:
            regressed = (-pct) > eff_tol
            sign_label = f"{pct * 100:+.1f}%"
            status = "REGRESS" if regressed else ("FASTER" if pct > 0.05 else "OK")
        if regressed:
            ok = False
        print(f"{k:<25} {bv:>12.3f} {cv:>12.3f} {sign_label:>11} {status:>10}")
    print("-" * 74)
    return ok


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Trove macOS 回归测试与性能基准")
    ap.add_argument("--items", type=int, default=5000, help="基准图库条目数（默认 5000）")
    ap.add_argument("--test", action="store_true", help="运行回归测试套件")
    ap.add_argument("--bench", action="store_true", help="运行性能基准测试")
    ap.add_argument("--out", default=None, help="写出基准 JSON 的路径")
    ap.add_argument("--compare", default=None, help="与历史基线 JSON 对比")
    ap.add_argument("--tolerance", type=float, default=0.05, help="主指标允许波动比例（默认 0.05）")
    args = ap.parse_args(argv)
    if not args.test and not args.bench:
        args.test = True
        args.bench = True

    TMP_PARENT.mkdir(parents=True, exist_ok=True)
    run_tmp = Path(tempfile.mkdtemp(prefix=f"run-{os.getpid()}-", dir=TMP_PARENT))
    rc = 0
    try:
        if args.test:
            run_tests(run_tmp)
        result = None
        if args.bench:
            result = run_bench(run_tmp, max(100, args.items))
            print("\n=== Benchmark Results ===")
            for k, v in result["metrics"].items():
                print(f"  {k:<25}: {v}")
            if args.out:
                out_p = Path(args.out)
                out_p.parent.mkdir(parents=True, exist_ok=True)
                out_p.write_text(json.dumps(result, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
                print(f"[bench] wrote {out_p}")
            if args.compare:
                base = json.loads(Path(args.compare).read_text(encoding="utf-8"))
                if not compare_results(result, base, args.tolerance):
                    print("[bench] FAILED: performance regression detected", file=sys.stderr)
                    rc = 1
    finally:
        shutil.rmtree(run_tmp, ignore_errors=True)
        try:
            if TMP_PARENT.exists() and not any(TMP_PARENT.iterdir()):
                TMP_PARENT.rmdir()
        except OSError:
            pass
    return rc


if __name__ == "__main__":
    sys.exit(main())
