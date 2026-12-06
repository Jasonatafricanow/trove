#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_atlas —— 图片墙的图集（N 张缩略图拼一张 WebP + 每格几何）。

为什么单独一个模块
    ThumbProvider 的契约是「一个 id 一个文件」；图集是另一种派生数据（N 张 → 一张
    + 每格几何），缓存键、生成成本、生命周期都不同，混进去会让两边的缓存与统计
    互相污染。

对外契约（新增；单张 /thumb/<id> 一字不动）
    GET /atlas?w=<档位>&ids=<逗号分隔>        图片（image/webp）
    GET /atlas.json?w=<档位>&ids=<逗号分隔>   每格几何清单
    未生成 → 两个端点都回 503，由前端回退单张路径并稍后重试。

拼装规则
    shelf 打包（按行放、行高取该行最高），**保留每格原始宽高比**。前端按
    s = 卡片宽 / 格宽 缩放后 background-position 落位；justified 下卡片宽高比等于
    图片宽高比（grid.js thumbHeight 由 aspectOf 反推），所以不会形变。统一方格会
    裁内容或留黑边，故不采用。

成本（本机实测，100 格）
    拼装 3ms、编码主导：96 档 WebP q75 m0 = 38ms / 212KB，160 档 q80 m4 = 423ms /
    474KB。Pillow 不释放 GIL，所以生成一律走后台线程，请求路径只查缓存。
