#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
eagle_taggroup —— 标签分组（3.5.8）

改的是库根 metadata.json 的 tagsGroups 数组，与 Eagle 的 TagManager.groups 同一处
（Eagle 见 ref/eagle-frontend/app.bundle.js:23090 读入、:42498-42511 保存映射、
:42522-42529 写回 metadata.json）。三个写操作都走 eagle_meta_tx.meta_apply，
返回形状见那里的 RESULT_KEYS。

分组只是"哪些标签算一类"的归类信息，绝不碰任何条目的 tags 字段：Eagle 的
removeGroup(groupID, isRemoveTags)（app.bundle.js:48280-48304）带一个"连组里的标签
一起永久删掉"的分支，我们不做 —— 删标签是 eagle_tag.tag_delete 的职责，两件事
分开，删掉一个分组永远不会顺手删掉用户的数据。

磁盘形状（对齐 Eagle，app.bundle.js:42498-42511）：

    "tagsGroups": [{"id": "...", "name": "题材", "tags": ["风景", "人像"]}]

color / description 是可选的，我们只在真有值时写，空值把键删掉而不是写空串
（Eagle 那边 undefined 也是不带）。
"""

from __future__ import annotations

from pathlib import Path

from eagle_atomic import jload
from eagle_meta_tx import (OP_TAGGROUP_CREATE, OP_TAGGROUP_DELETE,
                           OP_TAGGROUP_UPDATE, meta_apply, new_id)

MAX_NAME = 60
MAX_TAGS = 200


def _meta_path(lib) -> Path:
    return Path(lib).expanduser().resolve() / "metadata.json"


def _groups(meta) -> list:
    """metadata 里的 tagsGroups 数组；不是数组（缺失 / {} / 垃圾）就当空数组。"""
    arr = meta.get("tagsGroups") if isinstance(meta, dict) else None
    return arr if isinstance(arr, list) else []


def _clean_name(name) -> str:
    n = str(name or "").strip()
    if not n:
        raise ValueError("分组名不能为空")
    if len(n) > MAX_NAME:
        raise ValueError("分组名太长（最多 %d 字）" % MAX_NAME)
    return n


def _clean_tags(tags) -> list:
    """标签名数组：去空白、去重（大小写不敏感）、保序。"""
    if tags is None:
        return []
    if isinstance(tags, str):
        tags = [tags]
    if not isinstance(tags, (list, tuple)):
        raise ValueError("tags 必须是标签名数组")
    out, seen = [], set()
    for t in tags:
        s = str(t or "").strip()
        if not s:
            continue
        k = s.lower()
        if k in seen:
            continue
        seen.add(k)
        out.append(s)
    if len(out) > MAX_TAGS:
        raise ValueError("一个分组最多 %d 个标签" % MAX_TAGS)
    return out


def taggroup_list(lib) -> list:
    """库根 metadata.json 的 tagsGroups 清单（每次读盘，与 list_saved_filters 同口径）。

    容错：文件不存在 / JSON 坏了 / 不是对象 / 不是数组 → 返回空清单；
    数组里的非对象成员、没有 id 的成员直接跳过（它们没法被 UI 寻址）。
    """
    p = _meta_path(lib)
    try:
        obj = jload(p) if p.is_file() else {}
    except Exception:
        return []
    rows = []
    for g in _groups(obj):
        if not isinstance(g, dict):
            continue
        gid = str(g.get("id") or "").strip()
        if not gid:
            continue
        try:
            tags = _clean_tags(g.get("tags"))
        except Exception:          # 组里的 tags 是垃圾（对象 / 数字）时读路径不炸
            tags = []
        row = {"id": gid, "name": str(g.get("name") or ""), "tags": tags}
        for k in ("color", "description"):
            if g.get(k):
                row[k] = g[k]
        rows.append(row)
    return rows


def taggroup_create(lib, name, tags=None, color=None, description=None,
                    journal_dir=None, force: bool = False,
                    emulate_backup: bool = True) -> dict:
    name = _clean_name(name)
    tag_names = _clean_tags(tags)
    color = str(color or "").strip()
    description = str(description or "").strip()

    def fn(meta, ctx):
        arr = meta.get("tagsGroups")
        if not isinstance(arr, list):
            arr = meta["tagsGroups"] = []
        used = {g.get("id") for g in arr if isinstance(g, dict)}
        node = {"id": new_id(used), "name": name, "tags": tag_names}
        if color:
            node["color"] = color
        if description:
            node["description"] = description
        arr.append(node)
        ctx["result"] = {"id": node["id"], "name": name, "tags": len(tag_names)}

    return meta_apply(lib, OP_TAGGROUP_CREATE, fn, journal_dir, force, emulate_backup)


def taggroup_update(lib, gid, patch, journal_dir=None, force: bool = False,
                    emulate_backup: bool = True) -> dict:
    gid = str(gid or "").strip()
    if not gid:
        raise ValueError("缺少分组 id")
    patch = patch if isinstance(patch, dict) else {}
    new_name = _clean_name(patch["name"]) if patch.get("name") is not None else None
    new_tags = _clean_tags(patch["tags"]) if patch.get("tags") is not None else None

    def fn(meta, ctx):
        arr = _groups(meta)
        node = next((g for g in arr if isinstance(g, dict) and str(g.get("id")) == gid), None)
        if node is None:
            raise ValueError("分组不存在：%s" % gid)
        if new_name is not None:
            node["name"] = new_name
        if new_tags is not None:
            node["tags"] = new_tags
        for k in ("color", "description"):
            if patch.get(k) is not None:
                v = str(patch.get(k) or "").strip()
                if v:
                    node[k] = v
                else:
                    node.pop(k, None)
        ctx["result"] = {"id": gid, "name": node.get("name"),
                         "tags": len(node.get("tags") or [])}

    return meta_apply(lib, OP_TAGGROUP_UPDATE, fn, journal_dir, force, emulate_backup)


def taggroup_delete(lib, gid, journal_dir=None, force: bool = False,
                    emulate_backup: bool = True) -> dict:
    gid = str(gid or "").strip()
    if not gid:
        raise ValueError("缺少分组 id")

    def fn(meta, ctx):
        arr = _groups(meta)
        node = next((g for g in arr if isinstance(g, dict) and str(g.get("id")) == gid), None)
        if node is None:
            raise ValueError("分组不存在：%s" % gid)
        arr.remove(node)
        ctx["result"] = {"id": gid, "name": node.get("name"),
                         "tags": [str(t) for t in (node.get("tags") or [])]}

    return meta_apply(lib, OP_TAGGROUP_DELETE, fn, journal_dir, force, emulate_backup)
