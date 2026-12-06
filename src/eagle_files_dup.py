"""eagle_files_dup —— 内容查重：find_duplicates（size 分组 → 组内 sha1）。

task-26 从 eagle_files.py 机械搬移，对外符号、函数签名、返回形状一律不变。
W4 在此模块新增条目级合并：merge_plan（只读计划）/ merge_duplicates（真写，一条日志可 undo）。

依赖单向：eagle_asset / eagle_core / eagle_files_util / eagle_write，不 import eagle_files。
"""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path

from eagle_asset import sha1_file
from eagle_core import Library, load_item
from eagle_files_util import _original_of
from eagle_write import apply as _apply, build_changes as _build_changes

_PREFIX_BYTES = 8192


def _prefix_sha1(path: Path) -> str | None:
    """读取文件头 8KB 算快速摘要：大文件同体积但不同内容时免去全量 SHA-1 读取。"""
    try:
        with open(path, "rb") as f:
            return hashlib.sha1(f.read(_PREFIX_BYTES)).hexdigest()
    except OSError:
        return None


# --------------------------------------------------------------------------
# 查重
# --------------------------------------------------------------------------

def find_duplicates(lib: Path, min_size: int = 1024, max_items: int | None = None,
                    L: Library | None = None) -> dict:
    """按 size 分组 → 前缀预筛 → 组内并行算 sha1 → 输出真正内容相同的组。

    两段式是为了别把整库都哈希一遍：绝大多数文件 size 是唯一的，直接排除。
    返回 {groups, dup_items, wasted, scanned, hashed, min_size}
    """
    lib = Path(lib).resolve()
    if L is None:
        L = Library(lib)
    by_size: dict[int, list[tuple[str, dict, Path]]] = {}
    scanned = 0
    # 快照遍历：写请求（导入）会往同一个 items 里插新 id，直接迭代 dict 会抛
    # RuntimeError: dictionary changed size during iteration。
    for iid, m in list(L.items.items()):
        if m.get("isDeleted"):
            continue
        # 先判体积下限，再直接信任 Library 已解析的 _original（避免对无体积碰撞的条目打千次 stat()）
        try:
            size = int(m.get("size") or 0)   # size 可能是 "12.5"/"abc" 等脏值
        except (TypeError, ValueError):
            size = 0
        if size < min_size:
            continue
        if "_original" in m:
            orig = m.get("_original")
            if not orig:
                continue
        else:
            orig = _original_of(m)
            if not orig or not orig.exists():
                continue
        scanned += 1
        by_size.setdefault(size, []).append((iid, m, orig))

    # 收集所有候选组，对 > 2 * _PREFIX_BYTES 的大文件先用 8KB 前缀摘要预筛，再并行全量 SHA-1
    to_hash: list[tuple[int, str, dict, Path]] = []
    for size, ms in by_size.items():
        if len(ms) < 2:
            continue
        if max_items and len(ms) > max_items:
            continue
        if size > _PREFIX_BYTES * 2:
            by_pre: dict[str, list[tuple[str, dict, Path]]] = {}
            for iid, m, orig in ms:
                pre = _prefix_sha1(orig)
                if pre is not None:
                    by_pre.setdefault(pre, []).append((iid, m, orig))
            for sub in by_pre.values():
                if len(sub) >= 2:
                    for iid, m, orig in sub:
                        to_hash.append((size, iid, m, orig))
        else:
            for iid, m, orig in ms:
                try:
                    if not orig.exists():
                        continue
                except OSError:
                    continue
                to_hash.append((size, iid, m, orig))

    hashed = 0
    by_size_hash: dict[tuple[int, str], list[tuple[str, dict, Path]]] = {}
    if to_hash:
        def _hash_one(rec):
            try:
                return sha1_file(rec[3])
            except Exception:
                return None

        if len(to_hash) >= 4:
            workers = max(2, min(8, os.cpu_count() or 4))
            with ThreadPoolExecutor(max_workers=workers) as ex:
                digests = list(ex.map(_hash_one, to_hash))
        else:
            digests = [_hash_one(rec) for rec in to_hash]
        for (size, iid, m, orig), digest in zip(to_hash, digests):
            if digest is None:
                continue
            hashed += 1
            by_size_hash.setdefault((size, digest), []).append((iid, m, orig))

    groups: list[dict] = []
    for (size, digest), hit in by_size_hash.items():
        if len(hit) < 2:
            continue
        hit.sort(key=lambda t: t[1].get("btime") or 0)
        groups.append({
            "size": size,
            "sha1": digest,
            "count": len(hit),
            "wasted": size * (len(hit) - 1),
            "keep": hit[0][0],
            "ids": [i for i, _m, _o in hit],
            "names": [m.get("name") for _i, m, _o in hit],
            "paths": [str(o) if o else "" for _i, _m, o in hit],
            "trashed": [bool(m.get("isDeleted")) for _i, m, _o in hit],
        })

    groups.sort(key=lambda g: g["wasted"], reverse=True)
    return {
        "groups": groups,
        "dup_items": sum(g["count"] - 1 for g in groups),
        "wasted": sum(g["wasted"] for g in groups),
        "scanned": scanned,
        "hashed": hashed,
        "min_size": min_size,
    }


