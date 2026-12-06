#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_types.py —— 类型 / 形状 / 颜色 / 日期判定的单一事实源。

这些判定原来在 eagle_conditions.py（筛选）和 eagle_group.py（分组）里各写了一份，
两份已经分叉，同一张图在「筛选」与「分组」下会得出互相矛盾的结论：

    判定        筛选侧（改前）                     分组侧（改前）
    扩展名      TYPE_SETS，image 含 psd/ai        _FORMAT_EXTS，psd/ai 属 design
    形状        _shape_of，阈值 2.5 硬编码        _shape_key，阈值 2.5 硬编码
    「灰」      相邻通道差 >= 8（阈值 8）          max-min <= 24（阈值 24）
    主色        遍历全部 palette                 只取 palettes[0]
    「日」      UTC（time.gmtime）                本地日（time.localtime）

本模块把每一行收敛成一份实现，eagle_conditions / eagle_group 都从这里取，
两边不再各留一份可以各自漂移的表。只依赖标准库；不做磁盘 IO；不修改入参。

颜色为什么是「一份底层 + 两个谓词」，而不是强行合成一个谓词：
    筛选的 color 谓词回答「这张图的主色是否接近某个指定色」，
    分组回答「这张图属于哪个色桶」——这是两个不同的问题。
    分组的桶名要与侧栏 12 个中文色名一一对应，只有 HSL 色相分桶能给出稳定的
    桶边界；筛选要与 Eagle 的 isMatchColorRule 对齐（Lab ΔE76 距离 + 阈值 20/10，
    出处见 eagle_conditions.py 的注释），把其中任何一个换成另一个都会让它失真。
    真正分叉、也确实会让两边自相矛盾的是**底层**：主色取哪一条 palette、
    「灰」的阈值是多少、RGB/HEX 怎么解析、色相怎么算。这些在这里只有一份：
    rgb_of_item() / is_grayscale_rgb() / to_rgb() / hue_of()。
