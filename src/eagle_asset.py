#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_asset —— 条目资产层：图片尺寸 / 主色 / 文件名清洗 / 哈希 / 条目落盘

这里放的是「条目（item）本身的资产能力」，被 eagle_files（导入 / 重命名 / 查重）
与 eagle_pack（图包导入）共用，所以全部是**公开名**，没有下划线私有名：

    clean_name         文件名清洗（非法字符 / 空名 / . 与 ..）
    image_dims         图片尺寸（Pillow 优先，退回 stdlib 头解析）
    new_meta / ingest_one 里的视频分支：时长与分辨率走 eagle_video.probe（纯 stdlib）
    image_dims_stdlib  PNG / GIF / BMP / JPEG / WEBP 五种格式的头解析
    image_palette      平均主色，Eagle palettes 形状
    sha1_file          分块 sha1
    mtime_path / load_mtime   库级 mtime.json 的路径与读取
    new_meta           Eagle 形状的条目元数据（字段集合与顺序有真库样本依据）
    ingest_one         条目落盘骨架（建目录 → 登记日志 → 复制 → 写元数据）

为什么单独成模块：eagle_pack 过去直接 from eagle_files import _clean_name,
_dims, _load_mtime, _mtime_path, _new_meta, _palette 引用六个私有名，eagle_files
内部一改就断（L3 审查 #8）；同时 eagle_files.import_files 与 eagle_pack.import_pack
各写了一份同构的条目落盘循环（#9），现在共用 ingest_one。

改动前先读的不变量：

  1. new_meta 的字段集合与**书写顺序**来自 1520 条真库样本统计，Eagle 侧按行
     解析紧凑 JSON，顺序不能改。
  2. noThumbnail: True 与条件性 noPreview 不能改：缩略图在库外缓存按需生成。
  3. palettes 形状 [{"color": [r, g, b], "ratio": 100}] 不能改成第三种形状。
  4. ingest_one 的 move 语义：**先复制**，元数据落盘成功之后才删源文件；任何中途
     失败都只清掉库内副本，源文件必须留在原位置（铁律：隔离而非删除）。
  5. mtime.json 的 {<id>: ts, "all": ts} 结构由调用方维护，ingest_one 只登记单条
     （"all" 由调用方在整批成功后刷新）。
