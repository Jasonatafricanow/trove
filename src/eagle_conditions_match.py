"""条件 DSL 的求值层 —— 单条规则与整棵条件树的匹配（统一编译路径）。

eagle_conditions 按职责拆出来的一层（机械等价重构，行为不变）：

  * compile_conditions / match_condition / match_rule / matches 共用预编译谓词
  * _day_bounds_ms 对「on 同一天」预计算本地自然日 [lo, hi) 浮点边界
  * 支持字符串（含安全长度受限的正则）、数值（含单位换算）、日期、集合、
    type / rating / shape / color 等全量属性与嵌套 AND / OR / boolean=FALSE 取反

属性表与校验在 eagle_conditions_spec，条件树的文字描述在
eagle_conditions_text；对外请继续从 eagle_conditions（重导出入口）取名字。
"""

from __future__ import annotations

from datetime import datetime, timedelta
import re
import time

# 类型 / 形状 / 颜色 / 日期判定统一归口到 eagle_types（单一事实源）。
from eagle_conditions_spec import _canon, _rule_def
from eagle_types import (
    COLOR_ACCURACY,
    COLOR_CHANNEL_GUARD,
    COLOR_MAIN_RATIO,
    COLOR_SIMILAR,
    DAY_MS as _DAY,
    TYPE_SETS,
    color_near_lab,
    hex_to_rgb as _hex_to_rgb,
    is_grayscale_rgb,
    local_date_of,
    palette_color,
    ratio_pct as _ratio_pct,
    rgb_to_lab,
    shape_of,
)

# re 没有超时，灾难性回溯（如 (a+)+$）能把一次请求挂死。不引第三方依赖，只能给模式
# 和文本都设上限：超限一律判不匹配（宁可漏判，也不能挂死进程）。
_REGEX_MAX_PATTERN = 500
_REGEX_MAX_TEXT = 2000


def _to_float(v) -> float:
    """数值条件值转 float：超大整数（如 10**400）会 OverflowError，不能让它冒成 500。"""
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        return 0.0
    try:
        return float(v)
    except (OverflowError, ValueError):
        return 0.0


def _pair(rule: dict) -> tuple[float, float]:
    v = rule.get("value")
    if isinstance(v, (int, float)) and not isinstance(v, bool):
        v = [v]
    if not isinstance(v, list) or not v:
        return 0.0, 0.0
    a = _to_float(v[0])
    b = _to_float(v[1]) if len(v) > 1 else a
    return a, b


def _unit_scale(rule: dict, d: dict) -> float:
    """把规则里的值换算到库内单位：fileSize 用字节，duration 用秒。"""
    unit = rule.get("unit") or d.get("unitDefault") or (d.get("unit") or ("",))[0]
    if d["field"] == "size":
        return 1024.0 if unit == "kb" else 1024.0 * 1024.0
    return {"s": 1.0, "m": 60.0, "h": 3600.0}.get(unit, 1.0)


def _day_bounds_ms(v: float) -> tuple[float, float] | None:
    """本地自然日的 [当日0点, 次日0点) 毫秒区间，避免循环内逐条调 localtime()。"""
    d = local_date_of(v)
    if d is None:
        return None
    try:
        lo = datetime(d.year, d.month, d.day).timestamp() * 1000.0
        nd = d + timedelta(days=1)
        hi = datetime(nd.year, nd.month, nd.day).timestamp() * 1000.0
        return lo, hi
    except (OverflowError, OSError, ValueError):
        return None


def _match_grayscale(m: dict) -> bool:
    pals = m.get("palettes")
    if not isinstance(pals, (list, tuple)) or not pals:
        return False
    seen = False
    for p in reversed(pals):
        if _ratio_pct(p) < 2:
            continue
        c = palette_color(p)
        if c is None:
            continue
        seen = True
        if not is_grayscale_rgb(c):
            return False
    return seen


# ---------------------------------------------------------------- 单条 / 条件树求值（统一走编译谓词）
def match_rule(rule: dict, m: dict, ctx: dict | None = None) -> bool:
    """求一条规则。属性/方法不认识，或者库里没有这个数据 → False。"""
    return _compile_rule(rule, ctx or {}, time.time() * 1000.0)(m)


