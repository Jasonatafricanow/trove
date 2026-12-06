#!/usr/bin/env python3
# -*- coding: utf-8 -*-
r"""eagle_exif —— 从原图里读相机 EXIF，喂条件 DSL 的相机/ISO/光圈/焦距/快门（纯标准库）

Eagle 的 metadata.json 里没有相机信息（真库实测：60 条 jpg 条目零相机字段），
要按相机/ISO/光圈/焦距/快门筛选只能自己解原图。这一层只做两件事：

    read_exif(path)  ->  {"camera", "iso", "aperture", "focalLength", "shutter"}
    ExifIndex        库级索引：解析结果落**库外**缓存，查询侧零文件 IO

为什么必须缓存：本机单次文件系统调用约 105µs，10,265 条串行 stat+open 约 1s 起；
放进冷启动会把索引从 1.5s 拖成几秒，放查询路径会把条件求值拖进文件 IO。所以查询
只读内存映射，解析只在后台预热线程里做，缓存键是 (id, size, mtime_ns) —— 原图换了
（同名重导入 / 外部改图）自动重解。库内一个字节都不写（与 eagle_phash / eagle_face
同一条纪律）。

缓存布局（照 eagle_face 按库分目录）：
    <cache_dir>/<库路径 sha1 前 12 位>/exif.json
        {"version": 1, "lib": <库路径>, "items": {<id>: [size, mtime_ns,
         camera, iso, aperture, focalLength, shutter]}}

解析范围（不解像素；JPEG/TIFF 系零依赖，HEIC 系走**可选**依赖）：
    * TIFF 头在文件开头      —— DNG / TIFF / NEF 等 TIFF 系原图
    * 字节流里嵌 "Exif\0\0"  —— JPEG APP1、其它容器里原样嵌着的 EXIF 块
      （JPEG 的 APP1 段长字段只有 16 位，128KB 窗口足够；窗口不够时再补读一段）
    * ISO-BMFF 的 EXIF item  —— HEIC/HEIF/AVIF：EXIF 挂在 meta/iinf 引用的 item 上
      （item 载荷 = 4 字节偏移 + TIFF 头），字节流里没有 Exif\0\0 标记，得交给
      pillow-heif（可选依赖，eagle_thumb.ensure_heif 惰性注册）让 PIL 读；没装 → {}

归一化口径（与条件 DSL 的数值比较对齐）：
    camera      Make + " " + Model，缺一个就只用另一个；都没有 → 该条目该属性不匹配
    aperture    FNumber 有理数 → 浮点（f/1.8 → 1.8）
    shutter     ExposureTime 有理数 → **秒**（1/250 → 0.004）
    focalLength FocalLength 有理数 → 毫米（35mm → 35）
    iso         ISOSpeedRatings → 整数

CLI：python -X utf8 src/eagle_exif.py FILE [FILE...]
"""

from __future__ import annotations

import hashlib
import json
import numbers
import os
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

try:
    from eagle_atomic import atomic_write_json, jload
    from eagle_mime import NON_MP4_FTYP_BRANDS
    from eagle_platform import library_key, same_path
    from eagle_types import TYPE_SETS
except ImportError:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from eagle_atomic import atomic_write_json, jload     # noqa: E402
    from eagle_mime import NON_MP4_FTYP_BRANDS          # noqa: E402
    from eagle_platform import library_key, same_path     # noqa: E402
    from eagle_types import TYPE_SETS                     # noqa: E402

# 这些格式永远不含相机 EXIF，后台预热直接跳过 stat/open
_NO_EXIF_EXTS = (
    TYPE_SETS["video"] | TYPE_SETS["audio"] | TYPE_SETS["font"]
    | TYPE_SETS["office"]
    | frozenset(("gif", "bmp", "svg", "ico", "txt", "md", "json", "csv", "zip"))
)

# 2 = 新增 HEIC/HEIF 解析。旧缓存里 heic 行全是 None，而键 (size, mtime_ns) 没变、
# 命中就不再重解，不升版本这些行永远空着 —— 缓存只是加速，重建一次即可。
EXIF_VERSION = 2