# --------------------------------------------------------------------------
# 条目级合并（dup.merge）：把重复条目并进保留项，其余移入回收站
# --------------------------------------------------------------------------

_TEXT_FIELDS = ("annotation", "url")


def _star_of(m: dict) -> int:
    """star 可能是脏值（None / "3" / 越界），合并时按 0 兜底。"""
    try:
        return int(m.get("star") or 0)
    except (TypeError, ValueError):
        return 0


def _id_list(ids) -> list[str]:
    """ids 收 list/tuple（action 层已按 list[str] 校验）；直接调用域函数时也容忍 "a,b"。"""
    if isinstance(ids, str):
        ids = ids.split(",")
    out: list[str] = []
    for i in ids or []:
        iid = str(i).strip()
        if iid and iid not in out:
            out.append(iid)
    return out


def merge_plan(lib: Path, keep: str, ids, L: Library | None = None) -> dict:
    """dup.merge 的只读计划：校验输入 + 算出保留项要补什么、哪几条进回收站。

    「跨库拒绝」的判据是 load_item 返回 None —— 条目不属于这个库目录。
    返回 {keep, keepName, ids, extras, tags, folders, star, annotation, url, specs, notes, skipped}；
    specs 是 [(条目 id, 意图规格)]，保留项在前、被合并项在后 —— 意图规格还要经
    eagle_write.build_changes 翻译成「要写入的字段」才能交给 apply（merge_duplicates 干这件事）。
    """
    lib = Path(lib).resolve()
    if not isinstance(keep, str) or not keep.strip():
        raise ValueError("dup.merge：keep 必须是一条条目 id")
    keep = keep.strip()
    extra_ids = _id_list(ids)
    if not extra_ids:
        raise ValueError("dup.merge：ids 至少要给一条要合并掉的重复条目")
    if keep in extra_ids:
        raise ValueError(f"dup.merge：keep 不能同时出现在 ids 里（{keep}）")

    k = load_item(lib, keep)
    if k is None:
        raise ValueError(f"dup.merge：条目不在本库，拒绝跨库合并（{keep}）")

    tags = list(k.get("tags") or [])
    folders = list(k.get("folders") or [])
    star = _star_of(k)
    text = {f: (k.get(f) or "") for f in _TEXT_FIELDS}
    extras: list[dict] = []
    specs: list[tuple[str, dict]] = []
    skipped: list[str] = []

    for iid in extra_ids:
        m = load_item(lib, iid)
        if m is None:
            raise ValueError(f"dup.merge：条目不在本库，拒绝跨库合并（{iid}）")
        add_tags = [t for t in (m.get("tags") or []) if t not in tags]
        tags.extend(add_tags)
        add_folders = [f for f in (m.get("folders") or []) if f not in folders]
        folders.extend(add_folders)
        star = max(star, _star_of(m))
        for f in _TEXT_FIELDS:
            if not text[f] and (m.get(f) or ""):
                text[f] = m.get(f)
        already = bool(m.get("isDeleted"))
        extras.append({"id": iid, "name": m.get("name"), "addTags": add_tags,
                       "addFolders": add_folders, "star": _star_of(m), "alreadyDeleted": already})
        if already and not add_tags and not add_folders:
            # 已在回收站、又没有新东西可并：不再写一次（避免白 bump modificationTime）
            skipped.append(iid)
            continue
        specs.append((iid, {"isDeleted": True}))

    keep_spec: dict = {}
    add_all_tags = [t for t in tags if t not in (k.get("tags") or [])]
    if add_all_tags:
        keep_spec["addTags"] = add_all_tags
    add_all_folders = [f for f in folders if f not in (k.get("folders") or [])]
    if add_all_folders:
        keep_spec["addFolders"] = add_all_folders
    if star > _star_of(k):
        keep_spec["star"] = star
    for f in _TEXT_FIELDS:
        if text[f] and text[f] != (k.get(f) or ""):
            keep_spec[f] = text[f]
    if keep_spec:
        specs.insert(0, (keep, keep_spec))

    notes = [f"保留 {keep}，合并 {len(extra_ids)} 条重复条目"]
    if skipped:
        notes.append("已在回收站且无新增内容：" + ", ".join(skipped))
    return {"keep": keep, "keepName": k.get("name"), "ids": extra_ids, "extras": extras,
            "tags": tags, "folders": folders, "star": star,
            "annotation": text["annotation"], "url": text["url"],
            "specs": specs, "notes": notes, "skipped": skipped}


