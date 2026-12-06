#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_group.py —— 素材条目的分组（纯标准库、自包含、只读）。

条目 m 是内存里的 dict（来自每个条目的 metadata.json），字段形如：
    id, name, ext, width, height, size, star, tags(list[str]), folders(list[str]),
    btime(ms), mtime(ms), url, annotation, duration,
    palettes(list[{color:[r,g,b], ratio:float}]), isDeleted
另有内部字段：
    _px       = width*height（缺省/无效时用 width*height 现算）
    _original = Path 或 None（None 表示原文件缺失；本模块不读它）

对外只有三件东西：GROUP_KEYS / group_items / group_counts / describe_key。
本模块不做任何磁盘 IO、不修改入参、不 import 任何第三方库。

分组语义参考 Eagle 的侧栏分组习惯。格式 / 形状 / 颜色 / 日期的判定都归口到
eagle_types.py（单一事实源）：改前这里和 eagle_conditions.py 各有一份，
两份已经分叉（psd 的归属、「灰」的阈值 24 vs 8、UTC 日 vs 本地日）。
"""

from __future__ import annotations

from datetime import timedelta
import time

from eagle_types import (
    COLOR_BUCKETS,
    EXT_CLASS,
    FORMAT_GROUPS,
    FORMAT_LABELS,
    FORMAT_ORDER,
    SHAPE_BUCKETS,
    color_bucket as _color_key,
    format_key,
    local_date_of,
    shape_of,
    to_num as _num,
    today,
)

__all__ = ["GROUP_KEYS", "group_items", "group_counts", "describe_key"]

# 键 → {"label": 中文名, "multi": bool}；插入顺序即 UI 展示顺序。
GROUP_KEYS: dict[str, dict] = {
    "folder": {"label": "文件夹", "multi": True},
    "tag": {"label": "标签", "multi": True},
    "person": {"label": "人物", "multi": True},
    "rating": {"label": "评分", "multi": False},
    "color": {"label": "颜色", "multi": False},
    "format": {"label": "格式", "multi": False},
    "shape": {"label": "形状", "multi": False},
    "date": {"label": "添加日期", "multi": False},
    "size": {"label": "文件大小", "multi": False},
    "resolution": {"label": "分辨率", "multi": False},
}

_NONE_FOLDER = ("__none__", "未分类")
_NONE_TAG = ("__none__", "未标签")

_MB = 1024.0 * 1024.0
_MP = 1000.0 * 1000.0


# --------------------------------------------------------------------------
# 小工具
# --------------------------------------------------------------------------
def _uniq(seq):
    """保序去重（folders/tags 里可能重复，同一组里只算一次）。

    裸字符串按单个值处理：以前 for x in "猫" 会把一个标签拆成一个个汉字。
    """
    if isinstance(seq, str):
        return [seq] if seq else []
    if not seq:
        return []
    seen = set()
    out = []
    for x in seq:
        try:
            if x in seen:
                continue
            seen.add(x)
        except TypeError:
            if x in out:
                continue
        out.append(x)
    return out


# _today / _local_date_of 归口到 eagle_types（today / local_date_of），
# 与 eagle_conditions 的「同一天」判定用的是同一个本地自然日定义。
_today = today
_local_date_of = local_date_of


# --------------------------------------------------------------------------
# folder / tag（multi=True）
# --------------------------------------------------------------------------
def _g_folder(items, ctx):
    names = ctx.get("folder_names") or {}
    buckets: dict = {}
    none_ids = []
    for m in items:
        raw = m.get("folders")
        if isinstance(raw, str):
            fids = (raw,) if raw else ()
        elif not raw:
            fids = ()
        elif len(raw) == 1:
            fids = raw
        else:
            fids = _uniq(raw)
        if not fids:
            none_ids.append(m.get("id"))
            continue
        iid = m.get("id")
        for fid in fids:
            buckets.setdefault(fid, []).append(iid)
    pairs = [(fid, str(names.get(fid) or fid), ids) for fid, ids in buckets.items()]
    pairs.sort(key=lambda p: (p[1], str(p[0])))
    out = list(pairs)
    if none_ids:
        out.append((_NONE_FOLDER[0], _NONE_FOLDER[1], none_ids))
    return out


def _g_tag(items, ctx):
    buckets: dict = {}
    none_ids = []
    for m in items:
        raw = m.get("tags")
        if isinstance(raw, str):
            raw = (raw,)
        if not raw:
            none_ids.append(m.get("id"))
            continue
        iid = m.get("id")
        if len(raw) == 1:
            s = str(raw[0])
            if s.strip():
                buckets.setdefault(s, []).append(iid)
            else:
                none_ids.append(iid)
            continue
        seen = set()
        any_tag = False
        for t in raw:
            s = str(t)
            if not s.strip() or s in seen:
                continue
            seen.add(s)
            any_tag = True
            buckets.setdefault(s, []).append(iid)
        if not any_tag:
            none_ids.append(iid)
    # 真实标签恰好叫 "__none__" 时不能占掉「未标签」的键，否则 group_counts 会互相覆盖
    out = [(t if t != _NONE_TAG[0] else t + "#2", t, ids)
           for t, ids in sorted(buckets.items(), key=lambda kv: kv[0])]
    if none_ids:
        out.append((_NONE_TAG[0], _NONE_TAG[1], none_ids))
    return out


_NONE_PERSON = ("__none__", "未识别")


def _g_person(items, ctx):
    """按人物分组（一个人出现在几张图里就进几个桶，与 tag 同构）。

    人物标签来自**库外**人脸索引：eagle_library.load_items 把 FaceIndex.people_of(iid)
    的结果挂到条目的 _people 上，brief() 再以 people 字段暴露出来。索引没建时
    全库都落进「未识别」，不会报错。
    """
    buckets: dict = {}
    none_ids = []
    for m in items:
        # 分组收到两种形状的行：/api/items 的分组路径给的是**完整条目字典**
        # （人物在 _people），brief 行给的是 people。两个都收。
        raw = m.get("people")
        if raw is None:
            raw = m.get("_people")
        if isinstance(raw, str):
            raw = (raw,)
        if not raw:
            none_ids.append(m.get("id"))
            continue
        iid = m.get("id")
        if len(raw) == 1:
            s = str(raw[0])
            if s.strip():
                buckets.setdefault(s, []).append(iid)
            else:
                none_ids.append(iid)
            continue
        seen = set()
        any_lbl = False
        for t in raw:
            s = str(t)
            if not s.strip() or s in seen:
                continue
            seen.add(s)
            any_lbl = True
            buckets.setdefault(s, []).append(iid)
        if not any_lbl:
            none_ids.append(iid)
    # 真有人物叫 "__none__" 时不能占掉「未识别」的键，否则 group_counts 会互相覆盖
    out = [(t if t != _NONE_PERSON[0] else t + "#2", t, ids)
           for t, ids in sorted(buckets.items(), key=lambda kv: kv[0])]
    if none_ids:
        out.append((_NONE_PERSON[0], _NONE_PERSON[1], none_ids))
    return out


# --------------------------------------------------------------------------
# rating：0 → 未评分，1..5 → ★1..★5（顺序：未评分在最前）
# --------------------------------------------------------------------------
_RATING_ORDER = [("0", "未评分")] + [(str(n), "★" + str(n)) for n in range(1, 6)]


def _rating_key(m) -> str:
    n = int(_num(m.get("star"), 0.0))
    if n < 0:
        n = 0
    elif n > 5:
        n = 5
    return str(n)


# --------------------------------------------------------------------------
# color：只看 palettes[0].color（忽略 $$hashKey 等其它字段）
# --------------------------------------------------------------------------
_COLOR_LABELS = {"black": "黑", "white": "白", "gray": "灰", "red": "红",
                 "orange": "橙", "yellow": "黄", "green": "绿", "cyan": "青",
                 "blue": "蓝", "purple": "紫", "magenta": "品红", "none": "未知"}
# 桶的顺序来自 eagle_types.COLOR_BUCKETS（单一事实源），这里只挂中文名。
_COLOR_ORDER = [(k, _COLOR_LABELS[k]) for k in COLOR_BUCKETS]

# _color_key 归口到 eagle_types.color_bucket：颜色解析、主色提取（palettes[0]）、
# 色相分桶、灰阶阈值（GRAY_SPAN=24）都只有一份，eagle_conditions 的 color 属性
# 用的是同一份底层实现。_to_rgb / _rgb_of_item / _hue 已随实现一起搬走。


# --------------------------------------------------------------------------
# format：ext → 大类
# --------------------------------------------------------------------------
# 整张扩展名表归口到 eagle_types（EXT_CLASS / FORMAT_ORDER / format_key）：
# eagle_conditions 的 type 虚拟分类由同一张表投影而来。这里只做别名导入，
# 保留 _FORMAT_EXTS / _FORMAT_LABELS / _FORMAT_ORDER / _format_key 这些老名字。
_FORMAT_EXTS = FORMAT_GROUPS
_FORMAT_LABELS = FORMAT_LABELS
_FORMAT_ORDER = FORMAT_ORDER
_EXT_CLASS = EXT_CLASS
_format_key = format_key


# --------------------------------------------------------------------------
# shape：Eagle 的长宽比规则（>= 2.5 算全景），宽高缺失归 unknown
# --------------------------------------------------------------------------
_SHAPE_LABELS = {"panoramic-landscape": "全景横", "landscape": "横图",
                 "square": "方图", "portrait": "竖图",
                 "panoramic-portrait": "全景竖", "unknown": "未知"}
# 桶的顺序来自 eagle_types.SHAPE_BUCKETS（单一事实源），这里只挂中文名。
_SHAPE_ORDER = [(k, _SHAPE_LABELS[k]) for k in SHAPE_BUCKETS]


def _shape_key(m) -> str:
    """形状分桶；判定（含 2.5 阈值）归口到 eagle_types.shape_of，缺失归 unknown。"""
    return shape_of(m.get("width"), m.get("height")) or "unknown"


# --------------------------------------------------------------------------
# date：btime 按本地自然日分桶，桶之间互斥
# --------------------------------------------------------------------------
_DATE_ORDER = [
    ("today", "今天"),
    ("yesterday", "昨天"),
    ("week", "最近 7 天"),
    ("month", "最近 30 天"),
    ("quarter", "最近 90 天"),
    ("year", "最近一年"),
]


def _day_start_ms(d) -> float:
    return time.mktime((d.year, d.month, d.day, 0, 0, 0, 0, 0, -1)) * 1000.0


def _date_cutoffs():
    """一次算好最近 1 年的本地 0 点毫秒边界，万级循环内全走浮点比较（免逐条 localtime）。"""
    ref = _today()
    return (
        _day_start_ms(ref),
        _day_start_ms(ref - timedelta(days=1)),
        _day_start_ms(ref - timedelta(days=6)),
        _day_start_ms(ref - timedelta(days=29)),
        _day_start_ms(ref - timedelta(days=89)),
        _day_start_ms(ref - timedelta(days=364)),
    )


def _date_key(m, ref_today=None, cutoffs=None):
    """返回 (组key, 年份)；年份只在按年分组时有值。"""
    raw = m.get("btime")
    if not raw:
        return "unknown", None
    try:
        ms = float(raw)
    except (TypeError, ValueError, OverflowError):
        return "unknown", None
    if ms <= 0:
        return "unknown", None
    if cutoffs is None:
        ref = ref_today if ref_today is not None else _today()
        d0 = _local_date_of(ms)
        if d0 is None:
            return "unknown", None
        d = (ref - d0).days
        if d <= 0:
            return "today", None
        if d == 1:
            return "yesterday", None
        if d <= 6:
            return "week", None
        if d <= 29:
            return "month", None
        if d <= 89:
            return "quarter", None
        if d <= 364:
            return "year", None
        return "y%d" % d0.year, d0.year
    t0, t1, t6, t29, t89, t364 = cutoffs
    if ms >= t0:
        return "today", None
    if ms >= t1:
        return "yesterday", None
    if ms >= t6:
        return "week", None
    if ms >= t29:
        return "month", None
    if ms >= t89:
        return "quarter", None
    if ms >= t364:
        return "year", None
    d0 = _local_date_of(ms)
    if d0 is None:
        return "unknown", None
    return "y%d" % d0.year, d0.year


def _g_date(items, ctx):
    buckets = {k: [] for k, _ in _DATE_ORDER}
    years: dict = {}
    unknown = []
    cutoffs = _date_cutoffs()
    for m in items:
        gk, yr = _date_key(m, cutoffs=cutoffs)
        if gk == "unknown":
            unknown.append(m.get("id"))
        elif yr is None:
            buckets[gk].append(m.get("id"))
        else:
            years.setdefault(yr, []).append(m.get("id"))
    out = [(k, lab, buckets[k]) for k, lab in _DATE_ORDER]
    for yr in sorted(years, reverse=True):  # 新的年份在前
        out.append(("y%d" % yr, "%d 年" % yr, years[yr]))
    out.append(("unknown", "未知", unknown))
    return out


# --------------------------------------------------------------------------
# size：字节分桶（1 MB = 1024*1024）
# --------------------------------------------------------------------------
_SIZE_ORDER = [
    ("s0", "空"),
    ("s1", "小于 1 MB"),
    ("s2", "1 – 5 MB"),
    ("s3", "5 – 20 MB"),
    ("s4", "20 – 100 MB"),
    ("s5", "100 MB 以上"),
]


def _size_key(m) -> str:
    b = _num(m.get("size"), 0.0)
    if b <= 0:
        return "s0"
    mb = b / _MB
    if mb < 1:
        return "s1"
    if mb < 5:
        return "s2"
    if mb < 20:
        return "s3"
    if mb < 100:
        return "s4"
    return "s5"


# --------------------------------------------------------------------------
# resolution：像素数分桶（1 MP = 1_000_000，优先用内部字段 _px）
# 区间一律左闭右开：[1,4) → r2、[4,12) → r3、[12,30) → r4、[30,∞) → r5，
# 与 size 的 [1,5)、[5,20)、[20,100) 保持一致（恰好 4 MP 算 r3）。
# --------------------------------------------------------------------------
_RES_ORDER = [
    ("r0", "未知"),
    ("r1", "小于 1 MP"),
    ("r2", "1 – 4 MP"),
    ("r3", "4 – 12 MP"),
    ("r4", "12 – 30 MP"),
    ("r5", "30 MP 以上"),
]


def _px_of(m) -> float:
    px = _num(m.get("_px"), 0.0)
    if px > 0:
        return px
    w = _num(m.get("width"), 0.0)
    h = _num(m.get("height"), 0.0)
    if w > 0 and h > 0:
        return w * h
    return 0.0


def _resolution_key(m) -> str:
    px = _px_of(m)
    if px <= 0:
        return "r0"
    mp = px / _MP
    if mp < 1:
        return "r1"
    if mp < 4:
        return "r2"
    if mp < 12:
        return "r3"
    if mp < 30:
        return "r4"
    return "r5"


# --------------------------------------------------------------------------
# 单值分组的通用构造器
# --------------------------------------------------------------------------
def _g_value(order, classify):
    def build(items, ctx):
        buckets = {k: [] for k, _ in order}
        for m in items:
            buckets[classify(m)].append(m.get("id"))
        return [(k, lab, buckets[k]) for k, lab in order]
    return build


_BUILDERS = {
    "folder": _g_folder,
    "tag": _g_tag,
    "person": _g_person,
    "rating": _g_value(_RATING_ORDER, _rating_key),
    "color": _g_value(_COLOR_ORDER, _color_key),
    "format": _g_value(_FORMAT_ORDER, _format_key),
    "shape": _g_value(_SHAPE_ORDER, _shape_key),
    "date": _g_date,
    "size": _g_value(_SIZE_ORDER, _size_key),
    "resolution": _g_value(_RES_ORDER, _resolution_key),
}


# --------------------------------------------------------------------------
# 对外 API
# --------------------------------------------------------------------------
def group_items(items, key, ctx=None):
    """把条目分组，返回 [{"key","label","count","ids"}]，已按展示顺序排好。

    - 空组不返回（count 恒 > 0）。
    - key 不认识 → raise ValueError("不认识的分组方式：{key}")。
    - ctx 里可能有 {"folder_names": {fid: name}}（文件夹 id → 名字）。
    - multi=True 的键（folder/tag）里，一个条目可能出现在多组中。
    """
    builder = _BUILDERS.get(key)
    if builder is None:
        raise ValueError("不认识的分组方式：%s" % (key,))
    ctx = ctx or {}
    out = []
    for gkey, label, ids in builder(list(items or []), ctx):
        if not ids:
            continue
        out.append({"key": gkey, "label": label, "count": len(ids), "ids": list(ids)})
    return out


_COUNT_BUILDERS = {
    "folder": lambda items, ctx: [(k, cnt) for k, _lab, ids in _g_folder(items, ctx) for cnt in (len(ids),) if cnt],
    "tag": lambda items, ctx: [(k, cnt) for k, _lab, ids in _g_tag(items, ctx) for cnt in (len(ids),) if cnt],
    "person": lambda items, ctx: [(k, cnt) for k, _lab, ids in _g_person(items, ctx) for cnt in (len(ids),) if cnt],
}


def _count_by_classifier(items, order, classify) -> dict[str, int]:
    counts: dict[str, int] = {k: 0 for k, _ in order}
    for m in items:
        counts[classify(m)] += 1
    return {k: v for k, v in counts.items() if v > 0}


def _count_date(items) -> dict[str, int]:
    counts: dict[str, int] = {k: 0 for k, _ in _DATE_ORDER}
    years: dict[int, int] = {}
    unknown = 0
    cutoffs = _date_cutoffs()
    for m in items:
        gk, yr = _date_key(m, cutoffs=cutoffs)
        if gk == "unknown":
            unknown += 1
        elif yr is None:
            counts[gk] += 1
        else:
            years[yr] = years.get(yr, 0) + 1
    out = {k: v for k, _lab in _DATE_ORDER if (v := counts[k]) > 0}
    for yr in sorted(years, reverse=True):
        out["y%d" % yr] = years[yr]
    if unknown:
        out["unknown"] = unknown
    return out


_DIRECT_COUNTERS = {
    "rating": (_RATING_ORDER, _rating_key),
    "color": (_COLOR_ORDER, _color_key),
    "format": (_FORMAT_ORDER, _format_key),
    "shape": (_SHAPE_ORDER, _shape_key),
    "size": (_SIZE_ORDER, _size_key),
    "resolution": (_RES_ORDER, _resolution_key),
}


def group_counts(items, key, ctx=None):
    """{组key: 条数}，给侧栏/下拉显示用；直接累计计数，零列表分配。"""
    if key not in _BUILDERS:
        raise ValueError("不认识的分组方式：%s" % (key,))
    items = list(items or [])
    if key == "date":
        return _count_date(items)
    spec = _DIRECT_COUNTERS.get(key)
    if spec is not None:
        return _count_by_classifier(items, spec[0], spec[1])
    ctx = ctx or {}
    return {gkey: len(ids) for gkey, _lab, ids in _BUILDERS[key](items, ctx) if ids}


def describe_key(key):
    """该分组方式的中文名；不认识的键原样返回。"""
    if isinstance(key, str):
        info = GROUP_KEYS.get(key)
        if info:
            return info["label"]
    return key