# 条件 DSL 的属性名（eagle_conditions_spec 里 camera/iso/aperture/focalLength/shutter 的
# field 是 _exif_<名>）。顺序 = 缓存行里 5 个值的顺序，改顺序要同时改 EXIF_VERSION。
EXIF_FIELDS = ("camera", "iso", "aperture", "focalLength", "shutter")

# 注入到条目 dict 上的私有键前缀：派生值不进 libindex 缓存（照 person 的 _people），
# 也不出现在 /api/items 的 brief 里。
FIELD_PREFIX = "_exif_"

EXIF_MARK = b"Exif\x00\x00"
_READ = 128 * 1024          # 首读窗口：JPEG APP1 段长 16 位（≤64KB），留一倍余量
_READ_JPEG_INIT = 4096      # JPEG 常规头在前 4KB 内：先读 4KB，仅在不够时扩充至 128KB
_READ_BIG = 1024 * 1024     # 首读没解出来（IFD 落在窗口外）时补读到的上限

# TIFF tag（只要这 7 个，其余一律跳过）
_TAG_MAKE = 0x010F
_TAG_MODEL = 0x0110
_TAG_EXIF_IFD = 0x8769
_TAG_ISO = 0x8827
_TAG_FNUMBER = 0x829D
_TAG_EXPOSURE = 0x829A
_TAG_FOCAL = 0x920A
_WANT = frozenset((_TAG_MAKE, _TAG_MODEL, _TAG_ISO, _TAG_FNUMBER,
                   _TAG_EXPOSURE, _TAG_FOCAL, _TAG_EXIF_IFD))

# TIFF 字段类型 → 单元素字节数（1 BYTE / 2 ASCII / 3 SHORT / 4 LONG / 5 RATIONAL /
# 6 SBYTE / 7 UNDEFINED / 8 SSHORT / 9 SLONG / 10 SRATIONAL / 11 FLOAT / 12 DOUBLE）
_TYPE_SIZE = {1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8}
_MAX_COUNT = 4096           # 单个字段的元素数上限（防病态 count 撑爆分配）

# ISO-BMFF 主品牌（major brand）里的 HEIF/AVIF 系。真库 309 条 heic 实测（52 抽样）：
# heic 50 / heix 1 / mif1 1 —— 三类都覆盖；mp4/mov 的 isom/qt 不在内，别为视频白开 PIL。
_HEIF_BRANDS = NON_MP4_FTYP_BRANDS - frozenset((b"M4A ", b"M4B ", b"f4a ", b"f4b "))


# --------------------------------------------------------------------------
# TIFF 解析（在已读进来的 bytes 上，越界一律当「没读到」而不是抛）
# --------------------------------------------------------------------------

