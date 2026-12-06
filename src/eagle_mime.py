#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
eagle_mime —— MIME 嗅探（从 eagle_core.py 拆出）

搬运自 eagle_core.py，代码一字未改：
    NON_MP4_FTYP_BRANDS   ISO BMFF 里不属于 mp4 视频的 brand（HEIF/HEIC、AVIF、纯音频）
    sniff_mime            按文件头判断类型，认不出时返回 fallback

只依赖标准库；被 m1-viewer/server.py 与 eagle_core 引用。
"""

from __future__ import annotations


# ISO BMFF（ftyp 盒子）里这些 brand 不是 mp4 视频：
# HEIF/HEIC 图片、AVIF 图片、以及纯音频容器。命中的一律不走 video/mp4。
NON_MP4_FTYP_BRANDS = frozenset({
    b"heic", b"heix", b"hevc", b"hevx", b"heim", b"heis", b"hevm", b"hevs",
    b"mif1", b"msf1", b"mif2",
    b"avif", b"avis",
    b"M4A ", b"M4B ", b"f4a ", b"f4b ",
})


def sniff_mime(head: bytes, fallback: str = "application/octet-stream") -> str:
    if head[:4] == b"RIFF" and head[8:12] == b"WEBP":
        return "image/webp"
    if head[:8] == b"\x89PNG\r\n\x1a\n":
        return "image/png"
    if head[:3] == b"\xff\xd8\xff":
        return "image/jpeg"
    if head[:4] == b"GIF8":
        return "image/gif"
    if head[:2] == b"BM":
        return "image/bmp"
    # ftyp 盒子至少 12 字节：短缓冲区（head[8:12] 为空）会被误判成 mp4
    if len(head) >= 12 and head[4:8] == b"ftyp" and head[8:12] not in NON_MP4_FTYP_BRANDS:
        return "video/mp4"
    if head[:4] == b"%PDF":
        return "application/pdf"
    return fallback
