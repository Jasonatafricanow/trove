"""eagle_files_rename —— 条目重命名：单条 rename_item / 批量 rename_batch。

task-26 从 eagle_files.py 机械搬移，对外符号、函数签名、返回形状、错误消息
文本一律不变。批量改名仍然整批共用一份撤销日志（Ctrl+Z 一次回滚全部）。

依赖单向：eagle_asset / eagle_core / eagle_write / eagle_files_util，
不 import eagle_files（避免环）。
"""

from __future__ import annotations

import os
from pathlib import Path

from eagle_asset import clean_name, load_mtime, mtime_path

from eagle_core import atomic_write_json, load_item, now_ms, ts_name
from eagle_files_util import _item_dir
from eagle_library import _resolve_child
from eagle_write import Journal, ensure_writable


def _same_file(a: Path, b: Path) -> bool:
    try:
        return a.exists() and b.exists() and os.path.samefile(a, b)
    except OSError:
        return False


def _rename_via_temp_if_needed(src: Path, dst: Path) -> None:
    """重命名文件；在大小写不敏感卷（macOS APFS / Windows）仅改大小写时走两步临时名。"""
    if _same_file(src, dst) and src.name != dst.name:
        tmp = src.with_name(f".rn-{os.getpid()}-{os.urandom(4).hex()}-{dst.name}")
        src.rename(tmp)
        tmp.rename(dst)
    else:
        src.rename(dst)


# --------------------------------------------------------------------------
# 重命名条目
# --------------------------------------------------------------------------

def _plan_rename(lib: Path, iid: str, new_name: str):
    """rename 的校验 + 目标路径计算：dry_run 预览与真跑共用这一条路径。

    参数/状态不合法时抛与真跑完全相同的 ValueError（文本一致），所以预览不会再
    出现「预览说没变化、真跑却报错」的分歧。
    返回 (m, old_name, new_name, old_file, new_file, ext)。
    """
    lib = Path(lib).expanduser().resolve()
    # 只读目标条目：Library() 要扫全库（1500+ 条约 5s），改名用不上。
    m = load_item(lib, iid)
    if m is None:
        raise ValueError(f"条目不存在：{iid}")
    new_name = clean_name(new_name)
    old_name = str(m.get("name") or "").strip()
    if old_name == new_name:
        raise ValueError("新名字和旧名字一样")

    d = _item_dir(m)
    ext = str(m.get("ext") or "").strip()
    old_file = _resolve_child(d, f"{old_name}.{ext}" if ext else old_name)
    if old_file is None:
        # iterdir() 顺序不定：先按名字排序、同名优先，保证同一目录每次改名都落到
        # 同一个文件上（原来取 cand[0] 可能改错文件）。
        cand = sorted((q for q in d.iterdir()
                       if q.is_file() and q.name not in ("metadata.json",)
                       and not q.name.endswith("_thumbnail.png")),
                      key=lambda q: q.name)
        if not cand:
            raise ValueError(f"找不到原文件：{d / (f'{old_name}.{ext}' if ext else old_name)}")
        same_stem = [q for q in cand if q.stem == old_name]
        old_file = (same_stem or cand)[0]
        ext = old_file.suffix[1:].lower()
    elif old_file.suffix:
        ext = old_file.suffix[1:].lower()
    new_file = d / (f"{new_name}.{ext}" if ext else new_name)
    if new_file.exists() and not _same_file(old_file, new_file):
        raise ValueError(f"目标文件名已存在：{new_file.name}")
    return m, old_name, new_name, old_file, new_file, ext


def rename_item(lib: Path, iid: str, new_name: str,
                journal_dir: Path | None = None, force: bool = False,
                emulate_backup: bool = True, journal: "Journal | None" = None) -> dict:
    """改条目名。

    必须同时改三处，少一处 Eagle 就找不到缩略图：
      1. images/<id>.info/ 里的原文件  <旧名>.<ext> → <新名>.<ext>
      2. 同目录的缩略图               <旧名>_thumbnail.png → <新名>_thumbnail.png
      3. metadata.json 的 name

    原文件用 rename 记录进日志（大图不做 base64 备份，太浪费）。
    返回 {id, old, new, journal, touched}
    """
    lib = Path(lib).expanduser().resolve()
    ensure_writable(lib, force=force)
    # 校验与目标路径计算与 dry_run 预览共用（同一条路径、同一错误文本）
    m, old_name, new_name, old_file, new_file, ext = _plan_rename(lib, iid, new_name)
    d = _item_dir(m)

    jd = Path(journal_dir) if journal_dir else lib.parent / "m2-journal"
    jd.mkdir(parents=True, exist_ok=True)
    t = now_ms()
    own = journal is None      # 批量重命名由 rename_batch 把日志传进来，整批共用一份
    j = journal if journal is not None else Journal(jd / f"{ts_name()}-rename.json")
    j.backup(d / "metadata.json", lib)
    j.backup(mtime_path(lib), lib)

    touched: list[str] = []
    j.rename(old_file, new_file, lib)
    touched.append(str(new_file.relative_to(lib)).replace("\\", "/"))

    old_thumb = _resolve_child(d, f"{old_name}_thumbnail.png")
    new_thumb = d / f"{new_name}_thumbnail.png"
    has_thumb = old_thumb is not None and old_thumb.exists()
    if has_thumb:
        j.rename(old_thumb, new_thumb, lib)
        touched.append(str(new_thumb.relative_to(lib)).replace("\\", "/"))

    if own:
        # 两阶段：先把「打算改哪些名字」落进日志，再动文件。中途崩溃时已经改完的
        # 那部分仍有撤销记录；预登记但没真正执行的条目，undo 会安全跳过
        # （eagle_write 的 rename 分支只在 dst 存在且 src 不存在时才回搬）。
        j.save(lib, "rename", list(touched), state="pending")
    _rename_via_temp_if_needed(old_file, new_file)
    if has_thumb:
        _rename_via_temp_if_needed(old_thumb, new_thumb)

    obj = {k: v for k, v in m.items() if not k.startswith("_")}
    obj["name"] = new_name
    if ext:
        # fallback 推出的 ext 必须回写，否则改名后 _original 指向不存在的路径
        obj["ext"] = ext
    obj["modificationTime"] = t
    obj["lastModified"] = t
    atomic_write_json(obj, d / "metadata.json")

    mtime = load_mtime(lib)
    mtime[iid] = t
    mtime["all"] = t
    atomic_write_json(mtime, mtime_path(lib))

    jp = j.save(lib, "rename", touched) if own else None
    return {"id": iid, "old": old_name, "new": new_name,
            "journal": str(jp) if jp else None, "touched": touched}