class _Tiff:
    """一个 TIFF 块的读取器：buf 是已读进来的字节，base 是 TIFF 头在 buf 里的位置。"""

    def __init__(self, buf: bytes, base: int) -> None:
        self.buf = buf
        self.base = base
        self.end = len(buf)
        head = buf[base:base + 2]
        self.bo = "little" if head == b"II" else ("big" if head == b"MM" else None)

    def u16(self, off: int):
        if self.bo is None or off < 0 or off + 2 > self.end:
            return None
        return int.from_bytes(self.buf[off:off + 2], self.bo)

    def u32(self, off: int):
        if self.bo is None or off < 0 or off + 4 > self.end:
            return None
        return int.from_bytes(self.buf[off:off + 4], self.bo)

    def value(self, field: int, typ: int, count: int):
        """取一个 IFD entry 的第一个分量；读不到 → None。"""
        size = _TYPE_SIZE.get(typ)
        if not size or count < 1 or count > _MAX_COUNT:
            return None
        total = size * count
        if total <= 4:
            raw = self.buf[field:field + total]        # 值就嵌在 entry 里
        else:
            off = self.u32(field)
            if off is None:
                return None
            start = self.base + off
            if start < self.base or start + total > self.end:
                return None
            raw = self.buf[start:start + total]
        if not raw:
            return None
        if typ in (1, 6, 7):
            return raw[0]
        if typ == 2:
            text = raw.split(b"\x00", 1)[0].decode("latin-1", "replace").strip()
            return text or None
        if typ == 3:
            return int.from_bytes(raw[:2], self.bo)
        if typ == 4:
            return int.from_bytes(raw[:4], self.bo)
        if typ in (5, 10):
            num = int.from_bytes(raw[:4], self.bo, signed=(typ == 10))
            den = int.from_bytes(raw[4:8], self.bo, signed=(typ == 10))
            if den == 0:
                return None
            return num / den
        if typ == 8:
            return int.from_bytes(raw[:2], self.bo, signed=True)
        if typ == 9:
            return int.from_bytes(raw[:4], self.bo, signed=True)
        return None

    def ifd(self, off: int):
        """解一个 IFD → {tag: value}；连条目表都没读全 → None（调用方可以补读再试）。"""
        n = self.u16(off)
        if n is None:
            return None
        if n == 0 or n > 512:
            return {}
        if off + 2 + n * 12 + 4 > self.end:
            return None
        out: dict = {}
        for i in range(n):
            e = off + 2 + i * 12
            tag = self.u16(e)
            typ = self.u16(e + 2)
            count = self.u32(e + 4)
            if tag is None or typ is None or count is None:
                return None
            if tag not in _WANT:
                continue
            val = self.value(e + 8, typ, count)
            if val is not None:
                out[tag] = val
        return out


def _clean(v):
    if not isinstance(v, str):
        return None
    v = " ".join(v.split())
    return v or None


def _normalize(tags: dict) -> dict:
    """EXIF tag → 条件 DSL 的五个字段（缺的键直接不出现）。"""
    out: dict = {}
    make = _clean(tags.get(_TAG_MAKE))
    model = _clean(tags.get(_TAG_MODEL))
    if make and model:
        out["camera"] = make + " " + model
    elif make or model:
        out["camera"] = make or model
    iso = tags.get(_TAG_ISO)
    if isinstance(iso, int) and not isinstance(iso, bool) and iso > 0:
        out["iso"] = iso
    for name, tag in (("aperture", _TAG_FNUMBER), ("shutter", _TAG_EXPOSURE),
                      ("focalLength", _TAG_FOCAL)):
        val = tags.get(tag)
        if isinstance(val, (int, float)) and not isinstance(val, bool) and val > 0:
            out[name] = float(val)
    return out


def _from_tiff(buf: bytes, base: int) -> dict:
    t = _Tiff(buf, base)
    if t.bo is None or t.u16(base + 2) != 42:
        return {}
    off = t.u32(base + 4)
    if off is None:
        return {}
    tags = t.ifd(base + off)
    if not tags:
        return {}
    sub = tags.get(_TAG_EXIF_IFD)
    if isinstance(sub, int) and not isinstance(sub, bool):
        exif = t.ifd(base + sub)
        if exif:
            tags = {**tags, **exif}          # ISO/光圈/快门/焦距多数在 ExifIFD 里
    return _normalize(tags)


def _is_heif(buf: bytes) -> bool:
    """ISO-BMFF 且主品牌属于 HEIF/AVIF 系（= EXIF 在 item 里，字节流搜不到）。"""
    return len(buf) >= 12 and buf[4:8] == b"ftyp" and buf[8:12] in _HEIF_BRANDS


def _pil_number(val):
    """PIL 的 EXIF 数值 → float；IFDRational（numbers.Rational，不是 int/float）也认。"""
    if isinstance(val, bool) or not isinstance(val, (int, float, numbers.Rational)):
        return None
    try:
        return float(val)
    except (TypeError, ValueError, ZeroDivisionError):
        return None