def match_condition(cond: dict, m: dict, ctx: dict | None = None, depth: int = 0) -> bool:
    """求一组条件（支持 AND / OR 短路求值及嵌套子组）。"""
    return _compile_cond(cond, ctx or {}, time.time() * 1000.0, depth)(m)


def matches(conditions, m: dict, ctx: dict | None = None) -> bool:
    """顶层入口：一组 Condition 之间是 AND（和 Eagle 一致）。"""
    return compile_conditions(conditions, ctx)(m)


# ---------------------------------------------------------------- 预编译求值器（热路径）
def _always_false(_m) -> bool:
    return False


def _always_true(_m) -> bool:
    return True


def _compile_string_pred(rule: dict, getter):
    method = rule.get("method")
    if method == "empty":
        return lambda m: not str(getter(m) or "")
    if method == "not-empty":
        return lambda m: bool(str(getter(m) or ""))
    raw_b = str(rule.get("value") or "")
    if method == "regex":
        if not raw_b or len(raw_b) > _REGEX_MAX_PATTERN:
            return _always_false
        try:
            pat = re.compile(raw_b, re.I)
        except re.error:
            return _always_false
        search = pat.search

        def _rx(m):
            a = str(getter(m) or "").lower()
            return len(a) <= _REGEX_MAX_TEXT and search(a) is not None

        return _rx
    b = raw_b.lower()
    if method == "equal":
        return lambda m: str(getter(m) or "").lower() == b
    if method == "unequal":
        return lambda m: str(getter(m) or "").lower() != b
    if method == "startWith":
        return lambda m: str(getter(m) or "").lower().startswith(b)
    if method == "endWith":
        return lambda m: str(getter(m) or "").lower().endswith(b)
    if method == "contain":
        return lambda m: b in str(getter(m) or "").lower()
    if method == "uncontain":
        return lambda m: b not in str(getter(m) or "").lower()
    return _always_false


