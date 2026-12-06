r"""eagle_phash —— 感知哈希查重：dHash 指纹 → 汉明距离分组（近似重复）。

为什么还要一套：eagle_files_dup.find_duplicates 是「size 完全相同 → 组内比 sha1」，
只能回答「字节一模一样」。同一张图改过 EXIF、重存一次、缩放一档、从别的站点再下一遍，
size 就不同，永远进不了它的视野（A4-04）。

实现要点：
- 指纹 = dHash 64 位（9×8 灰度、比每行相邻像素），对亮度整体偏移 / 有损压缩 / 轻微
  重采样不敏感；纯色图会退化成全 0，这一点在文档里写清楚（同色图会被判成一组）。
- 源图优先用条目自带的 <name>_thumbnail.png（库内那张小图，已经在屏幕上看到的就是它），
  没有缩略图才读原文件；读不了（不是图 / 坏了）的条目直接跳过。
- 指纹只算一次：按「源文件的 (size, mtime_ns)」记账，落在**库外**的缓存目录里，
  库内全程只读（与 eagle_library 的索引缓存同一条纪律）。
- 分组用「多段分桶 + 并查集」，不是两两比 O(n²)：64 位切 4 段（阈值 ≤3）或 8 段
  （阈值 ≤7），汉明距离 ≤t 时 t+1 段里必有一段完全相同（鸽巢），所以只需在桶内
  比较候选。指纹相同的条目直接并起来，不参与桶内两两比。

CLI：python -X utf8 src/eagle_phash.py LIB [--threshold 3] [--min-size 1024]
     [--cache-dir DIR]
"""

from __future__ import annotations

import hashlib
import json
import os
import sys
from pathlib import Path

try:
    from eagle_atomic import atomic_write_json, jload
    from eagle_core import Library
    from eagle_files_util import _original_of
    from eagle_platform import library_key, same_path
except ImportError:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from eagle_atomic import atomic_write_json, jload     # noqa: E402
    from eagle_core import Library                        # noqa: E402
    from eagle_files_util import _original_of             # noqa: E402
    from eagle_platform import library_key, same_path     # noqa: E402

PHASH_VERSION = 1
HASH_BITS = 64
DEFAULT_THRESHOLD = 3
MAX_THRESHOLD = 7        # 8 段 8 位是分桶能保证住的极限（距离 ≤7）；再高分桶失效
MAX_GROUPS = 2000        # 报告上限，防止病态库把响应撑爆
MAX_BUCKET = 2000        # 单个桶参与两两比的不同指纹数上限（软护栏）


# --------------------------------------------------------------------------
# 指纹
# --------------------------------------------------------------------------

def dhash(path, size: int = 8) -> int | None:
    """图片 → 64 位 dHash；读不了（缺文件 / 不是图 / 坏了）返回 None。"""
    try:
        from PIL import Image
        with Image.open(path) as im:
            g = im.convert("L").resize((size + 1, size), Image.LANCZOS)
            px = g.tobytes()
    except Exception:
        return None
    bits = 0
    for row in range(size):
        base = row * (size + 1)
        for col in range(size):
            bit = 1 if px[base + col] < px[base + col + 1] else 0
            bits = (bits << 1) | bit
    return bits


def hamming(a: int, b: int) -> int:
    return (a ^ b).bit_count()


def _bands(h: int, width: int) -> list[int]:
    return [(h >> off) & ((1 << width) - 1) for off in range(0, HASH_BITS, width)]


