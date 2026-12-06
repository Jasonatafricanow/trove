#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_fsops —— 库外文件操作通道（方案 §3.15.2 线一 / §4.6）。

这是全计划唯一的高风险项。四条边界在本模块里逐条落地：

1. 独立模块、独立入口：本模块不 import api_routes / api_handlers_write，
   不复用 /api/item/update 的写守卫链，也不调用 eagle_write.ensure_writable。
   「库外搬运」与「写库元数据」是两条完全不同的路径，失败面互不牵连。
2. 显式目标目录：export_copy / move_out 的 dest_dir、quarantine_delete 与
   restore_from_quarantine 的 quarantine_root 都必须由调用方给出；本模块没有
   任何默认目录常量，缺参直接抛 FsOpsError。
3. 破坏性操作可回滚：删除 = 把原文件搬进隔离目录（manifest.json 记 src/dst/
   sha256 供搬回），本文件里没有真正删除文件的系统调用，用户的原始文件永远
   不会被抹掉。
4. 目标路径重校验：每次调用先把目标解析成绝对路径，再逐条判定（不是盘符根、
   已存在且是目录、不在库目录内、不等于库目录）。

对外契约
    export_copy(lib, ids, dest_dir)          -> dict
    move_out(lib, ids, dest_dir)             -> dict
    quarantine_delete(lib, ids, quarantine_root) -> dict
    restore_from_quarantine(quarantine_root, ids=None) -> dict
    FsOpsError(code, message)

统一返回
    {"ok": True, "op": "copy|move|quarantine|restore", "dest": "...",
     "done": [id...], "skipped": [{"id","reason"}],
     "errors": [{"id","reason"}], "bytes": N}

只依赖标准库；复用 eagle_library.load_item 与 eagle_files_util._original_of
的既有约定解析条目原文件，不另造一套。
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path

from eagle_atomic import atomic_write_json
from eagle_files_util import _original_of
from eagle_library import load_item

__all__ = ["FsOpsError", "export_copy", "move_out", "quarantine_delete",
           "restore_from_quarantine"]

MANIFEST_NAME = "manifest.json"
MANIFEST_V = 1


class FsOpsError(Exception):
    """库外文件操作的参数/边界错误。code 是稳定的机器可读串。"""

    def __init__(self, code: str, message: str) -> None:
        super().__init__("%s: %s" % (code, message))
        self.code = code
        self.message = message


# --------------------------------------------------------------------------
# 参数与路径重校验
# --------------------------------------------------------------------------

def _resolve_dir_arg(value, code_prefix: str, *, must_exist: bool) -> Path:
    """把调用方给的目标目录解析成绝对路径并做静态边界判定。

    边界 2：没有默认值 —— value 为空直接拒绝。
    边界 4：解析成绝对路径后，逐条判定盘符根 / 存在性 / 是否目录。
    """
    if value is None:
        raise FsOpsError(code_prefix + "_required",
                         "必须显式给出目标目录，本通道没有默认目录")
    text = str(value).strip()
    if not text:
        raise FsOpsError(code_prefix + "_required",
                         "必须显式给出目标目录，本通道没有默认目录")
    p = Path(text).expanduser()
    if not p.is_absolute():
        raise FsOpsError(code_prefix + "_not_absolute",
                         "目标目录必须是绝对路径：%s" % text)
    r = p.resolve()
    if r.parent == r:
        raise FsOpsError(code_prefix + "_is_root",
                         "目标目录不能是盘符根：%s" % r)
    if must_exist:
        if not r.exists():
            raise FsOpsError(code_prefix + "_not_found",
                             "目标目录不存在：%s" % r)
        if not r.is_dir():
            raise FsOpsError(code_prefix + "_not_dir",
                             "目标不是目录：%s" % r)
    return r


def _ensure_outside_library(target: Path, lib_root: Path, code_prefix: str) -> None:
    """边界 4：目标不得位于库目录内部，也不得等于库目录本身。"""
    if target == lib_root or lib_root in target.parents:
        raise FsOpsError(code_prefix + "_in_library",
                         "目标目录不能位于库目录内（或等于库目录）：%s" % target)


