#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
eagle_tag —— 标签（从 eagle_organize.py 拆出）

改的是被牵连的条目 metadata.json 的 tags 字段 + 库根 tags.json 的 historyTags。
三个写操作（rename / merge / delete）共用 _tag_op；library_tags / tag_usage 是只读查询。

_tag_op 没有走 eagle_meta_tx.meta_apply：它按"标签名 → 新名"的函数去扫条目，
落盘时机与库根 metadata.json 无关，且要单独维护 historyTags 的增删。返回形状与
其它 op 一致，见 eagle_meta_tx.RESULT_KEYS。
"""

from __future__ import annotations

from pathlib import Path

from eagle_core import (Library, atomic_write_bytes, atomic_write_json, jload,  # noqa: F401
                        now_ms, ts_name)
from eagle_meta_tx import (OP_TAG_DELETE, OP_TAG_MERGE, OP_TAG_RENAME, op_result)
from eagle_write import (Journal, _rel_in_root, ensure_writable, prepare_item_meta,  # noqa: F401
                         reserve_emulate_backup, update_mtime_index, write_emulate_backup)


def _key(v) -> str:
    """标签名比较键：大小写 / 首尾空白不敏感。"""
    return str(v).strip().lower()


def _tag_specs(L: Library, fn, candidates: list[str] | None = None) -> list[tuple[str, dict]]:
    """按 fn(tag) -> 新标签名或 None(删除) 生成条目改动。

    candidates 是候选条目 id（调用方用 Library.tag_items 内存索引预先圈好）；
    给了它只扫这几条，否则遍历全库条目。
    """
    specs = []
    if candidates is None:
        src = L.items.items()
    else:
        src = ((iid, L.items.get(iid)) for iid in candidates)
    for iid, m in src:
        if not m:
            continue
        tags = m.get("tags") or []
        if not tags:
            continue
        out, changed = [], False
        for tg in tags:
            nt = fn(tg)
            if nt is None:
                changed = True
                continue
            if nt != tg:            # 仅大小写变化也是真改动（_key 会吞掉大小写）
                changed = True
            if not any(_key(nt) == _key(o) for o in out):
                out.append(nt)
        if changed:
            specs.append((iid, {"tags": out}))
    return specs


def _tag_op(lib, op: str, fn, new_names=(), journal_dir=None, force=False,
            emulate_backup=True, drop_names=(), L: Library | None = None,
            candidates: list[str] | None = None) -> dict:
    """drop_names：这次操作里被改掉/删掉的旧标签名，要从 historyTags 里剔除。

    只处理 new_names 是不够的：重命名 Portrait→X 时旧名 Portrait 不在 new_names 里，
    会永远留在 historyTags，library_tags 便一直以 count=0 的形式把它列出来。

    L / candidates 由调用方给：L 是内存里的 Library，candidates 是用 tag_items
    圈出的候选条目 id。给了它们就不必读全库（约 0.5s）来找含该标签的条目。
    """
    lib = Path(lib).expanduser().resolve()
    ensure_writable(lib, force=force)
    t = now_ms()
    if L is None:
        L = Library(lib)
    specs = _tag_specs(L, fn, candidates)
    # 即使没有任何条目含这个标签，historyTags 仍要清理/登记（否则删掉一个
    # 零命中标签时 historyTags 里会永远留着它）。
    if not specs and not (new_names or drop_names):
        return op_result(updated=0, journal=None, touched=[], notes=["没有条目需要修改"],
                         ids=[], result={"items": 0})

    meta_path = lib / "metadata.json"
    mtime_path = lib / "mtime.json"
    tags_path = lib / "tags.json"
    tags_obj = {}
    if tags_path.is_file():
        loaded = jload(tags_path)
        if isinstance(loaded, dict):
            tags_obj = loaded
    orig_hist = tags_obj.get("historyTags")
    hist = orig_hist if isinstance(orig_hist, list) else []
    new_keys = {_key(x) for x in new_names if x}
    drop_keys = {_key(x) for x in drop_names if x}
    keep = [h for h in hist if _key(h) not in new_keys and _key(h) not in drop_keys]
    seen_keys = {_key(k) for k in keep}
    for h in new_names:
        k = _key(h)
        if h and k not in seen_keys:
            seen_keys.add(k)
            keep.append(h)
    tags_dirty = keep != (orig_hist or [])

    if not specs and not tags_dirty:
        return op_result(updated=0, journal=None, touched=[], notes=["没有条目需要修改"],
                         ids=[], result={"items": 0})

    jdir = Path(journal_dir) if journal_dir else (lib.parent / "m2-journal")
    jdir.mkdir(parents=True, exist_ok=True)
    journal = Journal(jdir / f"{ts_name()}-{op}.json")
    # _tag_op 不修改库根 metadata.json：restorable=False 避免撤销标签操作时把之后的
    # 文件夹 / 智能文件夹 / 标签分组改动一并回滚掉。
    journal.backup(meta_path, lib, restorable=False)
    if specs and mtime_path.is_file():
        journal.backup(mtime_path, lib)
    if tags_dirty:
        journal.backup(tags_path, lib)

    item_writes: list[tuple[str, Path, dict]] = []
    for iid, ch in specs:
        m = L.items[iid]
        mp = m["_meta_path"]
        journal.backup(mp, lib)
        item_writes.append((iid, mp, prepare_item_meta(m, ch, t)))

    backup_rel = reserve_emulate_backup(lib, journal) if emulate_backup else None

    # 两阶段落盘：先写 pending 日志，再落盘条目与 tags.json / mtime.json
    planned = [_rel_in_root(mp, lib) for _, mp, _ in item_writes]
    if specs and mtime_path.is_file():
        planned.append("mtime.json")
    if tags_dirty:
        planned.append("tags.json")
    if backup_rel:
        planned.append(backup_rel)
    journal.save(lib, op, planned, state="pending")

    touched: list[str] = []
    for _, mp, obj in item_writes:
        atomic_write_json(obj, mp)
        touched.append(_rel_in_root(mp, lib))

    changed_ids = [iid for iid, _, _ in item_writes]
    update_mtime_index(lib, changed_ids, t, touched)

    if tags_dirty:
        tags_obj["historyTags"] = keep
        atomic_write_json(tags_obj, tags_path)
        touched.append("tags.json")

    if backup_rel:
        write_emulate_backup(lib, backup_rel, touched)

    jp = journal.save(lib, op, touched, state="committed")
    return op_result(updated=len(changed_ids), journal=str(jp), touched=touched, notes=[],
                     ids=changed_ids, result={"items": len(changed_ids)})


def tag_rename(lib, old: str, new: str, journal_dir=None, force: bool = False,
               emulate_backup: bool = True, L: Library | None = None,
               candidates: list[str] | None = None) -> dict:
    old, new = (old or "").strip(), (new or "").strip()
    if not old or not new:
        raise ValueError("标签名不能为空")
    if old == new:
        raise ValueError("新旧标签名相同")
    r = _tag_op(lib, OP_TAG_RENAME, lambda tg: new if _key(tg) == _key(old) else tg, (new,),
                journal_dir, force, emulate_backup, drop_names=(old,),
                L=L, candidates=candidates)
    r["result"].update({"old": old, "new": new})
    return r


def tag_merge(lib, src: str, dst: str, journal_dir=None, force: bool = False,
              emulate_backup: bool = True, L: Library | None = None,
              candidates: list[str] | None = None) -> dict:
    src, dst = (src or "").strip(), (dst or "").strip()
    if not src or not dst:
        raise ValueError("标签名不能为空")
    if src == dst:
        raise ValueError("两个标签相同")
    r = _tag_op(lib, OP_TAG_MERGE, lambda tg: dst if _key(tg) == _key(src) else tg, (dst,),
                journal_dir, force, emulate_backup, drop_names=(src,),
                L=L, candidates=candidates)
    r["result"].update({"src": src, "dst": dst})
    return r


def tag_delete(lib, name: str, journal_dir=None, force: bool = False,
               emulate_backup: bool = True, L: Library | None = None,
               candidates: list[str] | None = None) -> dict:
    name = (name or "").strip()
    if not name:
        raise ValueError("标签名不能为空")
    r = _tag_op(lib, OP_TAG_DELETE, lambda tg: None if _key(tg) == _key(name) else tg, (),
                journal_dir, force, emulate_backup, drop_names=(name,),
                L=L, candidates=candidates)
    r["result"]["name"] = name
    return r


def library_tags(lib, L: Library | None = None) -> list[dict]:
    """当前库所有标签 + 计数（含历史标签），供 UI 标签管理器用。

    L 是调用方已经建好的 Library（内存索引）；传了就不再自己扫一遍全库。
    """
    if L is None:
        L = Library(Path(lib).expanduser().resolve())
    rows = [{"name": n, "count": c} for n, c in L.tags.most_common()]
    known = {r["name"] for r in rows}
    for h in L.tag_history:
        if h and h not in known:
            rows.append({"name": h, "count": 0})
            known.add(h)
    return rows


def tag_usage(lib, L: Library | None = None) -> dict:
    """标签 -> 条目 id 列表（小写归一化键）。"""
    if L is None:
        L = Library(Path(lib).expanduser().resolve())
    return {k: list(v) for k, v in L.tag_items.items()}