def _find_groups(hashes: dict[str, int], threshold: int) -> list[list[str]]:
    """并查集分组；返回长度 ≥2 的组（组内元素 = 条目 id）。"""
    parent: dict[str, str] = {iid: iid for iid in hashes}

    def find(x: str) -> str:
        root = x
        while parent[root] != root:
            root = parent[root]
        while parent[x] != root:          # 路径压缩
            parent[x], x = root, parent[x]
        return root

    def union(a: str, b: str) -> None:
        ra, rb = find(a), find(b)
        if ra != rb:
            parent[rb] = ra

    by_hash: dict[int, list[str]] = {}
    for iid, h in hashes.items():
        by_hash.setdefault(h, []).append(iid)
    # 指纹完全相同的：一次并起来，不做两两比（纯色图会整批落在同一个指纹上）。
    for ids in by_hash.values():
        for other in ids[1:]:
            union(ids[0], other)

    if threshold > 0 and len(by_hash) > 1:
        width = 16 if threshold <= 3 else 8
        buckets: dict[tuple[int, int], list[int]] = {}
        for h in by_hash:
            for bi, seg in enumerate(_bands(h, width)):
                buckets.setdefault((bi, seg), []).append(h)
        for members in buckets.values():
            if len(members) < 2:
                continue
            if len(members) > MAX_BUCKET:     # 病态桶：只留正好相同的那些，放弃近似匹配
                continue
            for i in range(len(members)):
                for j in range(i + 1, len(members)):
                    ha, hb = members[i], members[j]
                    if hamming(ha, hb) <= threshold:
                        union(by_hash[ha][0], by_hash[hb][0])

    groups: dict[str, list[str]] = {}
    for iid in hashes:
        groups.setdefault(find(iid), []).append(iid)
    return [g for g in groups.values() if len(g) > 1]


# --------------------------------------------------------------------------
# 缓存（库外）
# --------------------------------------------------------------------------

def _cache_file(cache_dir, lib_path: Path) -> Path:
    return Path(cache_dir) / (library_key(lib_path, length=40) + ".json")


def _stat_pair(p) -> list | None:
    try:
        st = os.stat(p)
        return [st.st_size, st.st_mtime_ns]
    except OSError:
        return None


def _load_cache(cache_dir, lib_path: Path) -> dict:
    if not cache_dir:
        return {}
    try:
        raw = jload(_cache_file(cache_dir, lib_path))
    except Exception:
        return {}
    if not isinstance(raw, dict) or raw.get("version") != PHASH_VERSION:
        return {}
    if not same_path(raw.get("lib"), lib_path):
        return {}
    items = raw.get("items")
    return items if isinstance(items, dict) else {}


def _save_cache(cache_dir, lib_path: Path, items: dict) -> bool:
    if not cache_dir:
        return False
    try:
        Path(cache_dir).mkdir(parents=True, exist_ok=True)
        atomic_write_json({"version": PHASH_VERSION, "lib": str(lib_path),
                           "items": items}, _cache_file(cache_dir, lib_path))
        return True
    except Exception:
        return False


# --------------------------------------------------------------------------
# 扫描
# --------------------------------------------------------------------------