def _from_heif(path) -> dict:
    """HEIC/HEIF/AVIF 的 EXIF：靠可选依赖 pillow-heif 让 PIL 解；缺依赖/解不开 → {}。

    PIL 给的是 Python 值，这里按 tag 摊成字符串/整数/浮点，再交给与 JPEG 分支**同一个**
    _normalize —— camera 拼接、iso 整数、aperture/shutter/focalLength 的正数校验完全一致。
    """
    try:
        from eagle_thumb import ensure_heif
        if not ensure_heif():
            return {}
        from PIL import Image
        with Image.open(path) as im:
            ex = im.getexif()
            if not ex:
                return {}
            tags = dict(ex)
            if _TAG_EXIF_IFD in tags:                  # ISO/光圈/快门/焦距多数在 ExifIFD
                tags.update(ex.get_ifd(_TAG_EXIF_IFD) or {})
    except Exception:
        return {}                       # 没装依赖 / 不是有效图片 / EXIF 坏：与从前一样空表
    picked: dict = {}
    for tag in (_TAG_MAKE, _TAG_MODEL):
        val = tags.get(tag)
        if isinstance(val, str):
            picked[tag] = val
    iso = _pil_number(tags.get(_TAG_ISO))
    if iso is not None and iso.is_integer():
        picked[_TAG_ISO] = int(iso)
    for tag in (_TAG_FNUMBER, _TAG_EXPOSURE, _TAG_FOCAL):
        num = _pil_number(tags.get(tag))
        if num is not None:
            picked[tag] = num
    return _normalize(picked)


def _from_png_exif(buf: bytes) -> dict:
    """扫描 PNG chunk 查找标准 eXIf 块（载荷直接为 TIFF 头，无 Exif\\0\\0 前缀）。"""
    pos = 8
    end = len(buf)
    while pos + 12 <= end:
        length = int.from_bytes(buf[pos:pos + 4], "big")
        ctype = buf[pos + 4:pos + 8]
        body = pos + 8
        nxt = body + length + 4
        if nxt > end or length < 0:
            break
        if ctype == b"eXIf":
            return _from_tiff(buf[body:body + length], 0)
        if ctype == b"IEND":
            break
        pos = nxt
    return {}


def read_exif(path) -> dict:
    """读一个原图文件 → 归一化字段；读不了 / 没有 EXIF → {}（不抛异常）。"""
    try:
        with open(path, "rb") as f:
            head = f.read(16)
            if len(head) < 8:
                return {}
            # 先嗅探前 16 字节魔数，立即跳过不可能含 EXIF 的容器（视频 / GIF / BMP / PDF / 文本等），
            # 避免对非 EXIF 大文件无谓读取 128KB。
            if _is_heif(head):                               # HEIC/HEIF/AVIF：EXIF 在 item 里
                return _from_heif(path)
            is_tiff = head[:2] in (b"II", b"MM")
            is_png = head[:8] == b"\x89PNG\r\n\x1a\n"
            is_exif_container = (
                is_tiff
                or head[:2] == b"\xff\xd8"                   # JPEG
                or (head[:4] == b"RIFF" and head[8:12] == b"WEBP")
                or is_png
            )
            if not is_exif_container:
                return {}
            if head[:2] == b"\xff\xd8":
                # JPEG 大多数 EXIF 在前 4KB 头部内：先读 4KB，仅在没命中时再扩读
                buf = head + f.read(_READ_JPEG_INIT - len(head))
                pos = buf.find(EXIF_MARK)
                if pos >= 0:
                    out = _from_tiff(buf, pos + len(EXIF_MARK))
                    if out:
                        return out
                if len(buf) == _READ_JPEG_INIT:
                    buf += f.read(_READ - len(buf))
            else:
                buf = head + f.read(_READ - len(head))
            if is_tiff:
                out = _from_tiff(buf, 0)                     # TIFF 系原图：头在 0
                if out:
                    return out
                if len(buf) >= _READ:
                    buf += f.read(_READ_BIG - len(buf))      # IFD 在窗口外，补读一段
                return _from_tiff(buf, 0)
            if is_png:
                out = _from_png_exif(buf)
                if out:
                    return out
                if len(buf) >= _READ:
                    buf += f.read(_READ_BIG - len(buf))
                    out = _from_png_exif(buf)
                    if out:
                        return out
            pos = buf.find(EXIF_MARK)                        # 容器里原样嵌着的 EXIF 块
            if pos < 0:
                return {}
            base = pos + len(EXIF_MARK)
            out = _from_tiff(buf, base)
            if out:
                return out
            if len(buf) >= _READ:
                buf += f.read(_READ_BIG - len(buf))
            return _from_tiff(buf, base)
    except OSError:
        return {}


