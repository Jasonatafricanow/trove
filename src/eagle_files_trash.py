"""eagle_files_trash —— 回收站：list_trash 列表 / trash_empty 清空（隔离而非删除）。

task-26 从 eagle_files.py 机械搬移，对外符号、函数签名、返回形状、错误消息
文本一律不变。清空仍然是把 images/<id>.info 整个搬到库外隔离区，永不 rm。

依赖单向：eagle_asset / eagle_core / eagle_write / eagle_files_util，
不 import eagle_files（避免环）。
"""

from __future__ import annotations

import os
import shutil
from pathlib import Path

from eagle_asset import load_mtime, mtime_path

from eagle_core import Library, atomic_write_json, now_ms, ts_name
from eagle_files_util import _item_dir, _original_of, quarantine_root
from eagle_write import Journal, ensure_writable


# --------------------------------------------------------------------------
# 回收站
# --------------------------------------------------------------------------

def list_trash(lib: Path, L: Library | None = None) -> list[dict]:
    """列出回收站里的条目（只看元数据，不动文件）。

    L 是调用方已经建好的 Library（内存索引）；传了就不再自己扫一遍全库
    （那样要读 1500+ 个 metadata.json，约 0.5s）。
    """
    lib = Path(lib).resolve()
    if L is None:
        L = Library(lib)
    out = []
    # 快照遍历：清空回收站（trash_empty → drop_items）会就地改同一个 dict。
    for iid, m in list(L.items.items()):
        if not m.get("isDeleted"):
            continue
        orig = _original_of(m)
        out.append({
            "id": iid,
            "name": m.get("name"),
            "ext": m.get("ext"),
            "size": m.get("size") or 0,
            "deletedTime": m.get("deletedTime"),
            "dir": str(m.get("_dir") or ""),
            "hasOriginal": bool(orig and orig.exists()),
        })
    def _dt(r):                      # deletedTime 可能是 int/str/None，混排会 TypeError
        try:
            return float(r.get("deletedTime"))
        except (TypeError, ValueError):
            return 0.0
    out.sort(key=_dt, reverse=True)
    return out


def trash_empty(lib: Path, ids=None, journal_dir: Path | None = None,
                force: bool = False, L: Library | None = None) -> dict:
    """清空回收站：把 images/<id>.info 整个搬到库外隔离区，不 rm。

    隔离区：<库父目录>/<库名>.trash/<时间戳>/<id>.info
    同时写一份 manifest.json 说明这批是谁，方便手工找回。
    撤销会把它们原样搬回库里。
    返回 {removed, ids, quarantine, journal, manifest}
    """
    lib = Path(lib).resolve()
    ensure_writable(lib, force=force)
    if L is None:
        L = Library(lib)

    # ids 省略(None) 才是"清空全部"；显式传 [] 是"这些（零个）"，
    # 不能被当成省略而清掉整库回收站。
    if ids is not None:
        targets = [i for i in ids if (L.items.get(i) or {}).get("isDeleted")]
    else:
        targets = [i for i, m in L.items.items() if m.get("isDeleted")]
    if not targets:
        return {"removed": 0, "ids": [], "quarantine": None, "journal": None,
                "manifest": None, "notes": ["回收站已经是空的"]}

    jd = Path(journal_dir) if journal_dir else lib.parent / "m2-journal"
    jd.mkdir(parents=True, exist_ok=True)
    stamp = ts_name()
    qdir = quarantine_root(lib) / stamp
    qdir.mkdir(parents=True, exist_ok=True)

    t = now_ms()
    j = Journal(jd / f"{stamp}-trash-empty.json")
    j.backup(mtime_path(lib), lib)

    # 先收齐可搬移条目并把整批 pending 日志一次性落盘（O(1) 写日志代替原来逐条 fsync 的 O(k²)）。
    # 若中途崩溃：已搬走的条目可通过 pending 日志搬回，尚未搬走的条目原目录仍在库内，
    # eagle_write._verify_journal / undo 对 pending 日志会优雅跳过仍在原位的条目。
    plan: list[tuple[str, dict, Path, Path]] = []
    for iid in targets:
        m = L.items[iid]
        d = _item_dir(m)
        if not d.is_dir():
            continue
        dst = qdir / d.name
        j.move_out(d, dst, lib)
        plan.append((iid, m, d, dst))
    if not plan:
        return {"removed": 0, "ids": [], "quarantine": None, "journal": None,
                "manifest": None, "notes": ["回收站条目目录已不存在"]}

    j.save(lib, "trash-empty", [f"images/{iid}.info" for iid, _, _, _ in plan], state="pending")

    moved: list[dict] = []
    failed: list[dict] = []
    kept_moves: list[dict] = []
    for idx, (iid, m, d, dst) in enumerate(plan):
        mv_rec = j.moves[idx]
        tmp = qdir / (d.name + ".partial")
        try:
            # 先搬成 <id>.info.partial 再原子改名：跨设备复制到一半就崩溃时 dst
            # 还不存在，undo 不会拿半成品去覆盖库里完好的原目录。
            shutil.move(str(d), str(tmp))
            os.replace(str(tmp), str(dst))
        except Exception as e:            # 单个搬移失败不该让已搬走的没有日志
            if not d.exists():
                # 原目录已搬走（只是最后改名失败）：记录改指 .partial，
                # 否则指向不存在的 dst，undo 就找不回它。
                mv_rec["to"] = str(tmp)
                kept_moves.append(mv_rec)
            failed.append({"id": iid, "reason": str(e)})
            continue
        kept_moves.append(mv_rec)
        moved.append({
            "id": iid,
            "name": m.get("name"),
            "ext": m.get("ext"),
            "size": m.get("size") or 0,
            "deletedTime": m.get("deletedTime"),
            "dir": d.name,
        })
    j.moves = kept_moves

    manifest = qdir / "manifest.json"
    atomic_write_json({
        "library": str(lib),
        "time": stamp,
        "count": len(moved),
        "items": moved,
        "failed": failed,
        "note": "Eagle 回收站清空的隔离副本，可直接把 <id>.info 搬回 images/ 找回",
    }, manifest)

    mtime = load_mtime(lib)
    for r in moved:
        mtime.pop(r["id"], None)
    mtime["all"] = t
    atomic_write_json(mtime, mtime_path(lib))

    jp = j.save(lib, "trash-empty", [f"images/{r['id']}.info" for r in moved])
    notes = []
    if failed:
        notes.append(f"{len(failed)} 个条目搬移失败：" +
                     "；".join(f"{f['id']}({f['reason']})" for f in failed))
    return {"removed": len(moved), "ids": [r["id"] for r in moved],
            "quarantine": str(qdir), "journal": str(jp),
            "manifest": str(manifest), "notes": notes}


