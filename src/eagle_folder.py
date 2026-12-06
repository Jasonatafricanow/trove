#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
eagle_folder —— 文件夹（从 eagle_organize.py 拆出）

改的是库根 metadata.json 的 folders 树，以及被牵连的条目 metadata.json 的 folders 字段。
6 个写操作都走 eagle_meta_tx.meta_apply，返回形状见那里的 RESULT_KEYS。
"""

from __future__ import annotations

from pathlib import Path

from eagle_core import jload, now_ms
from eagle_item_write import _strip_folder
from eagle_meta_tx import (OP_FOLDER_CREATE, OP_FOLDER_DELETE, OP_FOLDER_MOVE,
                           OP_FOLDER_ORDER_BY, OP_FOLDER_RENAME, OP_FOLDER_SORT,
                           meta_apply, new_id)

FOLDER_ORDER_BY = ("BTIME", "NAME", "RATING", "MANUAL", "IMPORT")


# --------------------------------------------------------------------------
# 文件夹树工具
# --------------------------------------------------------------------------

def _walk(nodes, parent=None):
    """深度遍历文件夹树，产出 (node, 同级列表, 父节点)。"""
    for n in nodes or []:
        yield n, nodes, parent
        yield from _walk(n.get("children") or [], n)


def _find(folders, fid):
    for n, sibs, parent in _walk(folders):
        if n.get("id") == fid:
            return n, sibs, parent
    return None, None, None


def _desc_ids(node) -> list[str]:
    out = []
    for n, _, _ in _walk(node.get("children") or []):
        out.append(n.get("id"))
    return out


def _new_folder(name: str, used: set[str] | None = None) -> dict:
    """Eagle 实测字段顺序：id,name,description,children,modificationTime,tags,password,passwordTips"""
    return {
        "id": new_id(used),
        "name": name,
        "description": "",
        "children": [],
        "modificationTime": now_ms(),
        "tags": [],
        "password": "",
        "passwordTips": "",
    }


# --------------------------------------------------------------------------
# 文件夹写操作
# --------------------------------------------------------------------------

def folder_create(lib, name: str, parent_id: str | None = None, journal_dir=None,
                  force: bool = False, emulate_backup: bool = True) -> dict:
    name = (name or "").strip()
    if not name:
        raise ValueError("文件夹名不能为空")

    def fn(meta, ctx):
        folders = meta.setdefault("folders", [])
        used = {n.get("id") for n, _, _ in _walk(folders)}
        node = _new_folder(name, used)
        if parent_id:
            p, sibs, _ = _find(folders, parent_id)
            if p is None:
                raise ValueError(f"父文件夹不存在：{parent_id}")
            p.setdefault("children", []).append(node)
        else:
            folders.append(node)
        # 根文件夹时 parent 为 None（不要写成 ""，调用方用它判断层级）
        ctx["result"] = {"id": node["id"], "name": name, "parent": parent_id}

    return meta_apply(lib, OP_FOLDER_CREATE, fn, journal_dir, force, emulate_backup)


def folder_rename(lib, fid: str, name: str, journal_dir=None, force: bool = False,
                  emulate_backup: bool = True) -> dict:
    name = (name or "").strip()
    if not name:
        raise ValueError("文件夹名不能为空")

    def fn(meta, ctx):
        n, _, _ = _find(meta.get("folders", []), fid)
        if n is None:
            raise ValueError(f"文件夹不存在：{fid}")
        old = n.get("name")
        n["name"] = name
        n["modificationTime"] = ctx["time"]
        ctx["result"] = {"id": fid, "old": old, "name": name}

    return meta_apply(lib, OP_FOLDER_RENAME, fn, journal_dir, force, emulate_backup)


def folder_scope_ids(lib, fid: str, recursive: bool = False) -> list[str]:
    """删除 fid（recursive 时含全部后代）会波及的文件夹 id 列表。

    调用方拿它去 Library.children 里圈候选条目，省掉 meta_apply 的全库扫描。
    """
    mpath = Path(lib).expanduser().resolve() / "metadata.json"
    try:
        meta = jload(mpath)
    except (OSError, ValueError) as e:
        # metadata.json 读不出来 / 不是合法 JSON：调用方只 except ValueError，
        # 这里统一成 ValueError，别让它穿透成 500。
        raise ValueError(f"metadata.json 读不出来：{e}") from e
    if not isinstance(meta, dict):
        raise ValueError("metadata.json 顶层不是对象")
    node, _, _ = _find(meta.get("folders", []), fid)
    if node is None:
        raise ValueError(f"文件夹不存在：{fid}")
    ids = _desc_ids(node) if recursive else []
    ids.append(fid)
    return ids


def folder_delete(lib, fid: str, recursive: bool = False, journal_dir=None,
                  force: bool = False, emulate_backup: bool = True,
                  strip_ids: list[str] | None = None) -> dict:
    def fn(meta, ctx):
        folders = meta.get("folders", [])
        node, sibs, _ = _find(folders, fid)
        if node is None:
            raise ValueError(f"文件夹不存在：{fid}")
        kids = node.get("children") or []
        idx = sibs.index(node)
        if kids and recursive:
            for k in _desc_ids(node):
                _strip_folder(ctx, k, strip_ids)
            sibs.pop(idx)
            ctx["notes"].append(f"递归删除，含 {len(kids)} 个子文件夹")
        elif kids:
            sibs[idx:idx + 1] = kids          # 子文件夹上移到原位置
            ctx["notes"].append(f"子文件夹上移 {len(kids)} 个")
        else:
            sibs.pop(idx)
        moved = _strip_folder(ctx, fid, strip_ids)
        ctx["result"] = {"id": fid, "name": node.get("name"), "items_unfiled": moved}

    return meta_apply(lib, OP_FOLDER_DELETE, fn, journal_dir, force, emulate_backup)


def folder_move(lib, fid: str, parent_id: str | None = None, index: int | None = None,
                journal_dir=None, force: bool = False, emulate_backup: bool = True) -> dict:
    def fn(meta, ctx):
        folders = meta.setdefault("folders", [])
        node, sibs, _ = _find(folders, fid)
        if node is None:
            raise ValueError(f"文件夹不存在：{fid}")
        if parent_id:
            if parent_id == fid or parent_id in _desc_ids(node):
                raise ValueError("不能把文件夹移动到它自己或它的子文件夹里")
            p, _, _ = _find(folders, parent_id)
            if p is None:
                raise ValueError(f"目标文件夹不存在：{parent_id}")
        sibs.pop(sibs.index(node))
        target = (_find(folders, parent_id)[0].setdefault("children", [])
                  if parent_id else folders)
        if index is None or index < 0 or index > len(target):
            target.append(node)
        else:
            target.insert(index, node)
        ctx["result"] = {"id": fid, "parent": parent_id, "index": target.index(node)}

    return meta_apply(lib, OP_FOLDER_MOVE, fn, journal_dir, force, emulate_backup)


def folder_sort(lib, parent_id: str | None, order: list[str], journal_dir=None,
                force: bool = False, emulate_backup: bool = True) -> dict:
    """按给定 id 顺序重排某一层文件夹（手动排序）。"""
    order = list(dict.fromkeys(order or []))    # 重复 id 会让后者覆盖前者，先去重
    if not order:
        raise ValueError("order 不能为空")       # 空顺序不该白写一次盘、白记一条日志

    def fn(meta, ctx):
        folders = meta.get("folders", [])
        if parent_id:
            p, _, _ = _find(folders, parent_id)
            if p is None:
                raise ValueError(f"父文件夹不存在：{parent_id}")
            target = p.setdefault("children", [])
        else:
            target = folders
        rank = {fid: i for i, fid in enumerate(order)}
        known = {n.get("id") for n in target}
        extra = [fid for fid in rank if fid not in known]
        if extra:
            # 顺序里混进了不属于这一层的 id：静默忽略会把「排序没生效」藏起来
            raise ValueError(f"order 里有不属于该层的文件夹 id：{extra[:3]}")
        before = [n.get("id") for n in target]
        target.sort(key=lambda n: rank.get(n.get("id"), len(rank)))
        ctx["result"] = {"before": before, "after": [n.get("id") for n in target]}

    return meta_apply(lib, OP_FOLDER_SORT, fn, journal_dir, force, emulate_backup)


def folder_set_order_by(lib, fid: str, order_by: str = "BTIME", sort_increase: bool = True,
                        journal_dir=None, force: bool = False,
                        emulate_backup: bool = True) -> dict:
    if order_by not in FOLDER_ORDER_BY:
        raise ValueError(f"orderBy 只能是 {FOLDER_ORDER_BY}")

    def fn(meta, ctx):
        n, _, _ = _find(meta.get("folders", []), fid)
        if n is None:
            raise ValueError(f"文件夹不存在：{fid}")
        n["orderBy"] = order_by
        n["sortIncrease"] = bool(sort_increase)
        n["modificationTime"] = ctx["time"]
        ctx["result"] = {"id": fid, "orderBy": order_by, "sortIncrease": bool(sort_increase)}

    return meta_apply(lib, OP_FOLDER_ORDER_BY, fn, journal_dir, force, emulate_backup)
