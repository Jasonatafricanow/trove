#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_video —— 不装任何东西读视频容器头：时长 + 分辨率。

为什么要这个模块
    Eagle 给每条视频写 duration（秒）与 resolutionWidth/resolutionHeight，这三
    个字段是「时长 / 分辨率」筛选与排序的唯一数据源（eagle_conditions_spec.py
    的 duration 属性、eagle_library.query 的 duration/px 键）。Trove 的导入路径
    原来只算图片尺寸（eagle_asset.image_dims 认 PNG/GIF/BMP/JPEG/WEBP），视频一律
    w=h=0 + noPreview，于是自己导进来的视频既筛不到也排不了 —— 而真库 1071 条
    视频（Eagle 自己导的）100% 都带着这三个字段。

为什么不用 ffprobe
    本仓硬约束是「Python 零第三方」；ffprobe 是外部二进制，装没装、在不在 PATH
    都不确定，还要多一条进程管理路径。容器头里这几个数字本来就在固定位置。

支持范围（按容器魔数分派，不按扩展名猜）
    ISO BMFF  mp4 / mov / m4v / 3gp     真库 1071 条视频全是这一类（667 mp4 + 404 mov）
    EBML      webm / mkv                采集入口的原生 webm
    RIFF      avi                       老库常见，成本极低顺带支持
其余容器（wmv / flv / mpg）返回空 dict —— 与改动前行为一致，不会更差。

口径（照真库样本，别改）
    duration 单位是**秒**（float；真库样本 15.893333 / 0.348299）
    width/height 是**显示尺寸**：tkhd 的 16.16 定点，已含旋转方向（真库
    606x1280 的竖屏视频拿到的就是 606x1280，不是编码尺寸）