"""

from __future__ import annotations

import hashlib
import shutil
import struct
from pathlib import Path

from eagle_core import atomic_write_json, jload
from eagle_mime import NON_MP4_FTYP_BRANDS
from eagle_types import format_key
from eagle_video import probe as video_probe

__all__ = [
    "clean_name", "image_dims", "image_dims_stdlib", "image_palette",
    "sha1_file", "mtime_path", "load_mtime", "new_meta", "ingest_one",
]

_BAD_NAME_CHARS = set('<>:"/\\|?*')
# Windows 保留设备名：这些名字（或带扩展名如 NUL.txt）无法作为普通文件创建
_RESERVED_NAMES = {"CON", "PRN", "AUX", "NUL",
                   *(f"COM{i}" for i in range(1, 10)),
                   *(f"LPT{i}" for i in range(1, 10))}
_HASH_CHUNK = 1 << 20


# --------------------------------------------------------------------------
# 名字 / 哈希
# --------------------------------------------------------------------------

def clean_name(name: str) -> str:
    """清洗条目名：去空白、拒绝空名、拒绝 . / .. 与 Windows 非法字符。"""
    n = str(name).strip()
    if not n:
        raise ValueError("名字不能为空")
    if n in (".", "..") or any(c in _BAD_NAME_CHARS for c in n):
        raise ValueError(f"名字里有非法字符：{name}")
    if n != n.rstrip(" ."):          # Windows 会静默丢掉结尾的点/空格
        raise ValueError(f"名字不能以点或空格结尾：{name}")
    if n.split(".")[0].upper() in _RESERVED_NAMES:
        raise ValueError(f"名字是系统保留名：{name}")
    return n


def sha1_file(p: Path) -> str:
    """分块算一个文件的 sha1（1MB 一块，大图不吃内存）。"""
    h = hashlib.sha1()
    with open(p, "rb") as f:
        while True:
            b = f.read(_HASH_CHUNK)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


# --------------------------------------------------------------------------
# 图片尺寸 / 主色
# --------------------------------------------------------------------------

def _isobmff_ispe_dims(f, total: int) -> tuple[int, int]:
    """纯标准库读 HEIC/HEIF/AVIF 的 meta -> iprp -> ipco -> ispe 像素尺寸。"""
    _HEIF_BRANDS = NON_MP4_FTYP_BRANDS - frozenset((b"M4A ", b"M4B ", b"f4a ", b"f4b "))
    f.seek(0)
    head = f.read(12)
    if len(head) < 12 or head[4:8] != b"ftyp" or head[8:12] not in _HEIF_BRANDS:
        return 0, 0

    def walk_boxes(start: int, end: int):
        pos = start
        while pos + 8 <= end:
            f.seek(pos)
            h = f.read(8)
            if len(h) < 8:
                break
            sz = int.from_bytes(h[:4], "big")
            btype = h[4:8]
            hdr = 8
            if sz == 1:
                ext = f.read(8)
                if len(ext) < 8:
                    break
                sz = int.from_bytes(ext, "big")
                hdr = 16
            elif sz == 0:
                sz = end - pos
            if sz < hdr or pos + sz > end:
                break
            yield btype, pos + hdr, pos + sz
            pos += sz

    for bt, b0, b1 in walk_boxes(0, total):
        if bt != b"meta" or b1 - b0 < 4:
            continue
        for st, s0, s1 in walk_boxes(b0 + 4, b1):  # meta 是 FullBox（4 字节 version+flags）
            if st != b"iprp":
                continue
            for ct, c0, c1 in walk_boxes(s0, s1):
                if ct != b"ipco":
                    continue
                dims = None
                rot = 0
                for pt, p0, p1 in walk_boxes(c0, c1):
                    if pt == b"ispe" and p1 - p0 >= 12 and dims is None:
                        f.seek(p0 + 4)
                        wh = f.read(8)
                        if len(wh) == 8:
                            w, h = struct.unpack(">II", wh)
                            if w > 0 and h > 0:
                                dims = (int(w), int(h))
                    elif pt == b"irot" and p1 - p0 >= 1:
                        f.seek(p0)
                        b = f.read(1)
                        if b:
                            rot = b[0] & 0x03
                if dims:
                    return (dims[1], dims[0]) if rot in (1, 3) else dims
    return 0, 0


def image_dims_stdlib(p: Path) -> tuple[int, int]:
    """不依赖 Pillow 的图片尺寸解析（PNG / GIF / BMP / JPEG / WEBP / HEIC / AVIF）。"""
    try:
        with open(p, "rb") as f:
            head = f.read(32)
            if len(head) >= 12 and head[4:8] == b"ftyp":
                f.seek(0, 2)
                w, h = _isobmff_ispe_dims(f, f.tell())
                if w and h:
                    return w, h
            if head[:8] == b"\x89PNG\r\n\x1a\n":
                w, h = struct.unpack(">II", head[16:24])
                return int(w), int(h)
            if head[:6] in (b"GIF87a", b"GIF89a"):
                w, h = struct.unpack("<HH", head[6:10])
                return int(w), int(h)
            if head[:2] == b"BM":
                w, h = struct.unpack("<ii", head[18:26])
                return int(w), abs(int(h))
            if head[:4] == b"RIFF" and head[8:12] == b"WEBP":
                fourcc = head[12:16]
                if fourcc == b"VP8X":
                    w = int.from_bytes(head[24:27], "little") + 1
                    h = int.from_bytes(head[27:30], "little") + 1
                    return w, h
                if fourcc == b"VP8 ":
                    w = int.from_bytes(head[26:28], "little") & 0x3FFF
                    h = int.from_bytes(head[28:30], "little") & 0x3FFF
                    return w, h
                if fourcc == b"VP8L":
                    bits = int.from_bytes(head[21:25], "little")
                    return (bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1
            if head[:2] == b"\xff\xd8":
                f.seek(2)
                while True:
                    b = f.read(1)
                    if not b:
                        break
                    if b != b"\xff":
                        continue
                    marker = f.read(1)
                    while marker == b"\xff":
                        marker = f.read(1)
                    if not marker:
                        break
                    m = marker[0]
                    if m == 0x01 or 0xD0 <= m <= 0xD8:
                        continue
                    ln = f.read(2)
                    if len(ln) < 2:
                        break
                    seg = int.from_bytes(ln, "big")
                    if 0xC0 <= m <= 0xCF and m not in (0xC4, 0xC8, 0xCC):
                        data = f.read(5)
                        if len(data) < 5:
                            break
                        h = int.from_bytes(data[1:3], "big")
                        w = int.from_bytes(data[3:5], "big")
                        return int(w), int(h)
                    if seg < 2:
                        break
                    f.seek(seg - 2, 1)
    except Exception:
        pass
    return 0, 0


def image_dims(p: Path) -> tuple[int, int]:
    """优先用 Pillow（环境里有），失败退回 stdlib 解析。"""
    try:
        from PIL import Image, ImageOps  # type: ignore
        with Image.open(p) as im:
            im = ImageOps.exif_transpose(im)
            return int(im.width), int(im.height)
    except Exception:
        return image_dims_stdlib(p)


def _palette_from_image(im, in_place: bool = False) -> list[dict]:
    """从已打开的 PIL Image 算平均色：先降采样再转 RGB，并用 C 层 ImageStat 算均值。"""
    from PIL import ImageStat  # type: ignore
    try:
        if getattr(im, "format", None) == "JPEG":
            im.draft("RGB", (64, 64))
    except Exception:
        pass
    if in_place or (im.width <= 64 and im.height <= 64):
        work = im
    else:
        work = im.copy()
    if work.width > 64 or work.height > 64:
        work.thumbnail((64, 64))
    if work.mode != "RGB":
        work = work.convert("RGB")
    if work.width <= 0 or work.height <= 0:
        return []
    mean = ImageStat.Stat(work).mean
    if len(mean) < 3:
        return []
    r, g, b = int(mean[0]), int(mean[1]), int(mean[2])
    return [{"color": [r, g, b], "ratio": 100}]


def image_palette(p: Path) -> list[dict]:
    """取一张图的平均色，写成 Eagle 的 palettes 形状；拿不到就给空数组。"""
    try:
        from PIL import Image  # type: ignore
        with Image.open(p) as im:
            return _palette_from_image(im, in_place=True)
    except Exception:
        return []


def image_dims_and_palette(p: Path, need_dims: bool = True,
                           need_palette: bool = True) -> tuple[tuple[int, int], list[dict]]:
    """单次打开图片同时提取宽高与主色，避免导入时把每张图片打开解码两遍。"""
    if not need_dims and not need_palette:
        return (0, 0), []
    try:
        from PIL import Image, ImageOps  # type: ignore
        with Image.open(p) as im:
            im = ImageOps.exif_transpose(im)
            dims = (int(im.width), int(im.height)) if need_dims else (0, 0)
            pals = _palette_from_image(im, in_place=True) if need_palette else []
            return dims, pals
    except Exception:
        dims = image_dims_stdlib(p) if need_dims else (0, 0)
        return dims, []


# --------------------------------------------------------------------------
# 库级 mtime.json
# --------------------------------------------------------------------------

def mtime_path(lib: Path) -> Path:
    """库级 mtime.json 的路径（Eagle 用它判断要不要重载）。"""
    return Path(lib) / "mtime.json"


def load_mtime(lib: Path) -> dict:
    """读库级 mtime.json；不存在或损坏时给空 dict（不抛异常）。"""
    p = mtime_path(lib)
    if not p.exists():
        return {}
    try:
        obj = jload(p)
        return obj if isinstance(obj, dict) else {}
    except Exception:
        return {}


# --------------------------------------------------------------------------
# 条目元数据
# --------------------------------------------------------------------------

def new_meta(iid: str, name: str, ext: str, size: int, dims, palettes,
             tags, folders, t: int, video: dict | None = None) -> dict:
    """Eagle 形状的条目元数据。字段顺序来自 1520 条真库样本统计，不要改。

    video 非空表示这是视频条目（eagle_video.probe 的返回值）。真库 1071 条视频
    样本的顺序是 width → height → resolutionWidth → resolutionHeight → duration
    （图片是 height → width），所以视频不能再走图片那条分支。
    """
    w, h = dims
    obj = {
        "id": iid,
        "name": name,
        "size": size,
        "btime": t,
        "mtime": t,
        "ext": ext,
        "tags": list(tags or []),
        "folders": list(folders or []),
        "isDeleted": False,
        "url": "",
        "annotation": "",
        "modificationTime": t,
    }
    if video:
        obj["width"] = w
        obj["height"] = h
        if w and h:
            obj["resolutionWidth"] = int(video.get("resolutionWidth") or w)
            obj["resolutionHeight"] = int(video.get("resolutionHeight") or h)
        if video.get("duration"):
            # 真库口径：秒，6 位小数（样本 15.893333 / 0.348299）
            obj["duration"] = round(float(video["duration"]), 6)
    else:
        obj["height"] = h
        obj["width"] = w
    obj["lastModified"] = t
    obj["palettes"] = palettes
    if not w or not h:
        obj["noPreview"] = True
    obj["noThumbnail"] = True   # 缩略图在库外缓存按需生成，库里没有
    return obj


# --------------------------------------------------------------------------
# 条目落盘（eagle_files.import_files / eagle_pack.import_pack 共用）
# --------------------------------------------------------------------------

def ingest_one(lib: Path, iid: str, j, mtime: dict, t: int, *,
               src: Path | None = None, dest_name: str | None = None,
               move: bool = False, adopt: bool = False,
               name: str = "", ext: str = "", tags=None, folders=None,
               dims=None, palettes=None, overrides: dict | None = None,
               video: dict | None = None, write_json=None) -> dict:
    """把一个条目落盘成 images/<iid>.info/（含原文件与 metadata.json）。

    调用方负责：挑好 iid（new_id + used.add）、传进整批共用的 Journal 与
    mtime dict、算好 name/ext/初始 dims/palettes/overrides。

    参数：
      src        源文件；None 表示只有元数据（在线书签条目），不复制文件
      dest_name  库内文件名；None 时用 src.name
      move       元数据写成功后删掉 src（先复制后删，见模块 docstring 不变量 4）
      adopt      move 时把「库内文件 ← 源位置」登记进撤销日志（撤销搬回库外）
      dims       已有尺寸；缺项（0）时从落库文件算
      palettes   已有主色；为空时从落库文件算
      video      调用方已声明的视频信息（图包导入用来照抄源包的 duration /
                 resolutionWidth，包内只有元数据没有原文件时唯一的数据来源）；
                 有原文件时仍会用 eagle_video.probe 读出的值覆盖它
      ext        扩展名；为空时从落库文件名推
      overrides  元数据构造之后的字段覆盖（图包导入用来照抄源包字段）
      write_json 元数据写盘函数；默认本模块的 atomic_write_json。eagle_files 显式
                 传自己模块里的同名函数，好让「注入写入失败」的安全测试仍能命中
                 （W1 的 test_import_move_safety 用 monkeypatch 换掉
                 eagle_files.atomic_write_json，注入点必须还在 import_files 的路径上）

    返回 {"ok", "id", "dir", "file", "obj", "size", "name", "ext", "reason"}。
    失败不抛异常：库内半成品目录已经 rmtree 掉，src 保证还在原位置。
    """
    lib = Path(lib)
    d = lib / "images" / f"{iid}.info"
    if d.exists():
        # 目标目录已存在 = 这个 id 之前已经导入过（或 id 撞车）。直接拒绝：既不能
        # 覆盖既有资产，也不能走下面的 except —— 那里会 rmtree 把旧目录删掉。
        return {"ok": False, "id": iid, "dir": d, "file": None, "obj": None,
                "size": 0, "name": name, "ext": ext, "reason": "目标目录已存在"}
    # 快照 Journal 长度：若单条失败触发 except，回滚本条向共享批日志里追加的记录，
    # 避免失败条目在 journal 里留下指向已删除目录/文件的悬空记录。
    j_snap = (
        len(getattr(j, "files", ())),
        len(getattr(j, "created", ())),
        len(getattr(j, "created_dirs", ())),
        len(getattr(j, "adopts", ())),
        set(getattr(j, "_backed", ())),
    )
    try:
        j.mkdir(d, lib)
        d.mkdir(parents=True, exist_ok=True)

        size = 0
        w, h = (int(dims[0] or 0), int(dims[1] or 0)) if dims else (0, 0)
        pals = list(palettes) if palettes else []
        dst: Path | None = None

        if src is not None:
            src = Path(src)
            dst = d / (dest_name or src.name)
            # move=True 也先复制：只有元数据全部写成功之后才删源文件。中途任何
            # 异常都只是把库内这份副本 rmtree 掉，源文件仍在原位置
            # （铁律：隔离而非删除，永远不 rm 用户数据）。
            shutil.copy2(str(src), str(dst))
            if move and adopt:
                # 先登记收编：撤销时把库内这份搬回库外原位置
                j.adopt(dst, src, lib)
            size = dst.stat().st_size
            if not ext and dst.suffix:
                ext = dst.suffix[1:].lower()
            # 视频走容器头（eagle_video），图片走单次打开同取宽高+主色。
            if format_key(ext) == "video":
                probed = video_probe(dst)
                if probed:
                    video = {**(video or {}), **probed}
            if format_key(ext) == "video" and video:
                w = int(video.get("width") or w)
                h = int(video.get("height") or h)
            else:
                need_dims = not w or not h
                need_pals = not pals
                if need_dims or need_pals:
                    d_got, p_got = image_dims_and_palette(
                        dst, need_dims=need_dims, need_palette=need_pals
                    )
                    if need_dims:
                        w, h = d_got
                    if need_pals:
                        pals = p_got

        obj = new_meta(iid, name, ext, size, (w, h), pals, tags, folders, t, video=video)
        if overrides:
            obj.update(overrides)

        # 先登记再写：backup 遇到不存在的文件会把它记进 created，
        # 撤销时 removed 才有计数（图片本身由 created_dirs 整棵 rmtree 带走）。
        j.backup(d / "metadata.json", lib)
        (write_json or atomic_write_json)(obj, d / "metadata.json")
        if move and src is not None:
            # 元数据已经落盘，这时才真正把源文件移走。这一步失败同样走 except：
            # 副本被清掉、源文件还在原位置，不会丢用户数据。
            try:
                Path(src).resolve().relative_to(Path(lib).resolve())
                src_inside_lib = True
            except ValueError:
                src_inside_lib = False
            if not src_inside_lib:
                Path(src).unlink()
        mtime[iid] = t
        return {"ok": True, "id": iid, "dir": d, "file": dst, "obj": obj,
                "size": size, "name": name, "ext": ext, "reason": None}
    except Exception as e:                  # noqa: BLE001 —— 单条失败由调用方记进 skipped
        shutil.rmtree(d, ignore_errors=True)
        # 回滚共享批 Journal 中本条写入的记录
        if hasattr(j, "files"):
            del j.files[j_snap[0]:]
        if hasattr(j, "created"):
            del j.created[j_snap[1]:]
        if hasattr(j, "created_dirs"):
            del j.created_dirs[j_snap[2]:]
        if hasattr(j, "adopts"):
            del j.adopts[j_snap[3]:]
        if hasattr(j, "_backed"):
            j._backed.clear()
            j._backed.update(j_snap[4])
        return {"ok": False, "id": iid, "dir": d, "file": None, "obj": None,
                "size": 0, "name": name, "ext": ext,
                "reason": f"{type(e).__name__}: {e}"}
