#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
eagle_thumb —— 缩略图解析与库外生成（从 eagle_core.py 拆出）

搬运自 eagle_core.py，代码一字未改：
    short_edge_size   按 Eagle 的规则算目标尺寸（短边 = edge，长边等比）
    ThumbProvider     Eagle 自带缩略图优先；缺失或要更大尺寸时在**库外**缓存目录生成

依赖 eagle_atomic 的 _write_lock / _replace_with_retry：并发下 im.save 先写临时
文件再原子替换，避免留下半截 webp。

原图解码（只影响"要更大尺寸"这条路，320 档位照旧直接用 Eagle 自带缩略图）：
    HEIC/HEIF  Pillow 解不了，靠**可选**依赖 pillow-heif（惰性注册，缺失即降级）
    NEF 等     TIFF 系 RAW 里自带完整 JPEG 预览，纯标准库抽出来用（无依赖）
两种都拿不到就回落 Eagle 的 320 缩略图 —— 与加这层之前完全一致。
"""

from __future__ import annotations

import io
import os
import struct
import subprocess
import tempfile
import threading
import time
from pathlib import Path

from eagle_atomic import atomic_save
from eagle_platform import IS_APPLE
from eagle_types import TYPE_SETS

_VIDEO_EXTS = TYPE_SETS["video"]
_MAX_TIFF_COUNT = 4096
_SIPS_BIN = "/usr/bin/sips" if IS_APPLE and os.path.isfile("/usr/bin/sips") else None


def scale_image(im, tw: int, th: int, fast_small: bool = False):
    """先做整数倍 C 层盒式降采样再重采样收尾（ThumbProvider 与 AtlasStore 共用）。"""
    from PIL import Image
    f = min(im.width // tw if tw else 1, im.height // th if th else 1)
    if f >= 2:
        im = im.reduce(f)
    if im.size != (tw, th):
        filt = Image.BILINEAR if (fast_small and max(tw, th) <= 260) else Image.LANCZOS
        im = im.resize((tw, th), filt)
    return im


# 缓存上限（A2 报的「无上限、无淘汰」）：全是能重新生成的派生数据，但会一直长。
# 默认 1 GiB，超了按 mtime 从最旧开始删。--cache-max-mb 0 = 不限。
CACHE_MAX_BYTES = 1024 ** 3
# 刚写出来的文件不参与淘汰：可能还有请求正拿着它的路径读（Windows 上删不掉，
# 而且发完文件前删掉等于白重算）。
PRUNE_MIN_AGE = 60.0
# 自动裁剪的间隔。一次 prune 要 glob 整个缓存目录（上万文件几十毫秒），
# 不能每生成一张图就做一次。
PRUNE_INTERVAL = 600.0


# --------------------------------------------------------------------------
# 缩略图：Eagle 自带缓存优先；更大尺寸在库外生成
# --------------------------------------------------------------------------

def short_edge_size(w: int, h: int, edge: int) -> tuple[int, int]:
    """按 Eagle 的规则算目标尺寸：短边 = edge，长边等比。"""
    if not w or not h:
        return edge, edge
    if w <= h:
        return edge, max(1, round(h * edge / w))
    return max(1, round(w * edge / h)), edge


# --------------------------------------------------------------------------
# 原图解码：可选 pillow-heif（HEIC/HEIF）+ 内嵌 JPEG 预览（TIFF 系 RAW）
# --------------------------------------------------------------------------

# pillow-heif 是**可选**依赖：装了才能解 HEIC/HEIF，没装就照旧回落 Eagle 的 320 缩略图。
# 惰性注册 —— 只有真要解这些格式时才 import，jpg/png 主路径一行开销都不加。
HEIF_EXTS = frozenset({"heic", "heif"})
# Pillow 解不了、但文件里自带完整 JPEG 预览的 TIFF 系 RAW。
RAW_PREVIEW_EXTS = frozenset({"nef", "cr2", "arw", "dng", "orf", "rw2", "pef"})

_HEIF_READY: bool | None = None      # None=还没试过 / True=已注册 / False=不可用（降级）
_HEIF_LOCK = threading.Lock()        # /thumb 是免锁前缀，注册要防并发首次撞车


def ensure_heif() -> bool:
    """惰性注册 pillow-heif 的 HEIF opener。缺这个可选依赖就返回 False（调用方降级）。"""
    global _HEIF_READY
    if _HEIF_READY is None:
        with _HEIF_LOCK:
            if _HEIF_READY is None:
                try:
                    import pillow_heif
                    pillow_heif.register_heif_opener()
                    _HEIF_READY = True
                except Exception:
                    _HEIF_READY = False
    return _HEIF_READY


# TIFF 字段类型 → 字节数（只认挑预览用得到的类型，其余按 1 字节保守处理）
_TIFF_TYPE_SIZE = {1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8}


def _tiff_ifd(f, off: int, bo: str) -> dict:
    """读一个 IFD 的标签表 → {tag: [值]}；偏移越界 / 结构损坏一律返回 {}。"""
    f.seek(off)
    head = f.read(2)
    if len(head) < 2:
        return {}
    n = struct.unpack(bo + "H", head)[0]
    if not n or n > 512:                 # 明显不是 IFD：别拿着坏偏移往下读
        return {}
    raw = f.read(n * 12)
    if len(raw) < n * 12:
        return {}
    out: dict[int, list] = {}
    for i in range(n):
        tag, typ, cnt = struct.unpack_from(bo + "HHI", raw, i * 12)
        if cnt > _MAX_TIFF_COUNT:
            continue
        size = _TIFF_TYPE_SIZE.get(typ, 1) * cnt
        if size <= 4:
            payload = raw[i * 12 + 8:i * 12 + 12][:size]
        else:
            f.seek(struct.unpack_from(bo + "I", raw, i * 12 + 8)[0])
            payload = f.read(size)
            if len(payload) < size:
                continue
        if typ == 3:
            out[tag] = list(struct.unpack_from(bo + "%dH" % cnt, payload, 0))
        elif typ == 4:
            out[tag] = list(struct.unpack_from(bo + "%dI" % cnt, payload, 0))
    return out


def extract_preview_jpeg(path) -> bytes | None:
    """抽 TIFF 系 RAW（NEF 等）里**最大**的那张内嵌 JPEG 预览；没有就返回 None。

    Pillow 解不了这类文件的 raw 数据（要 demosaic），但相机写进去的预览本身就是完整
    JPEG（NEF 里通常还有好几张，挑最大的）。纯标准库读 IFD，不引入 RAW 解码依赖。
    """
    try:
        with open(path, "rb") as f:
            head = f.read(8)
            if len(head) < 8:
                return None
            if head[:2] == b"II":
                bo = "<"
            elif head[:2] == b"MM":
                bo = ">"
            else:
                return None
            if struct.unpack(bo + "H", head[2:4])[0] != 42:
                return None
            stack = [struct.unpack(bo + "I", head[4:8])[0]]
            seen: set[int] = set()
            best = (0, 0)                # (字节数, 偏移)
            while stack:
                off = stack.pop()
                if not off or off in seen or len(seen) >= 64:
                    continue
                seen.add(off)
                tags = _tiff_ifd(f, off, bo)
                joff = (tags.get(0x0201) or [0])[0]
                jlen = (tags.get(0x0202) or [0])[0]
                if joff and jlen > best[0]:
                    best = (jlen, joff)
                stack.extend(tags.get(0x014A) or [])      # SubIFD：预览常挂在这里
            if not best[0]:
                return None
            f.seek(best[1])
            data = f.read(best[0])
            if len(data) < best[0] or data[:2] != b"\xff\xd8":
                return None                 # 截断 / 不是 JPEG：宁可回落 320 也不喂坏图
            return data
    except OSError:
        return None


class ThumbProvider:
    """Eagle 已有缩略图直接复用；缺失或需要更大尺寸时，在**库外**缓存目录生成。"""

    def __init__(self, cache_dir: Path | None = None, generate: bool = True,
                 max_bytes: int = CACHE_MAX_BYTES) -> None:
        self.cache_dir = Path(cache_dir) if cache_dir else None
        self.generate = generate and self.cache_dir is not None
        self.hits = 0
        self.generated = 0
        self.failed = 0
        self.max_bytes = int(max_bytes) if max_bytes else 0   # 0 = 不限
        self._pruned_at = 0.0
        self._prune_lock = threading.Lock()
        self._stat_lock = threading.Lock()
        self._encode_sem = threading.BoundedSemaphore(max(2, min(6, os.cpu_count() or 4)))
        self._inflight_lock = threading.Lock()
        self._inflight: dict[tuple[str, int], threading.Event] = {}
        self.last_prune: dict | None = None                    # 最近一次裁剪结果（诊断用）

    def _inc_hit(self) -> None:
        with self._stat_lock:
            self.hits += 1

    def _inc_gen(self) -> None:
        with self._stat_lock:
            self.generated += 1

    def _inc_fail(self) -> None:
        with self._stat_lock:
            self.failed += 1

    def cache_path(self, iid: str, width: int) -> Path | None:
        if not self.cache_dir:
            return None
        return self.cache_dir / f"{iid}_{width}.webp"

    @staticmethod
    def _is_cache_name(name: str) -> bool:
        return (name.endswith(".webp")
                or (name.startswith("atlas_") and name.endswith(".json"))
                or name.startswith(".tmp-")
                or ".tmp-" in name)

    def _scan_cache(self, webp_only: bool = False):
        """单趟 os.scandir 枚举缓存目录（Windows 下自带免费 stat，替代 4 次 glob + stat）。"""
        d = self.cache_dir
        if not d or not d.is_dir():
            return
        try:
            with os.scandir(d) as it:
                for entry in it:
                    name = entry.name
                    if webp_only:
                        if not name.endswith(".webp"):
                            continue
                    elif not self._is_cache_name(name):
                        continue
                    yield entry
        except OSError:
            return

    def cache_stats(self) -> dict:
        """库外缩略图缓存的占用情况（含上限与是否已超）。"""
        d = self.cache_dir
        if not d or not d.is_dir():
            return {"dir": str(d) if d else "", "files": 0, "bytes": 0,
                    "generate": self.generate, "maxBytes": self.max_bytes, "over": False}
        n = total = 0
        for e in self._scan_cache(webp_only=True):
            try:
                total += e.stat().st_size
                n += 1
            except OSError:
                pass
        return {"dir": str(d), "files": n, "bytes": total, "generate": self.generate,
                "maxBytes": self.max_bytes, "over": bool(self.max_bytes and total > self.max_bytes)}

    def _cache_files(self) -> list[Path]:
        """缓存目录里的全部派生文件：单张缩略图、图集图片、图集几何清单、写了一半的临时文件。"""
        return [Path(e.path) for e in self._scan_cache(webp_only=False)]

    def prune(self, max_bytes: int | None = None,
              min_age: float = PRUNE_MIN_AGE) -> dict:
        """按 mtime 从最旧开始删，直到缓存总量回到上限内。

        只删库外的派生数据：库里的原图、Eagle 自带缩略图、库内 metadata 一个字节都不动。
        min_age 秒内新写出来的文件跳过（可能正被某个请求读着）。
        """
        cap = self.max_bytes if max_bytes is None else int(max_bytes or 0)
        now = time.time()
        files: list[tuple[float, int, str]] = []
        total = 0
        for e in self._scan_cache(webp_only=False):
            try:
                st = e.stat()
            except OSError:
                continue
            total += st.st_size
            files.append((st.st_mtime, st.st_size, e.path))
        res = {"removed": 0, "bytes": 0, "total": total, "kept": len(files),
               "over": False, "cap": cap}
        if not cap or total <= cap:
            self.last_prune = res
            return res
        res["over"] = True
        files.sort(key=lambda t: t[0])          # 最旧的先删
        seen_unlinked: set[str] = set()
        for mt, size, path_str in files:
            if total <= cap:
                break
            if path_str in seen_unlinked or now - mt < min_age:
                continue
            try:
                os.unlink(path_str)
            except OSError:
                continue                        # 正被别人占着：留到下一轮
            seen_unlinked.add(path_str)
            total -= size
            res["removed"] += 1
            res["bytes"] += size
            res["kept"] -= 1
            # 成对清理图集的 .webp 与 .json，避免半截孤儿文件残留
            bname = os.path.basename(path_str)
            if bname.startswith("atlas_") and bname.endswith((".webp", ".json")):
                mate = (path_str[:-5] + ".json") if bname.endswith(".webp") else (path_str[:-5] + ".webp")
                if mate not in seen_unlinked:
                    try:
                        msz = os.path.getsize(mate)
                        os.unlink(mate)
                        seen_unlinked.add(mate)
                        total -= msz
                        res["removed"] += 1
                        res["bytes"] += msz
                        res["kept"] = max(0, res["kept"] - 1)
                    except OSError:
                        pass
        res["total"] = total
        res["over"] = total > cap
        self.last_prune = res
        return res

    def maybe_prune(self) -> dict | None:
        """自动裁剪：每 PRUNE_INTERVAL 秒最多触发一次，异步在后台线程执行不阻塞请求线程。"""
        if not self.max_bytes:
            return None
        now = time.time()
        with self._prune_lock:
            if now - self._pruned_at < PRUNE_INTERVAL:
                return None
            self._pruned_at = now
        try:
            threading.Thread(target=self.prune, name="thumb-prune", daemon=True).start()
        except Exception:
            return self.prune()
        return None

    def cache_clear(self) -> dict:
        """清掉库外缓存。库本身一个字节都不动 —— 缓存全是能重新生成的派生数据。"""
        d = self.cache_dir
        if not d or not d.is_dir():
            return {"removed": 0, "bytes": 0}
        n = total = 0
        for e in self._scan_cache(webp_only=False):
            try:
                sz = e.stat().st_size
                os.unlink(e.path)
                total += sz
                n += 1
            except OSError:
                pass
        return {"removed": n, "bytes": total}

    def get(self, m: dict, width: int = 320) -> Path | None:
        """返回可直接发送的文件路径，None 表示拿不到。"""
        # 1) 原始请求宽度且 Eagle 自己有缩略图 → 直接用（零成本、零写入）
        if width <= 320 and m.get("_thumb"):
            self.hits += 1
            return m["_thumb"]
        # 2) 库里没有缩略图、或要更大尺寸 → 查/生成库外缓存
        if not self.generate:
            return (m.get("_thumb") or m.get("_original")) if width <= 320 else m.get("_thumb")
        iid = m.get("_id")
        if not iid:
            return m.get("_thumb")
        dst = self.cache_path(iid, width)
        if dst and dst.is_file():
            self.hits += 1
            return dst
        if not self.generate_from(m, width):
            return m.get("_thumb")
        return dst

    @staticmethod
    def _open_image(Image, src: str, ext: str):
        """打开原图（返回 (PIL Image, temp_path_to_cleanup)）。

        HEIC/HEIF 先惰性注册可选的 pillow-heif；TIFF 系 RAW 抽内嵌 JPEG 预览；
        macOS 上若 Pillow 仍无法直接解码，则退回系统内置 /usr/bin/sips 转临时 PNG。
        """
        if ext in HEIF_EXTS:
            ensure_heif()
        if ext in RAW_PREVIEW_EXTS:
            preview = extract_preview_jpeg(src)
            if preview:
                return Image.open(io.BytesIO(preview)), None
        try:
            im = Image.open(src)
            im.load()
            return im, None
        except Exception:
            if _SIPS_BIN:
                fd, tmp_png = tempfile.mkstemp(prefix=".sips-", suffix=".png")
                os.close(fd)
                try:
                    cp = subprocess.run(
                        [_SIPS_BIN, "-s", "format", "png", str(src), "--out", tmp_png],
                        capture_output=True, timeout=20,
                    )
                    if cp.returncode == 0 and os.path.getsize(tmp_png) > 0:
                        return Image.open(tmp_png), tmp_png
                except Exception:
                    pass
                try:
                    os.unlink(tmp_png)
                except OSError:
                    pass
            raise

    def generate_from(self, m: dict, width: int) -> bool:
        src = m.get("_original")
        iid = m.get("_id") or ""
        if not src or not self.cache_dir or not iid:
            self._inc_fail()
            return False
        ext = (m.get("ext") or "").lower()
        if ext in _VIDEO_EXTS:
            self._inc_fail()
            return False

        # Singleflight：并发请求同一张 (iid, width) 缩略图时只解码/编码一次，其余等待结果
        key = (iid, int(width))
        ev = None
        is_owner = False
        with self._inflight_lock:
            existing = self._inflight.get(key)
            if existing is None:
                ev = threading.Event()
                self._inflight[key] = ev
                is_owner = True
            else:
                ev = existing
        if not is_owner:
            ev.wait(timeout=30.0)
            dst = self.cache_path(iid, width)
            if dst and dst.is_file():
                self._inc_hit()
                return True
            return False

        tmp_decode = None
        try:
            dst = self.cache_path(iid, width)
            if dst and dst.is_file():
                self._inc_hit()
                return True
            from PIL import Image, ImageOps
            self.cache_dir.mkdir(parents=True, exist_ok=True)
            with self._encode_sem:
                im, tmp_decode = self._open_image(Image, src, ext)
                with im:
                    # 先按长宽比计算目标尺寸，再对 JPEG 做含余量的草图解码（避免超宽全景图被模糊降采样）
                    tw, th = short_edge_size(im.width, im.height, width)
                    if getattr(im, "format", None) == "JPEG":
                        try:
                            im.draft("RGB", (tw * 2, th * 2))
                        except Exception:
                            pass
                    im = ImageOps.exif_transpose(im)
                    tw, th = short_edge_size(im.width, im.height, width)
                    if im.mode in ("P", "LA"):
                        im = im.convert("RGBA")
                    elif im.mode not in ("RGB", "RGBA"):
                        im = im.convert("RGB")
                    im = scale_image(im, tw, th, fast_small=False)
                    atomic_save(dst, lambda tmp: im.save(tmp, "WEBP", quality=84, method=1))
            self._inc_gen()
            self.maybe_prune()                  # 后台检查缓存上限，不阻塞当前 HTTP 请求
            return True
        except Exception:
            self._inc_fail()
            return False
        finally:
            if tmp_decode:
                try:
                    os.unlink(tmp_decode)
                except OSError:
                    pass
            with self._inflight_lock:
                self._inflight.pop(key, None)
                ev.set()