DAY_MS = 86400000


def trash_purge(lib: Path, days, journal_dir: Path | None = None,
                force: bool = False, L: Library | None = None) -> dict:
    """按保留期清理回收站：把「删除时间早于 days 天前」的条目搬进库外隔离区。

    复用 trash_empty（同一套隔离区 / manifest / 撤销日志），一个字节都不 rm。
    两条边界写死在这里：
      1. days 必须 ≥ 1 —— 0 或负数会把刚删的条目一起清掉，那是「清空回收站」
         （trash_empty）的语义，不是「按保留期清理」，所以直接报错而不是悄悄放宽；
      2. **没有 deletedTime 的条目一律跳过** —— 这个字段是后补的，老条目没有时间戳，
         把缺失当成 0 就等于清空整个回收站，与用户点「清理 N 天前」的预期差得最远。
    返回 trash_empty 的字典，另加 days / candidates / skippedNoTime。
    """
    lib = Path(lib).resolve()
    ensure_writable(lib, force=force)
    try:
        d = int(days)
    except (TypeError, ValueError):
        raise ValueError("days 必须是整数")
    if d < 1:
        raise ValueError("days 必须 ≥1（0 等于清空回收站，请用清空回收站）")
    if L is None:
        L = Library(lib)

    cutoff = now_ms() - d * DAY_MS
    targets: list[str] = []
    no_time = 0
    for iid, m in L.items.items():
        if not m.get("isDeleted"):
            continue
        t = m.get("deletedTime")
        if isinstance(t, bool) or not isinstance(t, (int, float)) or t <= 0:
            no_time += 1
            continue
        if t <= cutoff:
            targets.append(iid)

    if not targets:
        return {"removed": 0, "ids": [], "quarantine": None, "journal": None,
                "manifest": None, "days": d, "candidates": 0,
                "skippedNoTime": no_time,
                "notes": ["回收站里没有删除时间早于 %d 天前的条目" % d]}

    r = trash_empty(lib, ids=targets, journal_dir=journal_dir, force=force, L=L)
    r["days"] = d
    r["candidates"] = len(targets)
    r["skippedNoTime"] = no_time
    return r
