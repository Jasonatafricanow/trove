#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
eagle_library —— 只读索引与查询（从 eagle_core.py 拆出）

搬运自 eagle_core.py：
    ID_RE / ITEM_JSON_RE / FILTER_RE   条目 id 校验与查询语法正则
    load_item                          单条目只读加载（不做全库遍历）
    Library                            把 .library 读进内存 + 派生/查询
    _resolve_child / _name_variants     文件名解析（精确优先 + NFC/NFD 兜底，macOS 移植新增）

依赖 eagle_atomic（jload / atomic_write_json）与 eagle_conditions（条件树求值）；单向、无环。
"""

from __future__ import annotations

import datetime
import hashlib
import heapq
import json
import marshal
import os
import random
import re
import sys
import threading
import time
import unicodedata
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from operator import attrgetter
from pathlib import Path

from eagle_atomic import atomic_write_bytes, atomic_write_json, jload
from eagle_exif import FIELD_PREFIX, ExifIndex, conditions_use_exif
from eagle_platform import library_key, same_path

_NAME_KEY = attrgetter("name")


ID_RE = re.compile(r"^[0-9A-Za-z_-]{1,128}$")
ITEM_JSON_RE = re.compile(r"images/([^/]+)\.info/metadata\.json$")
# 日期字段：与 eagle_conditions_spec 对齐，createTime / timestamp 分别映射至 btime / mtime。
DATE_FIELDS = ("btime", "mtime", "createTime", "timestamp")
_DATE_ALIAS = {"createTime": "btime", "createtime": "btime", "timestamp": "mtime"}
# 思维：标签/扩展名等是精确匹配，数值字段支持比较；!= 取反（右键排除走这条）
FILTER_RE = re.compile(
    r"^(tag|ext|name|url|annotation|folder|person|star|w|h|px|size"
    r"|btime|mtime|createTime|timestamp)\s*(>=|<=|!=|>|<|=|:)\s*(.+)$",
    re.I)

# 日期值：绝对（2026 / 2026-06 / 2026-06-05）与相对（7d / 2w / 3m / 1y）两种写法。
_REL_DATE_RE = re.compile(r"^(\d{1,4})\s*([dwmy])$", re.I)
_DATE_WORDS = ("今天", "昨天", "本周", "本月", "今年")


def _day_start(d: "datetime.date") -> int:
    """本地自然日的 0 点 → epoch 毫秒（与 eagle_types.local_date_of 同一份本地时区定义）。"""
    return int(time.mktime((d.year, d.month, d.day, 0, 0, 0, 0, 0, -1)) * 1000)


def _shift_months(d: "datetime.date", n: int) -> "datetime.date":
    """加减月份，日号超界时收到当月最后一天（1/31 + 1 个月 → 2/28）。"""
    y = d.year + (d.month - 1 + n) // 12
    m = (d.month - 1 + n) % 12 + 1
    ny, nm = (y + 1, 1) if m == 12 else (y, m + 1)
    last = (datetime.date(ny, nm, 1) - datetime.timedelta(days=1)).day
    return datetime.date(y, m, min(d.day, last))


def _shift_years(d: "datetime.date", n: int) -> "datetime.date":
    y = d.year + n
    try:
        return d.replace(year=y)
    except ValueError:                 # 2/29 → 平年落到 2/28
        return d.replace(year=y, month=2, day=28)


def parse_date_value(raw) -> tuple[int, int] | None:
    """查询语法里的日期值 → [起, 止] 毫秒闭区间；解析不了返回 None（该过滤词忽略）。

    : 与 = 都按「落在区间内」解释；> / >= / < / <= 按区间端点比较：
        btime>=2026-06-01   从这天 0 点起（含）
        btime<=2026-06-30   到这天 23:59:59.999（含）
        btime:2026-06       整个六月；btime:2026 整个 2026 年
      取值写法：2026 / 2026-06 / 2026-06-05 / 今天 / 昨天 / 本周 / 本月 / 今年 /
                7d（最近 7 天，含今天）/ 2w / 3m（最近 3 个月）/ 1y。
    """
    s = str(raw or "").strip()
    if not s:
        return None
    d0 = datetime.date.today()
    rel = _REL_DATE_RE.match(s)
    if rel:
        n, unit = int(rel.group(1)), rel.group(2).lower()
        if n <= 0:
            return None
        if unit == "d":
            start = d0 - datetime.timedelta(days=n - 1)
        elif unit == "w":
            start = d0 - datetime.timedelta(days=n * 7 - 1)
        elif unit == "m":
            start = _shift_months(d0, -n) + datetime.timedelta(days=1)
        else:
            start = _shift_years(d0, -n) + datetime.timedelta(days=1)
        return _day_start(start), _day_start(d0 + datetime.timedelta(days=1)) - 1
    if s in _DATE_WORDS:
        if s == "今天":
            start = d0
        elif s == "昨天":
            start = end0 = d0 - datetime.timedelta(days=1)
            return _day_start(start), _day_start(end0 + datetime.timedelta(days=1)) - 1
        elif s == "本周":
            start = d0 - datetime.timedelta(days=d0.isoweekday() - 1)
        elif s == "本月":
            start = d0.replace(day=1)
        else:
            start = d0.replace(month=1, day=1)
        return _day_start(start), _day_start(d0 + datetime.timedelta(days=1)) - 1
    mt = re.match(r"^(\d{4})(?:-(\d{1,2})(?:-(\d{1,2}))?)?$", s)
    if not mt:
        return None
    y = int(mt.group(1))
    mo = int(mt.group(2)) if mt.group(2) else None
    dy = int(mt.group(3)) if mt.group(3) else None
    if y < 1970 or y > 9999:
        return None
    try:
        if dy is not None:
            first = datetime.date(y, mo, dy)
            last = first
        elif mo is not None:
            first = datetime.date(y, mo, 1)
            last = _shift_months(first, 1) - datetime.timedelta(days=1)
        else:
            first = datetime.date(y, 1, 1)
            last = datetime.date(y, 12, 31)
    except ValueError:
        return None
    return _day_start(first), _day_start(last + datetime.timedelta(days=1)) - 1


def _name_variants(name: str) -> tuple[str, ...]:
    """name 的另一种 Unicode 归一化形式（NFC <-> NFD）；ASCII 短路免归一化。"""
    if not name or name.isascii():
        return ()
    nfc = unicodedata.normalize("NFC", name)
    nfd = unicodedata.normalize("NFD", name)
    out: list[str] = []
    for alt in (nfc, nfd):
        if alt != name and alt not in out:
            out.append(alt)
    return tuple(out)


def _resolve_child(parent: Path, name: str, names: set[str] | None = None) -> Path | None:
    """解析 parent 下的条目文件：精确匹配优先，未命中则试 NFC/NFD 与大小写不敏感匹配。

    兼容 Windows/macOS 混用或保留大写扩展名（如 metadata ext='jpg' 而磁盘为 IMG_001.JPG）。
    """
    if not name:
        return None
    ascii_name = name.isascii()
    if names is not None:
        if name in names:
            return parent / name
        if not ascii_name:
            for alt in _name_variants(name):
                if alt in names:
                    return parent / alt
        want_low = name.lower() if ascii_name else unicodedata.normalize("NFC", name).lower()
        for fn in names:
            fn_low = fn.lower() if fn.isascii() else unicodedata.normalize("NFC", fn).lower()
            if fn_low == want_low:
                return parent / fn
        return None
    if (parent / name).is_file():
        return parent / name
    if not ascii_name:
        for alt in _name_variants(name):
            if (parent / alt).is_file():
                return parent / alt
    want_low = name.lower() if ascii_name else unicodedata.normalize("NFC", name).lower()
    try:
        with os.scandir(parent) as it:
            for e in it:
                if e.is_file():
                    en = e.name
                    en_low = en.lower() if en.isascii() else unicodedata.normalize("NFC", en).lower()
                    if en_low == want_low:
                        return Path(e.path)
    except OSError:
        pass
    return None


def split_query(q: str) -> list[str]:
    """把查询串切成 token：空白分隔，双引号把一段包成**一个** token。

    引号只作分组用（切完就丢，不进值），所以带空格的标签/文件夹名/人物标签写成
    tag!="陈 小姐"、folder:"旧 照片" 也能整体传进来。不做转义：值里不能含引号。
    """
    out: list[str] = []
    buf: list[str] = []
    quoted = False
    for ch in q:
        if ch == '"':
            quoted = not quoted
        elif ch.isspace() and not quoted:
            if buf:
                out.append("".join(buf))
                buf = []
        else:
            buf.append(ch)
    if buf:
        out.append("".join(buf))
    return out

try:
    from eagle_conditions import (
        compile_conditions as _compile_conditions,
        matches as _conditions_matches,
    )
except ImportError:  # 允许作为脚本从别处 import 时兜底
    import sys as _sys
    _sys.path.insert(0, str(Path(__file__).resolve().parent))
    from eagle_conditions import (
        compile_conditions as _compile_conditions,
        matches as _conditions_matches,
    )


def _normalize_tag_groups(raw) -> list[dict]:
    """把库根 metadata.json 的 tagsGroups 规整成与 eagle_taggroup.taggroup_list 同形的清单。"""
    if not isinstance(raw, list):
        return []
    rows: list[dict] = []
    for g in raw:
        if not isinstance(g, dict):
            continue
        gid = str(g.get("id") or "").strip()
        if not gid:
            continue
        raw_tags = g.get("tags")
        if isinstance(raw_tags, str):
            raw_tags = [raw_tags]
        tags: list[str] = []
        if isinstance(raw_tags, (list, tuple)):
            seen: set[str] = set()
            for t in raw_tags:
                s = str(t or "").strip()
                if not s:
                    continue
                k = s.lower()
                if k in seen:
                    continue
                seen.add(k)
                tags.append(s)
        row: dict = {"id": gid, "name": str(g.get("name") or ""), "tags": tags}
        for k in ("color", "description"):
            if g.get(k):
                row[k] = g[k]
        rows.append(row)
    return rows


# 排序键表提升到模块级，避免每次 query() 重新构造 8 个 lambda
_SORT_KEYS = {
    "btime":    lambda m: (m.get("btime") or 0),
    "mtime":    lambda m: (m.get("mtime") or 0),
    "name":     lambda m: str(m.get("name") or "").lower(),
    "ext":      lambda m: (str(m.get("ext") or "").lower(), str(m.get("name") or "").lower()),
    "size":     lambda m: (m.get("size") or 0),
    "px":       lambda m: (m.get("_px") or 0),
    "star":     lambda m: (m.get("star") or 0),
    "duration": lambda m: (m.get("duration") or 0),
}

_SIZE_UNITS = (
    ("kb", 1024), ("mb", 1024 ** 2), ("gb", 1024 ** 3),
    ("k", 1024), ("m", 1024 ** 2), ("g", 1024 ** 3),
)


def _parse_num_filter(raw: str):
    """支持 4M / 500kb / 2GB 这类简写；解析不了返回 None。"""
    s = str(raw).strip().lower()
    try:
        for unit, mu in _SIZE_UNITS:
            if s.endswith(unit) and len(s) > len(unit):
                return float(s[:-len(unit)]) * mu
        return float(s)
    except (TypeError, ValueError):
        return None


def _compile_filters(filters: list, folder_names: dict | None = None,
                     folder_sets: dict | None = None) -> list:
    """把查询语法过滤词预编译成谓词列表（每条查询只解析一次数值 / 日期 / 小写串）。"""
    preds = []
    fnames = folder_names or {}
    fsets = folder_sets or {}
    for field, op, raw in filters:
        neg = op == "!="
        if field == "tag":
            val = raw.lower()
            if neg:
                preds.append(lambda m, v=val: not any(v == str(t).lower() for t in (m.get("tags") or ())))
            else:
                preds.append(lambda m, v=val: any(v == str(t).lower() for t in (m.get("tags") or ())))
        elif field == "name":
            val = raw.lower()
            if neg:
                preds.append(lambda m, v=val: v not in str(m.get("name") or "").lower())
            else:
                preds.append(lambda m, v=val: v in str(m.get("name") or "").lower())
        elif field == "url":
            val = raw.lower()
            if neg:
                preds.append(lambda m, v=val: v not in str(m.get("url") or "").lower())
            else:
                preds.append(lambda m, v=val: v in str(m.get("url") or "").lower())
        elif field == "annotation":
            val = raw.lower()
            if neg:
                preds.append(lambda m, v=val: v not in str(m.get("annotation") or "").lower())
            else:
                preds.append(lambda m, v=val: v in str(m.get("annotation") or "").lower())
        elif field == "person":
            val = raw.lower()
            if neg:
                preds.append(lambda m, v=val: not any(v == str(p).lower() for p in (m.get("_people") or ())))
            else:
                preds.append(lambda m, v=val: any(v == str(p).lower() for p in (m.get("_people") or ())))
        elif field == "ext":
            val = raw.lower()
            if neg:
                preds.append(lambda m, v=val: (m.get("ext") or "").lower() != v)
            else:
                preds.append(lambda m, v=val: (m.get("ext") or "").lower() == v)
        elif field == "folder":
            scope = fsets.get(raw)
            if scope:
                if neg:
                    preds.append(lambda m, sc=scope: not any(fid in sc for fid in (m.get("folders") or ())))
                else:
                    preds.append(lambda m, sc=scope: any(fid in sc for fid in (m.get("folders") or ())))
            else:
                rlow = raw.lower()
                def _fld_match(m, r=raw, rl=rlow, fn=fnames, ng=neg):
                    fids = m.get("folders") or ()
                    ok = False
                    for fid in fids:
                        if fid == r or str(fn.get(fid, "")).lower() == rl:
                            ok = True
                            break
                    return (not ok) if ng else ok
                preds.append(_fld_match)
        elif field in DATE_FIELDS:
            span = parse_date_value(raw)
            if span is None:
                continue
            lo, hi = span[0], span[1]
            if op == ">":
                preds.append(lambda m, f=field, h=hi, ng=neg: _date_cmp_gt(m, f, h, ng))
            elif op == ">=":
                preds.append(lambda m, f=field, l=lo, ng=neg: _date_cmp_ge(m, f, l, ng))
            elif op == "<":
                preds.append(lambda m, f=field, l=lo, ng=neg: _date_cmp_lt(m, f, l, ng))
            elif op == "<=":
                preds.append(lambda m, f=field, h=hi, ng=neg: _date_cmp_le(m, f, h, ng))
            else:
                preds.append(lambda m, f=field, l=lo, h=hi, ng=neg: _date_cmp_in(m, f, l, h, ng))
        else:
            target = _parse_num_filter(raw)
            if target is None:
                continue
            mkey = {"star": "star", "w": "width", "h": "height", "px": "_px"}.get(field, "size")
            if op == ">":
                preds.append(lambda m, k=mkey, t=target: _num_field(m, k) > t)
            elif op == ">=":
                preds.append(lambda m, k=mkey, t=target: _num_field(m, k) >= t)
            elif op == "<":
                preds.append(lambda m, k=mkey, t=target: _num_field(m, k) < t)
            elif op == "<=":
                preds.append(lambda m, k=mkey, t=target: _num_field(m, k) <= t)
            elif neg:
                preds.append(lambda m, k=mkey, t=target: _num_field(m, k) != t)
            else:
                preds.append(lambda m, k=mkey, t=target: _num_field(m, k) == t)
    return preds


def _num_field(m: dict, k: str) -> float:
    v = m.get(k)
    if not v:
        return 0.0
    if type(v) is int or type(v) is float:
        return float(v)
    try:
        return float(v)
    except (TypeError, ValueError):
        return 0.0


def _date_val_num(m: dict, field: str) -> float:
    key = _DATE_ALIAS.get(field, field)
    v = m.get(key)
    if not v:
        return 0.0
    if type(v) is int or type(v) is float:
        return float(v)
    try:
        return float(v)
    except (TypeError, ValueError):
        return 0.0


def _date_cmp_gt(m: dict, f: str, hi: float, neg: bool) -> bool:
    v = _date_val_num(m, f)
    ok = v > 0 and v > hi
    return (not ok) if neg else ok


def _date_cmp_ge(m: dict, f: str, lo: float, neg: bool) -> bool:
    v = _date_val_num(m, f)
    ok = v > 0 and v >= lo
    return (not ok) if neg else ok


def _date_cmp_lt(m: dict, f: str, lo: float, neg: bool) -> bool:
    v = _date_val_num(m, f)
    ok = v > 0 and v < lo
    return (not ok) if neg else ok


def _date_cmp_le(m: dict, f: str, hi: float, neg: bool) -> bool:
    v = _date_val_num(m, f)
    ok = v > 0 and v <= hi
    return (not ok) if neg else ok


def _date_cmp_in(m: dict, f: str, lo: float, hi: float, neg: bool) -> bool:
    v = _date_val_num(m, f)
    ok = v > 0 and lo <= v <= hi
    return (not ok) if neg else ok


def rand_window_order(rows: list[dict], spread: int, seed: int) -> list[dict]:
    """随机视图的窗口打散：结果集按 n*spread% 切成窗口，窗口内洗牌、窗口先后不变。

    spread 是「随机性」（0-100）：100 = 整池洗牌（真随机）；0 = 原顺序（等于不随机）；
    30 = 每 30% 一段内部随机，段与段的先后仍是默认排序。这样随机既不会永远只在同一段里
    打转（客户端洗牌只洗了首屏那 120 张），也不会把排序靠前的一批整个挤掉。

    seed 相同 → 顺序相同（前端「换一批」就是换 seed）；offset/limit 切片由调用方做。
    """
    n = len(rows)
    if n <= 1 or spread <= 0:
        return list(rows)
    size = max(1, int(round(n * spread / 100.0)))
    rnd = random.Random(seed)
    out: list[dict] = []
    for i in range(0, n, size):
        chunk = list(rows[i:i + size])
        rnd.shuffle(chunk)
        out.extend(chunk)
    return out


# --------------------------------------------------------------------------
# 只读索引
# --------------------------------------------------------------------------

def _px_of(m: dict) -> int:
    """width*height，缺省/被写坏（字符串等）时按 0 算（常规 int 走快速路径）。"""
    w = m.get("width")
    h = m.get("height")
    if type(w) is int and type(h) is int:
        return w * h
    def _n(v):
        try:
            return float(v)
        except (TypeError, ValueError):
            return 0.0
    return int(_n(w) * _n(h))


def _load_item_resolved(lib_r: Path, iid: str) -> dict | None:
    """内部单条目加载：lib_r 须为已 resolve 的库根 Path，避免高频调用重复解析路径。"""
    if not iid or not ID_RE.match(iid):
        return None
    d = lib_r / "images" / f"{iid}.info"
    mp = d / "metadata.json"
    if not mp.is_file():
        return None
    try:
        m = jload(mp)
    except Exception:
        return None
    if not isinstance(m, dict):
        return None
    m["_dir"] = d
    m["_meta_path"] = mp
    m["_id"] = iid
    name = str(m.get("name") or "")
    ext = (m.get("ext") or "").lower()
    m["_thumb"] = _resolve_child(d, f"{name}_thumbnail.png")
    m["_original"] = _resolve_child(d, f"{name}.{ext}") if ext else None
    m["_px"] = _px_of(m)
    return m


def load_item(lib: Path, iid: str) -> dict | None:
    """只读一个条目的 metadata，返回与 Library.load_items() 同形的 dict。

    Library() 会遍历 images/ 下所有 .info 目录（1500+ 条实测约 5s），
    而改名、改标签这类单条目写操作只需要一个条目。返回 None 表示这个
    id 在库里不存在（或目录名与 id 不一致）。
    """
    if not iid or not ID_RE.match(iid):
        return None
    return _load_item_resolved(Path(lib).expanduser().resolve(), iid)


def _read_item_dir(d):
    """并行读一条：metadata.json + 条目目录清单（只读，不碰 self）。"""
    d_path = d.path
    try:
        with open(os.path.join(d_path, "metadata.json"), "rb") as f:
            m = json.load(f)
    except Exception as e:
        return d, None, None, e
    try:
        with os.scandir(d_path) as it:
            files = {e.name for e in it if e.is_file()}
    except OSError:
        files = set()
    return d, m, files, None


# --------------------------------------------------------------------------
# 索引缓存（P1-4）：怨那 10265 条的冷启动 1.50s 里，1.49s 全花在重读 metadata.json
# --------------------------------------------------------------------------
#
# 缓存**只写库外**（调用方给的缓存目录，通常是 <state-dir>/libindex），库内一个字节
# 都不写；不给缓存目录（index_cache_dir=None）时行为与从前完全一样。
# 命中判据是「廉价指纹」：images/ 下的条目目录名 + 每个条目目录的 mtime + 库根
# metadata.json / tags.json / mtime.json 三个文件的 (size, mtime_ns)。算一次指纹约 20ms，
# 而重扫要 1.5s。指纹不匹配、缓存读不出来、结构不认识 —— 一律静默退回全量重扫：
# 缓存只负责快，「对不对」由「不匹配就重扫」保证。
INDEX_CACHE_VERSION = 2
# 冷扫完不立刻写：marshal dumps 虽然极快，依然延迟到首屏加载完成后由后台线程落盘。
INDEX_CACHE_WRITE_DELAY = 2.0
# EXIF 预热同理：整库解析实测 3.7s（怨那 10265 条）+ 1.1s stat，启动时立刻开跑会跟索引
# 扫描/首屏请求抢盘，等两秒再开。它只决定 camera/iso/光圈/焦距/快门 什么时候能筛出来，
# 冷启动一个字节的 EXIF 文件都不读。
EXIF_WARM_DELAY = 2.0


def _index_cache_file(cache_dir: Path, lib_path: Path) -> Path:
    """一个库一份缓存，文件名是库路径的 sha1（统一走 eagle_platform.library_key）。"""
    key = library_key(lib_path, length=40)
    return Path(cache_dir) / f"{key}.mcache"


def _same_shape(a: dict | None, b: dict | None) -> bool:
    """两份指纹的「结构」是否一致：条目名清单 + 库根三个文件（大小/时间）都没变。

    为什么不直接比整份指纹：Windows 上新写完的目录，mtime 要等这个目录**被打开**才
    落盘（实测：建完 .info 立刻读到的 mtime 比 listdir 之后小 1ms，中间怎么 sleep 都
    一样）。而冷扫正是在算完第一份指纹之后才去 listdir 每个条目目录 —— 所以第一份
    指纹天生比实际状态旧一拍，用它当缓存键的话下次启动必然不命中（实测 8 次只中 3 次）。
    结构一致时用第二轮（已落盘的）指纹，才是稳定的缓存键。

    反过来：扫描期间真有别的进程改了库（增删条目、改库根），结构就会变，这时宁可不写
    缓存。残留窗口：外部工具在扫描那 1.5s 内单独改某个条目目录的 metadata.json 且
    不碰库根（Eagle 与 Trove 自己都会更新 mtime.json）—— 那种情况下的记录可能被当成
    最新。为了一个纯加速缓存不值得再加一层逐条 stat。
    """
    if not a or not b:
        return False
    if [d[0] for d in a.get("dirs") or []] != [d[0] for d in b.get("dirs") or []]:
        return False
    return all(a.get(k) == b.get(k) for k in ("meta", "tags", "mtime"))


def _stat_pair(p: Path):
    """(size, mtime_ns)；文件不在就返回 None —— None 也是一个稳定的指纹值。"""
    try:
        s = os.stat(p)
    except OSError:
        return None
    return [int(s.st_size), int(s.st_mtime_ns)]


def _json_list(meta: dict, key: str, corrupt: list) -> list:
    """库根 metadata.json 里的对象数组字段：形状不对就在入口收敛成空数组。

    老写法 `meta.get(key) or []` 会把 dict 一路传下去，folder_create 走到
    `n.get("id")` 时抛 `AttributeError: 'str' object has no attribute 'get'`
    （N-8 实测：folders 写成对象）。这里只做「一定是 list[dict]」的归一，
    metadata.json 里的原始内容一个字节都不动。
    """
    v = meta.get(key)
    if v is None:
        return []
    if not isinstance(v, list):
        corrupt.append("%s: 不是数组（%s），已按空处理" % (key, type(v).__name__))
        return []
    out = [x for x in v if isinstance(x, dict)]
    if len(out) != len(v):
        corrupt.append("%s: %d 个成员不是对象，已跳过" % (key, len(v) - len(out)))
    return out


def compat_notes(meta: dict) -> list[str]:
    """给界面的库结构兼容提示（N-8）。

    只报「和我们的假设不符」的事实，不阻止使用 —— 未知键本来就原样保留
    （合成 5.0.0 库读写往返无损，见 A5 的 N-8 实测），这里针对的是会让功能
    静默错乱的那几种写法。措辞是给用户看的，不加内部术语。
    """
    out: list[str] = []
    ver = meta.get("applicationVersion")
    if not ver:
        out.append("库根 metadata.json 没有 applicationVersion，这个库可能不是 Eagle 写的")
    elif str(ver).split(".")[0] not in ("4", "5"):
        out.append("库是 Eagle %s 写的；本版本按 Eagle 4/5 的目录结构读写，不认识的字段会原样保留" % ver)
    for key in ("folders", "smartFolders"):
        v = meta.get(key)
        if v is not None and not isinstance(v, list):
            out.append("%s 不是数组（%s），已按空处理" % (key, type(v).__name__))
    return out


class Library:
    """把一个 Eagle 库读进内存。

    库内**全程只读**；唯一会写的只有库外的索引缓存，而且必须显式给 index_cache_dir
    （不给就一个字节都不写）。
    """

    def __init__(self, path: Path, index_cache_dir: Path | None = None) -> None:
        self.path = Path(path).expanduser().resolve()
        # 索引缓存目录（库外）。None = 不读也不写缓存，行为与从前一致。
        self.index_cache_dir = Path(index_cache_dir) if index_cache_dir else None
        self.cache_hit = False          # 本次 load_items 是否命中缓存（日志/测试用）
        self._cache_sig = None          # 冷扫那一份指纹，写缓存时原样带上
        self._cache_corrupt: list[str] = []
        self._cache_written = False     # 缓存只写一次（延迟线程与退出前补写会撞车）
        self._cache_write_lock = threading.Lock()
        self.rev = 0                    # 单调递增版本号，供 HTTP ETag 与查询缓存失效用
        self.items: dict[str, dict] = {}
        self.order: list[str] = []
        self._default_order: list[dict] | None = None
        self._default_order_ids: list[str] | None = None
        self._alive_bytes = 0
        self.folders: list[dict] = []
        self.smart_folders: list[dict] = []
        self.tag_groups: list[dict] = []
        self.tag_history: list[str] = []
        self.name = self.path.stem
        self.app_version = None
        self.modification_time = None
        self.corrupt: list[str] = []
        self.compat_notes: list[str] = []   # 给界面的库结构提示（N-8），load_meta 里算
        self.derived = None
        self.exif = (ExifIndex(self.index_cache_dir.parent / "exif", self.path)
                     if self.index_cache_dir is not None else None)
        self.load_meta()
        self.load_items()
        self.index()
        self.warm_exif()

    # ---- 读 ----
    def load_meta(self) -> None:
        try:
            meta = jload(self.path / "metadata.json")
        except Exception as e:
            self.corrupt.append(f"metadata.json: {e}")
            meta = {}
        if not isinstance(meta, dict):      # metadata.json 是 null/[]/"x" 时不崩库
            self.corrupt.append(f"metadata.json: 顶层不是对象（{type(meta).__name__}）")
            meta = {}
        self.folders = _json_list(meta, "folders", self.corrupt)
        self.smart_folders = _json_list(meta, "smartFolders", self.corrupt)
        self.tag_groups = _normalize_tag_groups(meta.get("tagsGroups"))
        self.name = meta.get("name") or self.path.stem
        self.app_version = meta.get("applicationVersion")
        self.modification_time = meta.get("modificationTime")
        self.compat_notes = compat_notes(meta)
        try:
            self.tag_history = (jload(self.path / "tags.json").get("historyTags") or [])
        except Exception:
            self.tag_history = []
        if hasattr(self, "children"):
            self._rebuild_folder_caches()
        self._default_order = None
        self.rev += 1

    def load_items(self) -> None:
        images = self.path / "images"
        if not images.is_dir():
            return
        try:
            with os.scandir(images) as it:
                entries = sorted(it, key=_NAME_KEY)
        except OSError:
            return
        # 同一次 scandir 既喂指纹也喂冷扫：命中就不再往下走（省 1.4s）。
        sig = self._cache_signature(entries) if self.index_cache_dir is not None else None
        if sig is not None and self._load_index_cache(sig):
            self.cache_hit = True
            return
        dirs = [d for d in entries if d.name.endswith(".info") and d.is_dir()]
        workers = max(4, min(16, os.cpu_count() or 4))
        with ThreadPoolExecutor(max_workers=workers) as ex:
            raw = list(ex.map(_read_item_dir, dirs, chunksize=32))
        corrupt_base = len(self.corrupt)
        for d, m, files, err in raw:
            if err is not None:
                self.corrupt.append(f"{d.name}/metadata.json: {err}")
                continue
            if not isinstance(m, dict):
                self.corrupt.append(f"{d.name}/metadata.json: 顶层不是对象（{type(m).__name__}）")
                continue
            iid = str(m.get("id") or d.name[:-5])
            if not ID_RE.match(iid):
                continue
            if iid in self.items:
                alt = d.name[:-5]
                self.corrupt.append(f"{d.name}: id {iid} 与已有条目重复")
                if not ID_RE.match(alt) or alt in self.items:
                    continue
                iid = alt
            name = m.get("name") or ""
            ext = (m.get("ext") or "").lower()
            dp = Path(d.path)
            mp = dp / "metadata.json"
            m["_dir"] = dp
            m["_meta_path"] = mp
            m["_id"] = iid
            m["_thumb"] = _resolve_child(dp, f"{name}_thumbnail.png", files)
            m["_original"] = _resolve_child(dp, f"{name}.{ext}", files) if ext else None
            m["_px"] = _px_of(m)
            if self.derived is not None:
                self._attach_people(m, iid)
            if self.exif is not None:
                self.exif.attach(m, iid)
            self.items[iid] = m
            self.order.append(iid)
        # Windows NTFS 目录 mtime 会延迟落盘，需重扫描 entries2；POSIX 同步落盘直接复用 sig。
        if sig is not None:
            if os.name == "nt":
                try:
                    with os.scandir(images) as it:
                        entries2 = sorted(it, key=lambda e: e.name)
                    sig2 = self._cache_signature(entries2)
                except OSError:
                    sig2 = None
                if _same_shape(sig, sig2):
                    self._cache_sig = sig2
                    self._cache_corrupt = list(self.corrupt[corrupt_base:])
                    self._schedule_index_cache_write()
            else:
                self._cache_sig = sig
                self._cache_corrupt = list(self.corrupt[corrupt_base:])
                self._schedule_index_cache_write()

    # ---- 索引缓存（库外，纯加速；任何异常都不影响功能）----
    def _attach_people(self, m: dict, iid: str) -> None:
        """注入库外派生字段（人脸）。冷扫与缓存命中两条路都走它，保证结果一致。"""
        try:
            m["_people"] = self.derived.people_of(iid)
        except Exception:
            m["_people"] = []

    def _cache_signature(self, entries) -> dict | None:
        """entries（按文件名排好序的 DirEntry 列表）对应的廉价指纹（单线程顺序扫描最省开销）。"""
        dirs = []
        dirs_append = dirs.append
        for e in entries:
            if not e.name.endswith(".info") or not e.is_dir():
                continue
            try:
                dirs_append((e.name, e.stat(follow_symlinks=False).st_mtime_ns))
            except OSError:
                return None
        return {"dirs": dirs,
                "meta": _stat_pair(self.path / "metadata.json"),
                "tags": _stat_pair(self.path / "tags.json"),
                "mtime": _stat_pair(self.path / "mtime.json")}

    def _load_index_cache(self, sig: dict) -> bool:
        """指纹匹配就把条目装回内存并返回 True；任何异常/不匹配都返回 False（静默冷扫）。"""
        try:
            cf = _index_cache_file(self.index_cache_dir, self.path)
            d = marshal.loads(cf.read_bytes())
        except Exception:
            return False
        if not isinstance(d, dict) or d.get("version") != INDEX_CACHE_VERSION:
            return False
        if d.get("py") != [sys.version_info[0], sys.version_info[1]]:
            return False
        if not same_path(d.get("lib"), self.path) or d.get("sig") != sig:
            return False
        recs = d.get("items")
        if not isinstance(recs, list) or not recs:
            return False
        items: dict[str, dict] = {}
        order: list[str] = []
        order_append = order.append
        p_cls = Path
        id_match = ID_RE.match
        has_derived = self.derived is not None
        has_exif = self.exif is not None
        attach_people = self._attach_people if has_derived else None
        exif_attach = self.exif.attach if has_exif else None
        for r in recs:
            if not isinstance(r, dict):
                return False
            iid = r.get("_id")
            if not isinstance(iid, str) or not id_match(iid) or iid in items:
                return False
            v = r.get("_dir")
            if v is not None:
                r["_dir"] = p_cls(v)
            v = r.get("_meta_path")
            if v is not None:
                r["_meta_path"] = p_cls(v)
            v = r.get("_thumb")
            if v is not None:
                r["_thumb"] = p_cls(v)
            v = r.get("_original")
            if v is not None:
                r["_original"] = p_cls(v)
            if has_derived:
                attach_people(r, iid)
            if has_exif:
                exif_attach(r, iid)
            items[iid] = r
            order_append(iid)
        self.items = items
        self.order = order
        c = d.get("corrupt")
        if isinstance(c, list):
            self.corrupt.extend(str(x) for x in c)
        return True

    def write_index_cache(self) -> bool:
        """把当前内存索引按冷扫时的指纹写进缓存；没给缓存目录/没扫过就返回 False。"""
        if self.index_cache_dir is None or self._cache_sig is None:
            return False
        with self._cache_write_lock:
            if self._cache_written:
                return False
            ok = self._write_index_cache_locked()
            if ok:
                self._cache_written = True
            return ok

    def _write_index_cache_locked(self) -> bool:
        recs = []
        recs_append = recs.append
        for iid in self.order:
            m = self.items.get(iid)
            if m is None:
                continue
            r = dict(m)
            # 派生与运行时缓存字段不落盘
            r.pop("_people", None)
            r.pop("_brief", None)
            r.pop("_search_blob", None)
            for k in [k for k in r if k.startswith(FIELD_PREFIX)]:
                r.pop(k, None)
            for k in ("_dir", "_meta_path", "_thumb", "_original"):
                v = r.get(k)
                if v is not None:
                    r[k] = str(v)
            recs_append(r)
        payload = {"version": INDEX_CACHE_VERSION,
                   "py": [sys.version_info[0], sys.version_info[1]],
                   "lib": str(self.path),
                   "sig": self._cache_sig,
                   "corrupt": list(self._cache_corrupt),
                   "items": recs}
        try:
            f = _index_cache_file(self.index_cache_dir, self.path)
            f.parent.mkdir(parents=True, exist_ok=True)
            atomic_write_bytes(marshal.dumps(payload), f)
        except Exception:
            return False
        return True

    def _schedule_index_cache_write(self) -> None:
        try:
            threading.Thread(target=self._index_cache_write_later, daemon=True,
                             name="index-cache").start()
        except Exception:
            pass

    def _index_cache_write_later(self) -> None:
        time.sleep(INDEX_CACHE_WRITE_DELAY)
        self.write_index_cache()

    def refresh_derived(self) -> None:
        """重新注入库外派生字段（人脸归属），**不重读任何 metadata.json**。"""
        if self.derived is None:
            return
        for iid, m in self.items.items():
            try:
                m["_people"] = self.derived.people_of(iid)
            except Exception:
                m["_people"] = []
            m.pop("_brief", None)
            m.pop("_search_blob", None)
        self._default_order = None
        self.rev += 1

    def warm_exif(self) -> None:
        """后台预热 EXIF 缓存（延迟启动，别跟冷启动抢盘）；没接 EXIF 就什么都不做。"""
        if self.exif is not None:
            self.exif.warm(self.items, self.order, delay=EXIF_WARM_DELAY)

    @staticmethod
    def _safe_int(v) -> int:
        try:
            return int(v or 0)
        except (TypeError, ValueError, OverflowError):
            return 0

    @staticmethod
    def _star_bucket(m: dict) -> int:
        st = m.get("star") or 0
        if type(st) is not int:
            try:
                st = int(st)
            except (TypeError, ValueError):
                st = 0
        return 0 if st < 0 else (5 if st > 5 else st)

    @staticmethod
    def _item_fids(m: dict) -> tuple[str, ...]:
        flds = m.get("folders") or ()
        if not flds:
            return ()
        out: list[str] = []
        seen: set[str] | None = None
        id_match = ID_RE.match
        for fid in flds:
            if isinstance(fid, str) and id_match(fid):
                if len(flds) > 1:
                    if seen is None:
                        seen = set()
                    if fid in seen:
                        continue
                    seen.add(fid)
                out.append(fid)
        return tuple(out)

    @staticmethod
    def _has_hashkey_leak(m: dict) -> bool:
        pals = m.get("palettes")
        if isinstance(pals, list):
            for x in pals:
                if isinstance(x, dict) and "$hashKey" in x:
                    return True
        return False

    def _index_delta(self, iid: str, m: dict, sign: int) -> None:
        """按 +1 / -1 增量增删单条目在所有内存倒排索引与计数中的贡献。"""
        has_orig = bool(m.get("_original"))
        ext = m.get("ext") or ""
        if has_orig:
            self._stats_cache["withOriginal"] += sign
        elif ext:
            if sign > 0:
                self._missing_ids.add(iid)
            else:
                self._missing_ids.discard(iid)
        if not m.get("_thumb"):
            self._stats_cache["noThumbFile"] += sign
            k_nt = "noThumbFlagged" if m.get("noThumbnail") else "noThumbUnmarked"
            self._stats_cache[k_nt] += sign
        if self._has_hashkey_leak(m):
            self._stats_cache["hashkeyLeak"] += sign

        if m.get("isDeleted"):
            if sign > 0:
                if iid not in self._deleted_set:
                    self._deleted_set.add(iid)
                    self._deleted_ids.append(iid)
            else:
                if iid in self._deleted_set:
                    self._deleted_set.discard(iid)
                    self._deleted_ids = [x for x in self._deleted_ids if x in self._deleted_set]
            self._deleted_count = len(self._deleted_set)
            return

        self._alive_count += sign
        self._alive_bytes += sign * self._safe_int(m.get("size"))
        if not has_orig and ext:
            self._missing_alive_count += sign
        sb = self._star_bucket(m)
        self._star_counts[sb] += sign

        flds = m.get("folders") or ()
        if not flds:
            self._unfiled_count += sign
            (self._unfiled_ids.add if sign > 0 else self._unfiled_ids.discard)(iid)
        else:
            for fid in self._item_fids(m):
                if sign > 0:
                    self.children[fid].add(iid)
                else:
                    s = self.children.get(fid)
                    if s is not None:
                        s.discard(iid)

        raw_tags = m.get("tags")
        if isinstance(raw_tags, str):
            raw_tags = (raw_tags,)
        if not raw_tags:
            self._untagged_count += sign
            (self._untagged_ids.add if sign > 0 else self._untagged_ids.discard)(iid)
        else:
            seen_t: set[str] | None = None
            for t in raw_tags:
                if not isinstance(t, str):
                    continue
                key = t.lower()
                if len(raw_tags) > 1:
                    if seen_t is None:
                        seen_t = set()
                    if key in seen_t:
                        continue
                    seen_t.add(key)
                if sign > 0:
                    self.tags[t] += 1
                    self.tag_names.setdefault(key, t)
                    self.tag_items[key].add(iid)
                else:
                    cur_c = self.tags.get(t, 0) - 1
                    if cur_c <= 0:
                        self.tags.pop(t, None)
                    else:
                        self.tags[t] = cur_c
                    s = self.tag_items.get(key)
                    if s is not None:
                        s.discard(iid)
                        if not s:
                            del self.tag_items[key]
                            self.tag_names.pop(key, None)

        ek = ext or "?"
        if sign > 0:
            self.exts[ek] += 1
        else:
            cur_e = self.exts.get(ek, 0) - 1
            if cur_e <= 0:
                self.exts.pop(ek, None)
            else:
                self.exts[ek] = cur_e
        ext_lc = ext.lower() if isinstance(ext, str) else ""
        if ext_lc:
            if sign > 0:
                self.ext_items[ext_lc].add(iid)
            else:
                s = self.ext_items.get(ext_lc)
                if s is not None:
                    s.discard(iid)
                    if not s:
                        del self.ext_items[ext_lc]

    def index(self) -> None:
        children: dict[str, set[str]] = defaultdict(set)
        tags_cnt: Counter = Counter()
        tag_items: dict[str, set[str]] = defaultdict(set)
        exts_cnt: Counter = Counter()
        ext_items: dict[str, set[str]] = defaultdict(set)
        tag_names: dict[str, str] = {}
        order_pos: dict[str, int] = {}
        deleted_ids: list[str] = []
        deleted_set: set[str] = set()
        missing_ids: set[str] = set()
        untagged_ids: set[str] = set()
        unfiled_ids: set[str] = set()
        star_counts = [0, 0, 0, 0, 0, 0]
        alive_count = unfiled_count = untagged_count = missing_alive = alive_bytes = 0
        no_thumb_file = no_thumb_flagged = no_thumb_unmarked = hashkey_leak = with_original = 0

        items = self.items
        id_match = ID_RE.match
        for pos, iid in enumerate(self.order):
            order_pos[iid] = pos
            m = items[iid]
            has_orig = bool(m.get("_original"))
            ext = m.get("ext") or ""
            if has_orig:
                with_original += 1
            elif ext:
                missing_ids.add(iid)
            if not m.get("_thumb"):
                no_thumb_file += 1
                if m.get("noThumbnail"):
                    no_thumb_flagged += 1
                else:
                    no_thumb_unmarked += 1
            if self._has_hashkey_leak(m):
                hashkey_leak += 1

            if m.get("isDeleted"):
                deleted_ids.append(iid)
                deleted_set.add(iid)
                continue

            alive_count += 1
            alive_bytes += self._safe_int(m.get("size"))
            if not has_orig and ext:
                missing_alive += 1
            star_counts[self._star_bucket(m)] += 1

            flds = m.get("folders") or ()
            if not flds:
                unfiled_count += 1
                unfiled_ids.add(iid)
            else:
                seen_f = None
                for fid in flds:
                    if isinstance(fid, str) and id_match(fid):
                        if len(flds) > 1:
                            if seen_f is None:
                                seen_f = set()
                            if fid in seen_f:
                                continue
                            seen_f.add(fid)
                        children[fid].add(iid)

            raw_tags = m.get("tags")
            if isinstance(raw_tags, str):
                raw_tags = (raw_tags,)
            if not raw_tags:
                untagged_count += 1
                untagged_ids.add(iid)
            else:
                seen_t = None
                for t in raw_tags:
                    if not isinstance(t, str):
                        continue
                    key = t.lower()
                    tags_cnt[t] += 1
                    tag_names.setdefault(key, t)
                    if len(raw_tags) > 1:
                        if seen_t is None:
                            seen_t = set()
                        if key in seen_t:
                            continue
                        seen_t.add(key)
                    tag_items[key].add(iid)
            exts_cnt[ext or "?"] += 1
            if isinstance(ext, str) and ext:
                ext_items[ext.lower()].add(iid)

        self.children = children
        self.tags = tags_cnt
        self.tag_items = tag_items
        self.exts = exts_cnt
        self.ext_items = ext_items
        self.tag_names = tag_names
        self._order_pos = order_pos
        self._order_set = set(order_pos)
        self._alive_count = alive_count
        self._alive_bytes = alive_bytes
        self._deleted_ids = deleted_ids
        self._deleted_set = deleted_set
        self._deleted_count = len(deleted_ids)
        self._unfiled_count = unfiled_count
        self._unfiled_ids = unfiled_ids
        self._untagged_count = untagged_count
        self._untagged_ids = untagged_ids
        self._star_counts = star_counts
        self._missing_ids = missing_ids
        self._missing_alive_count = missing_alive
        self._default_order = None
        self._stats_cache = {
            "noThumbFile": no_thumb_file,
            "noThumbFlagged": no_thumb_flagged,
            "noThumbUnmarked": no_thumb_unmarked,
            "hashkeyLeak": hashkey_leak,
            "withOriginal": with_original,
        }
        self._rebuild_folder_caches()
        self.rev += 1

    def _rebuild_folder_caches(self) -> None:
        """单趟 DFS 预建文件夹节点表 / 名字表 / 扁平列表（含子树去重计数）与条件上下文。"""
        nodes_map: dict[str, dict] = {}
        names_map: dict[str, str] = {}
        name_to_id: dict[str, str] = {}
        flat_list: list[dict] = []
        children = self.children

        def walk(nodes: list, depth: int) -> set[str]:
            union_ids: set[str] = set()
            for n in nodes:
                fid = n.get("id")
                name = n.get("name")
                if fid:
                    nodes_map[fid] = n
                    names_map[fid] = name or ""
                    low = str(name or "").lower()
                    if low and low not in name_to_id:
                        name_to_id[low] = fid
                own_set = children.get(fid, ())
                slot = len(flat_list)
                flat_list.append({"id": fid, "name": name, "depth": depth,
                                  "count": 0, "own": len(own_set)})
                sub_ids = set(own_set)
                ch = n.get("children") or ()
                if ch:
                    sub_ids |= walk(ch, depth + 1)
                flat_list[slot]["count"] = len(sub_ids)
                union_ids |= sub_ids
            return union_ids

        walk(self.folders, 0)
        self._folder_nodes = nodes_map
        self._folder_names = names_map
        self._folder_name_to_id = name_to_id
        self._descendants_cache: dict[str, set[str]] = {}
        self._flat_folders = flat_list
        self._condition_ctx = {"folder_names": names_map}

    def apply_rename(self, iid: str, new_name: str) -> bool:
        """改名后的增量刷新：只动这一个条目。"""
        m = self.items.get(iid)
        if not m or not new_name:
            return False
        d = m.get("_dir")
        if d is None:
            return False
        ext = (m.get("ext") or "").lower()
        old_orig = bool(m.get("_original"))
        old_thumb = bool(m.get("_thumb"))
        m["name"] = new_name
        m["_thumb"] = _resolve_child(d, f"{new_name}_thumbnail.png")
        m["_original"] = _resolve_child(d, f"{new_name}.{ext}") if ext else None
        m.pop("_brief", None)
        m.pop("_search_blob", None)
        new_orig = bool(m["_original"])
        new_thumb = bool(m["_thumb"])
        if old_orig != new_orig:
            delta = 1 if new_orig else -1
            self._stats_cache["withOriginal"] += delta
            if ext:
                if new_orig:
                    self._missing_ids.discard(iid)
                    if not m.get("isDeleted"):
                        self._missing_alive_count = max(0, self._missing_alive_count - 1)
                else:
                    self._missing_ids.add(iid)
                    if not m.get("isDeleted"):
                        self._missing_alive_count += 1
        if old_thumb != new_thumb:
            delta = -1 if new_thumb else 1
            self._stats_cache["noThumbFile"] += delta
            if m.get("noThumbnail"):
                self._stats_cache["noThumbFlagged"] += delta
            else:
                self._stats_cache["noThumbUnmarked"] += delta
        self._default_order = None
        self.rev += 1
        return True

    def drop_items(self, ids) -> int:
        """把若干条目从内存索引里移除（它们的 .info 已被搬出库）。"""
        n = 0
        for iid in ids or []:
            if self.items.pop(iid, None) is not None:
                n += 1
        if n:
            self.order = [i for i in self.order if i in self.items]
            self.index()
        return n

    def apply_meta(self, iid: str, reindex: bool = True) -> bool:
        """单条目写完后 O(1) 增量刷回内存索引，不必重扫全库 O(N) 索引。

        reindex=False 用于批量刷新：调用方刷完多个条目后自己调一次 index()。
        """
        m = _load_item_resolved(self.path, iid)
        if m is None:
            return False
        old_m = self.items.get(iid)
        if iid not in self._order_set:
            self._order_pos[iid] = len(self.order)
            self._order_set.add(iid)
            self.order.append(iid)
        if self.derived is not None:
            try:
                m["_people"] = self.derived.people_of(iid)
            except Exception:
                m["_people"] = []
        if self.exif is not None:
            self.exif.attach(m, iid)
        self.items[iid] = m
        self._default_order = None
        if reindex:
            if old_m is not None:
                self._index_delta(iid, old_m, -1)
            self._index_delta(iid, m, +1)
            if (old_m is None
                    or (old_m.get("folders") or ()) != (m.get("folders") or ())
                    or bool(old_m.get("isDeleted")) != bool(m.get("isDeleted"))):
                self._rebuild_folder_caches()
            self.rev += 1
        else:
            self.rev += 1
        return True

    def reload_meta_only(self) -> "Library":
        """返回一个只重读了库级配置的新实例，items 沿用当前内存。"""
        new = object.__new__(Library)
        new.__dict__.update(self.__dict__)
        new.corrupt = list(self.corrupt)
        new.load_meta()
        new.index()
        return new

    # ---- 派生 ----
    def flat_folders(self) -> list[dict]:
        """文件夹列表。count = 含子文件夹的条目总数（去重），own = 直接挂在本文件夹下的条目数。"""
        return [dict(f) for f in self._flat_folders]

    def folder_nodes(self) -> dict[str, dict]:
        return dict(self._folder_nodes)

    def smartfolder(self, sf_id: str) -> dict | None:
        """按 id 找一个智能文件夹（Eagle 存在 metadata.json 的 smartFolders 里）。"""
        for s in self.smart_folders:
            if s.get("id") == sf_id:
                return s
        return None

    def descendants(self, fid: str) -> set[str]:
        cached = self._descendants_cache.get(fid)
        if cached is not None:
            return set(cached)
        nodes = self._folder_nodes
        ids = {fid}
        stack = [fid]
        while stack:
            cur = stack.pop()
            node = nodes.get(cur)
            if not node:
                continue
            for ch in (node.get("children") or ()):
                cid = ch.get("id")
                if cid and cid not in ids:
                    ids.add(cid)
                    stack.append(cid)
        self._descendants_cache[fid] = ids
        return set(ids)

    def folder_scope(self, raw: str) -> set[str]:
        """folder: 记号的值（文件夹 id 或名字）→ 子树 id 集合，与 folder 参数同语义。"""
        raw = str(raw or "").strip()
        if not raw:
            return set()
        if raw in self._folder_nodes:
            return self.descendants(raw)
        fid = self._folder_name_to_id.get(raw.lower())
        if fid:
            return self.descendants(fid)
        return set()

    def missing_ids(self) -> set[str]:
        """原文件不在磁盘上的条目 id（Eagle 的「缺失的文件」）。"""
        return set(self._missing_ids)

    def summary_stats(self) -> dict:
        """O(1) 返回库级统计摘要（HTTP /api/stats 与 MCP stats 共用单一事实源）。"""
        st = self._stats_cache
        return {
            "path": str(self.path),
            "name": self.name,
            "items": len(self.order),
            "deleted": self._deleted_count,
            "noThumbFile": st["noThumbFile"],
            "noThumbFlagged": st["noThumbFlagged"],
            "noThumbUnmarked": st["noThumbUnmarked"],
            "hashkeyLeak": st["hashkeyLeak"],
            "withOriginal": st["withOriginal"],
            "distinctTags": len(self.tags),
            "folders": len(self._flat_folders),
            "corrupt": self.corrupt[:5],
        }

    # ---- 查询 ----
    def condition_ctx(self) -> dict:
        """条件求值需要的上下文：文件夹 id → 名字（folderName 属性要用）。"""
        return self._condition_ctx

    def _get_default_order(self) -> list[dict]:
        """缓存默认视图（存活项、btime_desc）的有序对象列表，O(1) 响应默认分页。"""
        cached = self._default_order
        if cached is not None:
            return cached
        items = self.items
        alive = [items[iid] for iid in self.order if not items[iid].get("isDeleted")]
        alive.sort(key=_SORT_KEYS["btime"], reverse=True)
        self._default_order = alive
        self._default_order_ids = None
        return alive

    def _get_default_order_ids(self) -> list[str]:
        """缓存默认视图（存活项、btime_desc）的有序 ID 列表，供过滤直扫复用。"""
        alive = self._get_default_order()
        ids = self._default_order_ids
        if ids is None:
            ids = [m["_id"] for m in alive]
            self._default_order_ids = ids
        return ids

    def _query_exec(self, *, folder: str | None = None, tag: str | None = None,
                    ext: str | None = None, q: str | None = None,
                    sort: str = "btime_desc", offset: int = 0, limit: int | None = None,
                    include_deleted: bool = False, deleted_only: bool = False,
                    untagged: bool = False, unfiled: bool = False,
                    ids: list[str] | None = None, missing: bool = False,
                    conditions=None, need_bytes: bool = False) -> tuple[list[dict], int, int]:
        if deleted_only:
            include_deleted = True

        field, _, direction = str(sort or "").partition("_")
        if field not in _SORT_KEYS:
            field, direction = "btime", "desc"
        elif direction not in ("asc", "desc"):
            direction = "desc"

        # 1) 默认无筛选且 btime_desc：直接切片 O(1) 缓存视图
        if (not folder and not tag and not ext and not q and not untagged
                and not unfiled and not missing and not conditions
                and not include_deleted and not deleted_only and ids is None
                and field == "btime" and direction == "desc"):
            alive = self._get_default_order()
            total = len(alive)
            page = alive if limit is None else alive[offset:offset + limit]
            return page, total, (self._alive_bytes if need_bytes else 0)

        folder_ids = self.descendants(folder) if folder else None
        cond_pred = None
        if conditions:
            cond_ctx = self._condition_ctx
            if self.exif is not None and conditions_use_exif(conditions):
                self.exif.ensure(self.items, self.order)
                self.warm_exif()
            cond_pred = _compile_conditions(conditions, cond_ctx)
        terms: list[str] = []
        raw_filters: list[tuple[str, str, str]] = []
        if q:
            for tok in split_query(q):
                mt = FILTER_RE.match(tok)
                if mt:
                    raw_filters.append((mt.group(1).lower(), mt.group(2), mt.group(3)))
                else:
                    terms.append(tok.lower())
        id_filter = set(ids) if ids is not None else None
        if id_filter is not None and not id_filter:
            return [], 0, 0

        filter_preds = ()
        if raw_filters:
            has_folder_f = any(f[0] == "folder" for f in raw_filters)
            folder_names = self._folder_names if has_folder_f else None
            folder_sets = {raw: self.folder_scope(raw) for f, _op, raw in raw_filters if f == "folder"} if has_folder_f else None
            filter_preds = tuple(_compile_filters(raw_filters, folder_names, folder_sets))

        tag_low = tag.lower() if tag else None
        ext_low = ext.lower() if ext else None
        missing_set = self._missing_ids if missing else None

        # 2) 从内存倒排索引挑选最小候选集，尽可能跳过全库扫描
        items = self.items
        skip_deleted_check = False
        skip_tag_check = False
        skip_folder_check = False
        skip_id_check = False
        skip_missing_check = False
        skip_ext_check = False
        skip_untagged_check = False
        skip_unfiled_check = False

        cand_sets: list[tuple[str, object]] = []
        if deleted_only:
            cand_sets.append(("deleted", self._deleted_set))
        if id_filter is not None:
            cand_sets.append(("id", id_filter))
        if missing_set is not None:
            cand_sets.append(("missing", missing_set))
        if not include_deleted:
            if tag_low is not None:
                cand_sets.append(("tag", self.tag_items.get(tag_low, ())))
            if ext_low is not None:
                cand_sets.append(("ext", self.ext_items.get(ext_low, ())))
            if untagged:
                cand_sets.append(("untagged", self._untagged_ids))
            if unfiled:
                cand_sets.append(("unfiled", self._unfiled_ids))
            if folder_ids is not None:
                if len(folder_ids) == 1:
                    cand_sets.append(("folder", self.children.get(folder, ())))
                else:
                    merged: set[str] = set()
                    ch = self.children
                    for fid in folder_ids:
                        s = ch.get(fid)
                        if s:
                            merged.update(s)
                    cand_sets.append(("folder", merged))
            for f_name, f_op, f_raw in raw_filters:
                if f_op in (":", "="):
                    if f_name == "tag":
                        cand_sets.append(("q_tag", self.tag_items.get(f_raw.lower(), ())))
                    elif f_name == "ext":
                        cand_sets.append(("q_ext", self.ext_items.get(f_raw.lower(), ())))

        already_sorted = False
        cand_ids = self.order
        if cand_sets:
            kind, best = min(cand_sets, key=lambda kv: len(kv[1]))
            if len(best) == 0:
                return [], 0, 0
            if kind == "deleted":
                cand_ids = self._deleted_ids
                skip_deleted_check = True
            elif len(best) * 2 < len(self.order):
                cand_ids = best
                if kind == "id":
                    skip_id_check = True
                elif kind == "missing":
                    skip_missing_check = True
                elif kind == "tag":
                    skip_deleted_check = True
                    skip_tag_check = True
                elif kind == "ext":
                    skip_deleted_check = True
                    skip_ext_check = True
                elif kind == "untagged":
                    skip_deleted_check = True
                    skip_untagged_check = True
                elif kind == "unfiled":
                    skip_deleted_check = True
                    skip_unfiled_check = True
                elif kind == "folder":
                    skip_deleted_check = True
                    skip_folder_check = True
                else:
                    skip_deleted_check = True
        elif (
            not include_deleted
            and not deleted_only
            and field == "btime"
            and direction == "desc"
        ):
            cand_ids = self._get_default_order_ids()
            skip_deleted_check = True
            already_sorted = True

        rows: list[dict] = []
        append_row = rows.append
        total_bytes = 0
        for iid in cand_ids:
            m = items.get(iid)
            if m is None:
                continue
            if not skip_deleted_check:
                is_del = m.get("isDeleted")
                if is_del and not include_deleted:
                    continue
                if deleted_only and not is_del:
                    continue
            if not skip_id_check and id_filter is not None and iid not in id_filter:
                continue
            if not skip_missing_check and missing_set is not None and iid not in missing_set:
                continue
            if not skip_folder_check and folder_ids is not None:
                flds = m.get("folders")
                if not flds or not any(fid in folder_ids for fid in flds):
                    continue
            if not skip_tag_check and tag_low is not None:
                mtags = m.get("tags")
                if not mtags or not any(str(t).lower() == tag_low for t in mtags):
                    continue
            if not skip_untagged_check and untagged and (m.get("tags") or ()):
                continue
            if not skip_unfiled_check and unfiled and (m.get("folders") or ()):
                continue
            if not skip_ext_check and ext_low is not None and (m.get("ext") or "").lower() != ext_low:
                continue
            if terms:
                hay = m.get("_search_blob")
                if hay is None:
                    mtags = m.get("tags")
                    tstr = " ".join(str(t) for t in mtags) if mtags else ""
                    hay = f"{m.get('name') or ''} {m.get('annotation') or ''} {m.get('url') or ''} {tstr}".lower()
                    m["_search_blob"] = hay
                ok_terms = True
                for t in terms:
                    if t not in hay:
                        ok_terms = False
                        break
                if not ok_terms:
                    continue
            if filter_preds:
                ok_f = True
                for fp in filter_preds:
                    if not fp(m):
                        ok_f = False
                        break
                if not ok_f:
                    continue
            if cond_pred is not None and not cond_pred(m):
                continue
            append_row(m)
            if need_bytes:
                sz = m.get("size") or 0
                if type(sz) is int:
                    total_bytes += sz
                else:
                    total_bytes += self._safe_int(sz)

        total = len(rows)
        if already_sorted:
            if limit is None:
                return rows, total, total_bytes
            if offset < 0:
                offset = 0
            if limit <= 0 or offset >= total:
                return [], total, total_bytes
            return rows[offset:offset + limit], total, total_bytes

        key_fn = _SORT_KEYS[field]
        rev_sort = (direction != "asc")
        if limit is None:
            if not isinstance(cand_ids, list):
                rows.sort(key=lambda m, op=self._order_pos: op.get(m["_id"], 0))
            rows.sort(key=key_fn, reverse=rev_sort)
            return rows, total, total_bytes

        if offset < 0:
            offset = 0
        if limit <= 0 or offset >= total:
            return [], total, total_bytes
        need = offset + limit
        if total > 4000 and need * 16 <= total:
            order_pos = self._order_pos
            if rev_sort:
                top = heapq.nlargest(need, rows, key=lambda m: (key_fn(m), -order_pos.get(m["_id"], 0)))
            else:
                top = heapq.nsmallest(need, rows, key=lambda m: (key_fn(m), order_pos.get(m["_id"], 0)))
            return top[offset:need], total, total_bytes
        if not isinstance(cand_ids, list):
            rows.sort(key=lambda m, op=self._order_pos: op.get(m["_id"], 0))
        rows.sort(key=key_fn, reverse=rev_sort)
        return rows[offset:need], total, total_bytes

    def _query_rows(self, folder: str | None = None, tag: str | None = None, ext: str | None = None,
                    q: str | None = None, sort: str = "btime_desc",
                    include_deleted: bool = False, deleted_only: bool = False,
                    untagged: bool = False, unfiled: bool = False,
                    ids: list[str] | None = None, missing: bool = False,
                    conditions=None) -> list[dict]:
        """执行筛选 + 排序，返回全部命中条目列表。"""
        rows, _tot, _bytes = self._query_exec(
            folder=folder, tag=tag, ext=ext, q=q, sort=sort,
            offset=0, limit=None,
            include_deleted=include_deleted, deleted_only=deleted_only,
            untagged=untagged, unfiled=unfiled, ids=ids, missing=missing,
            conditions=conditions, need_bytes=False,
        )
        return rows

    def query(self, folder: str | None = None, tag: str | None = None, ext: str | None = None,
              q: str | None = None, sort: str = "btime_desc", offset: int = 0, limit: int = 120,
              include_deleted: bool = False, deleted_only: bool = False,
              untagged: bool = False, unfiled: bool = False,
              ids: list[str] | None = None, missing: bool = False,
              conditions=None) -> tuple[list[dict], int]:
        """查询条目，返回 (当前页条目列表, 总命中数)。"""
        rows, total, _bytes = self._query_exec(
            folder=folder, tag=tag, ext=ext, q=q, sort=sort,
            offset=offset, limit=limit,
            include_deleted=include_deleted, deleted_only=deleted_only,
            untagged=untagged, unfiled=unfiled, ids=ids, missing=missing,
            conditions=conditions, need_bytes=False,
        )
        return rows, total

    def query_ex(self, folder: str | None = None, tag: str | None = None, ext: str | None = None,
                 q: str | None = None, sort: str = "btime_desc", offset: int = 0, limit: int = 120,
                 include_deleted: bool = False, deleted_only: bool = False,
                 untagged: bool = False, unfiled: bool = False,
                 ids: list[str] | None = None, missing: bool = False,
                 conditions=None) -> tuple[list[dict], int, int]:
        """扩展查询：在 query() 基础上顺带返回全部命中条目的总字节数 total_bytes。"""
        return self._query_exec(
            folder=folder, tag=tag, ext=ext, q=q, sort=sort,
            offset=offset, limit=limit,
            include_deleted=include_deleted, deleted_only=deleted_only,
            untagged=untagged, unfiled=unfiled, ids=ids, missing=missing,
            conditions=conditions, need_bytes=True,
        )

    @staticmethod
    def _match_filters(m: dict, filters: list, hay: str, folder_names: dict | None = None,
                       folder_sets: dict | None = None) -> bool:
        """向后兼容的单条过滤入口（内部委托给预编译版本 _compile_filters）。"""
        return all(fp(m) for fp in _compile_filters(filters, folder_names, folder_sets))

    def brief_ro(self, m: dict) -> dict:
        """返回条目只读摘要视图并缓存在 m['_brief'] 中（调用方严禁就地修改返回值）。"""
        cached = m.get("_brief")
        if cached is not None:
            return cached
        b = {
            "id": m["_id"], "name": m.get("name"), "ext": m.get("ext"),
            "width": m.get("width"), "height": m.get("height"), "size": m.get("size"),
            "tags": m.get("tags") or [], "folders": m.get("folders") or [],
            "people": m.get("_people") or [],
            "btime": m.get("btime"), "mtime": m.get("mtime"), "star": m.get("star"),
            "isDeleted": bool(m.get("isDeleted")), "url": m.get("url") or "",
            "annotation": m.get("annotation") or "",
            "hasThumb": bool(m["_thumb"]), "noThumbnail": bool(m.get("noThumbnail")),
            "palette": (m.get("palettes") or [{}])[0].get("color"),
            "duration": m.get("duration"),
            "missing": bool(m.get("ext")) and not m.get("_original"),
            "path": str(m["_original"]) if m.get("_original") else None,
            "dir": str(m["_dir"]) if m.get("_dir") else None,
        }
        m["_brief"] = b
        return b

    def brief(self, m: dict) -> dict:
        """返回条目摘要的可变浅拷贝。"""
        return self.brief_ro(m).copy()
