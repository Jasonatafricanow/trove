#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""viewer_context —— M1 HTTP 服务的状态容器、库读写锁与路径守卫。

把原来挂在 Handler 类属性与 `api_routes.bind(globals())` 上的隐式全局状态，
收口到显式的 `AppContext` 实例中（挂载于 `server.ctx`），同时保留向后兼容的
属性访问与锁函数，彻底消除模块间魔法命名注入。
"""

from __future__ import annotations

import contextlib
import json
import os
from pathlib import Path
import sys
import threading
import time

HERE = Path(__file__).resolve().parent
if str(HERE.parent) not in sys.path:
    sys.path.insert(0, str(HERE.parent))

import eagle_conditions as ec  # noqa: E402
import eagle_files as ef  # noqa: E402
import eagle_write as ew  # noqa: E402
from eagle_atlas import AtlasStore  # noqa: E402
from eagle_backup import BackupStore  # noqa: E402
from eagle_core import Library, ThumbProvider, atomic_write_json, jload, now_ms  # noqa: E402
from eagle_face import FaceIndex, library_key  # noqa: E402
from eagle_face_setup import FaceSetup  # noqa: E402
from eagle_platform import IS_APPLE, IS_WINDOWS, norm_path, reveal_in_file_manager  # noqa: E402
from eagle_semantic import SemanticIndex  # noqa: E402
from eagle_watch import WatchStore, Watcher  # noqa: E402

ALLOWED_WIDTHS = (160, 320, 640, 1280, 2560)
RECENT_LIMIT = 8
MAX_CONDITIONS = ec.MAX_CONDITIONS
MAX_RULES = ec.MAX_RULES
_MAC_BUNDLE_EXTS = (
    ".app", ".photoslibrary", ".fcpbundle", ".framework",
    ".bundle", ".xcodeproj", ".xcworkspace",
)


def _in_app_bundle() -> bool:
    """是不是跑在打包好的应用里（macOS .app 的 Contents/Resources/app）。"""
    parts = HERE.resolve().parts
    return "Contents" in parts and any(p.endswith(".app") for p in parts)


def _user_state_root() -> Path:
    """用户级状态根目录（三平台标准库：Application Support / LOCALAPPDATA / XDG）。"""
    if os.name == "nt":
        base = os.environ.get("LOCALAPPDATA") or os.environ.get("APPDATA")
        return (Path(base) if base else Path.home() / "AppData" / "Local") / "Trove"
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support" / "Trove"
    base = os.environ.get("XDG_STATE_HOME")
    return (Path(base) if base else Path.home() / ".local" / "state") / "trove"


STATE_DIR = _user_state_root() if _in_app_bundle() else HERE.parent.parent / "work"


def _default_library_file() -> Path:
    for cand in (HERE.parent / "electron-shell" / "library.txt",
                 HERE.parent / "app" / "library.txt"):
        if cand.parent.is_dir():
            return cand
    return HERE.parent / "app" / "library.txt"


def _looks_like_library(p: Path) -> bool:
    return (p / "metadata.json").is_file() and (p / "images").is_dir()


def _recent_file(state_dir: Path | None = None) -> Path:
    return (state_dir or STATE_DIR) / "recent-libraries.json"


def load_recent(state_dir: Path | None = None) -> list[dict]:
    try:
        data = jload(_recent_file(state_dir))
        return [d for d in (data.get("libraries") or [])
                if isinstance(d, dict) and d.get("path")]
    except Exception:
        return []


def remember_library(path: Path, state_dir: Path | None = None) -> list[dict]:
    key = str(path)
    items = [d for d in load_recent(state_dir) if d.get("path") != key]
    items.insert(0, {"path": key, "name": path.stem, "time": now_ms()})
    items = items[:RECENT_LIMIT]
    rf = _recent_file(state_dir)
    try:
        rf.parent.mkdir(parents=True, exist_ok=True)
        atomic_write_json({"libraries": items}, rf)
    except Exception as e:
        print(f"[m1] 写最近库列表失败：{e}", file=sys.stderr)
    return items


def list_dir(target: Path) -> dict:
    """「打开库」对话框用的极简目录浏览：只列子目录，绝不返回文件内容。"""
    target = target.expanduser()
    if not target.is_absolute():
        raise ValueError(f"需要绝对路径：{target}")
    if not target.is_dir():
        raise FileNotFoundError(f"目录不存在：{target}")
    dirs: list[dict] = []
    libs: list[dict] = []
    entries = sorted(target.iterdir(), key=lambda x: x.name.lower())
    for e in entries:
        if e.name.startswith("."):
            continue
        try:
            if not e.is_dir():
                continue
        except OSError:
            continue
        low = e.name.lower()
        if low.endswith(".library"):
            libs.append({"name": e.name, "path": str(e), "valid": _looks_like_library(e)})
        elif IS_APPLE and low.endswith(_MAC_BUNDLE_EXTS):
            continue
        else:
            dirs.append({"name": e.name, "path": str(e)})
    return {"path": str(target),
            "parent": str(target.parent) if target.parent != target else "",
            "libraries": libs, "dirs": dirs}


def parse_conditions(raw):
    """把前端 / URL 传来的 conditions 解析并校验成条件树。空值 → None。"""
    if raw is None or raw == "" or raw == []:
        return None
    if isinstance(raw, str):
        raw = json.loads(raw)
    if isinstance(raw, dict):
        raw = raw.get("conditions", raw)
    if not raw:
        return None
    if not isinstance(raw, list):
        raise ValueError("conditions 必须是条件数组")
    ok, err = ec.validate_conditions(raw)
    if not ok:
        raise ValueError(f"条件不合法：{err}")
    return raw


def condition_notes(conditions) -> list[str]:
    if not conditions:
        return []
    return [f"{p} 在本库里没有数据，这条条件不会命中"
            for p in ec.unsupported_properties(conditions)]


def reveal_in_explorer(path: str) -> tuple[bool, str]:
    return reveal_in_file_manager(path)


def _norm_path(p) -> str:
    return norm_path(p)


def _is_under_root(target: str, root: str) -> bool:
    if not target or not root:
        return False
    if target == root:
        return True
    sep = "" if root.endswith("/") else "/"
    return target.startswith(root + sep)


def path_in_library(lib: Library, target) -> bool:
    return _is_under_root(_norm_path(target), _norm_path(lib.path))


def fs_dir_allowed(lib: Library, target: Path) -> bool:
    """允许当前库、父目录、用户主目录 (~)、macOS 外置卷 (/Volumes)、/、或含有效 .library 的目录。"""
    if path_in_library(lib, target):
        return True
    t = _norm_path(target)
    if not t:
        return False
    if t == _norm_path(lib.path.parent):
        return True
    if _is_under_root(t, _norm_path(Path.home())):
        return True
    if not IS_WINDOWS and t == "/":
        return True
    if IS_APPLE and _is_under_root(t, _norm_path("/Volumes")):
        return True
    try:
        expanded = Path(os.path.expanduser(str(target)))
        with os.scandir(expanded) as it:
            return any(e.name.lower().endswith(".library") and e.is_dir() and _looks_like_library(Path(e.path))
                       for e in it)
    except OSError:
        return False


REVEAL_EXTRA_ROOTS: list[Path] = []


def reveal_target_allowed(lib: Library, target: str) -> bool:
    """reveal 允许定位的路径：库内、条目登记过的原文件、或白名单导出目录。"""
    if path_in_library(lib, target):
        return True
    want = _norm_path(target)
    for root in REVEAL_EXTRA_ROOTS:
        r = _norm_path(root)
        if want == r or want.startswith(r + os.sep):
            return True
    target_nc = os.path.normcase(str(target))
    lib_prefix = _norm_path(lib.path) + os.sep
    for m in lib.items.values():
        o = m.get("_original")
        if not o:
            continue
        o_nc = os.path.normcase(str(o))
        if o_nc == target_nc:
            return True
        if not o_nc.startswith(lib_prefix) and _norm_path(o) == want:
            return True
    return False


# ---------- 库锁（读共享 / 写独占）----------

class _LibraryLock:
    """每库一把：写独占（同线程可重入）、读共享。"""

    def __init__(self) -> None:
        self._cond = threading.Condition()
        self._readers = 0
        self._own_reads: dict[int, int] = {}
        self._writer: int | None = None
        self._write_depth = 0
        self._waiting_writers = 0

    def acquire_write(self) -> None:
        me = threading.get_ident()
        with self._cond:
            if self._writer == me:
                self._write_depth += 1
                return
            self._waiting_writers += 1
            try:
                while self._writer is not None or self._readers > self._own_reads.get(me, 0):
                    self._cond.wait()
            finally:
                self._waiting_writers -= 1
            self._writer = me
            self._write_depth = 1

    def release_write(self) -> None:
        me = threading.get_ident()
        with self._cond:
            if self._writer != me:
                return
            self._write_depth -= 1
            if self._write_depth <= 0:
                self._writer = None
                self._write_depth = 0
                self._cond.notify_all()

    def acquire_read(self) -> None:
        me = threading.get_ident()
        with self._cond:
            while ((self._writer is not None and self._writer != me)
                   or (self._waiting_writers and not self._own_reads.get(me))):
                self._cond.wait()
            self._readers += 1
            self._own_reads[me] = self._own_reads.get(me, 0) + 1

    def release_read(self) -> None:
        me = threading.get_ident()
        with self._cond:
            self._readers -= 1
            n = self._own_reads.get(me, 0) - 1
            if n > 0:
                self._own_reads[me] = n
            else:
                self._own_reads.pop(me, None)
            if self._readers <= 0:
                self._readers = 0
                self._cond.notify_all()

    @contextlib.contextmanager
    def read(self):
        self.acquire_read()
        try:
            yield self
        finally:
            self.release_read()

    def __enter__(self):
        self.acquire_write()
        return self

    def __exit__(self, *exc):
        self.release_write()
        return False


_WRITE_LOCKS: dict[str, _LibraryLock] = {}
_WRITE_LOCKS_GUARD = threading.Lock()


def library_write_lock(lib_path) -> _LibraryLock:
    key = ew.norm(lib_path)
    with _WRITE_LOCKS_GUARD:
        lk = _WRITE_LOCKS.get(key)
        if lk is None:
            lk = _WRITE_LOCKS[key] = _LibraryLock()
        return lk


# ---------- 服务运行上下文（单实例挂载于 server.ctx）----------

class AppContext:
    """M1 HTTP 服务显式状态容器：取代全局 Handler 类属性散落注入。"""

    WRITE_STATE_TTL = 1.0

    def __init__(self) -> None:
        self.here = HERE
        self.allowed_widths = ALLOWED_WIDTHS
        self.max_conditions = MAX_CONDITIONS
        self.max_rules = MAX_RULES
        self.lib: Library | None = None
        self.thumbs: ThumbProvider = ThumbProvider(None, generate=False)
        self.atlas: AtlasStore | None = None
        self.face: FaceIndex = FaceIndex(None)
        self.face_setup: FaceSetup = FaceSetup(None)
        self.semantic: SemanticIndex = SemanticIndex(None)
        self.semantic_root: Path | None = None
        self.backup: BackupStore = BackupStore(None)
        self.watch: Watcher = Watcher(WatchStore(None), import_fn=None)
        self.journal_dir: Path | None = None
        self.index_cache_dir: Path | None = None
        self.pack_export_dir: Path | None = None
        self.phash_cache_dir: Path | None = None
        self.collect_rules_file: Path | None = None
        self.library_file: Path | None = None
        self.state_dir: Path = STATE_DIR
        self.write_enabled: bool = True
        self.quiet: bool = True
        self.allowed_hosts: set[str] | None = {"127.0.0.1", "localhost", "::1", "[::1]"}
        self._switch_lock = threading.RLock()
        self._write_state_lock = threading.Lock()
        self._write_state_cache: tuple = (0.0, "", False, None)

    def bind_face(self, face_base, lib_path) -> FaceIndex:
        base = Path(face_base) if face_base else None
        self.face = FaceIndex(
            base / "libs" / library_key(str(lib_path)) if base else None,
            base_dir=base,
            library=str(lib_path) if base else None,
        )
        self.face_setup = FaceSetup(base)
        return self.face

    def bind_semantic(self, root, lib_path) -> SemanticIndex:
        base = Path(root) if root else None
        cache = base / library_key(str(lib_path)) if base else None
        return SemanticIndex(cache, base_dir=base, library=str(lib_path) if base else None)

    def semantic_for_lib(self) -> SemanticIndex | None:
        if not self.semantic_root or self.lib is None:
            return None
        root = Path(self.semantic_root)
        cache = root / library_key(self.lib.path)
        cur = self.semantic
        if cur is None or getattr(cur, "cache_dir", None) != cache:
            cur = self.bind_semantic(root, self.lib.path)
            self.semantic = cur
        return cur

    def sync_derived(self) -> None:
        face = self.face
        base = face.base_dir if face is not None else None
        if base is None:
            self.lib.derived = None
            return
        lib_path = str(self.lib.path)
        if face is None or face.library != lib_path:
            face = self.bind_face(base, lib_path)
        self.lib.derived = face
        self.lib.refresh_derived()

    def reload(self) -> None:
        with self._switch_lock:
            self.lib = Library(self.lib.path, index_cache_dir=self.index_cache_dir)
            self.sync_derived()

    def refresh_items(self, ids) -> None:
        lib = self.lib
        for _iid in (ids or []):
            if not _iid:
                continue
            if not lib.apply_meta(_iid, reindex=False):
                self.reload()
                return
        lib.load_meta()
        lib.index()

    def reload_meta(self) -> None:
        with self._switch_lock:
            self.lib = self.lib.reload_meta_only()
            self.sync_derived()

    def refresh_derived_locked(self) -> None:
        """在写锁保护下重注入库外派生字段，防止扫码/改名后台回调撞上并发读/写。"""
        lib = self.lib
        if lib is None:
            return
        with library_write_lock(lib.path):
            lib.refresh_derived()

    def write_state(self) -> dict:
        now = time.time()
        lib = self.lib
        lib_key = ew.norm(lib.path) if lib is not None else ""
        enabled = bool(self.write_enabled)
        with self._write_state_lock:
            ts, c_lib, c_en, cached = self._write_state_cache
            if (cached is not None and c_lib == lib_key and c_en == enabled
                    and (now - ts) < self.WRITE_STATE_TTL):
                return cached
        opened = ew.eagle_open_library()
        blocked = bool(opened and ew.norm(opened) == lib_key)
        d = {
            "enabled": enabled,
            "blockedByEagle": blocked,
            "eagleLibrary": opened,
            "journalDir": str(self.journal_dir or ""),
        }
        with self._write_state_lock:
            self._write_state_cache = (time.time(), lib_key, enabled, d)
        return d

    def remember_library_file(self, target: Path) -> None:
        f = self.library_file
        if not f:
            return
        try:
            Path(f).parent.mkdir(parents=True, exist_ok=True)
            tmp = Path(str(f) + ".tmp")
            tmp.write_text(str(target) + "\n", encoding="utf-8")
            os.replace(tmp, f)
        except Exception as e:
            print(f"[m1] 写 {f} 失败：{e}", file=sys.stderr)

    def watch_import(self, paths: list) -> dict:
        if not self.write_enabled:
            return {
                "imported": 0,
                "skipped": [{"path": p, "reason": "服务以只读模式启动（--read-only）"}
                            for p in paths],
            }
        lib = self.lib
        with library_write_lock(lib.path):
            r = ef.import_files(
                lib.path, list(paths),
                journal_dir=self.journal_dir,
                force=False, move=False, L=lib,
            )
            self.refresh_items(r.get("ids"))
        return r