"""

from __future__ import annotations

import datetime
import math
import time

__all__ = [
    # 扩展名分类
    "FORMAT_GROUPS", "FORMAT_LABELS", "FORMAT_ORDER", "EXT_CLASS",
    "norm_ext", "format_key", "TYPE_GROUPS", "TYPE_SETS",
    # 形状
    "SHAPE_RATIO", "SHAPE_VALUES", "SHAPE_BUCKETS", "shape_of",
    # 颜色
    "COLOR_BUCKETS", "GRAY_SPAN", "DARK_MAX", "LIGHT_MIN", "HUE_BUCKETS",
    "COLOR_SIMILAR", "COLOR_ACCURACY", "COLOR_MAIN_RATIO", "COLOR_CHANNEL_GUARD",
    "to_num", "to_rgb", "hex_to_rgb", "palette_color", "rgb_of_item", "ratio_pct",
    "is_grayscale_rgb", "hue_of", "color_bucket_of_rgb", "color_bucket",
    "rgb_to_lab", "delta_e76", "color_near_rgb",
    # 日期
    "DAY_MS", "today", "local_date_of",
]


# ============================================================ 1. 扩展名分类
# 唯一一张扩展名表：ext（小写、不带点）→ 规范类别。
# 分组（eagle_group 的 format 键）直接用它；筛选（eagle_conditions 的 type 属性）
# 的虚拟分类由它投影出来（见下面的 TYPE_SETS），不再单独维护第二张表。
FORMAT_GROUPS = (
    ("image", "图片", "jpg jpeg png gif webp bmp tif tiff svg avif heic heif ico"),
    ("raw", "原始", "raw cr2 cr3 nef arw dng orf rw2 raf pef"),
    ("design", "设计", "psd ai sketch fig xd indd"),
    ("video", "视频", "mp4 mov avi mkv webm m4v wmv flv mpg mpeg 3gp"),
    ("audio", "音频", "mp3 wav flac aac m4a ogg opus aiff wma"),
    ("doc", "文档", "pdf doc docx xls xlsx ppt pptx txt md csv key numbers pages"),
    ("font", "字体", "ttf otf woff woff2 eot"),
)

FORMAT_LABELS = {k: lab for k, lab, _ in FORMAT_GROUPS}
FORMAT_LABELS["other"] = "其他"
# 分组桶的展示顺序；"other" 永远在最后。
FORMAT_ORDER = [(k, FORMAT_LABELS[k]) for k, _, _ in FORMAT_GROUPS] + [("other", "其他")]

EXT_CLASS: dict[str, str] = {}
for _k, _lab, _exts in FORMAT_GROUPS:
    for _e in _exts.split():
        EXT_CLASS[_e] = _k


def norm_ext(ext) -> str:
    """扩展名归一：去空白、转小写、去掉前导点。认不出就返回空串。"""
    return str(ext or "").strip().lower().lstrip(".")


def format_key(item_or_ext) -> str:
    """条目或扩展名 → 分组桶（FORMAT_GROUPS 里的类别，认不出 → "other"）。

    接受两种入参：条目 dict（取它的 ext 字段）或扩展名字符串。
    eagle_group 的 format 分组直接把条目传进来，两边共用同一张表。
    """
    ext = item_or_ext.get("ext") if isinstance(item_or_ext, dict) else item_or_ext
    return EXT_CLASS.get(norm_ext(ext), "other")


# Eagle 的 type 属性值域里的大类 → 本模块的规范类别。
# 投影规则只有这一处：image 就是「图片」桶，doc（文档）就是 Eagle 的 office。
TYPE_GROUPS = {
    "video": "video",
    "audio": "audio",
    "font": "font",
    "image": "image",
    "office": "doc",
    "raw": "raw",
}

# type 值 → 扩展名集合。除了大类，jpg/jpeg/tif 这些具体扩展名也能直接当 type 值用。
TYPE_SETS: dict[str, set[str]] = {
    _name: {_e for _e, _c in EXT_CLASS.items() if _c == _cls}
    for _name, _cls in TYPE_GROUPS.items()
}
TYPE_SETS["jpeg"] = TYPE_SETS["jpg"] = {"jpg", "jpeg"}
TYPE_SETS["tif"] = {"tif", "tiff"}


# ============================================================ 2. 形状
# 出处：Eagle 的 isMatchShapeRule —— 长宽比 >= 2.5 算全景。
SHAPE_RATIO = 2.5

SHAPE_VALUES = ("panoramic-landscape", "landscape", "square",
                "portrait", "panoramic-portrait")
# 分组桶比筛选多一个「未知」（宽高缺失/非法）。
SHAPE_BUCKETS = SHAPE_VALUES + ("unknown",)


def shape_of(w, h) -> str:
    """宽高 → 形状名；宽高缺失或非法返回 ""（未知）。"""
    w = to_num(w, 0.0)
    h = to_num(h, 0.0)
    if w <= 0 or h <= 0:
        return ""
    if w / h >= SHAPE_RATIO:
        return "panoramic-landscape"
    if h / w >= SHAPE_RATIO:
        return "panoramic-portrait"
    if w > h:
        return "landscape"
    if h > w:
        return "portrait"
    return "square"


# ============================================================ 3. 颜色
# 分组的色桶顺序（也是 UI 顺序）；"none" 表示没有可用色板。
COLOR_BUCKETS = ("black", "white", "gray", "red", "orange", "yellow", "green",
                 "cyan", "blue", "purple", "magenta", "none")

# 灰阶判定：最大通道差 <= GRAY_SPAN 就算「灰」。
# 改前筛选侧用的是「相邻通道差 >= 8 就算彩」，分组侧用的是「max-min <= 24」，
# 同一张 [120,100,100] 在分组里是灰、在筛选里不是灰 —— 归口后统一取 24。
#
# 注意：这里**有意不追随 Eagle 前端**。Eagle 的 isMatchColorRule 用「两两通道差 < 8
# 且 ratio >= 0.02」判灰（docs/反编译报告/报告-Eagle前端.md:474-475、
# rule-match.js:742-748）；若把 24 改成 8，会同时改变「grayscale 筛选命中集」与
# gray/black/white 分组桶这两个对外结果（用户可见的条目集合与分组计数），属对外
# 契约变更。B3 类型归口时已决定统一到分组口径 24
# （docs/_archive/封存-进度清单与逐轮实施记录.md:51），故保持 24 并在此注明差异。
GRAY_SPAN = 24
DARK_MAX = 60      # 灰阶里最亮通道 < 60 → 黑
LIGHT_MIN = 200    # 灰阶里最亮通道 > 200 → 白

# 色相分桶的上界（左闭右开），最后一段 magenta 到 360；h < 15 或 h >= 345 归 red。
HUE_BUCKETS = (
    ("red", 15.0), ("orange", 45.0), ("yellow", 70.0), ("green", 165.0),
    ("cyan", 195.0), ("blue", 260.0), ("purple", 300.0), ("magenta", 360.0),
)

# 出处：Eagle 的 isMatchColorRule（Lab ΔE76 距离 + 主色占比门槛）。
COLOR_SIMILAR = 20.0        # similar 的阈值
COLOR_ACCURACY = 10.0       # accuracy 的阈值
COLOR_MAIN_RATIO = 33.0     # palette0 占比（%）门槛
COLOR_CHANNEL_GUARD = 96    # 主色与目标色任一通道差 > 96 直接判否


def to_num(v, default=0.0) -> float:
    """尽量把 v 变成 float，失败就给 default（None/字符串/空/NaN 都算失败）。"""
    if isinstance(v, bool):
        return float(int(v))
    try:
        f = float(v)
    except (TypeError, ValueError):
        return default
    if f != f:  # NaN
        return default
    return f


def to_rgb(c):
    """[r,g,b] / (r,g,b) / '#rrggbb' → (r,g,b)（0..255）；认不出返回 None。"""
    if isinstance(c, str):
        s = c.strip().lstrip("#")
        if len(s) == 3:
            s = "".join(ch * 2 for ch in s)
        if len(s) < 6:
            return None
        try:
            return (int(s[0:2], 16), int(s[2:4], 16), int(s[4:6], 16))
        except ValueError:
            return None
    if isinstance(c, (list, tuple)) and len(c) >= 3:
        vals = []
        for i in range(3):
            v = to_num(c[i], -1.0)
            if v < 0:
                return None
            vals.append(min(255, int(round(v))))
        return (vals[0], vals[1], vals[2])
    return None


def hex_to_rgb(s):
    """'#rrggbb' / '#rgb' → [r,g,b]；认不出返回 None。"""
    rgb = to_rgb(s) if isinstance(s, str) else None
    return list(rgb) if rgb else None


def palette_color(p):
    """单条 palette 的颜色 → (r,g,b)；不是 dict / 没有可用颜色 → None。"""
    if not isinstance(p, dict):
        return None
    return to_rgb(p.get("color"))


def rgb_of_item(m) -> tuple[int, int, int] | None:
    """条目主色 = palettes[0].color；没有 palettes / 首项没有可用颜色 → None。"""
    pals = m.get("palettes") if isinstance(m, dict) else None
    if not isinstance(pals, (list, tuple)) or not pals:
        return None
    return palette_color(pals[0])


def ratio_pct(p) -> float:
    """取 palette.ratio，单位就是百分数（0~100）。

    单位判据只有一条：**Eagle 库里 ratio 就是百分数**，不再按 r <= 1 猜单位。
    出处：docs/_sealed/docs/eagle-架构情报.md（已封存；palettes 的 ratio 求和约 97.5~98.3）、
    src/eagle_asset.py:181（本库自己写 palette 时也是 ratio: 100）。
    改前用 r <= 1 猜「0~1 比例」，会把 0.5% 这种低占比色板放大成 50%，直接影响
    筛选的 grayscale(>=2) 与主色(>=33) 门槛判定。
    """
    if not isinstance(p, dict):
        return 0.0
    try:
        r = float(p.get("ratio") or 0)
    except (TypeError, ValueError):
        return 0.0
    return r


def is_grayscale_rgb(rgb) -> bool:
    """统一的「灰」判定：最大通道差 <= GRAY_SPAN。rgb 为 None → False。"""
    if not rgb:
        return False
    return max(rgb[0], rgb[1], rgb[2]) - min(rgb[0], rgb[1], rgb[2]) <= GRAY_SPAN


def hue_of(r, g, b) -> float:
    """RGB → HSL 色相（0..360）。"""
    mx, mn = max(r, g, b), min(r, g, b)
    d = mx - mn
    if d <= 0:
        return 0.0
    if mx == r:
        h = 60.0 * (((g - b) / d) % 6)
    elif mx == g:
        h = 60.0 * ((b - r) / d + 2)
    else:
        h = 60.0 * ((r - g) / d + 4)
    return h % 360.0


def color_bucket_of_rgb(rgb) -> str:
    """主色 → 色桶名（COLOR_BUCKETS 之一）；rgb 为 None → "none"。"""
    if rgb is None:
        return "none"
    r, g, b = rgb
    mx = max(r, g, b)
    if is_grayscale_rgb(rgb):          # 饱和度很低 → 灰阶，再按明度细分
        if mx < DARK_MAX:
            return "black"
        if mx > LIGHT_MIN:
            return "white"
        return "gray"
    h = hue_of(r, g, b)
    if h < 15.0 or h >= 345.0:
        return "red"
    for name, upper in HUE_BUCKETS:
        if h < upper:
            return name
    return "magenta"


def color_bucket(m) -> str:
    """条目 → 色桶名（只看主色 palettes[0]）。"""
    return color_bucket_of_rgb(rgb_of_item(m))


# sRGB [0..255] → 线性光查找表：省去每条颜色匹配时的 3 次浮点幂运算
_SRGB_LIN = tuple(
    ((i / 255.0 + 0.055) / 1.055) ** 2.4 if (i / 255.0) > 0.04045 else (i / 255.0) / 12.92
    for i in range(256)
)
_LAB_C1 = 1.0 / 3.0
_LAB_C2 = 16.0 / 116.0


def _srgb_lin(c) -> float:
    if isinstance(c, int) and 0 <= c <= 255:
        return _SRGB_LIN[c]
    v = c / 255.0
    return ((v + 0.055) / 1.055) ** 2.4 if v > 0.04045 else v / 12.92


def rgb_to_lab(rgb):
    """sRGB → CIE Lab（D65）。纯数学，不引第三方库。"""
    lut = _SRGB_LIN
    c0, c1, c2 = rgb[0], rgb[1], rgb[2]
    r = lut[c0] if (type(c0) is int and 0 <= c0 <= 255) else _srgb_lin(c0)
    g = lut[c1] if (type(c1) is int and 0 <= c1 <= 255) else _srgb_lin(c1)
    b = lut[c2] if (type(c2) is int and 0 <= c2 <= 255) else _srgb_lin(c2)
    x = (r * 0.4124 + g * 0.3576 + b * 0.1805) / 0.95047
    y = r * 0.2126 + g * 0.7152 + b * 0.0722
    z = (r * 0.0193 + g * 0.1192 + b * 0.9505) / 1.08883
    fx = x ** _LAB_C1 if x > 0.008856 else (7.787 * x + _LAB_C2)
    fy = y ** _LAB_C1 if y > 0.008856 else (7.787 * y + _LAB_C2)
    fz = z ** _LAB_C1 if z > 0.008856 else (7.787 * z + _LAB_C2)
    return (116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz))


def delta_e76_sq(a, b) -> float:
    """CIE76 色差平方（热路径避免重复开方）。"""
    dl = a[0] - b[0]
    da = a[1] - b[1]
    db = a[2] - b[2]
    return dl * dl + da * da + db * db


def delta_e76(a, b) -> float:
    """CIE76 色差。"""
    return math.sqrt(delta_e76_sq(a, b))


def color_near_lab(c0, target_rgb, target_lab, sim_sq: float) -> bool:
    """预计算目标 Lab 后的快速色差判定（条件编译器热路径用）。"""
    r0, g0, b0 = int(c0[0]), int(c0[1]), int(c0[2])
    if r0 == target_rgb[0] and g0 == target_rgb[1] and b0 == target_rgb[2]:
        return True
    if sim_sq <= 0.0:
        return False
    return delta_e76_sq(rgb_to_lab((r0, g0, b0)), target_lab) < sim_sq


def color_near_rgb(c0, target, sim) -> bool:
    """主色 c0 与目标色 target 是否在 Lab 阈值 sim 之内（含完全相等）。"""
    r0, g0, b0 = int(c0[0]), int(c0[1]), int(c0[2])
    if r0 == target[0] and g0 == target[1] and b0 == target[2]:
        return True
    if sim <= 0:
        return False
    return delta_e76_sq(rgb_to_lab((r0, g0, b0)), rgb_to_lab(target)) < sim * sim


# ============================================================ 4. 日期
# 「日」一律按**本地自然日**算（time.localtime），筛选与分组共用同一份定义。
# 改前筛选侧的 on 用 UTC（time.gmtime），东八区下凌晨 0:00–8:00 的条目会被算到前一天。
DAY_MS = 1000 * 60 * 60 * 24


def today() -> datetime.date:
    """本地时区的今天（自然日）。"""
    lt = time.localtime()
    return datetime.date(lt.tm_year, lt.tm_mon, lt.tm_mday)


def local_date_of(ms) -> datetime.date | None:
    """毫秒时间戳 → 本地自然日；非法值（<= 0 / 非数字 / 越界）返回 None。"""
    v = to_num(ms, -1.0)
    if v <= 0:
        return None
    try:
        lt = time.localtime(v / 1000.0)
    except (OverflowError, OSError, ValueError):
        return None
    try:
        return datetime.date(lt.tm_year, lt.tm_mon, lt.tm_mday)
    except ValueError:
        return None
