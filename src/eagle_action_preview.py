#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_action_preview —— dry_run 的只读预览实现（绝不落盘）

eagle_actions 的每个 action 都支持 dry_run=True。本模块就是那一步的实现：只用只读
API（jload / Library / load_item / folder_scope_ids / list_trash / latest_journal）
读一遍库里已有的元数据，算出「真跑会改什么」，返回一列人类可读的中文说明——
一个字节都不写、一个目录都不建。

    _meta_of / _walk_nodes / _find_node / _level_ids / _sf_of / _tag_hits
        只读小工具（读库根 metadata.json 与内存索引）
    _pv_<域>_<op>(lib, **kw) -> list[str]
        每个 action 一条预览；参数非法时抛与写入路径同一类异常，错误消息文本一致
    _pv_readonly(lib, **kw) -> []
        只读 action 用：影响面恒为空

依赖单向：本模块只 import 领域只读 API，不 import eagle_action_registry。
"""

from __future__ import annotations

import os
from pathlib import Path

from eagle_asset import clean_name
from eagle_conditions import (count_rules, describe, unsupported_properties,
                              validate_conditions)
from eagle_core import Library, jload, load_item
from eagle_files import list_trash
from eagle_files_rename import _plan_rename
from eagle_folder import FOLDER_ORDER_BY, folder_scope_ids
from eagle_smartfolder import validate_conditions_or_raise
from eagle_write import latest_journal


# --------------------------------------------------------------------------
# 只读小工具（preview 专用；只读 metadata.json，绝不落盘）
# --------------------------------------------------------------------------

def _meta_of(lib) -> dict:
    """库根 metadata.json（只读）。"""
    obj = jload(Path(lib).expanduser().resolve() / "metadata.json")
    return obj if isinstance(obj, dict) else {}


def _walk_nodes(nodes, parent=None):
    """只读遍历文件夹树，产出 (node, 同级列表, 父节点)。"""
    for n in nodes or []:
        yield n, nodes, parent
        yield from _walk_nodes(n.get("children") or [], n)


def _find_node(nodes, fid):
    for n, sibs, parent in _walk_nodes(nodes):
        if n.get("id") == fid:
            return n, sibs, parent
    return None, None, None


def _level_ids(nodes, parent_id) -> list:
    """某一层（parent_id=None 即库根）的文件夹 id 顺序。"""
    if not parent_id:
        return [n.get("id") for n in (nodes or [])]
    node, _, _ = _find_node(nodes, parent_id)
    return [n.get("id") for n in ((node or {}).get("children") or [])]


def _sf_of(lib, sfid):
    for s in (_meta_of(lib).get("smartFolders") or []):
        if s.get("id") == sfid:
            return s
    return None


def _tag_hits(lib, name):
    """含某个标签的条目 id（只读内存索引）。"""
    L = Library(lib)
    return list(L.tag_items.get((name or "").lower(), []))


# --------------------------------------------------------------------------
# preview：算影响面，不写盘
# --------------------------------------------------------------------------

def _pv_folder_create(lib, **kw):
    name = (kw.get("name") or "").strip()
    if not name:
        raise ValueError("文件夹名不能为空")
    parent_id = kw.get("parent_id")
    out = []
    if parent_id:
        node, _, _ = _find_node(_meta_of(lib).get("folders") or [], parent_id)
        if node is None:
            raise ValueError(f"父文件夹不存在：{parent_id}")
        out.append(f"在文件夹《{node.get('name')}》({parent_id}) 下新建子文件夹《{name}》")
    else:
        out.append(f"在库根新建文件夹《{name}》")
    out.append("库根 metadata.json：folders 树 +1 个节点（id 由 new_id 生成，13 位大写字母数字）")
    return out


def _pv_folder_rename(lib, **kw):
    fid, name = kw.get("fid"), (kw.get("name") or "").strip()
    if not name:
        raise ValueError("文件夹名不能为空")
    node, _, _ = _find_node(_meta_of(lib).get("folders") or [], fid)
    if node is None:
        raise ValueError(f"文件夹不存在：{fid}")
    return [f"文件夹 {fid} 改名：《{node.get('name')}》→《{name}》",
            "该节点的 modificationTime 刷新为当前时间（库根 metadata.json）"]


def _pv_folder_delete(lib, **kw):
    fid, recursive = kw.get("fid"), bool(kw.get("recursive"))
    ids = folder_scope_ids(lib, fid, recursive=recursive)   # 只读；不存在会抛 ValueError
    meta = _meta_of(lib)
    node, _, _ = _find_node(meta.get("folders") or [], fid)
    kids = (node or {}).get("children") or []
    L = Library(lib)
    hit = sorted({iid for i in ids for iid in L.children.get(i, [])})
    out = [f"删除文件夹《{(node or {}).get('name')}》({fid})",
           f"波及 {len(ids)} 个文件夹节点（recursive={recursive}）"]
    if kids and recursive:
        out.append(f"递归删除，含 {len(kids)} 个直接子文件夹及其全部后代")
    elif kids:
        out.append(f"非递归：{len(kids)} 个子文件夹上移到被删节点的原位置")
    out.append(f"{len(hit)} 条在库条目的 folders 字段会摘掉这些 id（不含回收站条目）")
    return out


def _pv_folder_move(lib, **kw):
    fid, parent_id, index = kw.get("fid"), kw.get("parent_id"), kw.get("index")
    meta = _meta_of(lib)
    node, _, _ = _find_node(meta.get("folders") or [], fid)
    if node is None:
        raise ValueError(f"文件夹不存在：{fid}")
    scope = set(folder_scope_ids(lib, fid, recursive=True))    # 含自身与全部后代
    if parent_id:
        if parent_id in scope:
            raise ValueError("不能把文件夹移动到它自己或它的子文件夹里")
        p, _, _ = _find_node(meta.get("folders") or [], parent_id)
        if p is None:
            raise ValueError(f"目标文件夹不存在：{parent_id}")
        where = f"文件夹《{p.get('name')}》({parent_id})"
    else:
        where = "库根"
    pos = "末尾" if index is None or index < 0 else f"第 {index} 位"
    return [f"把文件夹《{node.get('name')}》({fid}) 移到 {where}",
            f"插入位置：{pos}",
            f"会一起搬走的后代文件夹：{len(scope) - 1} 个"]


def _pv_folder_sort(lib, **kw):
    parent_id, order = kw.get("parent_id"), list(kw.get("order") or [])
    folders = _meta_of(lib).get("folders") or []
    if parent_id and _find_node(folders, parent_id)[0] is None:
        raise ValueError(f"父文件夹不存在：{parent_id}")
    before = _level_ids(folders, parent_id)
    rank = {fid: i for i, fid in enumerate(order)}
    after = sorted(before, key=lambda x: rank.get(x, len(rank)))
    if before == after:
        return [f"{'库根' if not parent_id else parent_id} 这一层的顺序已经是目标顺序，实际不会变化"]
    return [f"重排 {'库根' if not parent_id else parent_id} 这一层的 {len(before)} 个文件夹",
            f"顺序：{before} → {after}"]


def _pv_folder_set_order_by(lib, **kw):
    fid, order_by = kw.get("fid"), kw.get("order_by", "BTIME")
    if order_by not in FOLDER_ORDER_BY:
        raise ValueError(f"orderBy 只能是 {FOLDER_ORDER_BY}")
    node, _, _ = _find_node(_meta_of(lib).get("folders") or [], fid)
    if node is None:
        raise ValueError(f"文件夹不存在：{fid}")
    return [f"文件夹《{node.get('name')}》({fid}) 的排序方式："
            f"{node.get('orderBy') or '(未设置)'} → {order_by}",
            f"sortIncrease：{node.get('sortIncrease')} → {bool(kw.get('sort_increase', True))}"]


def _pv_smartfolder_create(lib, **kw):
    name, conds = (kw.get("name") or "").strip(), kw.get("conditions")
    if not name:
        raise ValueError("智能文件夹名不能为空")
    if not conds:
        raise ValueError("至少要有一个条件")
    validate_conditions_or_raise(conds)      # 与写入前同一套 DSL 校验
    return [f"新建智能文件夹《{name}》",
            f"条件树：{describe(conds)}（{count_rules(conds)} 条叶子规则，DSL 校验已通过）",
            "库根 metadata.json：smartFolders +1"]


def _pv_smartfolder_update(lib, **kw):
    sfid, patch = kw.get("sfid"), dict(kw.get("patch") or {})
    node = _sf_of(lib, sfid)
    if node is None:
        raise ValueError(f"智能文件夹不存在：{sfid}")
    if patch.get("conditions") is not None:
        validate_conditions_or_raise(patch["conditions"])
    keys = [k for k in ("name", "icon", "iconColor", "description", "conditions")
            if k in patch and patch[k] is not None]
    if not keys:
        return [f"智能文件夹《{node.get('name')}》({sfid}) 的 patch 里没有可写字段，实际不会变化"]
    return [f"更新智能文件夹《{node.get('name')}》({sfid})：字段 {keys}",
            f"其中 name：{node.get('name')} → {patch.get('name', node.get('name'))}",
            "该节点的 modificationTime 刷新"]


def _pv_smartfolder_delete(lib, **kw):
    sfid = kw.get("sfid")
    node = _sf_of(lib, sfid)
    if node is None:
        raise ValueError(f"智能文件夹不存在：{sfid}")
    return [f"删除智能文件夹《{node.get('name')}》({sfid})",
            "库根 metadata.json：smartFolders -1（条目本身不受影响，它只是个保存的筛选器）"]


def _pv_tag_set(lib, **kw):
    iid, tags = kw.get("iid"), list(kw.get("tags") or [])
    m = load_item(lib, iid)
    if m is None:
        raise ValueError(f"条目不存在：{iid}")
    new, seen = [], set()
    for t in tags:
        t = (t or "").strip()
        if t and t not in seen:
            seen.add(t)
            new.append(t)
    old = list(m.get("tags") or [])
    out = [f"条目《{m.get('name')}》({iid}) 的 tags：{old} → {new}"]
    if old == new:
        out.append("新旧一致，实际不会变化")
    out.append("该条目 metadata.json 的 tags / modificationTime / lastModified + 库根 mtime.json 刷新")
    return out


def _pv_tag_rename(lib, **kw):
    old, new = (kw.get("old") or "").strip(), (kw.get("new") or "").strip()
    if not old or not new:
        raise ValueError("标签名不能为空")
    if old == new:
        raise ValueError("新旧标签名相同")
    hits = _tag_hits(lib, old)
    return [f"标签《{old}》→《{new}》：{len(hits)} 条条目的 tags 会被改写",
            f"tags.json 的 historyTags：剔除《{old}》、加入《{new}》",
            f"受影响条目 id（最多 5 个）：{hits[:5]}"]


def _pv_tag_merge(lib, **kw):
    src, dst = (kw.get("src") or "").strip(), (kw.get("dst") or "").strip()
    if not src or not dst:
        raise ValueError("标签名不能为空")
    if src == dst:
        raise ValueError("两个标签相同")
    hits = _tag_hits(lib, src)
    return [f"标签《{src}》并入《{dst}》：{len(hits)} 条条目的 tags 会把 {src} 换成 {dst}",
            f"tags.json 的 historyTags：剔除《{src}》、加入《{dst}》",
            f"受影响条目 id（最多 5 个）：{hits[:5]}"]


def _pv_tag_delete(lib, **kw):
    name = (kw.get("name") or "").strip()
    if not name:
        raise ValueError("标签名不能为空")
    hits = _tag_hits(lib, name)
    return [f"删除标签《{name}》：{len(hits)} 条条目会去掉它",
            f"tags.json 的 historyTags 剔除《{name}》",
            f"受影响条目 id（最多 5 个）：{hits[:5]}"]


def _pv_import_files(lib, **kw):
    paths = list(kw.get("paths") or [])
    if not paths:
        raise ValueError("至少要给一个文件路径")
    folder_id, tags, move = kw.get("folder_id"), list(kw.get("tags") or []), bool(kw.get("move"))
    ok = [str(p) for p in paths if Path(p).is_file()]
    missing = [str(p) for p in paths if not Path(p).is_file()]
    out = [f"导入 {len(ok)} 个文件到 images/<新 id>.info/"
           f"（{'搬移，源文件从原位置移走' if move else '复制，源文件不动'}）"]
    if folder_id:
        out.append(f"归入文件夹 {folder_id}（不存在会在写入前报错）")
    if tags:
        out.append(f"打标签 {tags}")
    if missing:
        out.append(f"跳过 {len(missing)} 个不存在/不是文件的路径：{missing[:5]}")
    out.append("写盘量：每条约 1 份原文件副本 + 1 个 metadata.json；库根 mtime.json 刷新 + 1 份撤销日志")
    return out


def _pv_import_tree(lib, **kw):
    raw = kw.get("root")
    if not raw:
        raise ValueError("root 不能为空")     # Path("") 会变成 cwd，把工作目录当导入源
    root = Path(raw)
    if not root.is_dir():
        raise ValueError(f"不是目录：{root}")
    dirs = files = 0
    for dirpath, _dirnames, filenames in os.walk(root):
        dirs += 1
        files += sum(1 for f in filenames if (Path(dirpath) / f).is_file())
    return [f"导入目录树 {root}：{dirs} 个目录 → 最多 {dirs} 个文件夹（同名复用，可能更少），{files} 个文件",
            f"父文件夹：{kw.get('folder_id') or '库根'}；标签：{list(kw.get('tags') or []) or '无'}",
            "写盘量：每个文件一条条目 + 库根 metadata.json 的 folders 树变更 + 撤销日志"]


def _pv_rename_item(lib, **kw):
    iid, new_name = kw.get("iid"), kw.get("new_name")
    # 与真跑共用同一条校验路径：参数/状态不合法时抛同样的异常、同样的文本
    _m, old, nn, old_file, _new_file, _ext = _plan_rename(lib, iid, new_name)
    return [f"条目 {iid} 改名：《{old}》→《{nn}》",
            f"images/{iid}.info/ 里的原文件 {old_file.name} 与缩略图 {old}_thumbnail.png 一并改名",
            "条目 metadata.json 的 name + 库根 mtime.json 刷新"]


def _pv_rename_batch(lib, **kw):
    pairs = [list(p) for p in (kw.get("pairs") or [])]
    if not pairs:
        return ["pairs 为空：不会发生任何变化"]
    out = [f"批量改 {len(pairs)} 条条目的名字（整批共用一份撤销日志，一次 Ctrl+Z 全回滚）"]
    for iid, nn in pairs[:5]:
        m = load_item(lib, iid)
        if m is None:
            out.append(f"  {iid}：条目不存在，会记进 failed 而不影响其余")
        else:
            out.append(f"  {iid}：《{m.get('name')}》→《{clean_name(nn)}》")
    return out


def _pv_trash_empty(lib, **kw):
    ids = set(kw.get("ids") or [])
    rows = [r for r in list_trash(lib) if not ids or r["id"] in ids]
    if not rows:
        return ["回收站里没有匹配的条目：不会发生任何变化"]
    return [f"把 {len(rows)} 个回收站条目整个搬到库外隔离区 <库父目录>/<库名>.trash/<时间戳>/",
            "同时写 manifest.json、刷新库根 mtime.json；库内 images/<id>.info 被移走（不 rm 用户数据）",
            f"目标 id（最多 5 个）：{[r['id'] for r in rows[:5]]}",
            f"占用空间合计：{sum(int(r.get('size') or 0) for r in rows)} B"]


def _pv_undo(lib, **kw):
    jp = kw.get("journal_path")
    # 默认目录必须与真跑一致（undo → lib.parent/"m2-journal"）：用库根本身会让
    # latest_journal 把库根 metadata.json/mtime.json 当"没有 library 字段的老日志"选中。
    jdir = Path(kw.get("journal_dir")) if kw.get("journal_dir") else Path(lib).parent / "m2-journal"
    target = Path(jp) if jp else latest_journal(jdir, lib)
    if not target or not Path(target).exists():
        raise FileNotFoundError("找不到可撤销的日志")
    payload = jload(target) or {}
    if payload.get("consumed") and jp:
        raise RuntimeError(f"这份日志已经被撤销过了：{Path(jp).name}")
    return [f"撤销日志 {Path(target).name}（op={payload.get('op')}，时间 {payload.get('time')}）",
            f"回滚动作：{len(payload.get('files') or [])} 个文件按字节还原、"
            f"{len(payload.get('moves') or [])} 个搬回、{len(payload.get('renames') or [])} 个改回名字、"
            f"{len(payload.get('adopts') or [])} 个退回库外、"
            f"{len(payload.get('created') or [])} 个新建文件删除、"
            f"{len(payload.get('created_dirs') or [])} 个新建目录删除",
            "撤销后这份日志被标记 consumed，同一份不能再撤"]


def _pv_readonly(lib, **kw):
    """只读 action：不写盘，影响面为空。"""
    return []


def _pv_condition_filter(lib, **kw):
    conds = kw.get("conditions")
    ok, err = validate_conditions(conds)
    if not ok:
        raise ValueError(f"conditions 非法：{err}")
    L = Library(lib)
    rows, total = L.query(folder=kw.get("folder"), tag=kw.get("tag"), ext=kw.get("ext"),
                          q=kw.get("q"), conditions=conds,
                          include_deleted=bool(kw.get("include_deleted")),
                          offset=0, limit=len(L.order) or 1)
    unsupported = unsupported_properties(conds)
    out = [f"只读筛选（不写盘）：条件树 {describe(conds)} 命中 {total} 条",
           f"命中 id（最多 5 个）：{[m['_id'] for m in rows[:5]]}"]
    if unsupported:
        out.append(f"注意：{unsupported} 在库里没有对应数据，恒不匹配")
    return out
