#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_action_engine —— run_action 统一入口（含 dry_run 分发）

    run_action(name, lib, params=None, dry_run=False)

dry_run=True：只走 preview（eagle_action_preview 的只读实现），返回
    {"action", "dry_run": True, "needs_write", "would_change": [...]}，不写盘。
dry_run=False：调用 action 的 run —— 那只是领域公开 API 的适配器（_adapter）。

参数校验先于任何副作用：未知参数 / 缺必填参数 / 参数类型不对一律 ValueError，消息里带 action 名。

类型校验按注册表声明的 schema 走（eagle_action_registry 的 _p() 第一个参数）：GET /api/actions
已经把这个 type 对外暴露，执行侧不能只当注释。
"""

from __future__ import annotations

import os

from eagle_action_registry import get_action

# 声明过的类型名 → 判定函数。支持 "str|None" 这样的联合与 "list[str]" 这样的元素类型；
# path 收 str 与 os.PathLike；bool 单独判，避免 True/False 被 isinstance(1, int) 放过去。
_PRIMITIVES = {
    "str": lambda v: isinstance(v, str),
    "bool": lambda v: isinstance(v, bool),
    "int": lambda v: isinstance(v, int) and not isinstance(v, bool),
    "float": lambda v: isinstance(v, (int, float)) and not isinstance(v, bool),
    "dict": lambda v: isinstance(v, dict),
    "path": lambda v: isinstance(v, (str, os.PathLike)),
}


def _type_ok(spec_type: str, value) -> bool:
    """value 是否满足注册表声明的类型串（如 "str|None" / "list[str]"）。"""
    for part in spec_type.split("|"):
        part = part.strip()
        if part.startswith("list"):
            if not isinstance(value, (list, tuple)):
                continue
            inner = part[5:-1] if "[" in part else ""
            if inner and not all(_type_ok(inner, x) for x in value):
                continue
            return True
        fn = _PRIMITIVES.get(part)
        if fn is not None and fn(value):
            return True
    return False


def _check_params(a: dict, params: dict) -> None:
    spec = a["params"]
    unknown = [k for k in params if k not in spec]
    if unknown:
        raise ValueError(f"{a['name']}：未知参数 {unknown}（可用：{sorted(spec)}）")
    # 显式传 None 不算提供了必填参数（否则 run_action 会把 None 当默认值填下去）
    miss = [k for k, s in spec.items()
            if s.get("required") and (k not in params or params[k] is None)]
    if miss:
        raise ValueError(f"{a['name']}：缺少必填参数 {miss}")
    # 类型：None 视同「没提供」（必填的 None 上面已拦），只看显式给出的值。
    bad = [f"{k}={params[k]!r}（应为 {s['type']}）" for k, s in spec.items()
           if k in params and params[k] is not None and not _type_ok(s["type"], params[k])]
    if bad:
        raise ValueError(f"{a['name']}：参数类型不对 {bad}")


def _fill(a: dict, params: dict) -> dict:
    return {k: (params[k] if k in params else s.get("default"))
            for k, s in a["params"].items()}


def run_action(name: str, lib, params: dict | None = None, dry_run: bool = False) -> dict:
    """统一入口。

    dry_run=True：只走 preview（只读 API），返回
        {"action", "dry_run": True, "needs_write", "would_change": [...]}，不写盘。
    dry_run=False：调用 action 的 run —— 那只是领域公开 API 的适配器。
    """
    a = get_action(name)
    p = dict(params or {})
    _check_params(a, p)
    kw = _fill(a, p)
    if dry_run:
        return {"action": a["name"], "dry_run": True, "needs_write": a["needs_write"],
                "would_change": list(a["preview"](lib, **kw))}
    return a["run"](lib, **kw)