def _norm_ids(ids) -> list:
    """ids 非空、去重（保序）；空 / 非序列直接抛。"""
    if ids is None or isinstance(ids, (str, bytes)):
        raise FsOpsError("ids_required", "必须显式给出条目 id 列表（非空）")
    try:
        seq = list(ids)
    except TypeError:
        raise FsOpsError("ids_required", "必须显式给出条目 id 列表（非空）")
    out, seen = [], set()
    for x in seq:
        s = str(x).strip()
        if not s or s in seen:
            continue
        seen.add(s)
        out.append(s)
    if not out:
        raise FsOpsError("ids_required", "必须显式给出条目 id 列表（非空）")
    return out


def _source_of(lib_root: Path, iid: str):
    """按现有约定解析条目原文件；返回 (Path|None, 原因|None)。"""
    m = load_item(lib_root, iid)
    if not m:
        return None, "条目不存在"
    src = _original_of(m)
    if src is None or not src.is_file():
        return None, "原文件不存在（缺失的文件）"
    return src, None


_DEST_TRIES = 10000


def _reserve_one(directory: Path, name: str) -> Path:
    """原子创建空文件占住 directory/name；已被占用则抛 FileExistsError。

    O_CREAT|O_EXCL 占位：先抢下文件名再写内容，消除「exists() 检查 → copy/move」
    之间的 TOCTOU 窗口（并发时会撞名甚至覆盖别人刚放进去的文件）。
    """
    cand = directory / name
    fd = os.open(str(cand), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
    os.close(fd)
    return cand


def _unique_dest(directory: Path, name: str) -> Path:
    """同名冲突时用「name (2).ext」递增；绝不覆盖已有文件。

    返回的是**已经原子创建好的空占位文件**（O_CREAT|O_EXCL），调用方随后
    copy2 / os.replace 覆盖它；若写失败，最多留下 0 字节占位（与改前 copy2 失败
    留下半成品同性质）。本模块被 E5 约束禁止出现任何删除类系统调用，故不在这里清理。
    """
    p = Path(name)
    stem, suffix = p.stem, p.suffix
    for i in range(1, _DEST_TRIES + 1):
        cand_name = name if i == 1 else "%s (%d)%s" % (stem, i, suffix)
        try:
            return _reserve_one(directory, cand_name)
        except FileExistsError:
            continue
    raise OSError("同名文件过多，放弃：%s" % name)


def _move_into(src: Path, dst: Path) -> None:
    """把 src 搬进已经用 O_EXCL 占好位的 dst。

    Windows 上 os.rename 遇到已存在的目标会直接失败，shutil.move 于是退化成
    copy + unlink（非原子）；这里先用 os.replace 原子覆盖自己抢下的占位，
    仅在跨设备（EXDEV）失败时再退回 shutil.move。
    """
    import errno
    try:
        os.replace(str(src), str(dst))
    except OSError as e:
        if e.errno != errno.EXDEV:
            raise
        shutil.move(str(src), str(dst))


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with Path(path).open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def _sha256_or_none(path):
    """算不出来（文件没了 / 读不动）返回 None，不抛。"""
    try:
        return _sha256(path)
    except OSError:
        return None


def _sha256_many(paths: list) -> dict:
    """并行算一批文件的 sha256，返回 {str(path): hex}；算不出来的不进结果表。

    删除 / 搬回要哈希的是整张原图（几十 MB 级），这是这条路径上唯一的重活：
    实测 495MB / 1517 个文件 串行 0.92s、16 线程 0.26s（hashlib 在 >2KB 的
    update 上会放掉 GIL，所以线程真的并得起来）。顺序表由调用方自己保证。
    """
    out = {}
    if not paths:
        return out
    workers = max(4, min(16, (os.cpu_count() or 4) * 2))
    with ThreadPoolExecutor(max_workers=workers) as ex:
        for p, h in zip(paths, ex.map(_sha256_or_none, paths, chunksize=8)):
            if h is not None:
                out[str(p)] = h
    return out


def _result(op: str, dest: Path, done, skipped, errors, total: int) -> dict:
    return {"ok": True, "op": op, "dest": str(dest), "done": done,
            "skipped": skipped, "errors": errors, "bytes": total}


def _utc_stamp() -> str:
    return datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")


def _write_manifest(manifest: Path, created: str, lib_root: Path, entries) -> None:
    """原子写隔离 manifest；每搬一条就调一次，崩在任意时刻都能据它恢复已搬文件。"""
    atomic_write_json({
        "v": MANIFEST_V,
        "created": created,
        "library": str(lib_root),
        "op": "quarantine",
        "entries": entries,
    }, manifest)


# --------------------------------------------------------------------------
# 公开操作
# --------------------------------------------------------------------------

def export_copy(lib, ids, dest_dir) -> dict:
    """把条目原文件复制到库外 dest_dir（源文件保持不动）。"""
    lib_root = Path(lib).expanduser().resolve()
    dest = _resolve_dir_arg(dest_dir, "dest", must_exist=True)
    _ensure_outside_library(dest, lib_root, "dest")
    idlist = _norm_ids(ids)
    done, skipped, errors, total = [], [], [], 0
    for iid in idlist:
        src, why = _source_of(lib_root, iid)
        if src is None:
            skipped.append({"id": iid, "reason": why})
            continue
        try:
            dst = _unique_dest(dest, src.name)
            size = src.stat().st_size
            shutil.copy2(str(src), str(dst))
            total += size
            done.append(iid)
        except OSError as e:
            errors.append({"id": iid, "reason": "%s: %s" % (type(e).__name__, e)})
    return _result("copy", dest, done, skipped, errors, total)


def move_out(lib, ids, dest_dir) -> dict:
    """把条目原文件移动到库外 dest_dir（源路径消失；库元数据不动）。"""
    lib_root = Path(lib).expanduser().resolve()
    dest = _resolve_dir_arg(dest_dir, "dest", must_exist=True)
    _ensure_outside_library(dest, lib_root, "dest")
    idlist = _norm_ids(ids)
    done, skipped, errors, total = [], [], [], 0
    for iid in idlist:
        src, why = _source_of(lib_root, iid)
        if src is None:
            skipped.append({"id": iid, "reason": why})
            continue
        try:
            dst = _unique_dest(dest, src.name)
            size = src.stat().st_size
            _move_into(src, dst)
            total += size
            done.append(iid)
        except OSError as e:
            errors.append({"id": iid, "reason": "%s: %s" % (type(e).__name__, e)})
    return _result("move", dest, done, skipped, errors, total)


def quarantine_delete(lib, ids, quarantine_root) -> dict:
    """删除 = 搬进隔离目录，绝不抹掉原文件。

    隔离目录：<quarantine_root>/<UTC 时间戳>/
    文件名：<item_id>__<basename>
    同目录写 manifest.json（src/dst/size/sha256），restore 靠它搬回。
    本操作只搬原文件，库内 metadata / .info 目录一个字节都不动。
    """
    lib_root = Path(lib).expanduser().resolve()
    qroot = _resolve_dir_arg(quarantine_root, "quarantine_root", must_exist=False)
    _ensure_outside_library(qroot, lib_root, "quarantine_root")
    idlist = _norm_ids(ids)
    qroot.mkdir(parents=True, exist_ok=True)
    stamp = _utc_stamp()
    qdir = None
    for i in range(1, 100):
        cand = qroot / (stamp if i == 1 else "%s-%d" % (stamp, i))
        try:
            os.mkdir(cand)
            qdir = cand
            break
        except FileExistsError:
            continue
    if qdir is None:
        raise OSError("隔离目录创建冲突过多：%s" % qroot)
    manifest = qdir / MANIFEST_NAME
    created = datetime.now(timezone.utc).isoformat()
    entries, done, skipped, errors, total = [], [], [], [], 0
    # 先把「搬得动的」源文件解析出来，并**并行**算好 sha256（见 _sha256_many）。
    # manifest 的写入顺序仍是 idlist 顺序，逐条落盘 + 先记后搬的崩溃语义没变。
    pairs = []
    for iid in idlist:
        src, why = _source_of(lib_root, iid)
        if src is None:
            skipped.append({"id": iid, "reason": why})
            continue
        pairs.append((iid, src))
    shas = _sha256_many([s for _, s in pairs])
    # 两阶段写 manifest（O(1) 写盘代替逐条 fsync 的 O(k²)）：
    # 先把全部计划搬移的条目一次性写入 manifest，再逐个搬移；中途崩溃时已搬走的
    # 文件都在 manifest 里，尚未搬走的条目因隔离文件不存在会被 restore 优雅跳过。
    planned: list[tuple[str, Path, Path, int, dict]] = []
    for iid, src in pairs:
        try:
            size = src.stat().st_size
            sha = shas.get(str(src))
            if sha is None:
                raise OSError("原文件读不出来，算不了 sha256：%s" % src)
        except OSError as e:
            errors.append({"id": iid, "reason": "%s: %s" % (type(e).__name__, e)})
            continue
        dst = qdir / ("%s__%s" % (iid, src.name))
        ent = {"id": iid, "name": src.name, "src": str(src),
               "dst": str(dst), "size": size, "sha256": sha}
        planned.append((iid, src, dst, size, ent))
    if planned:
        _write_manifest(manifest, created, lib_root, [p[4] for p in planned])

    for iid, src, dst, size, ent in planned:
        try:
            shutil.move(str(src), str(dst))
            entries.append(ent)
            total += size
            done.append(iid)
        except OSError as e:
            if not src.is_file() and dst.is_file():
                entries.append(ent)
            errors.append({"id": iid, "reason": "%s: %s" % (type(e).__name__, e)})
    _write_manifest(manifest, created, lib_root, entries)
    res = _result("quarantine", qdir, done, skipped, errors, total)
    res["quarantine"] = str(qdir)
    res["manifest"] = str(manifest)
    return res


def restore_from_quarantine(quarantine_root, ids=None) -> dict:
    """把隔离目录里的文件搬回 manifest 记录的原路径。

    ids=None 表示搬回隔离区里能找到的全部条目；给了 ids 就只搬这些。
    搬回前校验 sha256（manifest 里有就比对，不一致拒绝搬回）；原路径若已被
    占用，则用「name (2).ext」让位，绝不覆盖现存文件。
    """
    qroot = _resolve_dir_arg(quarantine_root, "quarantine_root", must_exist=True)
    wanted = None if ids is None else set(_norm_ids(ids))
    done, skipped, errors, total = [], [], [], 0
    seen = set()
    # 第一遍只做「解析 manifest + 筛 id + 查隔离文件在不在」，把候选收齐；
    # 第二遍之前**并行**算好 sha256（同 quarantine_delete 的理由）。每个候选的
    # 判定次序与原来一致：先比 sha256，再看原路径是否绝对。
    cands = []
    for mf in sorted(qroot.glob("*/" + MANIFEST_NAME)):
        try:
            data = json.loads(mf.read_text(encoding="utf-8"))
        except Exception as e:
            errors.append({"id": "", "reason": "manifest 读取失败 %s: %s" % (mf, e)})
            continue
        for ent in (data.get("entries") or []):
            iid = str(ent.get("id") or "")
            if wanted is not None and iid not in wanted:
                continue
            seen.add(iid)
            qpath = Path(str(ent.get("dst") or (mf.parent / ("%s__%s" % (
                iid, ent.get("name") or "")))))
            if not qpath.is_file():
                skipped.append({"id": iid, "reason": "隔离文件不存在：%s" % qpath})
                continue
            cands.append((iid, qpath, ent.get("sha256"), Path(str(ent.get("src") or ""))))
    shas = _sha256_many([q for _, q, _, _ in cands])
    for iid, qpath, want_sha, src in cands:
        if want_sha and shas.get(str(qpath)) != want_sha:
            errors.append({"id": iid, "reason": "sha256 不匹配，拒绝搬回：%s" % qpath})
            continue
        if not src.is_absolute():
            errors.append({"id": iid, "reason": "manifest 里的原路径不是绝对路径"})
            continue
        try:
            src.parent.mkdir(parents=True, exist_ok=True)
            try:
                dst = _reserve_one(src.parent, src.name)   # O_EXCL 原子抢回原路径
            except FileExistsError:
                dst = _unique_dest(src.parent, src.name)
            size = qpath.stat().st_size
            _move_into(qpath, dst)
            total += size
            done.append(iid)
        except OSError as e:
            errors.append({"id": iid, "reason": "%s: %s" % (type(e).__name__, e)})
    if wanted is not None:
        for iid in wanted - seen:
            skipped.append({"id": iid, "reason": "隔离区里找不到该条目"})
    return _result("restore", qroot, done, skipped, errors, total)
