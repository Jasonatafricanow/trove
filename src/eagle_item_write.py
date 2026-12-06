#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
eagle_item_write —— 条目级写操作（从 eagle_organize.py 拆出）

两种形态，对应两种落盘时机：

1) **事务内补丁**：_set_item / _strip_folder。它们在 eagle_meta_tx.meta_apply 的
   ctx["touched_items"] 里登记"这条条目要改成什么"，改动在事务提交时统一落盘、
   统一记日志（同一个文件夹可能被多个操作碰到，所以这里是合并而不是覆盖）。
2) **独立落盘**：tag_set。只动一条条目的 tags，直接走 eagle_write.apply
   （自带写前守卫、原子替换、字节级撤销日志），不必开一次库级事务。

两者返回形状一致，见 eagle_meta_tx.RESULT_KEYS。
"""

from __future__ import annotations

from eagle_core import load_item
from eagle_meta_tx import OP_TAG_SET, normalize_result
from eagle_write import apply as _apply


def _set_item(ctx, iid: str, changes: dict) -> None:
    """合并条目改动（同一事务里同一文件夹可能被多个操作碰到）。"""
    cur = ctx["touched_items"].setdefault(iid, {})
    cur.update(changes)


def _strip_folder(ctx, fid: str, ids: list[str] | None = None) -> int:
    """把所有条目的 folders 里的 fid 去掉，返回受影响条目数。

    ids 是候选条目 id（调用方用 Library.children 内存索引预先圈好）；给了它
    就只读这几条（每条约 1ms），否则退回遍历全库条目（约 0.5s）。
    """
    n = 0
    if ids is None:
        src = ((iid, m.get("folders") or []) for iid, m in ctx["library"].items.items())
    else:
        src = ((iid, (load_item(ctx["lib"], iid) or {}).get("folders") or []) for iid in ids)
    for iid, fs in src:
        done = ctx["touched_items"].get(iid) or {}
        if "folders" in done:          # 同一事务里已被改过：以内存值为准，别用磁盘旧值覆盖
            fs = done["folders"]
        if fid in fs:
            _set_item(ctx, iid, {"folders": [f for f in fs if f != fid]})
            n += 1
    return n


def tag_set(lib, iid: str, tags: list[str], journal_dir=None, force: bool = False,
            emulate_backup: bool = True) -> dict:
    """整体覆盖某个条目的标签（UI 的标签编辑器用）。"""
    out, seen = [], set()
    for t in tags or []:
        t = (t or "").strip()
        # 去重键用大小写不敏感（与 _tag_specs / taggroup._clean_tags 同口径），
        # 落盘仍保留用户输入的原始大小写。
        k = t.lower()
        if t and k not in seen:
            seen.add(k)
            out.append(t)
    r = _apply(lib, [(iid, {"tags": out})], op=OP_TAG_SET, journal_dir=journal_dir,
               force=force, emulate_backup=emulate_backup)
    # apply() 只回 updated/journal/touched/skipped/ids，补成统一形状
    return normalize_result(r, result={"id": iid, "tags": out})
