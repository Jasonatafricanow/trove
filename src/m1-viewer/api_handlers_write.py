#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""写路由 handler（全部 POST 路由）。

写锁与只读模式守卫由 api_routes.ROUTES 的 lock_free / needs_write / allow_dry_run 字段
与 server.Handler.do_POST 统一驱动。状态通过 self.ctx（viewer_context.AppContext）读取，
共享辅助与锁由 viewer_context 提供；本模块不反向 import api_routes，避免循环导入。
"""

from __future__ import annotations

import contextlib
import os
import sys
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE.parent) not in sys.path:
    sys.path.insert(0, str(HERE.parent))
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import eagle_action_engine as eae  # noqa: E402
import eagle_action_registry as ear  # noqa: E402
import eagle_backup as eb  # noqa: E402
import eagle_collect as ec  # noqa: E402
import eagle_files as ef  # noqa: E402
import eagle_fsops as fs  # noqa: E402
import eagle_missing as em  # noqa: E402
import eagle_organize as eo  # noqa: E402
import eagle_pack as ep  # noqa: E402
import eagle_semantic as es  # noqa: E402
import eagle_write as ew  # noqa: E402
import viewer_context as vc  # noqa: E402
from eagle_atlas import warm_atlas_order  # noqa: E402
from eagle_core import Library, load_item  # noqa: E402
from eagle_face_setup import DEFAULT_PACKS  # noqa: E402


# ---------- 公共小工具 ----------

def _tag_candidates(lib, name: str) -> list[str]:
    """按标签名圈候选条目（按 strip+lower 匹配 tag_items，覆盖带首尾空白的旧标签）。"""
    want = (name or "").strip().lower()
    if not want:
        return []
    out: list[str] = []
    seen: set[str] = set()
    for k, ids in lib.tag_items.items():
        if str(k).strip().lower() != want:
            continue
        for iid in ids:
            if iid not in seen:
                seen.add(iid)
                out.append(iid)
    return out


def _face_err(self, r, code_map=None):
    code = r.get("code") or "failed"
    http = (code_map or {}).get(code, 400)
    self.send_json({"status": "error", "code": code,
                    "message": r.get("message") or "人脸操作失败"}, http)


def _backup_err(self, e):
    http = {"not_found": 404, "lib_mismatch": 409, "corrupt": 409, "busy": 409}.get(e.code, 400)
    self.send_json({"status": "error", "code": e.code, "message": e.message}, http)


def _parse_int_rows(self, b: dict) -> list[int] | None:
    """校验人脸 split / move 共用的非空整数行号数组；非法时已回 400 并返回 None。"""
    rows = b.get("rows")
    if not isinstance(rows, list) or not rows:
        self.send_json({"status": "error", "code": "bad_request",
                        "message": "rows 必须是非空数组"}, 400)
        return None
    try:
        return [int(x) for x in rows]
    except (TypeError, ValueError):
        self.send_json({"status": "error", "code": "bad_request",
                        "message": "rows 必须是整数数组"}, 400)
        return None


def _safe_file_stem(name: str) -> str:
    """把库名折成安全的文件名片段（保留中英文数字，其余折成 -）。"""
    s = "".join(c if (c.isalnum() or c in "-_") else "-" for c in (name or "").strip())
    return s.strip("-") or "library"


# ---------- 条目 / 撤销 / 切库 / 缓存 / 定位 ----------

def post_item_update(self, **params):
    """POST /api/item/update：批量改条目字段，走 eagle_write。"""
    if not self._guard_write():
        return
    body = self._read_json()
    ids = [str(x) for x in (body.get("ids") or [])]
    if not ids:
        raise ValueError("ids 不能为空")
    if len(ids) > 1000:
        raise ValueError("一次最多 1000 条")
    spec = {k: body[k] for k in ("tags", "addTags", "removeTags", "star", "annotation",
                                 "url", "addFolders", "removeFolders", "isDeleted")
            if k in body}
    if not spec:
        raise ValueError("没有要修改的字段")
    libp = self.lib.path
    planned: list[tuple[str, dict]] = []
    notes: dict[str, str] = {}
    for iid in ids:
        m = load_item(libp, iid)
        if not m:
            continue
        ch, ns = ew.build_changes(m, spec)
        if ch:
            planned.append((iid, ch))
            notes[iid] = "、".join(ns)
    if not planned:
        self.send_json({"status": "success",
                        "data": {"updated": 0, "message": "没有需要变更的条目"}})
        return
    r = ew.apply(libp, planned, op="api-update",
                 journal_dir=self.journal_dir, force=False)
    ctx = self.ctx
    stale = False
    updated_ids = [str(x) for x in (r.get("ids") or []) if x]
    if 1 <= len(updated_ids) <= 16:
        for _iid in updated_ids:
            if not ctx.lib.apply_meta(_iid, reindex=True):
                stale = True
                break
        if stale:
            ctx.reload()
    else:
        for _iid in updated_ids:
            if not ctx.lib.apply_meta(_iid, reindex=False):
                stale = True
                break
        if stale:
            ctx.reload()
        elif updated_ids:
            ctx.lib.index()
    r["notes"] = notes
    self.send_json({"status": "success", "data": r})


def post_undo(self, **params):
    """POST /api/undo：撤销一份日志（默认最近一份未撤销的）。"""
    if not self._guard_write():
        return
    ctx = self.ctx
    body = self._read_json() if (self.headers.get("Content-Length") or "0") != "0" else {}
    jp = body.get("journal")
    r = ew.undo(ctx.lib.path, Path(jp) if jp else None, ctx.journal_dir)
    ctx.reload()
    self.send_json({"status": "success", "data": r})


def post_library_switch(self, **params):
    """POST /api/library/switch：切换当前库（锁外预加载，持切换锁与旧库写锁切换）。"""
    ctx = self.ctx
    body = self._read_json()
    raw = str(body.get("path") or "").strip()
    if not raw:
        raise ValueError("path 不能为空")
    target = Path(raw).expanduser()
    if not target.is_dir():
        raise FileNotFoundError(f"库路径不存在：{target}")
    target = target.resolve()
    if not vc._looks_like_library(target):
        raise ValueError(f"这不像一个 Eagle 库（缺 metadata.json 或 images/）：{target}")
    old_lib = ctx.lib
    if old_lib is not None and ew.norm(target) == ew.norm(old_lib.path):
        self.send_json({"status": "success", "data": {
            "path": str(target), "name": old_lib.name, "changed": False}})
        return
    t0 = time.time()
    fresh = Library(target, index_cache_dir=ctx.index_cache_dir)
    load_ms = round((time.time() - t0) * 1000)
    t1 = time.time()
    with ctx._switch_lock:
        lock_cm = vc.library_write_lock(old_lib.path) if old_lib is not None else contextlib.nullcontext()
        with lock_cm:
            ctx.lib = fresh
            ctx.sync_derived()
            if ctx.semantic_root:
                ctx.semantic = ctx.bind_semantic(ctx.semantic_root, target)
    face_ms = round((time.time() - t1) * 1000)
    if ctx.atlas:
        ctx.atlas.prebuild(warm_atlas_order(fresh), fresh.items)
    recent = vc.remember_library(target, ctx.state_dir)
    ctx.remember_library_file(target)
    self.send_json({"status": "success", "data": {
        "path": str(target), "name": fresh.name, "changed": True,
        "itemCount": len(fresh.order), "folders": len(fresh.flat_folders()),
        "tags": len(fresh.tags), "corrupt": len(fresh.corrupt),
        "loadMs": load_ms, "faceMs": face_ms, "recent": recent}})


def post_cache_clear(self, **params):
    """POST /api/cache/clear：清库外缓存（默认仅缩略图；face=true 连人脸索引一起清，保留 runtime）。"""
    ctx = self.ctx
    b = self._read_json()
    d = ctx.thumbs.cache_clear()
    if b.get("face"):
        d["face"] = ctx.face.cache_clear(keep_runtime=True)
    self.send_json({"status": "success", "data": d})


def post_reveal(self, **params):
    """POST /api/reveal：在系统文件管理器里定位库内文件或条目原文件。"""
    ctx = self.ctx
    b = self._read_json()
    target = str(b.get("path") or "").strip()
    lib = ctx.lib
    with self.library_read_lock():
        if not target:
            for _iid in (b.get("ids") or []):
                _m = lib.items.get(str(_iid))
                if _m and _m.get("_original"):
                    target = str(_m["_original"])
                    break
        if not target:
            return self.send_json({"status": "error", "code": "not_found",
                                   "message": "这些条目没有原文件（可能已被外部删除）"}, 404)
        allowed = vc.reveal_target_allowed(lib, target)
    if not allowed:
        return self.send_json({"status": "error", "code": "forbidden",
                               "message": "只允许定位库内文件，或条目登记过的原文件"}, 403)
    target_exp = os.path.expanduser(target)
    ok, why = vc.reveal_in_explorer(target_exp)
    if not ok:
        return self.send_json({"status": "error", "code": "reveal_failed",
                               "message": why}, 400)
    return self.send_json({"status": "success", "data": {"path": target_exp}})


# ---------- 文件夹 ----------

def post_folder_create(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.folder_create(self.lib.path, b.get("name", ""), b.get("parentId"),
                         journal_dir=self.journal_dir, force=False)
    self._reload_meta()
    return self.send_json({"status": "success", "data": r})


def post_folder_rename(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.folder_rename(self.lib.path, b.get("id", ""), b.get("name", ""),
                         journal_dir=self.journal_dir, force=False)
    self._reload_meta()
    return self.send_json({"status": "success", "data": r})


def post_folder_delete(self, **params):
    if not self._guard_write():
        return
    ctx = self.ctx
    lib = ctx.lib
    b = self._read_json()
    fid = b.get("id", "")
    try:
        fids = eo.folder_scope_ids(lib.path, fid, bool(b.get("recursive")))
    except ValueError:
        fids = [fid]
    fset = set(fids)
    # 扫描全部 items（含回收站条目），避免删文件夹后回收站里留下悬挂 folders 引用
    strip_ids = [iid for iid, m in lib.items.items()
                 if fset.intersection(m.get("folders") or ())]
    r = eo.folder_delete(lib.path, fid, bool(b.get("recursive")),
                         journal_dir=ctx.journal_dir, force=False,
                         strip_ids=strip_ids)
    for iid in strip_ids:
        lib.apply_meta(iid, reindex=False)
    lib.load_meta()
    lib.index()
    return self.send_json({"status": "success", "data": r})


def post_folder_move(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.folder_move(self.lib.path, b.get("id", ""), b.get("parentId"), b.get("index"),
                       journal_dir=self.journal_dir, force=False)
    self._reload_meta()
    return self.send_json({"status": "success", "data": r})


def post_folder_sort(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.folder_sort(self.lib.path, b.get("parentId"), b.get("order") or [],
                       journal_dir=self.journal_dir, force=False)
    self._reload_meta()
    return self.send_json({"status": "success", "data": r})


def post_folder_order(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.folder_set_order_by(self.lib.path, b.get("id", ""), b.get("orderBy", "BTIME"),
                               bool(b.get("sortIncrease", True)),
                               journal_dir=self.journal_dir, force=False)
    self._reload_meta()
    return self.send_json({"status": "success", "data": r})


# ---------- 标签 ----------

def post_tag_rename(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    cand = _tag_candidates(self.lib, b.get("old"))
    r = eo.tag_rename(self.lib.path, b.get("old", ""), b.get("new", ""),
                      journal_dir=self.journal_dir, force=False,
                      L=self.lib, candidates=cand)
    self._refresh_items(r.get("ids"))
    return self.send_json({"status": "success", "data": r})


def post_tag_merge(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    cand = _tag_candidates(self.lib, b.get("src"))
    r = eo.tag_merge(self.lib.path, b.get("src", ""), b.get("dst", ""),
                     journal_dir=self.journal_dir, force=False,
                     L=self.lib, candidates=cand)
    self._refresh_items(r.get("ids"))
    return self.send_json({"status": "success", "data": r})


def post_tag_delete(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    cand = _tag_candidates(self.lib, b.get("name"))
    r = eo.tag_delete(self.lib.path, b.get("name", ""),
                      journal_dir=self.journal_dir, force=False,
                      L=self.lib, candidates=cand)
    self._refresh_items(r.get("ids"))
    return self.send_json({"status": "success", "data": r})


def post_tag_set(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.tag_set(self.lib.path, b.get("id", ""), b.get("tags") or [],
                   journal_dir=self.journal_dir, force=False)
    self._refresh_items([b.get("id", "")])
    return self.send_json({"status": "success", "data": r})


# ---------- 重命名 / 智能文件夹 / 回收站 ----------

def post_item_rename_batch(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    ids = [str(x) for x in (b.get("ids") or [])]
    names = [str(x) for x in (b.get("names") or [])]
    if not ids:
        raise ValueError("没有要重命名的条目")
    if len(ids) != len(names):
        raise ValueError(f"ids({len(ids)}) 与 names({len(names)}) 数量不一致")
    if len(ids) > 500:
        raise ValueError("一次最多重命名 500 条")
    r = ef.rename_batch(self.lib.path, list(zip(ids, names)),
                        journal_dir=self.journal_dir, force=False)
    for it in (r.get("items") or []):
        if not self.lib.apply_rename(str(it.get("id") or ""), str(it.get("new") or "")):
            self._reload()
            break
    return self.send_json({"status": "success", "data": r})


def post_item_rename(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = ef.rename_item(self.lib.path, b.get("id", ""), b.get("name", ""),
                       journal_dir=self.journal_dir, force=False)
    if not self.lib.apply_rename(str(r.get("id") or ""), str(r.get("new") or "")):
        self._reload()
    return self.send_json({"status": "success", "data": r})


def post_smartfolder_create(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.smartfolder_create(self.lib.path, b.get("name", ""), b.get("conditions") or [],
                              b.get("icon", ""), b.get("iconColor", ""),
                              journal_dir=self.journal_dir, force=False)
    self._reload_meta()
    return self.send_json({"status": "success", "data": r})


def post_smartfolder_update(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.smartfolder_update(self.lib.path, b.get("id", ""), b.get("patch") or {},
                              journal_dir=self.journal_dir, force=False)
    self._reload_meta()
    return self.send_json({"status": "success", "data": r})


def post_smartfolder_delete(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.smartfolder_delete(self.lib.path, b.get("id", ""),
                              journal_dir=self.journal_dir, force=False)
    self._reload_meta()
    return self.send_json({"status": "success", "data": r})


def post_trash_empty(self, **params):
    if not self._guard_write():
        return
    ctx = self.ctx
    b = self._read_json()
    r = ef.trash_empty(ctx.lib.path, b.get("ids"), journal_dir=ctx.journal_dir,
                       force=False, L=ctx.lib)
    ctx.lib.drop_items(r.get("ids"))
    return self.send_json({"status": "success", "data": r})


def post_trash_purge(self, **params):
    """POST /api/trash/purge：按保留期清理回收站（搬入库外隔离区，永不 rm）。"""
    if not self._guard_write():
        return
    ctx = self.ctx
    b = self._read_json()
    try:
        r = ef.trash_purge(ctx.lib.path, b.get("days"), journal_dir=ctx.journal_dir,
                           force=False, L=ctx.lib)
    except ValueError as e:
        self.send_json({"status": "error", "code": "bad_days", "message": str(e)}, 400)
        return
    ctx.lib.drop_items(r.get("ids"))
    return self.send_json({"status": "success", "data": r})


# ---------- 导入 ----------

_IMPORT_META_KEYS = ("name", "url", "annotation", "star", "tags")


def _import_overrides(meta, files, base_tags):
    """清洗 /api/import 的逐条元数据白名单（name / url / annotation / star / tags）。"""
    if not meta:
        return {}, 0
    known = {str(p) for p in files}
    base = [str(t).strip() for t in (base_tags or []) if str(t).strip()]
    out, unused = {}, 0
    for raw_key, raw_val in meta.items():
        key = str(raw_key)
        if key not in known:
            unused += 1
            continue
        if not isinstance(raw_val, dict):
            raise ValueError("meta[%s] 得是对象" % key)
        clean = {}
        for field in _IMPORT_META_KEYS:
            if field not in raw_val:
                continue
            val = raw_val[field]
            if field == "star":
                try:
                    n = int(val)
                    ok = 0 <= n <= 5
                except (TypeError, ValueError):
                    ok = False
                if not ok:
                    raise ValueError("meta[%s].star 得是 0…5 的整数（给了 %r）" % (key, val))
                clean["star"] = n
            elif field == "tags":
                if isinstance(val, str):
                    val = [val]
                if not isinstance(val, (list, tuple)):
                    raise ValueError("meta[%s].tags 得是字符串或字符串数组" % key)
                merged = base + [str(t).strip() for t in val if str(t).strip()]
                clean["tags"] = list(dict.fromkeys(merged))
            else:
                if not isinstance(val, str):
                    raise ValueError("meta[%s].%s 得是字符串" % (key, field))
                s = val.strip()
                if field == "name" and not s:
                    raise ValueError("meta[%s].name 不能是空的" % key)
                clean[field] = s
        if clean:
            out[key] = clean
    return out, unused


def post_import(self, **params):
    """POST /api/import：导入文件或目录树（拒绝库内路径）。"""
    if not self._guard_write():
        return
    b = self._read_json()
    fid = b.get("folderId")
    tags = b.get("tags")
    mv = bool(b.get("move"))
    lib_root = Path(self.lib.path).resolve()
    files, dirs, missing = [], [], []
    for x in (b.get("paths") or []):
        if not str(x).strip():
            continue
        q = Path(str(x)).expanduser()
        try:
            qr = q.resolve()
        except OSError:
            qr = q
        if qr == lib_root or lib_root in qr.parents:
            missing.append({"path": str(x), "reason": "路径在当前库内，已跳过"})
            continue
        if q.is_dir():
            dirs.append(str(q))
        elif q.is_file():
            files.append(str(q))
        else:
            missing.append({"path": str(x), "reason": "文件不存在或不是文件"})
    meta_in = b.get("meta")
    if meta_in is not None and not isinstance(meta_in, dict):
        return self.send_json({"status": "error", "code": "bad_meta",
                               "message": "meta 必须是 {源路径: {字段: 值}} 的对象"}, 400)
    try:
        overrides, unused_meta = _import_overrides(meta_in, files, tags)
    except ValueError as e:
        return self.send_json({"status": "error", "code": "bad_meta",
                               "message": str(e)}, 400)
    total = {"imported": 0, "ids": [], "skipped": list(missing),
             "folders": [], "dirs": 0, "notes": [], "tree": False}
    if unused_meta:
        total["notes"].append(
            "meta 里有 %d 个路径这次没导入（目录树 / 不存在的路径没有逐条覆盖）"
            % unused_meta)
    L = self.lib
    reload_needed = False
    try:
        if files:
            r = ef.import_files(self.lib.path, files, folder_id=fid, tags=tags,
                                journal_dir=self.journal_dir, force=False, move=mv, L=L,
                                overrides=overrides)
            total["imported"] += r.get("imported") or 0
            total["ids"] += r.get("ids") or []
            total["skipped"] += r.get("skipped") or []
            total["notes"] += r.get("notes") or []
        for d in dirs:
            try:
                r = ef.import_tree(self.lib.path, d, folder_id=fid, tags=tags,
                                   journal_dir=self.journal_dir, force=False, move=mv, L=L)
            except Exception as e:
                total["skipped"].append({"path": d, "reason": f"{type(e).__name__}: {e}"})
                reload_needed = True
                continue
            total["imported"] += r.get("imported") or 0
            total["ids"] += r.get("ids") or []
            total["skipped"] += r.get("skipped") or []
            total["folders"] += r.get("folders") or []
            total["notes"] += r.get("notes") or []
            total["dirs"] += r.get("dirs") or 0
            total["tree"] = True
    except Exception:
        self._reload()
        raise
    total["folder"] = fid
    if reload_needed:
        self._reload()
    else:
        self._refresh_items(total.get("ids"))
    return self.send_json({"status": "success", "data": total})


# ---------- 人脸（库外派生索引；仅 person/tag 写库）----------

def post_face_scan(self, **params):
    ctx = self.ctx
    b = self._read_json()
    try:
        limit = int(b.get("limit") or 0)
    except (TypeError, ValueError):
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "limit 必须是整数"}, 400)
    if limit < 0:
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "limit 不能为负"}, 400)
    r = ctx.face.scan_start(ctx.lib.path,
                            limit=limit,
                            force=bool(b.get("force")),
                            device=str(b.get("device") or "auto"),
                            on_done=ctx.refresh_derived_locked)
    if not r.get("ok"):
        return _face_err(self, r, {"busy": 409})
    return self.send_json({"status": "success", "data": r})


def post_face_cancel(self, **params):
    r = self.ctx.face.scan_cancel()
    if not r.get("ok"):
        return _face_err(self, r, {"not_running": 409})
    return self.send_json({"status": "success", "data": r})


def post_face_person_name(self, **params):
    ctx = self.ctx
    b = self._read_json()
    r = ctx.face.rename_person(b.get("id", ""), b.get("name", ""))
    if not r.get("ok"):
        return _face_err(self, r, {"not_found": 404})
    ctx.refresh_derived_locked()
    return self.send_json({"status": "success", "data": r})


def post_face_person_merge(self, **params):
    ctx = self.ctx
    b = self._read_json()
    r = ctx.face.merge_people(b.get("src", ""), b.get("dst", ""))
    if not r.get("ok"):
        return _face_err(self, r, {"not_found": 404})
    ctx.refresh_derived_locked()
    return self.send_json({"status": "success", "data": r})


def post_face_person_split(self, **params):
    ctx = self.ctx
    b = self._read_json()
    rows = _parse_int_rows(self, b)
    if rows is None:
        return
    r = ctx.face.split_person(b.get("person", ""), rows)
    if not r.get("ok"):
        return _face_err(self, r, {"not_found": 404})
    ctx.refresh_derived_locked()
    return self.send_json({"status": "success", "data": r})


def post_face_person_move(self, **params):
    ctx = self.ctx
    b = self._read_json()
    rows = _parse_int_rows(self, b)
    if rows is None:
        return
    pid = str(b.get("person") or "").strip()
    dst = str(b.get("dst") or "").strip()
    if not pid or not dst:
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "person 与 dst 都不能为空"}, 400)
    r = ctx.face.move_faces(pid, rows, dst)
    if not r.get("ok"):
        return _face_err(self, r, {"not_found": 404})
    ctx.refresh_derived_locked()
    return self.send_json({"status": "success", "data": r})


def post_collect(self, **params):
    """POST /api/collect：远端 URL 采集入库（出网下载在锁外，入库按批持锁）。"""
    if not self._guard_write():
        return
    b = self._read_json()
    items = b.get("items")
    if not isinstance(items, list) or not items:
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "items 必须是非空数组"}, 400)
    if len(items) > ec.MAX_ITEMS:
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "items 一次最多 %d 条" % ec.MAX_ITEMS}, 400)
    try:
        r = ec.collect(self.lib.path, items, folder_id=b.get("folderId"),
                       tags=b.get("tags"), journal_dir=self.journal_dir,
                       force=False, L=self.lib, lock=self.library_lock,
                       rules_file=self.collect_rules_file)
    except Exception:
        with self.library_lock():
            self._reload()
        raise
    with self.library_lock():
        self._refresh_items(r.get("ids"))
    return self.send_json({"status": "success", "data": r})


def post_face_person_tag(self, **params):
    """POST /api/face/person/tag：给人物名下条目批量加/去标签（写库，可撤销）。"""
    if not self._guard_write():
        return
    b = self._read_json()
    pid = str(b.get("person") or "").strip()
    tag = str(b.get("tag") or "").strip()
    remove = bool(b.get("remove"))
    if not pid:
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "person 不能为空"}, 400)
    if not tag:
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "tag 不能为空"}, 400)
    ids = self.face.person_items(pid)
    if not ids:
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "人物 %s 不存在，或名下没有条目" % pid}, 400)
    key = "removeTags" if remove else "addTags"
    libp = self.lib.path
    planned: list[tuple[str, dict]] = []
    found = 0
    for iid in ids:
        m = load_item(libp, iid)
        if not m:
            continue
        found += 1
        ch, _ns = ew.build_changes(m, {key: [tag]})
        if ch:
            planned.append((iid, ch))
    if not found:
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "人物 %s 名下的 %d 个条目都不在当前库里"
                                          % (pid, len(ids))}, 400)
    if not planned:
        return self.send_json({"status": "success",
                               "data": {"updated": 0, "ids": [], "journal": None,
                                        "tag": tag, "remove": remove,
                                        "message": "这 %d 条已经%s标签「%s」"
                                                   % (found, "没有" if remove else "有了", tag)}})
    r = ew.apply(libp, planned, op="face-tag", journal_dir=self.journal_dir, force=False)
    self._refresh_items(r.get("ids"))
    r["tag"] = tag
    r["remove"] = remove
    return self.send_json({"status": "success", "data": r})


def post_face_setup_runtime(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = self.face_setup.install_runtime(force=bool(b.get("force")))
    if not r.get("ok"):
        return _face_err(self, r, {"busy": 409, "no_cache": 400})
    return self.send_json({"status": "success", "data": r})


def post_face_setup_models(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    pack = str(b.get("pack") or "").strip() or "buffalo_l"
    force = bool(b.get("force"))
    if self.face_setup.cache_dir:
        st = self.face_setup.status()
        packs = (st.get("models") or {}).get("packs") or sorted(DEFAULT_PACKS)
        if pack not in packs:
            return self.send_json({"status": "error", "code": "bad_request",
                                   "message": "未知模型包：%s（可用：%s）"
                                              % (pack, "、".join(packs))}, 400)
    if not force and self.face_setup.models_ready(pack):
        return self.send_json({"status": "success",
                               "data": {"ok": True, "skipped": True, "pack": pack}})
    r = self.face_setup.install_models(pack)
    if not r.get("ok"):
        return _face_err(self, r, {"busy": 409, "no_cache": 400})
    return self.send_json({"status": "success", "data": r})


# ---------- 库级快照与回滚 ----------

def post_snapshot_create(self, **params):
    b = self._read_json()
    try:
        man = self.backup.create(self.lib.path, str(b.get("label") or ""))
    except eb.BackupError as e:
        return _backup_err(self, e)
    return self.send_json({"status": "success", "data": man})


def post_snapshot_restore(self, **params):
    """POST /api/snapshot/restore：把库级文件逐字节还原到某个快照（写库，受 ensure_writable 守卫）。"""
    if not self._guard_write():
        return
    b = self._read_json()
    sid = str(b.get("id") or "")
    try:
        r = self.backup.restore(self.lib.path, sid, safety=b.get("safety", True) is not False)
    except eb.BackupError as e:
        return _backup_err(self, e)
    self._reload()
    return self.send_json({"status": "success", "data": r})


def post_snapshot_delete(self, **params):
    b = self._read_json()
    try:
        r = self.backup.delete(self.lib.path, str(b.get("id") or ""))
    except eb.BackupError as e:
        return _backup_err(self, e)
    return self.send_json({"status": "success", "data": r})


# ---------- 监视文件夹 ----------

def post_watch_dirs(self, **params):
    b = self._read_json()
    d = str(b.get("dir") or "").strip()
    if not d:
        return self.send_json({"status": "error", "code": "bad_dir",
                               "message": "目录不能为空"}, 400)
    p = Path(d)
    if not p.is_absolute():
        return self.send_json({"status": "error", "code": "bad_dir",
                               "message": "需要绝对路径：%s" % d}, 400)
    if b.get("remove"):
        return self.send_json({"status": "success", "data": self.watch.store.remove_dir(d)})
    if not p.is_dir():
        return self.send_json({"status": "error", "code": "bad_dir",
                               "message": "目录不存在或不是目录：%s" % d}, 400)
    try:
        rp = p.resolve()
        root = self.lib.path.resolve()
        inside = rp == root or root in rp.parents
    except OSError:
        inside = False
    if inside:
        return self.send_json({"status": "error", "code": "bad_dir",
                               "message": "监视目录不能是当前库自身或其子目录：%s" % d}, 400)
    return self.send_json({"status": "success", "data": self.watch.store.add_dir(d)})


def post_watch_toggle(self, **params):
    b = self._read_json()
    v = b.get("enabled")
    if v is None:
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "缺少 enabled"}, 400)
    if isinstance(v, str):
        v = v.strip().lower() in ("1", "true", "yes", "on")
    else:
        v = bool(v)
    return self.send_json({"status": "success",
                           "data": self.watch.store.set_enabled(v)})


# ---------- 库外文件操作通道 ----------

def post_fs_ops(self, **params):
    """POST /api/fs-ops：复制 / 移出库 / 隔离删除 / 隔离区恢复。"""
    if not self._guard_write():
        return
    b = self._read_json()
    op = str(b.get("op") or "").strip()
    ids = b.get("ids") or []
    try:
        if op == "copy":
            r = fs.export_copy(self.lib.path, ids, b.get("dest"))
        elif op == "move":
            r = fs.move_out(self.lib.path, ids, b.get("dest"))
        elif op == "quarantine":
            r = fs.quarantine_delete(self.lib.path, ids, b.get("quarantineRoot"))
        elif op == "restore":
            r = fs.restore_from_quarantine(b.get("quarantineRoot"), ids or None)
        else:
            self.send_json({"status": "error", "code": "bad_op",
                            "message": "op 必须是 copy / move / quarantine / restore"}, 400)
            return
    except fs.FsOpsError as e:
        self.send_json({"status": "error", "code": e.code, "message": e.message}, 400)
        return
    if op in ("move", "quarantine", "restore"):
        self._reload()
    return self.send_json({"status": "success", "data": r})


# ---------- 已存筛选 ----------

def post_savedfilter_create(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.savedfilter_create(self.lib.path, b.get("name", ""), b.get("rule") or {},
                              journal_dir=self.journal_dir, force=False)
    return self.send_json({"status": "success", "data": r})


def post_savedfilter_update(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.savedfilter_update(self.lib.path, b.get("id", ""), b.get("patch") or {},
                              journal_dir=self.journal_dir, force=False)
    return self.send_json({"status": "success", "data": r})


def post_savedfilter_delete(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.savedfilter_delete(self.lib.path, b.get("id", ""),
                              journal_dir=self.journal_dir, force=False)
    return self.send_json({"status": "success", "data": r})


# ---------- 标签分组（刷新库级元数据缓存）----------

def post_taggroup_create(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.taggroup_create(self.lib.path, b.get("name", ""), b.get("tags") or [],
                           b.get("color"), b.get("description"),
                           journal_dir=self.journal_dir, force=False)
    self._reload_meta()
    return self.send_json({"status": "success", "data": r})


def post_taggroup_update(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.taggroup_update(self.lib.path, b.get("id", ""), b.get("patch") or {},
                           journal_dir=self.journal_dir, force=False)
    self._reload_meta()
    return self.send_json({"status": "success", "data": r})


def post_taggroup_delete(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    r = eo.taggroup_delete(self.lib.path, b.get("id", ""),
                           journal_dir=self.journal_dir, force=False)
    self._reload_meta()
    return self.send_json({"status": "success", "data": r})


# ---------- 缺失重定位 / 优雅退出 / 打包导出 / 缓存裁剪 / 通用动作 ----------

def post_missing_relink(self, **params):
    if not self._guard_write():
        return
    b = self._read_json()
    try:
        r = em.relink(self.lib.path, b.get("id", ""), b.get("path", ""),
                      journal_dir=self.journal_dir, force=False)
    except em.MissingError as e:
        self.send_json({"status": "error", "code": e.code, "message": e.message}, 400)
        return
    self._refresh_items(r.get("ids"))
    return self.send_json({"status": "success", "data": r})


def post_shutdown(self, **params):
    self.send_json({"status": "success", "data": {"stopping": True}})
    srv = getattr(self, "server", None)
    if srv is not None:
        def _stop():
            time.sleep(0.3)
            srv.shutdown()
        threading.Thread(target=_stop, daemon=True).start()


def post_pack_export(self, **params):
    b = self._read_json()
    ids = b.get("ids")
    if ids is not None and not isinstance(ids, list):
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "ids 必须是数组（省略 = 整库）"}, 400)
    if ids:
        ids = [str(x) for x in ids]
        if len(ids) > ep.EXPORT_DEFAULT_LIMIT:
            return self.send_json({"status": "error", "code": "bad_request",
                                   "message": "一次最多导出 %d 条"
                                              % ep.EXPORT_DEFAULT_LIMIT}, 400)
    else:
        ids = None
    ctx = self.ctx
    stem = _safe_file_stem(str(b.get("name") or "").strip() or ctx.lib.name)
    out_dir = Path(ctx.pack_export_dir)
    out = out_dir / ("%s-%s.eaglepack" % (stem, time.strftime("%Y%m%d-%H%M%S")))
    try:
        r = ep.make_pack(ctx.lib, out, ids=ids, thumbs=not bool(b.get("noThumbs")),
                         lock=self.library_read_lock)
    except ValueError as e:
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": str(e)}, 400)
    return self.send_json({"status": "success", "data": r})


def post_cache_prune(self, **params):
    ctx = self.ctx
    b = self._read_json()
    try:
        cap = b.get("maxMb")
        d = ctx.thumbs.prune(max_bytes=(int(cap) * 1024 * 1024) if cap is not None else None,
                             min_age=float(b.get("keepSec") or 60))
    except Exception as e:
        return self.send_error_json(500, str(e))
    return self.send_json({"status": "success", "data": d})


def post_action(self, **params):
    """POST /api/action：通用动作入口（按注册表执行，写 action 默认 dryRun=true）。"""
    ctx = self.ctx
    b = self._read_json()
    name = b.get("action")
    if not isinstance(name, str) or not name.strip():
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "action 必须是 action 名的字符串（见 GET /api/actions）"}, 400)
    name = name.strip()
    try:
        a = ear.get_action(name)
    except KeyError as e:
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": str(e).strip("'")}, 400)
    args = b.get("params")
    if args is None:
        args = {}
    if not isinstance(args, dict):
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "params 必须是对象"}, 400)
    if a["needs_write"]:
        dry = b.get("dryRun")
        dry = True if dry is None else bool(dry)
    else:
        dry = False
    if not dry and not self._guard_write():
        return
    args = dict(args)
    if "journal_dir" in a["params"] and not args.get("journal_dir"):
        args["journal_dir"] = ctx.journal_dir
    try:
        r = eae.run_action(name, ctx.lib.path, params=args, dry_run=dry)
    except ValueError as e:
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": str(e)}, 400)
    if not dry and a["needs_write"]:
        if a.get("category") in ("folder", "smartfolder", "taggroup"):
            ctx.reload_meta()
        else:
            ctx.reload()
    data = dict(r) if isinstance(r, dict) else {"result": r}
    data["action"] = name
    data["dry_run"] = dry
    return self.send_json({"status": "success", "data": data})


def post_dup_merge(self, **params):
    """POST /api/dup/merge：条目级重复合并（dryRun 默认 true，走 eagle_action_engine）。"""
    ctx = self.ctx
    b = self._read_json()
    if not isinstance(b, dict):
        b = {}
    args = {k: b[k] for k in ("keep", "ids", "journal_dir") if k in b}
    if not args.get("journal_dir"):
        args["journal_dir"] = ctx.journal_dir
    dry = b.get("dryRun")
    dry = True if dry is None else bool(dry)
    if not dry and not self._guard_write():
        return
    try:
        r = eae.run_action("dup.merge", ctx.lib.path, params=args, dry_run=dry)
    except ValueError as e:
        return self.send_error_json(400, str(e), "bad_request")
    if not dry:
        ctx.reload()
    data = dict(r) if isinstance(r, dict) else {"result": r}
    data["action"] = "dup.merge"
    data["dry_run"] = dry
    self.send_json({"status": "success", "data": data})


def post_semantic_search(self, **params):
    """POST /api/semantic/search：自然语言查询 → 按相似度排序的条目行。"""
    ctx = self.ctx
    b = self._read_json()
    if not isinstance(b, dict):
        b = {}
    q = str(b.get("q") or b.get("query") or "").strip()
    if not q:
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "q 不能为空"}, code=400)
    try:
        limit = int(b.get("limit") or es.SEARCH_LIMIT_DEFAULT)
    except (TypeError, ValueError):
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "limit 必须是整数"}, code=400)
    limit = max(1, min(limit, es.SEARCH_LIMIT_MAX))
    sem = ctx.semantic_for_lib()
    if sem is None:
        return self.send_json({"status": "error", "code": "no_cache",
                               "message": "语义检索未启用（--no-semantic）"}, code=503)
    res = sem.search(q, limit)
    if not res.get("ok"):
        return self.send_json({"status": "error",
                               "code": res.get("code") or "search_failed",
                               "message": res.get("message") or "语义查询失败"}, code=503)
    rows = []
    with self.library_read_lock():
        lib = ctx.lib
        items_map = lib.items
        for h in res.get("hits") or []:
            m = items_map.get(h.get("id"))
            if m is None:
                continue
            row = lib.brief(m)
            row["score"] = round(float(h.get("score") or 0.0), 4)
            rows.append(row)
    self.send_json({"status": "success", "data": {
        "items": rows, "total": len(rows), "q": q[:es.TEXT_MAX],
        "backend": res.get("backend"), "ms": res.get("ms")}})


def post_semantic_build(self, **params):
    """POST /api/semantic/build：后台建 / 增量更新语义索引。"""
    ctx = self.ctx
    b = self._read_json()
    if not isinstance(b, dict):
        b = {}
    try:
        limit = max(0, int(b.get("limit") or 0))
    except (TypeError, ValueError):
        return self.send_json({"status": "error", "code": "bad_request",
                               "message": "limit 必须是整数"}, code=400)
    sem = ctx.semantic_for_lib()
    if sem is None:
        return self.send_json({"status": "error", "code": "no_cache",
                               "message": "语义检索未启用（--no-semantic）"}, code=503)
    res = sem.build_start(limit=limit, force=bool(b.get("force")), fake=bool(b.get("fake")))
    if not res.get("ok"):
        code = res.get("code") or "build_failed"
        return self.send_json({"status": "error", "code": code,
                               "message": res.get("message") or "建索引失败"},
                              code=409 if code == "busy" else 503)
    self.send_json({"status": "success", "data": {
        "building": True, "pid": res.get("pid"), "fake": bool(res.get("fake")),
        "limit": limit, "progress": res.get("progress")}})