def rename_batch(lib: Path, pairs, journal_dir: Path | None = None,
                 force: bool = False) -> dict:
    """一次改多条名字，**整批共用一份撤销日志** —— Ctrl+Z 一次回滚全部。

    单批只读写一次 mtime.json、两次写 Journal（pending + committed），避免 O(K²)
    重复序列化的磁盘写放大。单条失败只记进 failed，不影响其余条目。
    """
    lib = Path(lib).expanduser().resolve()
    ensure_writable(lib, force=force)
    pairs = list(pairs)
    if not pairs:
        return {"renamed": 0, "failed": [], "touched": [], "items": [],
                "journal": None}
    jd = Path(journal_dir) if journal_dir else lib.parent / "m2-journal"
    jd.mkdir(parents=True, exist_ok=True)
    j = Journal(jd / f"{ts_name()}-rename-batch.json")

    plans = []
    failed: list[dict] = []
    seen_targets: set[Path] = set()
    for iid, new_name in pairs:
        try:
            m, old_name, clean_new, old_file, new_file, ext = _plan_rename(lib, iid, new_name)
        except Exception as e:                  # noqa: BLE001 —— 单条失败不拖垮整批
            failed.append({"id": iid, "error": str(e)})
            continue
        if new_file in seen_targets:
            failed.append({"id": iid, "error": f"目标文件名与同批条目冲突：{new_file.name}"})
            continue
        seen_targets.add(new_file)
        d = _item_dir(m)
        old_thumb = _resolve_child(d, f"{old_name}_thumbnail.png")
        new_thumb = d / f"{clean_new}_thumbnail.png"
        has_thumb = old_thumb is not None and old_thumb.exists()
        plans.append((iid, m, d, old_name, clean_new, old_file, new_file, ext,
                      old_thumb, new_thumb, has_thumb))

    if not plans:
        return {"renamed": 0, "failed": failed, "touched": [], "items": [],
                "journal": None}

    mp = mtime_path(lib)
    j.backup(mp, lib)
    planned_touched: list[str] = []
    for _iid, _m, d, _on, _nn, old_file, new_file, _ext, old_thumb, new_thumb, has_thumb in plans:
        j.backup(d / "metadata.json", lib)
        j.rename(old_file, new_file, lib)
        planned_touched.append(str(new_file.relative_to(lib)).replace("\\", "/"))
        if has_thumb:
            j.rename(old_thumb, new_thumb, lib)
            planned_touched.append(str(new_thumb.relative_to(lib)).replace("\\", "/"))
    j.save(lib, "rename-batch", planned_touched, state="pending")

    t = now_ms()
    renamed, touched, items, changed_ids = 0, [], [], []
    for iid, m, d, old_name, clean_new, old_file, new_file, ext, old_thumb, new_thumb, has_thumb in plans:
        try:
            _rename_via_temp_if_needed(old_file, new_file)
            if has_thumb:
                _rename_via_temp_if_needed(old_thumb, new_thumb)
            obj = {k: v for k, v in m.items() if not k.startswith("_")}
            obj["name"] = clean_new
            if ext:
                obj["ext"] = ext
            obj["modificationTime"] = t
            obj["lastModified"] = t
            atomic_write_json(obj, d / "metadata.json")
        except Exception as e:                  # noqa: BLE001
            failed.append({"id": iid, "error": str(e)})
            continue
        renamed += 1
        changed_ids.append(iid)
        items.append({"id": iid, "old": old_name, "new": clean_new})
        touched.append(str(new_file.relative_to(lib)).replace("\\", "/"))
        if has_thumb:
            touched.append(str(new_thumb.relative_to(lib)).replace("\\", "/"))

    if not touched:
        return {"renamed": 0, "failed": failed, "touched": [], "items": [],
                "journal": None}

    mtime = load_mtime(lib)
    for iid in changed_ids:
        mtime[iid] = t
    mtime["all"] = t
    atomic_write_json(mtime, mp)

    jp = j.save(lib, "rename-batch", touched)
    return {"renamed": renamed, "failed": failed, "touched": touched,
            "items": items, "journal": str(jp)}