读不出来就返回 {}，绝不抛异常：导入不该因为一条元数据读不到而失败。
"""

from __future__ import annotations

import struct
from pathlib import Path

__all__ = ["probe", "VIDEO_CONTAINERS"]

# 只列本模块真能读的容器；扩展名 → 类别的唯一真源仍是 eagle_types.FORMAT_GROUPS
ISO_BMFF = "iso-bmff"
EBML = "ebml"
RIFF = "riff"
VIDEO_CONTAINERS = (ISO_BMFF, EBML, RIFF)

_EBML_UNKNOWN_SIZE = (1 << 56) - 1
_MAX_DURATION = 1e7          # 秒；超过这个数只可能是坏数据（约 115 天）


def _read(f, start, end):
    """读 [start, end) 的字节；越界或读不满就给空 bytes。"""
    if end <= start:
        return b""
    f.seek(start)
    return f.read(end - start)


# --------------------------------------------------------------------------
# ISO BMFF（mp4 / mov）
# --------------------------------------------------------------------------

def _iso_boxes(f, start, end):
    """逐个产出 [start, end) 内的盒子 (类型, 载荷起点, 载荷终点)。

    size==1 表示后面跟 64 位 largesize；size==0 表示「一直到文件尾」。任何不合
    逻辑的尺寸都直接收工 —— 坏文件里这些数字可以是任意的。
    """
    pos = start
    while pos + 8 <= end:
        head = _read(f, pos, pos + 8)
        if len(head) < 8:
            return
        size = int.from_bytes(head[:4], "big")
        typ = head[4:8]
        body = pos + 8
        if size == 1:
            ext = _read(f, body, body + 8)
            if len(ext) < 8:
                return
            size = int.from_bytes(ext, "big")
            body = pos + 16
        elif size == 0:
            size = end - pos
        if size < body - pos:
            return
            # size==8 是合法盒子（QuickTime 在 mdat 前会插一个空 wide），不能当坏数据
        nxt = min(pos + size, end)
        yield typ, body, nxt
        pos = nxt


def _iso_bmff(f, total):
    """moov → mvhd（时长/timescale）+ moov → trak → tkhd（宽高 16.16）。"""
    out = {}
    moov = None
    for typ, b0, b1 in _iso_boxes(f, 0, total):
        if typ == b"moov":
            moov = (b0, b1)
            break
    if moov is None:
        # moov 可能在 mdat 之后（非 faststart），但顶层扫描已经跳过 mdat 了；
        # 扫完整文件还找不到就只能放弃。
        return out
    # 单趟遍历 moov 直接子盒，同时提取 mvhd（时长）和首个带有效宽高的 trak/tkhd
    for typ, b0, b1 in _iso_boxes(f, moov[0], moov[1]):
        if typ == b"mvhd" and "duration" not in out:
            ver = _read(f, b0, b0 + 1)
            if not ver:
                continue
            if ver[0] == 1:
                raw = _read(f, b0 + 4 + 16, b0 + 4 + 16 + 12)
                if len(raw) < 12:
                    continue
                ts = int.from_bytes(raw[:4], "big")
                dur = int.from_bytes(raw[4:12], "big")
                unknown = (1 << 64) - 1
            else:
                raw = _read(f, b0 + 4 + 8, b0 + 4 + 8 + 8)
                if len(raw) < 8:
                    continue
                ts = int.from_bytes(raw[:4], "big")
                dur = int.from_bytes(raw[4:8], "big")
                unknown = (1 << 32) - 1
            if ts and dur and dur != unknown:
                out["duration"] = dur / ts
        elif typ == b"trak" and "width" not in out:
            # tkhd 的宽高在盒子末尾 8 字节（v0/v1 都一样），从尾部取最稳。
            for t2, c0, c1 in _iso_boxes(f, b0, b1):
                if t2 != b"tkhd" or c1 - c0 < 8:
                    continue
                raw = _read(f, c1 - 8, c1)
                if len(raw) < 8:
                    break
                w = int.from_bytes(raw[:4], "big") >> 16
                h = int.from_bytes(raw[4:8], "big") >> 16
                mat = _read(f, c1 - 8 - 36, c1 - 8)
                if len(mat) == 36:
                    a = int.from_bytes(mat[0:4], "big", signed=True)
                    b = int.from_bytes(mat[4:8], "big", signed=True)
                    if abs(a) < abs(b):
                        w, h = h, w
                if w and h:
                    out["width"], out["height"] = w, h
                break
        if "duration" in out and "width" in out:
            break
    return out


# --------------------------------------------------------------------------
# EBML（webm / mkv）
# --------------------------------------------------------------------------

def _vint(f, start, keep):
    """读一个 EBML 变长整数；keep=True 时保留长度标记位（元素 ID 用）。

    返回 (值, 字节数)；首字节为 0（长度 > 8）或读不满时返回 (None, 0)。
    """
    f.seek(start)
    b = f.read(1)
    if not b:
        return None, 0
    v = b[0]
    if v == 0:
        return None, 0
    n, m = 1, 0x80
    while not (v & m) and n < 8:
        m >>= 1
        n += 1
    rest = f.read(n - 1)
    if len(rest) < n - 1:
        return None, 0
    num = v if keep else (v & (m - 1))
    for c in rest:
        num = (num << 8) | c
    return num, n


def _ebml_elements(f, start, end):
    """逐个产出 [start, end) 内的 EBML 元素 (id, 载荷起点, 载荷终点)。

    每次都从 pos 重新 seek，所以调用方在遍历过程中随便读、随便递归都安全。
    """
    pos = start
    while pos < end:
        eid, n1 = _vint(f, pos, True)
        if eid is None:
            return
        size, n2 = _vint(f, pos + n1, False)
        if size is None:
            return
        body = pos + n1 + n2
        unknown = (1 << (7 * n2)) - 1
        if size == unknown or body + size > end:
            size = end - body
        if size < 0:
            return
        yield eid, body, body + size
        pos = body + size


def _ebml(f, total):
    """Segment → Info → TimecodeScale/Duration；Segment → Tracks → Video → 宽高。"""
    out = {}
    state = {"scale": 1000000, "ticks": None}      # TimecodeScale 默认 1ms（纳秒）

    def walk(start, end, depth):
        for eid, b0, b1 in _ebml_elements(f, start, end):
            # 只要 Info 与 Tracks 宽高都拿到，立刻停止遍历（避免扫几 GB 的 Cluster 块）
            if state["ticks"] is not None and "width" in out:
                return
            if eid == 0x18538067 and depth < 3:                 # Segment
                walk(b0, b1, depth + 1)
            elif eid == 0x1549A966 and depth < 4:               # Info
                for k, c0, c1 in _ebml_elements(f, b0, b1):
                    if k == 0x2AD7B1:                           # TimecodeScale
                        raw = _read(f, c0, c1)
                        v = int.from_bytes(raw, "big") if raw else 0
                        if v:
                            state["scale"] = v
                    elif k == 0x4489:                           # Duration（float）
                        raw = _read(f, c0, c1)
                        if len(raw) in (4, 8):
                            state["ticks"] = struct.unpack(
                                ">f" if len(raw) == 4 else ">d", raw)[0]
            elif eid == 0x1654AE6B and depth < 4:               # Tracks
                for t, d0, d1 in _ebml_elements(f, b0, b1):
                    if t != 0xAE:                               # TrackEntry
                        continue
                    for v, e0, e1 in _ebml_elements(f, d0, d1):
                        if v != 0xE0:                           # Video
                            continue
                        for w, g0, g1 in _ebml_elements(f, e0, e1):
                            raw = _read(f, g0, g1)
                            if w == 0xB0 and raw:               # PixelWidth
                                out["width"] = int.from_bytes(raw, "big")
                            elif w == 0xBA and raw:             # PixelHeight
                                out["height"] = int.from_bytes(raw, "big")
                        break
                    if "width" in out:
                        break

    walk(0, total, 0)
    ticks = state["ticks"]
    if ticks and ticks > 0:
        secs = ticks * state["scale"] / 1e9
        if 0 < secs < _MAX_DURATION:
            out["duration"] = secs
    return out


# --------------------------------------------------------------------------
# RIFF（avi）
# --------------------------------------------------------------------------

def _riff_chunks(f, start, end):
    """逐个产出 [start, end) 内的 RIFF 块 (四字符类型, 载荷起点, 载荷终点)。"""
    pos = start
    while pos + 8 <= end:
        head = _read(f, pos, pos + 8)
        if len(head) < 8:
            return
        cid = head[:4]
        size = int.from_bytes(head[4:8], "little")
        body = pos + 8
        if body + size > end:
            return
        yield cid, body, body + size
        pos = body + size + (size & 1)          # RIFF 块按偶数字节对齐


def _avi(f, total):
    """LIST hdrl → avih：dwMicroSecPerFrame/dwTotalFrames/dwWidth/dwHeight。"""
    out = {}
    for cid, b0, b1 in _riff_chunks(f, 12, total):
        if cid != b"LIST" or _read(f, b0, b0 + 4) != b"hdrl":
            continue
        for c2, d0, d1 in _riff_chunks(f, b0 + 4, b1):
            if c2 != b"avih" or d1 - d0 < 40:
                continue
            raw = _read(f, d0, d1)
            us = int.from_bytes(raw[0:4], "little")
            frames = int.from_bytes(raw[16:20], "little")
            w = int.from_bytes(raw[32:36], "little")
            h = int.from_bytes(raw[36:40], "little")
            if us and frames:
                out["duration"] = us * frames / 1e6
            if w and h:
                out["width"], out["height"] = w, h
            break
        break
    return out


# --------------------------------------------------------------------------
# 对外
# --------------------------------------------------------------------------

def probe(p) -> dict:
    """读一个视频文件的容器头，返回 {} / {"width","height","duration"} 的子集。

    只认容器魔数，不认扩展名 —— 改名的文件也能读出来，认不出就直接 {}。
    """
    try:
        p = Path(p)
        total = p.stat().st_size
        if total < 16:
            return {}
        with open(p, "rb") as f:
            head = _read(f, 0, 12)
            if len(head) < 12:
                return {}
            if head[4:8] == b"ftyp":
                out = _iso_bmff(f, total)
            elif head[:4] == b"\x1a\x45\xdf\xa3":
                out = _ebml(f, total)
            elif head[:4] == b"RIFF" and head[8:12] == b"AVI ":
                out = _avi(f, total)
            else:
                return {}
        if out.get("duration", 0) and not 0 < out["duration"] < _MAX_DURATION:
            out.pop("duration", None)
        return out
    except Exception:                       # noqa: BLE001 —— 元数据读不到不该让导入失败
        return {}