def _compile_rule(rule: dict, ctx: dict, now_ms: float):
    if not isinstance(rule, dict):
        return _always_false
    prop = _canon(rule.get("property"))
    d = _rule_def(prop)
    if d is None or d.get("unsupported"):
        return _always_false
    method = rule.get("method")
    kind = d["kind"]

    if prop == "folderName":
        names = ctx.get("folder_names") or {}

        def _get_fnames(m):
            fids = m.get("folders")
            if not fids:
                return ""
            return " ".join(str(names.get(fid, "")) for fid in fids)

        return _compile_string_pred(rule, _get_fnames)

    if kind == "string":
        field = d["field"]
        return _compile_string_pred(rule, lambda m, f=field: m.get(f))

    if kind == "number":
        field = d["field"]
        scale = _unit_scale(rule, d) if d.get("unit") else 1.0
        v1, v2 = _pair(rule)
        # 将比较阈值换算回字段原生单位，循环内省去每条目的浮点除法
        t1, t2 = v1 * scale, v2 * scale

        def _num_val(m):
            x = m.get(field)
            if x is None:
                return None
            if type(x) is int or type(x) is float:
                return x
            try:
                return float(x)
            except (TypeError, ValueError, OverflowError):
                return None

        if method == "=":
            return lambda m: (x := _num_val(m)) is not None and x == t1
        if method == ">=":
            return lambda m: (x := _num_val(m)) is not None and x >= t1
        if method == "<=":
            return lambda m: (x := _num_val(m)) is not None and x <= t1
        if method == ">":
            return lambda m: (x := _num_val(m)) is not None and x > t1
        if method == "<":
            return lambda m: (x := _num_val(m)) is not None and x < t1
        if method == "between":
            return lambda m: (x := _num_val(m)) is not None and t1 <= x <= t2
        return _always_false

    if kind == "date":
        field = d["field"]
        v1, v2 = _pair(rule)

        def _date_val(m):
            x = m.get(field)
            if not x:
                return None
            if type(x) is int or type(x) is float:
                return float(x)
            try:
                return float(x)
            except (TypeError, ValueError, OverflowError):
                return None

        if method == "on":
            bounds = _day_bounds_ms(v1)
            if bounds is None:
                return _always_false
            lo, hi = bounds
            return lambda m: (x := _date_val(m)) is not None and lo <= x < hi
        if method == "before":
            hi = v1 + _DAY
            return lambda m: (x := _date_val(m)) is not None and x <= hi
        if method == "after":
            return lambda m: (x := _date_val(m)) is not None and x >= v1
        if method == "between":
            hi = v2 + _DAY
            return lambda m: (x := _date_val(m)) is not None and v1 <= x <= hi
        if method == "within":
            cutoff = now_ms - v1 * _DAY
            return lambda m: (x := _date_val(m)) is not None and x >= cutoff
        return _always_false

    if kind == "set":
        field = d["field"]
        strict_empty_guard = prop in ("tags", "folders", "person")
        if method == "empty":
            def _is_empty(m):
                v = m.get(field)
                if isinstance(v, str):
                    return not v
                return not (isinstance(v, (list, tuple, set)) and bool(v))
            return _is_empty
        if method == "not-empty":
            def _not_empty(m):
                v = m.get(field)
                if isinstance(v, str):
                    return bool(v)
                return isinstance(v, (list, tuple, set)) and bool(v)
            return _not_empty
        rv = rule.get("value")
        if isinstance(rv, str):
            rv = [rv]
        val_set = frozenset(str(v).lower() for v in (rv if isinstance(rv, (list, tuple, set)) else []))
        vlen = len(val_set)
        if vlen == 0:
            if method == "intersection":
                return _always_false if strict_empty_guard else _always_true
            if method == "equal":
                if strict_empty_guard:
                    return _always_false
                return lambda m: not m.get(field)
            return _always_false  # union / identity on empty set -> False

        def _cur_set(m):
            v = m.get(field)
            if not v:
                return None
            if isinstance(v, str):
                return {v.lower()}
            if isinstance(v, (list, tuple, set)):
                return {str(x).lower() for x in v}
            return None

        if method == "union":
            return lambda m: (s := _cur_set(m)) is not None and not val_set.isdisjoint(s)
        if method == "intersection":
            return lambda m: (s := _cur_set(m)) is not None and val_set.issubset(s)
        if method == "identity":
            return lambda m: (s := _cur_set(m)) is None or val_set.isdisjoint(s)
        if method == "equal":
            return lambda m: (s := _cur_set(m)) is not None and len(s) == vlen and val_set.issubset(s)
        return _always_false

    if prop == "type":
        val = str(rule.get("value") or "").lower()
        tset = TYPE_SETS.get(val)
        neg = method == "unequal"
        if tset is not None:
            if neg:
                return lambda m: (e := str(m.get("ext") or "").lower()) == "" or e not in tset
            return lambda m: (e := str(m.get("ext") or "").lower()) != "" and e in tset
        if neg:
            return lambda m: (e := str(m.get("ext") or "").lower()) == "" or e != val
        return lambda m: (e := str(m.get("ext") or "").lower()) != "" and e == val

    if prop == "rating":
        val = rule.get("value")
        if str(val) == "none":
            neg = method == "unequal"
            def _r_none(m):
                s = m.get("star") or 0
                try:
                    s = int(s)
                except (TypeError, ValueError):
                    s = 0
                return (s != 0) if neg else (s == 0)
            return _r_none
        try:
            n = int(val)
        except (TypeError, ValueError):
            return _always_false

        def _star_of(m):
            s = m.get("star") or 0
            if type(s) is int:
                return s
            try:
                return int(s)
            except (TypeError, ValueError):
                return 0

        if method == "equal":
            return lambda m: _star_of(m) == n
        if method == "unequal":
            return lambda m: _star_of(m) != n
        if method == "contain":
            return lambda m: _star_of(m) >= n
        return _always_false

    if prop == "shape":
        val = rule.get("value")
        neg = method == "unequal"
        if val == "custom":
            try:
                rw = float(rule.get("width") or 0)
                rh = float(rule.get("height") or 0)
            except (TypeError, ValueError):
                return _always_false
            if not (rw and rh):
                return _always_false
            ratio = rw / rh

            def _sh_custom(m):
                try:
                    iw = float(m.get("width") or 0)
                    ih = float(m.get("height") or 0)
                except (TypeError, ValueError):
                    return False
                if not (iw and ih):
                    return False
                res = abs(iw / ih - ratio) < 1e-6
                return (not res) if neg else res

            return _sh_custom
        if neg:
            return lambda m: shape_of(m.get("width"), m.get("height")) != val
        return lambda m: shape_of(m.get("width"), m.get("height")) == val

    if prop == "color":
        if method == "grayscale":
            return _match_grayscale
        target = _hex_to_rgb(rule.get("value"))
        if not target:
            return _always_false
        tr, tg, tb = int(target[0]), int(target[1]), int(target[2])
        target_rgb = (tr, tg, tb)
        target_lab = rgb_to_lab(target_rgb)
        sim = COLOR_ACCURACY if method == "accuracy" else COLOR_SIMILAR
        sim_sq = sim * sim

        def _col(m):
            pals = m.get("palettes")
            if not isinstance(pals, (list, tuple)) or not pals:
                return False
            c0 = palette_color(pals[0])
            if c0 is None:
                return False
            if (abs(c0[0] - tr) > COLOR_CHANNEL_GUARD
                    or abs(c0[1] - tg) > COLOR_CHANNEL_GUARD
                    or abs(c0[2] - tb) > COLOR_CHANNEL_GUARD):
                return False
            if c0[0] == tr and c0[1] == tg and c0[2] == tb:
                return True
            for p in pals[:2]:
                if _ratio_pct(p) < COLOR_MAIN_RATIO:
                    continue
                c = palette_color(p)
                if c is not None and color_near_lab(c, target_rgb, target_lab, sim_sq):
                    return True
            return False

        return _col

    return _always_false