def merge_duplicates(lib: Path, keep: str, ids, journal_dir: Path | None = None,
                     force: bool = False, emulate_backup: bool = True,
                     L: Library | None = None) -> dict:
    """把重复条目合并进 keep：标签/文件夹/星级/备注/URL 取并集，其余移入回收站。

    一次 apply 写一条 dup-merge 日志（含每条 metadata 的字节备份），撤销走既有 undo。
    返回 eagle_meta_tx.RESULT_KEYS 六键：{updated, journal, touched, notes, ids, result}。
    """
    lib = Path(lib).resolve()
    plan = merge_plan(lib, keep, ids, L=L)
    result = {"keep": plan["keep"], "keepName": plan["keepName"],
              "merged": [row["id"] for row in plan["extras"]],
              "tags": plan["tags"], "folders": plan["folders"],
              "trashed": [row["id"] for row in plan["extras"] if not row["alreadyDeleted"]]}
    # 意图规格 → build_changes 的「要写入的字段」；apply 收的是后者（与 h_post_01 同一口径）。
    planned: list[tuple[str, dict]] = []
    for iid, spec in plan["specs"]:
        m = load_item(lib, iid)
        if m is None:                       # 计划之后、真跑之前被删掉：跳过，别让 apply 白写
            continue
        ch, _notes = _build_changes(m, spec)
        if ch:
            planned.append((iid, ch))
    if not planned:
        return {"updated": 0, "journal": None, "touched": [], "skipped": 0, "ids": [],
                "notes": plan["notes"] + ["没有需要写盘的改动"], "result": result}
    r = _apply(lib, planned, op="dup-merge", journal_dir=journal_dir,
               emulate_backup=emulate_backup, force=force)
    return {"updated": r["updated"], "journal": r["journal"], "touched": r["touched"],
            "skipped": r["skipped"], "ids": r["ids"], "notes": plan["notes"], "result": result}

