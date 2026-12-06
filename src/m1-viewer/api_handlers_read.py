#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""只读路由 handler（全部 GET 路由）。

通过 `self.ctx`（AppContext）与 `viewer_context` 读取状态和共享读锁，不依赖全局注入。
高耗时端点（/api/items, /api/export.csv, /api/duplicates, /atlas*）标记 lock_free=True，
在内部仅对内存读取/快照阶段取 `self.library_read_lock()`，把 JSON/CSV 编码、哈希扫描与
网络写入全部放在锁外执行。
"""

from __future__ import annotations

from collections import deque
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import time
from types import SimpleNamespace
from urllib.parse import parse_qs, urlparse

HERE = Path(__file__).resolve().parent
if str(HERE.parent) not in sys.path:
    sys.path.insert(0, str(HERE.parent))
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import eagle_conditions as ec  # noqa: E402
import eagle_files as ef  # noqa: E402
import eagle_group as eg  # noqa: E402
import eagle_organize as eo  # noqa: E402
import eagle_phash as eph  # noqa: E402
import eagle_write as ew  # noqa: E402
from eagle_atlas import ATLAS_W, MAX_IDS  # noqa: E402
from eagle_core import ID_RE  # noqa: E402
from eagle_library import rand_window_order  # noqa: E402

import viewer_context as vc  # noqa: E402

PID_RE = re.compile(r"^[A-Za-z0-9_-]{1,40}$")
LIMIT_MAX = 20000
EXPORT_LIMIT_DEFAULT = 200000
EXPORT_LIMIT_MAX = 1000000
IMMUTABLE_CACHE = "public, max-age=31536000, immutable"

_CSV_COLS = (
    "id", "name", "ext", "width", "height", "size", "star",
    "tags", "folders", "url", "annotation", "btime", "mtime",
    "isDeleted", "path", "dir",
)
_CSV_FORMULA_PREFIX = frozenset(("=", "+", "-", "@", "\t", "\r"))


def _qs_one(qs: dict, name: str, default=None):
    v = qs.get(name)
    return v[0] if v and v[0] != "" else default


def _parse_item_query(self, qs: dict, lib):
    sf_cond, sf_notes, err = self._sf_conditions(_qs_one(qs, "sf"), lib=lib)
    if err:
        self.send_error_json(404, err)
        return None
    try:
        conds, notes = self._merged_conditions(sf_cond, _qs_one(qs, "conditions"), sf_notes)
    except (ValueError, json.JSONDecodeError) as e:
        self.send_json({"status": "error", "code": "bad_request",
                        "message": f"conditions 解析失败：{e}"}, code=400)
        return None
    ids_raw = qs["ids"][0] if "ids" in qs else None
    ids = None
    ids_empty = False
    if ids_raw is not None:
        ids = [s.strip() for s in ids_raw.split(",") if s.strip()]
        ids_empty = not ids
    kw = dict(
        folder=_qs_one(qs, "folder"),
        tag=_qs_one(qs, "tag"),
        ext=_qs_one(qs, "ext"),
        q=_qs_one(qs, "q"),
        sort=_qs_one(qs, "sort", "btime_desc"),
        include_deleted=_qs_one(qs, "includeDeleted") == "1",
        deleted_only=_qs_one(qs, "deletedOnly") == "1",
        untagged=_qs_one(qs, "untagged") == "1",
        unfiled=_qs_one(qs, "unfiled") == "1",
        missing=_qs_one(qs, "missing") == "1",
        conditions=conds,
        ids=ids,
    )
    return kw, notes, ids_empty


# ---------- 页面 / 静态资源 / 库信息 ----------

def get_index(self, **params):
    """GET /（及 /index.html、/ui.html 别名）：单页 UI（带内存缓存 + ETag/304）。"""
    self._serve_cached_asset(
        HERE / "index.html",
        "text/html; charset=utf-8",
        extra_headers=(
            ("X-Frame-Options", "DENY"),
            ("X-Content-Type-Options", "nosniff"),
            ("Referrer-Policy", "no-referrer"),
        ),
    )


def get_asset(self, **params):
    """GET /assets/<rel>：静态 .css / .js 资源（带内存缓存 + ETag/304）。"""
    rel = params.get("rel")
    if rel is None:
        rel = urlparse(self.path).path[len("/assets/"):]
    self._serve_asset(rel)


def get_library(self, **params):
    """GET /api/library：库级摘要与索引统计（支持弱 ETag / 304）。"""
    ctx = self.ctx
    lib = ctx.lib
    ws = ctx.write_state()
    etag = f'W/"lib-{lib.rev}-{1 if ws["enabled"] else 0}-{1 if ws["blockedByEagle"] else 0}"'
    if self._check_etag_304(etag):
        return
    self.send_json(
        {"status": "success", "data": {
            "name": lib.name, "path": str(lib.path),
            "applicationVersion": lib.app_version,
            "compatNotes": lib.compat_notes[:5],
            "itemCount": len(lib.order),
            "aliveCount": lib._alive_count,
            "unfiledCount": lib._unfiled_count,
            "untaggedCount": lib._untagged_count,
            "starCounts": list(lib._star_counts),
            "folders": lib.flat_folders(),
            "smartFolders": [{"id": s.get("id"), "name": s.get("name")}
                             for s in lib.smart_folders],
            "tagGroups": lib.tag_groups,
            "tags": [{"name": t, "count": c} for t, c in lib.tags.most_common()],
            "exts": [{"ext": e, "count": c} for e, c in lib.exts.most_common()],
            "tagHistory": lib.tag_history,
            "thumbWidths": list(ctx.allowed_widths),
            "missingCount": lib._missing_alive_count,
            "write": ws,
        }},
        etag=etag,
        cache_control="no-cache",
    )


def get_groups(self, **params):
    """GET /api/groups：分组方式清单。"""
    self.send_json({"status": "success", "data": {
        "groups": [{"key": k, "label": v.get("label", k), "multi": bool(v.get("multi"))}
                   for k, v in eg.GROUP_KEYS.items()]}})


# ---------- 条目列表 / 导出 / 单条目 / 统计 / 媒体 ----------

def get_items(self, **params):
    """GET /api/items：快照读锁取数并序列化（锁外 JSON 编码 + 发送；支持 ETag/304）。"""
    parsed_url = urlparse(self.path)
    qs = parse_qs(parsed_url.query, keep_blank_values=True)
    gkey = _qs_one(qs, "group")
    if gkey and gkey not in eg.GROUP_KEYS:
        self.send_json({"status": "error", "code": "bad_request",
                        "message": f"不认识的分组方式：{gkey}"}, code=400)
        return
    try:
        offset = max(0, int(_qs_one(qs, "offset", "0") or 0))
        limit = max(0, int(_qs_one(qs, "limit", "120") or 120))
        rand_raw = _qs_one(qs, "rand")
        spread = None if rand_raw is None else max(0, min(int(rand_raw), 100))
        seed = int(_qs_one(qs, "seed") or 0)
    except ValueError:
        self.send_json({"status": "error", "code": "bad_request",
                        "message": "offset/limit/rand/seed 必须是整数"}, 400)
        return
    limit = min(limit, LIMIT_MAX)

    etag = None
    with self.library_read_lock():
        lib = self.ctx.lib
        parsed = _parse_item_query(self, qs, lib)
        if parsed is None:
            return
        kw, notes, ids_empty = parsed
        if ids_empty:
            payload = {"items": [], "total": 0, "totalBytes": 0, "sfNotes": notes}
            if gkey:
                payload.update({"groups": [], "group": gkey})
            snap_payload = payload
        elif not gkey:
            if spread is None:
                qhash = hashlib.sha1(parsed_url.query.encode("utf-8")).hexdigest()[:12]
                etag = f'W/"items-{lib.rev}-{qhash}"'
                if self._check_etag_304(etag):
                    return
                rows, total, total_bytes = lib.query_ex(offset=offset, limit=limit, **kw)
            else:
                allrows, total, total_bytes = lib.query_ex(offset=0, limit=10 ** 7, **kw)
                rows = rand_window_order(allrows, spread, seed)[offset:offset + limit]
            briefs = [lib.brief_ro(m) for m in rows]
            snap_payload = {"items": briefs, "total": total,
                            "totalBytes": total_bytes, "sfNotes": notes}
        else:
            allrows, total, total_bytes = lib.query_ex(offset=0, limit=10 ** 7, **kw)
            by_id: dict = {}
            for m in allrows:
                by_id.setdefault(m.get("id"), deque()).append(m)
            flat, meta = [], []
            seen: set[int] = set()
            for g in eg.group_items(allrows, gkey, lib.condition_ctx()):
                gk, glabel = g["key"], g["label"]
                g_count = 0
                for iid in g["ids"]:
                    bucket = by_id.get(iid)
                    if not bucket:
                        continue
                    m = bucket[0]
                    mid = id(m)
                    if mid in seen:
                        continue
                    seen.add(mid)
                    bucket.popleft()
                    g_count += 1
                    flat.append((gk, glabel, m))
                if g_count:
                    meta.append({"key": gk, "label": glabel, "count": g_count})
            items = []
            for gk, glabel, m in flat[offset:offset + limit]:
                b = lib.brief(m)
                b["_group"] = gk
                b["_groupLabel"] = glabel
                items.append(b)
            snap_payload = {"items": items, "total": total, "totalBytes": total_bytes,
                            "groups": meta, "group": gkey, "sfNotes": notes}

    self.send_json(
        {"status": "success", "data": snap_payload},
        etag=etag,
        cache_control=("no-cache" if etag else "no-store"),
    )


def get_export_csv(self, **params):
    """GET /api/export.csv：持读锁快照行与摘要后在锁外构建并发送 CSV。"""
    qs = parse_qs(urlparse(self.path).query, keep_blank_values=True)
    try:
        exp_limit = int(_qs_one(qs, "limit") or EXPORT_LIMIT_DEFAULT)
    except (TypeError, ValueError):
        exp_limit = EXPORT_LIMIT_DEFAULT
    exp_limit = max(1, min(exp_limit, EXPORT_LIMIT_MAX))

    with self.library_read_lock():
        lib = self.ctx.lib
        parsed = _parse_item_query(self, qs, lib)
        if parsed is None:
            return
        kw, _notes, ids_empty = parsed
        if ids_empty:
            briefs = []
        else:
            rows, _total = lib.query(offset=0, limit=exp_limit + 1, **kw)
            if len(rows) > exp_limit:
                self.send_json(
                    {"status": "error", "code": "bad_request",
                     "message": f"导出超过上限 {exp_limit} 行；请收窄筛选或加 ?limit=（最大 {EXPORT_LIMIT_MAX}）"},
                    code=400,
                )
                return
            briefs = [lib.brief_ro(m) for m in rows]

    out = ["\ufeff" + ",".join(_CSV_COLS)]
    for b in briefs:
        cells = []
        for c in _CSV_COLS:
            v = b.get(c)
            if c in ("tags", "folders"):
                v = ";".join(v or ())
            elif c in ("btime", "mtime") and v:
                try:
                    v = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(v / 1000))
                except (TypeError, ValueError, OSError):
                    pass
            s = "" if v is None else str(v)
            if s and s[0] in _CSV_FORMULA_PREFIX:
                s = "'" + s
            if '"' in s or "," in s or "\r" in s or "\n" in s:
                s = '"' + s.replace('"', '""') + '"'
            cells.append(s)
        out.append(",".join(cells))
    body = ("\r\n".join(out) + "\r\n").encode("utf-8")
    self._write_response(
        200,
        (
            ("Content-Type", "text/csv; charset=utf-8"),
            ("Content-Disposition", 'attachment; filename="eagle-export.csv"'),
            ("Content-Length", str(len(body))),
        ),
        body,
    )


def get_item(self, **params):
    """GET /api/item/<id>：单条目完整元数据。"""
    lib = self.ctx.lib
    iid = params.get("id")
    if iid is None:
        iid = urlparse(self.path).path[len("/api/item/"):]
    m = lib.items.get(iid)
    if not m:
        self.send_error_json(404, "条目不存在")
        return
    out = {k: v for k, v in m.items() if not k.startswith("_")}
    out["_hasThumb"] = bool(m.get("_thumb"))
    out["_hasOriginal"] = bool(m.get("_original"))
    _d = m.get("_dir")
    out["_dir"] = str(_d.relative_to(lib.path)) if _d else ""
    self.send_json({"status": "success", "data": out})


def get_stats(self, **params):
    """GET /api/stats：库级诊断统计。"""
    ctx = self.ctx
    data = ctx.lib.summary_stats()
    data["atlas"] = ctx.atlas.stats() if ctx.atlas else None
    data["thumbCache"] = {
        "dir": str(ctx.thumbs.cache_dir) if ctx.thumbs.cache_dir else None,
        "generate": ctx.thumbs.generate,
        "hits": ctx.thumbs.hits,
        "generated": ctx.thumbs.generated,
        "failed": ctx.thumbs.failed,
    }
    self.send_json({"status": "success", "data": data})


def get_media(self, **params):
    """GET /thumb/<id> 与 /file/<id>：缩略图（长缓存）与原文件（支持 Range）。"""
    parsed = urlparse(self.path)
    kind, _, iid = parsed.path[1:].partition("/")
    if not ID_RE.match(iid):
        self.send_error_json(400, "非法 ID")
        return
    ctx = self.ctx
    m = ctx.lib.items.get(iid)
    if not m:
        self.send_error_json(404, "条目不存在")
        return
    if kind == "thumb":
        qs = parse_qs(parsed.query)
        try:
            w = int((qs.get("w") or ["320"])[0])
        except ValueError:
            w = 320
        widths = ctx.allowed_widths
        if w not in widths:
            w = min(widths, key=lambda x: abs(x - w))
        target = ctx.thumbs.get(m, w)
    else:
        target = m.get("_original")
    if target is None:
        self.send_error_json(404, "无该文件")
        return
    self.send_file(Path(target), IMMUTABLE_CACHE if kind == "thumb" else None)


# ---------- 文件夹 / 智能文件夹 / 条件 / 查重 / 回收站 / 标签 / 缺失 / 库浏览 / 缓存 ----------

def get_folders(self, **params):
    lib = self.ctx.lib
    self.send_json({"status": "success", "data": {
        "flat": lib.flat_folders(),
        "tree": lib.folders,
    }})


def get_smartfolders(self, **params):
    self.send_json({"status": "success", "data": {"smartFolders": [
        {"id": s.get("id"), "name": s.get("name"), "icon": s.get("icon", ""),
         "iconColor": s.get("iconColor", ""), "conditions": s.get("conditions", [])}
        for s in self.ctx.lib.smart_folders]}})


def get_condition_fields(self, **params):
    ctx = self.ctx
    self.send_json({"status": "success", "data": {
        "fields": ec.fields_meta(),
        "maxConditions": ctx.max_conditions,
        "maxRules": ctx.max_rules,
        "aliases": dict(ec.PROPERTY_ALIASES)}})


def get_duplicates(self, **params):
    """GET /api/duplicates：快照 lib 后在锁外执行磁盘哈希查重，不阻塞写请求。"""
    qs = parse_qs(urlparse(self.path).query)
    try:
        min_size = max(0, int((qs.get("minSize") or qs.get("min_size") or ["1024"])[0]))
    except ValueError:
        min_size = 1024
    mode = (qs.get("mode") or ["exact"])[0]
    with self.library_read_lock():
        lib = self.ctx.lib
        snap = SimpleNamespace(path=lib.path, items=dict(lib.items))
        phash_dir = self.ctx.phash_cache_dir

    if mode == "similar":
        try:
            threshold = int((qs.get("threshold") or [str(eph.DEFAULT_THRESHOLD)])[0])
        except ValueError:
            threshold = eph.DEFAULT_THRESHOLD
        try:
            data = eph.find_similar(snap.path, threshold=threshold, min_size=min_size,
                                    cache_dir=phash_dir, L=snap)
        except ValueError as e:
            self.send_error_json(400, str(e))
            return
    else:
        data = ef.find_duplicates(snap.path, min_size=min_size, L=snap)
    data["mode"] = mode
    self.send_json({"status": "success", "data": data})


def get_trash(self, **params):
    lib = self.ctx.lib
    self.send_json({"status": "success", "data": {"items": ef.list_trash(lib.path, lib)}})


def get_tags(self, **params):
    lib = self.ctx.lib
    self.send_json({"status": "success", "data": {"tags": eo.library_tags(lib.path, lib)}})


def get_missing(self, **params):
    """GET /api/missing：缺失原文件的条目报告。"""
    lib = self.ctx.lib
    mids = lib._missing_ids
    order_pos = lib._order_pos
    ordered = sorted((i for i in mids if i in order_pos), key=order_pos.__getitem__) if mids else ()
    items = []
    alive = 0
    for iid in ordered:
        m = lib.items.get(iid)
        if m is None or not m.get("ext") or m.get("_original"):
            continue
        d = m.get("_dir")
        if d is None:
            continue
        b = lib.brief(m)
        b["expectPath"] = str(d / f"{m.get('name')}.{m.get('ext')}")
        if not b["isDeleted"]:
            alive += 1
        items.append(b)
    self.send_json({"status": "success", "data": {
        "total": len(items),
        "alive": alive,
        "items": items}})


def get_libraries(self, **params):
    ctx = self.ctx
    lib = ctx.lib
    self.send_json({"status": "success", "data": {
        "current": {"path": str(lib.path), "name": lib.name},
        "hint": str(lib.path.parent),
        "recent": vc.load_recent(ctx.state_dir)}})


def get_fs(self, **params):
    qs = parse_qs(urlparse(self.path).query)
    lib = self.ctx.lib
    target = (qs.get("path") or [""])[0].strip() or str(lib.path.parent)
    if not vc.fs_dir_allowed(lib, Path(target)):
        self.send_error_json(403, "只能浏览当前库目录，或确实含 Eagle 库的目录",
                             "outside_browse_root")
        return
    try:
        data = vc.list_dir(Path(target))
    except FileNotFoundError as e:
        self.send_error_json(404, str(e))
        return
    except PermissionError as e:
        self.send_error_json(403, str(e), "permission_denied")
        return
    except ValueError as e:
        self.send_error_json(400, str(e))
        return
    self.send_json({"status": "success", "data": data})


def get_cache(self, **params):
    ctx = self.ctx
    d = ctx.thumbs.cache_stats()
    d["face"] = ctx.face.cache_stats()
    self.send_json({"status": "success", "data": d})


# ---------- 自省 / 撤销日志 / 语义状态 ----------

def get_capabilities(self, **params):
    import api_routes as _ar
    by_method: dict[str, int] = {}
    for r in _ar.ROUTES:
        by_method[r.method] = by_method.get(r.method, 0) + 1
    actions = None
    try:
        import eagle_actions as _ea
        actions = len(_ea.ACTIONS)
    except Exception:
        pass
    self.send_json({"status": "success", "data": {
        "routes": _ar.routes_meta(),
        "count": len(_ar.ROUTES),
        "counts": {"routes": len(_ar.ROUTES), "actions": actions},
        "byMethod": {m: by_method[m] for m in sorted(by_method)}}})


def get_actions(self, **params):
    try:
        import eagle_actions as ea
    except ImportError:
        return self.send_json({"status": "success", "data": {
            "actions": [], "note": "eagle_actions 模块不存在"}})
    except Exception as e:
        return self.send_json({"status": "success", "data": {
            "actions": [], "note": "eagle_actions 导入失败：%s: %s" % (type(e).__name__, e)}})
    try:
        actions = ea.list_actions()
    except Exception as e:
        return self.send_json({"status": "success", "data": {
            "actions": [], "note": "eagle_actions.list_actions 失败：%s: %s" % (type(e).__name__, e)}})
    self.send_json({"status": "success", "data": {"actions": actions}})


def _journal_info(p: Path, want: str, size: int = 0, mtime: float = 0.0) -> dict:
    info = {"path": str(p), "name": p.name, "size": size,
            "mtime": round(mtime, 3), "state": None, "op": None,
            "library": None, "consumed": False, "mine": False, "error": None}
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
    except Exception as e:
        info["error"] = "%s: %s" % (type(e).__name__, e)
        return info
    if isinstance(data, dict):
        info["state"] = data.get("state")
        info["op"] = data.get("op")
        info["library"] = data.get("library")
        info["consumed"] = bool(data.get("consumed"))
        lib = ew.norm(data.get("library") or "")
        info["mine"] = bool(want) and lib in ("", want)
    return info


def get_journal(self, **params):
    ctx = self.ctx
    jd = Path(ctx.journal_dir) if ctx.journal_dir else None
    want = ew.norm(ctx.lib.path)
    rows = []
    if jd and jd.is_dir():
        entries: list[tuple[float, int, Path]] = []
        try:
            with os.scandir(jd) as it:
                for e in it:
                    if not e.name.endswith(".json"):
                        continue
                    try:
                        st = e.stat()
                    except OSError:
                        continue
                    entries.append((st.st_mtime, st.st_size, Path(e.path)))
        except OSError:
            entries = []
        entries.sort(key=lambda x: x[0], reverse=True)
        rows = [_journal_info(p, want, size=sz, mtime=mt) for mt, sz, p in entries]
    self.send_json({"status": "success", "data": {
        "journalDir": str(jd or ""), "library": str(ctx.lib.path),
        "count": len(rows), "mine": sum(1 for r in rows if r["mine"]), "journals": rows}})


def get_semantic_status(self, **params):
    ctx = self.ctx
    sem = ctx.semantic_for_lib()
    if sem is None:
        return self.send_json({"status": "success", "data": {
            "available": False, "reason": "no_cache",
            "message": "语义检索未启用（--no-semantic 或没有缓存目录）",
            "backend": None, "count": 0, "cacheDir": "", "modelsDir": "", "dim": 0,
            "items": {"total": 0, "indexed": 0, "missing": 0, "stale": 0},
            "building": False, "progress": {"building": False, "phase": "idle"}}})
    with self.library_read_lock():
        items = dict(ctx.lib.items)
        order = list(ctx.lib.order)
    self.send_json({"status": "success", "data": sem.status(items, order)})


# ---------- 人脸（库外派生索引；只读）----------

def get_face_status(self, **params):
    self.send_json({"status": "success", "data": self.ctx.face.status()})


def get_face_people(self, **params):
    face = self.ctx.face
    qs = parse_qs(urlparse(self.path).query)
    pid = (qs.get("person") or [""])[0]
    if pid:
        if not PID_RE.match(pid):
            self.send_error_json(400, "非法人物 id")
            return
        self.send_json({"status": "success", "data": {
            "person": pid, "faces": face.person_faces(pid)}})
        return
    sort = (qs.get("sort") or ["count"])[0]
    self.send_json({"status": "success", "data": {
        "people": face.people(sort="name" if sort == "name" else "count"),
        "available": bool(face.available().get("ok"))}})


def get_face_item(self, **params):
    iid = str(params.get("id") or "")
    if not ID_RE.match(iid):
        self.send_error_json(400, "非法 ID")
        return
    self.send_json({"status": "success", "data": {
        "id": iid, "faces": self.ctx.face.item_faces(iid)}})


def get_face_crop(self, **params):
    pid = str(params.get("person") or "")
    if not PID_RE.match(pid):
        self.send_error_json(400, "非法人物 id")
        return
    p = self.ctx.face.crop_path(pid)
    if not p:
        self.send_error_json(404, "该人物还没有封面")
        return
    self.send_file(Path(p))


def get_face_setup_status(self, **params):
    self.send_json({"status": "success", "data": self.ctx.face_setup.status()})


# ---------- 图集（图片墙批量取图）----------

def _atlas_args(raw_path: str, lib):
    qs = parse_qs(urlparse(raw_path).query)
    try:
        w = int((qs.get("w") or ["96"])[0])
    except ValueError:
        w = 96
    if w not in ATLAS_W:
        w = min(ATLAS_W, key=lambda x: abs(x - w))
    seen, ids = set(), []
    items = lib.items
    for raw in (qs.get("ids") or [""])[0].split(","):
        iid = raw.strip()
        if not iid or iid in seen or not ID_RE.match(iid) or iid not in items:
            continue
        seen.add(iid)
        ids.append(iid)
        if len(ids) >= MAX_IDS:
            break
    return w, ids


def _atlas_send(self, which: str):
    ctx = self.ctx
    store = ctx.atlas
    with self.library_read_lock():
        lib = ctx.lib
        w, ids = _atlas_args(self.path, lib)
        if not ids:
            self.send_error_json(404, "无可用条目")
            return
        img, man = store.paths(w, ids) if store else (None, None)
        target = img if which == "webp" else man
        cached_hit = bool(target and target.is_file())
        job_items = None if (cached_hit or not store or not store.cache_dir) else [
            (i, lib.items[i]) for i in ids if i in lib.items
        ]
    if cached_hit:
        self.send_file(target, IMMUTABLE_CACHE)
        return
    if not store or not store.cache_dir:
        self.send_json({"status": "disabled", "code": "disabled",
                        "message": "本服务未启用图集（缩略图缓存已关闭）"})
        return
    if job_items:
        store.enqueue(w, ids, job_items, urgent=True)
    if which == "json":
        self.send_json({"status": "building", "code": "building",
                        "message": "图集生成中，请先按单张路径显示"})
        return
    self.send_json({"status": "error", "code": "building",
                    "message": "图集生成中，请先按单张路径显示"}, 503)


def get_atlas_webp(self, **params):
    """GET /atlas：图片墙图集 WebP。"""
    _atlas_send(self, "webp")


def get_atlas_json(self, **params):
    """GET /atlas.json：图集几何清单。"""
    _atlas_send(self, "json")


# ---------- 库级快照 / 监视文件夹 / 已存筛选 ----------

def get_snapshot_list(self, **params):
    ctx = self.ctx
    snaps = ctx.backup.list(ctx.lib.path)
    self.send_json({"status": "success", "data": {
        "snapshots": snaps,
        "status": ctx.backup.status(ctx.lib.path, snaps=snaps)}})


def get_watch_status(self, **params):
    self.send_json({"status": "success", "data": self.ctx.watch.status()})


def get_savedfilters(self, **params):
    self.send_json({"status": "success", "data": {
        "items": eo.list_saved_filters(self.ctx.lib.path)}})