# --------------------------------------------------------------------------
# 库级索引（库外缓存 + 查询侧零 IO）
# --------------------------------------------------------------------------

def _stat_pair(p):
    try:
        st = os.stat(p)
        return [st.st_size, st.st_mtime_ns]
    except OSError:
        return None


def _lib_key(lib) -> str:
    """一个库一个缓存目录名（委托 eagle_platform.library_key）。"""
    return library_key(lib, length=12)


def conditions_use_exif(conditions) -> bool:
    """条件树里有没有用到这五个属性（入口形状与 eagle_conditions_text._as_groups 一致）。

    用不到就不去碰索引：普通筛选（标签/文件夹/日期）一次都不该为 EXIF 付钱。
    """
    props = {FIELD_PREFIX + n for n in EXIF_FIELDS} | set(EXIF_FIELDS)

    def walk(c) -> bool:
        if not isinstance(c, dict):
            return False
        for r in (c.get("rules") or []):
            if not isinstance(r, dict):
                continue
            if "rules" in r:
                if walk(r):
                    return True
                continue
            if r.get("property") in props:
                return True
        return False

    if isinstance(conditions, dict):
        groups = [conditions] if "rules" in conditions else conditions.get("conditions")
    else:
        groups = conditions
    if isinstance(groups, dict):
        groups = [groups]
    if not isinstance(groups, list):
        return False
    return any(walk(c) for c in groups)