def _compile_cond(cond: dict, ctx: dict, now_ms: float, depth: int = 0):
    if not isinstance(cond, dict) or depth > 8:
        return _always_false
    rules = cond.get("rules") or []
    if not rules:
        return _always_false
    preds = [
        _compile_cond(r, ctx, now_ms, depth + 1) if (isinstance(r, dict) and "rules" in r)
        else _compile_rule(r, ctx, now_ms)
        for r in rules
    ]
    is_or = (cond.get("match") or "AND") == "OR"
    neg = str(cond.get("boolean") or "TRUE").strip().upper() == "FALSE"
    if len(preds) == 1:
        p0 = preds[0]
        return (lambda m: not p0(m)) if neg else p0
    if is_or:
        if neg:
            def _nor(m):
                for p in preds:
                    if p(m):
                        return False
                return True
            return _nor
        def _or(m):
            for p in preds:
                if p(m):
                    return True
            return False
        return _or
    if neg:
        def _nand(m):
            for p in preds:
                if not p(m):
                    return True
            return False
        return _nand
    def _and(m):
        for p in preds:
            if not p(m):
                return False
        return True
    return _and


def compile_conditions(conditions, ctx: dict | None = None):
    """把整棵条件树预编译为单次可调用谓词 `fn(item) -> bool`。

    一次查询只编译一次（预编译正则、预换算数值/日期阈值、预计算 Lab 色值、
    AND/OR 短路求值），在大库上较逐条解释执行快数倍至数十倍。
    """
    if conditions is None:
        return _always_true
    if isinstance(conditions, dict):
        if "conditions" in conditions and "rules" not in conditions:
            conditions = conditions.get("conditions")
        else:
            conditions = [conditions]
    if not isinstance(conditions, list):
        return _always_false
    if not conditions:
        return _always_true
    ctx = ctx or {}
    now_ms = time.time() * 1000.0
    preds = [_compile_cond(c, ctx, now_ms, 0) for c in conditions]
    if len(preds) == 1:
        return preds[0]

    def _all(m):
        for p in preds:
            if not p(m):
                return False
        return True

    return _all