def find_similar(lib, threshold: int = DEFAULT_THRESHOLD, min_size: int = 0,
                 cache_dir=None, L: Library | None = None,
                 max_groups: int = MAX_GROUPS) -> dict:
    """近似重复报告。lib = 库路径（Path）；cache_dir = 库外状态目录（可为 None）。

    返回 {groups, dup_items, wasted, scanned, hashed, cached, skipped, threshold,
          min_size, capped}
    groups 每项：{size, count, keep, ids, names, paths, sizes, dist, wasted, thumb}
    —— 形状刻意与 eagle_files_dup.find_duplicates 对齐（多一个 dist / thumb），
    前端两套报告可以共用一套渲染。
    """
    if not isinstance(threshold, int) or threshold < 0 or threshold > MAX_THRESHOLD:
        raise ValueError("threshold 必须是 0…%d 的整数" % MAX_THRESHOLD)
    lib = Path(lib).resolve()
    if L is None:
        L = Library(lib)

    cached_map = _load_cache(cache_dir, lib)
    items_snap = list(L.items.items())
    alive_ids = {iid for iid, m in items_snap if not m.get("isDeleted")}
    # 保留仍存活条目的既有缓存（包括本轮因 size < min_size 被过滤掉的小图，避免覆盖丢失缓存）
    keep_cache: dict[str, list] = {k: v for k, v in cached_map.items() if k in alive_ids}
    cache_dirty = len(keep_cache) != len(cached_map)
    src_of: dict[str, Path] = {}
    meta_of: dict[str, dict] = {}
    hashes: dict[str, int] = {}
    to_hash: list[tuple[str, dict, Path, list]] = []
    hashed = cached = skipped = 0

    for iid, m in items_snap:
        if m.get("isDeleted"):
            continue
        # 先按元数据体积过滤，再 stat 文件系统（避免对被过滤的小图白打 stat）
        try:
            size = int(m.get("size") or 0)
        except (TypeError, ValueError):
            size = 0
        if size < min_size:
            continue
        src = m.get("_thumb") or _original_of(m)
        if not src:
            skipped += 1
            continue
        src = Path(src)
        key = _stat_pair(src)
        if key is None:
            skipped += 1
            continue
        old = cached_map.get(iid)
        if isinstance(old, list) and len(old) == 3 and old[0] == key[0] and old[1] == key[1]:
            hashes[iid] = int(old[2])
            keep_cache[iid] = old
            src_of[iid] = src
            meta_of[iid] = m
            cached += 1
        else:
            to_hash.append((iid, m, src, key))

    if to_hash:
        from concurrent.futures import ThreadPoolExecutor
        workers = max(2, min(8, os.cpu_count() or 4))
        with ThreadPoolExecutor(max_workers=workers) as ex:
            results = list(ex.map(lambda t: dhash(t[2]), to_hash))
        for (iid, m, src, key), h in zip(to_hash, results):
            if h is None:
                skipped += 1
                continue
            hashes[iid] = h
            keep_cache[iid] = [key[0], key[1], h]
            src_of[iid] = src
            meta_of[iid] = m
            hashed += 1
            cache_dirty = True

    if cache_dirty:
        _save_cache(cache_dir, lib, keep_cache)      # 仅在缓存确实变化时才落盘

    out: list[dict] = []
    for g in _find_groups(hashes, threshold):
        g.sort(key=lambda i: (meta_of[i].get("btime") or 0))
        keep = g[0]
        kh = hashes[keep]
        sizes = []
        for i in g:
            try:
                sizes.append(int(meta_of[i].get("size") or 0))
            except (TypeError, ValueError):
                sizes.append(0)
        base = sizes[0]
        out.append({
            "size": base,
            "count": len(g),
            "keep": keep,
            "ids": list(g),
            "names": [meta_of[i].get("name") for i in g],
            "paths": [str(src_of[i]) for i in g],
            "sizes": sizes,
            "dist": max(hamming(kh, hashes[i]) for i in g),
            "wasted": max(0, sum(sizes) - base),
            "thumb": [bool(meta_of[i].get("_thumb")) for i in g],
        })
    out.sort(key=lambda x: x["wasted"], reverse=True)
    capped = len(out) > max_groups
    if capped:
        out = out[:max_groups]
    return {
        "groups": out,
        "dup_items": sum(x["count"] - 1 for x in out),
        "wasted": sum(x["wasted"] for x in out),
        "scanned": len(hashes),
        "hashed": hashed,
        "cached": cached,
        "skipped": skipped,
        "threshold": threshold,
        "min_size": min_size,
        "capped": capped,
    }


def main(argv: list[str]) -> int:
    args = argv[1:]
    if not args:
        print(__doc__.strip().splitlines()[-3].strip())
        return 2
    lib = Path(args[0])
    threshold = DEFAULT_THRESHOLD
    min_size = 0
    cache_dir = None
    i = 1
    while i < len(args):
        a = args[i]
        if a == "--threshold" and i + 1 < len(args):
            threshold = int(args[i + 1]); i += 2
        elif a == "--min-size" and i + 1 < len(args):
            min_size = int(args[i + 1]); i += 2
        elif a == "--cache-dir" and i + 1 < len(args):
            cache_dir = args[i + 1]; i += 2
        else:
            print("未知参数：%s" % a, file=sys.stderr)
            return 2
    rep = find_similar(lib, threshold=threshold, min_size=min_size, cache_dir=cache_dir)
    json.dump(rep, sys.stdout, ensure_ascii=False, indent=1)
    print()
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
