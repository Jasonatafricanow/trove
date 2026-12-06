#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
eagle_smartfolder —— 智能文件夹（从 eagle_organize.py 拆出）

改的是库根 metadata.json 的 smartFolders 数组。3 个写操作都走
eagle_meta_tx.meta_apply，返回形状见那里的 RESULT_KEYS。

**写入前过 conditions DSL 校验**：拆分前 smartfolder_create / smartfolder_update
只检查"条件非空"（原 eagle_organize.py:384-385、406-408），
m1-viewer/server.py:601/610（拆分前行号，对应现 server.py:697/706）调用处也不校验，
于是任何写坏的条件树都会原样落进 metadata.json，直到用户点开那个智能文件夹
才在求值时炸（eagle_conditions.match_condition）。现在非法 DSL 在写入前就被拒，
抛 ValueError —— server.py:369 把它映射成 HTTP 400 + bad_request。
"""

from __future__ import annotations

from eagle_conditions import validate_conditions
from eagle_meta_tx import (OP_SMARTFOLDER_CREATE, OP_SMARTFOLDER_DELETE,
                           OP_SMARTFOLDER_UPDATE, meta_apply, new_id)


def validate_conditions_or_raise(conditions, label: str = "智能文件夹") -> None:
    """conditions 不过 eagle_conditions 的 DSL 校验就抛 ValueError（带具体原因）。

    eagle_conditions.validate_conditions 返回 (是否合法, 错误信息)，错误信息已经是
    中文的具体原因（例如 'width 不支持方法 NOPE'、'match 只能是 "AND" 或 "OR"'），
    这里只补上"是哪一步"的前缀，方便前端直接把 message 显示给用户。
    """
    ok, err = validate_conditions(conditions)
    if not ok:
        raise ValueError(f"{label}条件非法：{err}")


def _sf_list(meta: dict) -> list:
    """smartFolders 可能被写成 null / 对象；这里统一收成 list，读路径不改写库。"""
    arr = meta.get("smartFolders")
    return arr if isinstance(arr, list) else []


def _clean_name(name: str) -> str:
    n = (name or "").strip()
    if not n:
        raise ValueError("智能文件夹名不能为空")
    if len(n) > 60:                    # 与 saved-filter 的 60 字上限对齐
        raise ValueError("智能文件夹名不能超过 60 字")
    return n


def smartfolder_create(lib, name: str, conditions: list, icon: str = "", icon_color: str = "",
                       journal_dir=None, force: bool = False,
                       emulate_backup: bool = True) -> dict:
    name = _clean_name(name)
    if not conditions:
        raise ValueError("至少要有一个条件")
    validate_conditions_or_raise(conditions)

    def fn(meta, ctx):
        arr = meta.get("smartFolders")
        if not isinstance(arr, list):
            arr = meta["smartFolders"] = []
        used = {s.get("id") for s in arr}
        node = {"id": new_id(used), "icon": icon, "iconColor": icon_color, "name": name,
                "description": "", "modificationTime": ctx["time"],
                "conditions": conditions, "children": []}
        arr.append(node)
        ctx["result"] = {"id": node["id"], "name": name, "count": len(conditions)}

    return meta_apply(lib, OP_SMARTFOLDER_CREATE, fn, journal_dir, force, emulate_backup)


def smartfolder_update(lib, sfid: str, patch: dict, journal_dir=None, force: bool = False,
                       emulate_backup: bool = True) -> dict:
    # 改名字同样要过空名/超长校验（create 拦了，update 不能开后门）
    if isinstance(patch, dict) and patch.get("name") is not None:
        patch = dict(patch)
        patch["name"] = _clean_name(patch["name"])
    # 只有真要写 conditions 时才校验：改名字/图标不该被一份历史遗留的坏条件挡住
    if isinstance(patch, dict) and patch.get("conditions") is not None:
        validate_conditions_or_raise(patch["conditions"])

    def fn(meta, ctx):
        arr = _sf_list(meta)
        node = next((s for s in arr if s.get("id") == sfid), None)
        if node is None:
            raise ValueError(f"智能文件夹不存在：{sfid}")
        changed = False
        for k in ("name", "icon", "iconColor", "description", "conditions"):
            if k in patch and patch[k] is not None and node.get(k) != patch[k]:
                node[k] = patch[k]
                changed = True
        if changed:
            # 只有真有字段变化才刷新 modificationTime，空 patch 不再动时间戳
            node["modificationTime"] = ctx["time"]
        ctx["result"] = {"id": sfid, "name": node.get("name")}

    return meta_apply(lib, OP_SMARTFOLDER_UPDATE, fn, journal_dir, force, emulate_backup)


def smartfolder_delete(lib, sfid: str, journal_dir=None, force: bool = False,
                       emulate_backup: bool = True) -> dict:
    def fn(meta, ctx):
        arr = _sf_list(meta)
        node = next((s for s in arr if s.get("id") == sfid), None)
        if node is None:
            raise ValueError(f"智能文件夹不存在：{sfid}")
        arr.remove(node)
        ctx["result"] = {"id": sfid, "name": node.get("name")}

    return meta_apply(lib, OP_SMARTFOLDER_DELETE, fn, journal_dir, force, emulate_backup)