"""

from __future__ import annotations

import hashlib
import io
import os
import threading
import time
from pathlib import Path
from queue import PriorityQueue

from eagle_atomic import atomic_save, atomic_write_json
from eagle_thumb import scale_image, short_edge_size

ATLAS_W = (96, 160, 320)     # 允许的档位（ALLOWED_WIDTHS 的前三档）
ATLAS_WIDTH = 2048           # 图集宽度上限，高度由行数决定（越宽行越少、高度越矮）
MAX_IDS = 200                # 一次最多拼多少格
QUALITY = 84
METHOD = 0                   # 实测 m2 比 m0 慢 4 倍（380ms vs 100ms/块）只小 3%
# 与前端 grid.js aspectOf() 的画幅夹取上下限同源：超长截图/超宽横幅在网格内一律按此居中裁切，
# 拼图集时预先等比居中裁切可避免单张 160x1258 长图把整行拖高数倍，同时保证可见区域逐像素一致。
AR_MIN = 0.3
AR_MAX = 3.4
ATLAS_PAD = 8                # 每格四周 4px 扩边防 WebP 块振铃与双线性/降采样渗色（0.5x 缩放仍保 2px 护城河）
# 生成线程数。原先按「Pillow 不释放 GIL」写成单线程，实测不成立：24 块（2322 格）单线程
# 8.9s、4 线程 2.6s（3.5x）、8 线程 1.85s（4.9x）、16 线程 1.88s —— 解码 PNG 占每块成本
# 的 55%，那一段 Pillow 是放 GIL 的。取「一半的核心、上限 8」：既吃到多核，又不和请求
# 线程抢解释器（预生成期间 /api/items p50 与 /thumb p50 实测不退化）。
WORKERS = max(2, min(8, (os.cpu_count() or 4) // 2))


def warm_atlas_order(lib) -> list[str]:
    """与前端默认视图（全部、includeDeleted=0、btime_desc）逐项一致的 ID 序列。

    必须过滤 isDeleted：只要前 100 条里混进 1 个回收站条目，整库 sha1 图集键就会全部错位。
    """
    alive = [i for i in lib.order if not (lib.items.get(i) or {}).get("isDeleted")]
    alive.sort(key=lambda i: ((lib.items.get(i) or {}).get("btime") or 0), reverse=True)
    return [str(x) for x in alive]


def key_of(width, ids):
    """缓存键：格式版本 + 档位 + id 串的 sha1。

    用内容（id 串）而不是「第几块」做键 —— 排序/筛选一变，id 串就变，键自动失效，
    不需要任何失效逻辑；v5 表示带 FFDH 行高排序、画幅夹取、四周 4px 扩边、中性灰底与 BICUBIC q84 清晰度。
    """
    raw = "v5|%d|%s" % (width, ",".join(ids))
    return "%d_%s" % (width, hashlib.sha1(raw.encode("utf-8")).hexdigest()[:16])


def pack(sizes, width=ATLAS_WIDTH, pad=0):
    """shelf 打包：按行从左到右放，放不下换行，行高取该行最高。

    pad > 0 时为每格预留四周间距（m = pad // 2），返回内框 (x, y, w, h) 与总尺寸 (aw, ah)。
    返回 (rects, atlas_w, atlas_h)，rects 与 sizes 一一对应。
    """
    m = pad // 2
    tail = pad - m
    rects, x, y, row_h = [], 0, 0, 0
    for w, h in sizes:
        sw, sh = w + pad, h + pad
        if x and x + sw > width:
            x, y, row_h = 0, y + row_h, 0
        rects.append((x + m, y + m, w, h))
        x += sw
        if sh > row_h:
            row_h = sh
    # 单格可能比 width 还宽（超宽图不缩放）：图集实际宽度取最大右边界，
    # 否则 paste 到 (aw, ah) 之外的内容会被裁掉。
    used = max((rx + rw + tail for rx, _ry, rw, _rh in rects), default=width)
    return rects, max(width, used), y + row_h


def _clamp_ar(im):
    """把极端长截图/超宽横幅居中裁切到 [AR_MIN, AR_MAX]，与前端 aspectOf + object-fit:cover 同口径。"""
    w, h = im.size
    if not w or not h:
        return im
    ar = w / h
    if ar < AR_MIN:
        nh = max(1, round(w / AR_MIN))
        if nh < h:
            y0 = (h - nh) // 2
            return im.crop((0, y0, w, y0 + nh))
    elif ar > AR_MAX:
        nw = max(1, round(h * AR_MAX))
        if nw < w:
            x0 = (w - nw) // 2
            return im.crop((x0, 0, x0 + nw, h))
    return im


def _paste_extruded(atlas, im, x, y, margin=ATLAS_PAD // 2):
    """贴图并在四周各外扩 margin px 边缘像素：杜绝 GPU/CSS 双线性缩放与降采样渗色。"""
    from PIL import Image
    w, h = im.size
    atlas.paste(im, (x, y))
    if w <= 0 or h <= 0 or margin <= 0:
        return
    aw, ah = atlas.size
    m_top = min(margin, y)
    m_bot = min(margin, ah - (y + h))
    m_lef = min(margin, x)
    m_rig = min(margin, aw - (x + w))
    # 用 C 层单次 resize + paste 铺满四条边，实色矩形 paste 铺满四角（零逐像素 putpixel 循环）
    if m_top > 0:
        strip = im.crop((0, 0, w, 1))
        atlas.paste(strip if m_top == 1 else strip.resize((w, m_top), Image.NEAREST), (x, y - m_top))
    if m_bot > 0:
        strip = im.crop((0, h - 1, w, h))
        atlas.paste(strip if m_bot == 1 else strip.resize((w, m_bot), Image.NEAREST), (x, y + h))
    if m_lef > 0:
        strip = im.crop((0, 0, 1, h))
        atlas.paste(strip if m_lef == 1 else strip.resize((m_lef, h), Image.NEAREST), (x - m_lef, y))
    if m_rig > 0:
        strip = im.crop((w - 1, 0, w, h))
        atlas.paste(strip if m_rig == 1 else strip.resize((m_rig, h), Image.NEAREST), (x + w, y))
    if m_top > 0 and m_lef > 0:
        atlas.paste(im.getpixel((0, 0)), (x - m_lef, y - m_top, x, y))
    if m_top > 0 and m_rig > 0:
        atlas.paste(im.getpixel((w - 1, 0)), (x + w, y - m_top, x + w + m_rig, y))
    if m_bot > 0 and m_lef > 0:
        atlas.paste(im.getpixel((0, h - 1)), (x - m_lef, y + h, x, y + h + m_bot))
    if m_bot > 0 and m_rig > 0:
        atlas.paste(im.getpixel((w - 1, h - 1)), (x + w, y + h, x + w + m_rig, y + h + m_bot))


def _scale(im, tw, th):
    """整数倍盒式降采样 + BICUBIC 收尾：兼顾构建速度与微对比度，缩小图集与 w=320 单图的清晰度落差。"""
    from PIL import Image
    f = min(im.width // tw if tw else 1, im.height // th if th else 1)
    if f >= 2:
        im = im.reduce(f)
    if im.size != (tw, th):
        im = im.resize((tw, th), Image.BICUBIC)
    return im


def build(items, width, thumbs):
    """拼一张图集。items = [(id, m), ...]（调用方已保证 id 存在）。

    返回 (webp bytes, 清单 dict)，一条都拼不出来时返回 None。
    源图优先级：Eagle 自带缩略图（零成本）→ 单张路径已经生成过的同档缓存；
    两者都没有的条目（无缩略图的图片/视频）**跳过**，留给前端走单张路径。
    """
    from PIL import Image
    tiles, cells = [], []
    for iid, m in items:
        src = m.get("_thumb")
        if not src:
            cp = thumbs.cache_path(iid, width)
            src = str(cp) if cp and cp.is_file() else None
        if not src:
            continue
        try:
            with Image.open(src) as im:
                rgb = _clamp_ar(im.convert("RGB"))
                tw, th = short_edge_size(rgb.width, rgb.height, width)
                tiles.append((iid, _scale(rgb, tw, th)))
        except Exception:
            continue
    if not tiles:
        return None
    # FFDH 按高度降序打包（压缩 40%+ 无效黑边与显存占用），清单仍按原始输入顺序输出
    order_idx = sorted(range(len(tiles)), key=lambda i: (-tiles[i][1].height, -tiles[i][1].width))
    sorted_rects, aw, ah = pack([tiles[i][1].size for i in order_idx], pad=ATLAS_PAD)
    rects = [None] * len(tiles)
    for k, i in enumerate(order_idx):
        rects[i] = sorted_rects[k]
    atlas = Image.new("RGB", (aw, ah), (128, 128, 128))
    for (iid, im), (x, y, w, h) in zip(tiles, rects):
        _paste_extruded(atlas, im, x, y, margin=ATLAS_PAD // 2)
        cells.append({"id": iid, "x": x, "y": y, "w": w, "h": h})
    buf = io.BytesIO()
    atlas.save(buf, "WEBP", quality=QUALITY, method=METHOD)
    return buf.getvalue(), {"w": aw, "h": ah, "cells": cells}


class AtlasStore:
    """图集的落盘缓存 + 单个后台生成线程。

    请求路径只查缓存（未命中就回 503），生成一律丢给后台线程：Pillow 不释放 GIL，
    在请求线程里拼 100 张要 ~0.2s，一屏 9 块就能把正在滚的墙拖死。
    缓存文件放 ThumbProvider 的同一目录、统一 atlas_ 前缀 —— 于是既有的
    cache_stats / cache_clear（按 *.webp 非递归 glob）自动覆盖图集。
    """

    def __init__(self, cache_dir, thumbs):
        self.cache_dir = Path(cache_dir) if cache_dir else None
        self.thumbs = thumbs
        self.built = 0
        self.failed = 0
        self.deduped = 0
        # 单条优先级队列：0 = 客户端当场要的块，1 = 预生成。原先分两条 Queue、worker
        # 先 get_nowait(_urgent) 再阻塞在 _q.get() —— 8 个 worker 全堵在普通队列上时，
        # 后塞进 _urgent 的块没有任何人取，实测 8046ms 都轮不到。PriorityQueue.get()
        # 在 put 时会被唤醒并重挑最小项，紧急块最坏只等当前正在拼的那一块。
        self._q = PriorityQueue()
        self._urgent_n = 0          # 在队的紧急块数（stats 用）
        self._seq = 0               # 同优先级按入队顺序，保证 FIFO
        self._pending = set()
        self._lock = threading.Lock()
        self._workers = []

    # ---------- 路径与状态 ----------
    def _paths_for_key(self, k: str):
        if not self.cache_dir:
            return None, None
        return (self.cache_dir / ("atlas_%s.webp" % k),
                self.cache_dir / ("atlas_%s.json" % k))

    def paths(self, width, ids):
        if not self.cache_dir:
            return None, None
        return self._paths_for_key(key_of(width, ids))

    def _ready_key(self, k: str) -> bool:
        img, man = self._paths_for_key(k)
        return bool(img and man and img.is_file() and man.is_file())

    def ready(self, width, ids):
        if not self.cache_dir:
            return False
        return self._ready_key(key_of(width, ids))

    def stats(self):
        return {"enabled": bool(self.cache_dir), "built": self.built,
                "failed": self.failed, "deduped": self.deduped,
                "queued": self._q.qsize(), "urgent": self._urgent_n}

    # ---------- 排队 ----------
    def enqueue(self, width, ids, items, urgent: bool = False):
        """把一个图集丢进后台队列。已在缓存或已在队列里返回 False。

        urgent=True 是前端当场要的那一块（滚到哪要哪），排到预生成前面。
        """
        if not self.cache_dir:
            return False
        k = key_of(width, ids)
        if self._ready_key(k):
            return False
        with self._lock:
            if k in self._pending:
                self.deduped += 1
                return False
            self._pending.add(k)
            if urgent:
                self._urgent_n += 1
            self._seq += 1
            seq = self._seq
        self._q.put((0 if urgent else 1, seq, (width, list(ids), list(items), k)))
        self._ensure_worker()
        return True

    def prebuild(self, order, items, widths=(160,), chunk=100, delay=0.015, wait=1.5,
                 max_chunks=0):
        """后台并发预热全库通用图集（默认单档 160px，覆盖全缩放底图与图片墙全分辨率）。"""
        if not self.cache_dir:
            return False

        def run():
            if wait > 0:
                time.sleep(wait)
            limit = len(order) if not max_chunks else min(len(order), max_chunks * chunk)
            for w in widths:
                for i in range(0, limit, chunk):
                    ids = order[i:i + chunk]
                    if len(ids) < 8:
                        break
                    # 有界背压：避免万级图库启动瞬间向 PriorityQueue 灌入数百份完整条目切片
                    while True:
                        with self._lock:
                            q_pending = len(self._pending)
                        if q_pending < 64:
                            break
                        time.sleep(0.05)
                    if self.enqueue(w, ids, [(x, items[x]) for x in ids if x in items]):
                        if delay > 0:
                            time.sleep(delay)

        threading.Thread(target=run, name='atlas-prebuild', daemon=True).start()
        return True

    def _ensure_worker(self):
        with self._lock:
            self._workers = [t for t in self._workers if t.is_alive()]
            while len(self._workers) < WORKERS:
                t = threading.Thread(target=self._run,
                                     name="atlas-builder-%d" % (len(self._workers) + 1),
                                     daemon=True)
                self._workers.append(t)
                t.start()

    def _run(self):
        """常驻 worker：队列空时阻塞在 get()，优先级队列保证紧急块先出。"""
        while True:
            prio, _seq, job = self._q.get()
            width, _ids, items, k = job
            try:
                self._build(width, items, k)
            except Exception:
                with self._lock:
                    self.failed += 1
            finally:
                with self._lock:
                    self._pending.discard(k)
                    if prio == 0:
                        self._urgent_n -= 1
                self._q.task_done()

    def _build(self, width, items, k):
        out = build(items, width, self.thumbs)
        if not out:
            with self._lock:
                self.failed += 1
            return
        data, man = out
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        img, meta = self._paths_for_key(k)
        atomic_save(img, lambda tmp: tmp.write_bytes(data))
        atomic_write_json(man, meta)
        with self._lock:
            self.built += 1
        _p = getattr(self.thumbs, "maybe_prune", None)
        if callable(_p):
            try:
                _p()
            except Exception:
                pass
