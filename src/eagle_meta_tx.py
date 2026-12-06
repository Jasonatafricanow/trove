#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
eagle_meta_tx —— 库级元数据事务外壳（从 eagle_organize.py 拆出）

这一层只管"把一次库级改动安全落盘"：库根 metadata.json、被牵连的条目 metadata.json、
tags.json / mtime.json，外加字节级撤销日志。具体改什么由调用方给的 fn(meta, ctx) 决定。

沿用 eagle_write 的四条铁律：写前守卫、原子替换、字节级撤销日志、Eagle JSON 兼容。
原文件永远不动（不重命名、不移动、不删除）。

职责划分（拆分自原 eagle_organize.py:1-627）：
    eagle_meta_tx.py      本文件：事务外壳、op 名常量、统一返回形状、条目 id 生成
    eagle_item_write.py   条目级写操作（_set_item / _strip_folder / tag_set）
    eagle_folder.py       文件夹（CRUD / 移动 / 排序 / 条目 folders 同步）
    eagle_smartfolder.py  智能文件夹（CRUD + conditions DSL 校验）
    eagle_tag.py          标签（改名 / 合并 / 删除 / 查询）
"""

from __future__ import annotations

import random
from pathlib import Path

from eagle_core import (Library, atomic_write_bytes, atomic_write_json, jload,  # noqa: F401
                        load_item, now_ms, ts_name)
from eagle_write import (Journal, WriteRefused, ensure_writable,  # noqa: F401
                         _rel_in_root, _unique_path, prepare_item_meta,
                         reserve_emulate_backup, update_mtime_index,
                         write_emulate_backup)

_ID_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"


# --------------------------------------------------------------------------
# op 名：写操作的日志 op 名只在这里定义一次（数值清单见 ALL_OPS）
# --------------------------------------------------------------------------
# 拆分前它们是散落在 eagle_organize.py:250/268/308/333/353/371/396/412/425/555/570/583/600
# 的字符串字面量，拼错了不会报错、只会静默写出一份名字不对的撤销日志。
OP_FOLDER_CREATE = "folder-create"
OP_FOLDER_RENAME = "folder-rename"
OP_FOLDER_DELETE = "folder-delete"
OP_FOLDER_MOVE = "folder-move"
OP_FOLDER_SORT = "folder-sort"
OP_FOLDER_ORDER_BY = "folder-orderby"
OP_SMARTFOLDER_CREATE = "smartfolder-create"
OP_SMARTFOLDER_UPDATE = "smartfolder-update"
OP_SMARTFOLDER_DELETE = "smartfolder-delete"
OP_TAG_RENAME = "tag-rename"
OP_TAG_MERGE = "tag-merge"
OP_TAG_DELETE = "tag-delete"
OP_TAG_SET = "tag-set"
OP_SAVEDFILTER_CREATE = "savedfilter-create"
OP_SAVEDFILTER_UPDATE = "savedfilter-update"
OP_SAVEDFILTER_DELETE = "savedfilter-delete"
OP_TAGGROUP_CREATE = "taggroup-create"
OP_TAGGROUP_UPDATE = "taggroup-update"
OP_TAGGROUP_DELETE = "taggroup-delete"
OP_MISSING_RELINK = "missing-relink"

ALL_OPS = (
    OP_FOLDER_CREATE, OP_FOLDER_RENAME, OP_FOLDER_DELETE, OP_FOLDER_MOVE,
    OP_FOLDER_SORT, OP_FOLDER_ORDER_BY,
    OP_SMARTFOLDER_CREATE, OP_SMARTFOLDER_UPDATE, OP_SMARTFOLDER_DELETE,
    OP_TAG_RENAME, OP_TAG_MERGE, OP_TAG_DELETE, OP_TAG_SET,
    OP_SAVEDFILTER_CREATE, OP_SAVEDFILTER_UPDATE, OP_SAVEDFILTER_DELETE,
    OP_TAGGROUP_CREATE, OP_TAGGROUP_UPDATE, OP_TAGGROUP_DELETE,
    OP_MISSING_RELINK,
)


# --------------------------------------------------------------------------
# 统一返回形状
# --------------------------------------------------------------------------
# 拆分前 13 个 op 有三套返回：
#   A 文件夹 / 智能文件夹（meta_apply）: updated, journal, touched, notes, result
#   B 标签改名 / 合并 / 删除（_tag_op）: updated, journal, touched, notes, ids, result
#   C tag_set（eagle_write.apply）:      updated, journal, touched, skipped, ids（没有 notes/result）
#
# 现在统一取 A ∪ B = 六个键。为什么选这套、而不是 C：
#   * ids 是既有对外契约：m1-viewer/server.py:643/653/663 拿它按 id 增量刷新内存索引，
#     server.py:764/771 聚合结果时也读 r.get("ids")；
#   * notes 同样是契约：server.py:766/774 读 r.get("notes")，m2-edit/test_pack.py:145
#     断言 r["notes"] 里含提示；
#   * result 是各 op 的语义载荷，m2-edit/test_organize.py:104/112/126/132/140/145/175
#     与 m1-viewer/server.py:574 都直接读 r["result"]；
#   * updated / journal / touched 三套本来都有。
# C 的 skipped 并进 notes（apply 只在 specs 里的条目读不回来时才给 skipped>0，
# 对 tag_set 就是"条目不存在"），这样形状里不必留一个只有一种 op 会用的键。
RESULT_KEYS = ("updated", "journal", "touched", "notes", "ids", "result")


def op_result(updated: int = 0, journal=None, touched=None, notes=None, ids=None,
              result=None) -> dict:
    """按统一形状拼一次写操作的返回值（六个键，一个不少）。"""
    return {
        "updated": int(updated or 0),
        "journal": journal,
        "touched": list(touched or []),
        "notes": list(notes or []),
        "ids": list(ids or []),
        "result": result if isinstance(result, dict) else {},
    }


def normalize_result(raw: dict, result: dict | None = None, notes=None) -> dict:
    """把 eagle_write.apply 那类"自带形状"的返回补成统一形状。

    raw 只保证有 updated / journal / touched；ids 与 skipped 视分支而定。
    skipped>0 表示 specs 里的条目读不回来（对 tag_set 就是条目不存在），
    转成一条 notes，不让它消失。
    """
    out_notes = list(notes or [])
    skipped = raw.get("skipped") or 0
    if skipped:
        out_notes.append(f"条目不存在，未写入:{skipped} 条")
    return op_result(updated=raw.get("updated") or 0, journal=raw.get("journal"),
                     touched=raw.get("touched"), notes=out_notes,
                     ids=raw.get("ids"), result=result)


# --------------------------------------------------------------------------
# 工具
# --------------------------------------------------------------------------

def new_id(used: set[str] | None = None) -> str:
    """生成 Eagle 风格 ID：13 位大写字母+数字。

    对外契约：eagle_files.py:35 与 eagle_pack.py:34 都写
    `from eagle_organize import folder_create, new_id`，拆分后由 eagle_organize 重导出。
    """
    if used is None:
        used = set()
    while True:
        v = "".join(random.choices(_ID_ALPHABET, k=13))
        if v not in used:
            return v


# --------------------------------------------------------------------------
# 事务外壳
# --------------------------------------------------------------------------

class _LazyLibrary:
    """惰性 Library：只有真被访问时才扫全库。

    库级操作（新建/改名/排序文件夹、改智能文件夹）根本不碰条目，没必要
    为此读 1500+ 个 metadata.json（实测约 0.5s）；只有删除文件夹这类要
    清理条目 folders 的操作才真需要条目。
    """

    def __init__(self, path: Path) -> None:
        self._path = path
        self._lib: Library | None = None

    def __getattr__(self, name: str):
        if self._lib is None:
            self._lib = Library(self._path)
        return getattr(self._lib, name)


def meta_apply(lib: Path, op: str, fn, journal_dir=None, force: bool = False,
               emulate_backup: bool = True) -> dict:
    """
    库级元数据事务。

    fn(meta, ctx) 在内存里改 meta（库根 metadata.json 的对象），
    需要改条目时调用 eagle_item_write._set_item(ctx, iid, changes)；
    返回后统一落盘 + 记日志。返回形状见本模块顶部 RESULT_KEYS。
    """
    lib = Path(lib).expanduser().resolve()
    ensure_writable(lib, force=force)
    t = now_ms()

    meta_path = lib / "metadata.json"
    meta = jload(meta_path)
    mtime_path = lib / "mtime.json"
    tags_path = lib / "tags.json"

    jdir = Path(journal_dir) if journal_dir else (lib.parent / "m2-journal")
    jdir.mkdir(parents=True, exist_ok=True)
    journal = Journal(jdir / f"{ts_name()}-{op}.json")
    journal.backup(meta_path, lib)
    ctx_tags: dict = {}
    if tags_path.is_file():
        loaded = jload(tags_path)
        if isinstance(loaded, dict):
            ctx_tags = loaded

    ctx = {"library": _LazyLibrary(lib), "lib": lib, "time": t, "touched_items": {}, "notes": [],
           "result": {}, "tags_obj": ctx_tags,
           "tags_dirty": False}

    fn(meta, ctx)

    # ---- 条目级：先全部读出 + 备份，再统一落盘 ----
    item_writes: list[tuple[str, Path, dict]] = []
    for iid, changes in ctx["touched_items"].items():
        m = load_item(lib, iid)
        if not m:
            ctx["notes"].append(f"条目不存在:{iid}")
            continue
        mp = m["_meta_path"]
        journal.backup(mp, lib)
        item_writes.append((iid, mp, prepare_item_meta(m, changes, t)))

    # 仅在确实会改写 mtime.json / tags.json 时才备份它们，避免：
    #   1) 每次文件夹操作都把几百 KB 的 mtime.json 塞进日志；
    #   2) 撤销文件夹操作时误把不相关的 tags.json / mtime.json 回滚到旧状态。
    if item_writes and mtime_path.is_file():
        journal.backup(mtime_path, lib)
    if ctx["tags_dirty"]:
        journal.backup(tags_path, lib)

    backup_rel = reserve_emulate_backup(lib, journal) if emulate_backup else None

    # ---- 两阶段落盘：库还没改，撤销日志先落盘 ----
    planned = [_rel_in_root(mp, lib) for _, mp, _ in item_writes]
    planned.append("metadata.json")
    if ctx["tags_dirty"]:
        planned.append("tags.json")
    if item_writes and mtime_path.is_file():
        planned.append("mtime.json")
    if backup_rel:
        planned.append(backup_rel)
    journal.save(lib, op, planned, state="pending")

    touched: list[str] = []
    changed_ids: list[str] = []
    for iid, mp, obj in item_writes:
        atomic_write_json(obj, mp)
        touched.append(_rel_in_root(mp, lib))
        changed_ids.append(iid)

    # ---- 库根 ----
    meta["modificationTime"] = t
    atomic_write_json(meta, meta_path)
    touched.append("metadata.json")

    if ctx["tags_dirty"]:
        atomic_write_json(ctx["tags_obj"], tags_path)
        touched.append("tags.json")

    update_mtime_index(lib, changed_ids, t, touched)

    if backup_rel:
        write_emulate_backup(lib, backup_rel, touched)

    jp = journal.save(lib, op, touched)
    # ids = 这次真被改写的条目 id（文件夹操作通常是空的；删文件夹清 folders 时会非空）
    return op_result(updated=len(changed_ids), journal=str(jp), touched=touched,
                     notes=ctx["notes"], ids=changed_ids, result=ctx["result"])
