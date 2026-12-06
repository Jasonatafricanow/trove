"""条件 DSL 的文字层 —— 条件树的人话摘要与统计。

eagle_conditions 按职责拆出来的一层（机械等价重构，行为不变）：

  * describe / _describe_cond：把条件树压成一句人能读的摘要
  * unsupported_properties：列出库里没有对应数据的属性（前端提示用）
  * count_rules：数条件树里实际有多少条叶子规则

属性表与校验在 eagle_conditions_spec；对外请继续从 eagle_conditions
（重导出入口）取名字。
"""

from __future__ import annotations

from eagle_conditions_spec import (
    NO_VALUE_METHODS,
    OPTION_LABELS,
    PROPERTY_RULES,
    _METHOD_CN,
    _canon,
    _rule_def,
    option_label,
)


def _as_groups(conditions) -> list:
    """把条件树入口统一成「组列表」：{conditions:[...]} 包装、单个组对象、列表都接受。

    形状规则与求值层 eagle_conditions_match.matches 完全一致，三处文字层函数共用，
    避免再分叉。
    """
    if isinstance(conditions, dict):
        if "rules" in conditions:
            return [conditions]
        inner = conditions.get("conditions")
        if isinstance(inner, dict):
            return [inner]
        return inner if isinstance(inner, list) else []
    return conditions if isinstance(conditions, list) else []


# ---------------------------------------------------------------- 描述 / 备注
def describe(conditions) -> str:
    """把条件树压成一句人能读的摘要（侧栏、智能文件夹列表用）。"""
    conditions = _as_groups(conditions)
    if not conditions:
        return ""
    parts = []
    for c in conditions:
        parts.append(_describe_cond(c))
    return " 且 ".join(p for p in parts if p)


def _describe_cond(c: dict) -> str:
    if not isinstance(c, dict):
        return ""
    rules = c.get("rules") or []
    bits = []
    for r in rules:
        if isinstance(r, dict) and "rules" in r:
            inner = _describe_cond(r)
            if inner:
                bits.append(f"（{inner}）")
            continue
        prop = _canon(r.get("property")) if isinstance(r, dict) else None
        d = _rule_def(prop) if isinstance(r, dict) else None
        if not d:
            continue
        label = d["label"]
        method = r.get("method")
        mcn = _METHOD_CN.get(method, method)
        if method in NO_VALUE_METHODS:
            bits.append(f"{label}{mcn}")
            continue
        val = r.get("value")
        if isinstance(val, list):
            val = "~".join(str(v) for v in val)
        elif OPTION_LABELS.get(prop):
            val = option_label(prop, val)
        unit = r.get("unit") or d.get("unitDefault") or ""
        bits.append(f"{label}{mcn}{val}{unit}")
    if not bits:
        return ""
    joiner = " 或 " if (c.get("match") or "AND") == "OR" else " 且 "
    text = joiner.join(bits)
    if len(bits) > 1:
        text = f"（{text}）"
    if (c.get("boolean") or "TRUE") == "FALSE":
        text = "非" + text
    return text


def unsupported_properties(conditions=None) -> list[str]:
    """条件里用到、但我们库里没有对应数据的属性（前端用来提示）。

    不传 conditions 时返回属性表里**全部**标了 unsupported 的标签（按属性表顺序）：
    界面上「本库永远筛不出结果」的就那几个，不必先造一条条件才知道。
    """
    if conditions is None:
        return [d["label"] for d in PROPERTY_RULES.values() if d.get("unsupported")]
    out: list[str] = []

    def walk(c):
        if not isinstance(c, dict):
            return
        for r in (c.get("rules") or []):
            if isinstance(r, dict) and "rules" in r:
                walk(r)
                continue
            d = _rule_def(r.get("property")) if isinstance(r, dict) else None
            if d and d.get("unsupported") and d["label"] not in out:
                out.append(d["label"])
    for c in _as_groups(conditions):
        walk(c)
    return out


def count_rules(conditions) -> int:
    """条件树里实际有多少条叶子规则（侧栏显示用）。"""
    n = 0

    def walk(c):
        nonlocal n
        if not isinstance(c, dict):
            return
        for r in (c.get("rules") or []):
            if isinstance(r, dict) and "rules" in r:
                walk(r)
            else:
                n += 1
    for c in _as_groups(conditions):
        walk(c)
    return n