class ExifIndex:
    """一个库一份 EXIF 索引。线程安全（ThreadingHTTPServer 一个请求一线程）。"""

    def __init__(self, cache_dir, library=None) -> None:
        base = Path(cache_dir).expanduser() if cache_dir else None
        self.library = str(library) if library else None
        self.cache_dir = (base / _lib_key(self.library)) if base else None
        self._lock = threading.RLock()
        self._map: dict | None = None       # id -> [size, mtime_ns, *EXIF_FIELDS]
        self._map_gen = 0                   # _map 变化版本号，ensure() 用于跳过重复全库遍历
        self._ensured_state: tuple[int, int] | None = None
        self._warm: threading.Thread | None = None
        self.warm_done = False
        self.scanned = 0                    # 本轮真解了几个文件
        self.cached = 0                     # 本轮命中缓存（只 stat）几个
        self.skipped = 0                    # stat 不到原文件（条目已删/外链）几个

    @property
    def cache_file(self):
        return (self.cache_dir / "exif.json") if self.cache_dir else None

    # ---- 缓存 ----
    def load(self) -> dict:
        """读缓存（只读一次）。坏了 / 版本不对 / 换了库一律当空表：缓存只是加速。"""
        with self._lock:
            if self._map is not None:
                return self._map
            items: dict = {}
            if self.cache_file is not None:
                try:
                    raw = jload(self.cache_file)
                except Exception:
                    raw = None
                if (isinstance(raw, dict) and raw.get("version") == EXIF_VERSION
                        and same_path(raw.get("lib"), self.library)
                        and isinstance(raw.get("items"), dict)):
                    items = raw["items"]
            self._map = items
            self._map_gen += 1
            return items

    def _save(self) -> bool:
        if self.cache_file is None:
            return False
        try:
            self.cache_dir.mkdir(parents=True, exist_ok=True)
            with self._lock:
                snap = dict(self.load())
            atomic_write_json({"version": EXIF_VERSION, "lib": self.library,
                               "items": snap}, self.cache_file)
            return True
        except Exception:
            return False

    # ---- 注入（纯内存） ----
    def attach(self, m: dict, iid) -> bool:
        """把缓存里的字段注入条目 dict。缓存没读到 → 什么都不做。"""
        mp = self._map
        if not mp:
            return False
        row = mp.get(str(iid))
        if not isinstance(row, list) or len(row) < 2 + len(EXIF_FIELDS):
            return False
        hit = False
        for i, name in enumerate(EXIF_FIELDS):
            val = row[2 + i]
            if val is not None:
                m[FIELD_PREFIX + name] = val
                hit = True
        return hit

    def ensure(self, items: dict, order) -> int:
        """查询路径用：读缓存 + 注入全部条目。**不碰文件系统**。"""
        mp = self.load()
        if not mp:
            return 0
        key = (id(items), self._map_gen)
        if self._ensured_state == key:
            return 0
        n = 0
        for iid in order:
            m = items.get(iid)
            if m is not None and self.attach(m, iid):
                n += 1
        self._ensured_state = key
        return n

    # ---- 后台预热 ----
    def warm(self, items: dict, order, delay: float = 0.0):
        """后台把整库解一遍（缓存命中的只 stat）。同一实例只起一个线程，返回该线程。"""
        with self._lock:
            if self._warm is not None:
                return self._warm
            self._warm = threading.Thread(target=self._warm_run, args=(items, order, delay),
                                          name="exif-warm", daemon=True)
            self._warm.start()
            return self._warm

    def _warm_run(self, items: dict, order, delay: float) -> None:
        if delay > 0:
            time.sleep(delay)
        mp = self.load()
        with self._lock:
            mp_snap = dict(mp)
        candidates = []
        for iid in list(order):
            m = items.get(iid)
            if m is None:
                continue
            ext = str(m.get("ext") or "").lower()
            if ext in _NO_EXIF_EXTS:
                self.skipped += 1
                continue
            path = m.get("_original")
            if not path:
                self.skipped += 1
                continue
            candidates.append((iid, m, path))

        def _probe_one(task):
            iid, m, path = task
            row = mp_snap.get(str(iid))
            m_sz = m.get("size")
            m_mt = m.get("mtime")
            if (isinstance(row, list) and len(row) >= 9
                    and row[7] is not None and row[8] is not None
                    and row[7] == m_sz and row[8] == m_mt):
                return iid, m, row, None, "hit"
            pair = _stat_pair(path)
            if pair is None:
                return iid, m, None, None, "skip"
            if isinstance(row, list) and len(row) >= 2 + len(EXIF_FIELDS) and row[0] == pair[0] and row[1] == pair[1]:
                return iid, m, row, None, "hit"
            fields = read_exif(path)
            new_row = [pair[0], pair[1]] + [fields.get(k) for k in EXIF_FIELDS] + [m_sz, m_mt]
            return iid, m, new_row, new_row, "scan"

        workers = max(2, min(8, os.cpu_count() or 4))
        changed = False
        new_rows: dict[str, list] = {}
        with ThreadPoolExecutor(max_workers=workers) as ex:
            for iid, m, row, updated, kind in ex.map(_probe_one, candidates, chunksize=32):
                if kind == "skip":
                    self.skipped += 1
                    continue
                if kind == "hit":
                    self.cached += 1
                else:
                    self.scanned += 1
                    new_rows[str(iid)] = updated
                    changed = True
                if row is not None:
                    for i, name in enumerate(EXIF_FIELDS):
                        val = row[2 + i]
                        if val is not None:
                            m[FIELD_PREFIX + name] = val
        if changed:
            with self._lock:
                mp.update(new_rows)
                self._map_gen += 1
                self._ensured_state = None
            self._save()
        self.warm_done = True

    def stats(self) -> dict:
        return {"cache": str(self.cache_file) if self.cache_file else None,
                "indexed": len(self._map or {}), "scanned": self.scanned,
                "cached": self.cached, "skipped": self.skipped,
                "warmDone": self.warm_done,
                "warming": bool(self._warm is not None and self._warm.is_alive())}


def _main(argv) -> int:
    if len(argv) < 2:
        print(__doc__.strip().splitlines()[-1])
        return 2
    for p in argv[1:]:
        row = {"path": p}
        row.update(read_exif(p))
        print(json.dumps(row, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(_main(sys.argv))
