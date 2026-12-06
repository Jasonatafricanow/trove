#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
M1 只读浏览器 —— 直接打开 Eagle 的 .library，浏览 / 搜索 / 预览。

只读承诺
    * 库目录（.library）**只被读**：Eagle 自己的缩略图直接复用，从不写入库。
    * 缺失缩略图或需要更大尺寸时，生成的图写到**库外**的缓存目录
      （默认 `<--state-dir>/thumbcache`，开发态 --state-dir 就是 <项目>/work，
      可用 --no-generate 彻底关闭）。
    * 状态与派生数据同样只写库外，且打包态落在**用户目录**（见 _in_app_bundle）。
    * 默认只绑 127.0.0.1；条目 ID 必须命中内存索引，杜绝路径穿越。

用法
    python server.py "/path/to/xxx.library" [--port 8770] [--state-dir DIR] [--no-generate]

接口与路由真源
    路由真源是 api_routes.py 的 ROUTES（method / path / handler / needs_write /
    allow_dry_run / lock_free / doc / params）；运行期状态与路径安全边界集中在
    viewer_context.py 的 AppContext 与辅助函数。
"""

from __future__ import annotations

import argparse
import json
import mimetypes
import os
import signal
import socket
import stat
import sys
import threading
import time
import urllib.error
import urllib.request
import webbrowser
from http.server import BaseHTTPRequestHandler
from http.server import ThreadingHTTPServer as _ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse, unquote

HERE = Path(__file__).resolve().parent
if str(HERE.parent) not in sys.path:
    sys.path.insert(0, str(HERE.parent))
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import api_routes  # noqa: E402
import eagle_write as ew  # noqa: E402
import viewer_context as vc  # noqa: E402
from eagle_platform import IS_WINDOWS  # noqa: E402
from eagle_atlas import AtlasStore, warm_atlas_order  # noqa: E402
from eagle_core import Library, ThumbProvider, sniff_mime  # noqa: E402
from eagle_face import FaceIndex  # noqa: E402
from eagle_semantic import SemanticIndex  # noqa: E402
from eagle_backup import BackupStore  # noqa: E402
from eagle_watch import WatchStore, Watcher  # noqa: E402
from eagle_version import SERVER_ID  # noqa: E402

# ---------- 兼容重导出（单一事实源在 viewer_context.py）----------
STATE_DIR = vc.STATE_DIR
ALLOWED_WIDTHS = vc.ALLOWED_WIDTHS
RECENT_LIMIT = vc.RECENT_LIMIT
MAX_CONDITIONS = vc.MAX_CONDITIONS
MAX_RULES = vc.MAX_RULES
_in_app_bundle = vc._in_app_bundle
_user_state_root = vc._user_state_root
_default_library_file = vc._default_library_file
_looks_like_library = vc._looks_like_library
_recent_file = vc._recent_file
load_recent = vc.load_recent
remember_library = vc.remember_library
list_dir = vc.list_dir
parse_conditions = vc.parse_conditions
condition_notes = vc.condition_notes
reveal_in_explorer = vc.reveal_in_explorer
_norm_path = vc._norm_path
_is_under_root = vc._is_under_root
path_in_library = vc.path_in_library
fs_dir_allowed = vc.fs_dir_allowed
REVEAL_EXTRA_ROOTS = vc.REVEAL_EXTRA_ROOTS
reveal_target_allowed = vc.reveal_target_allowed
_LibraryLock = vc._LibraryLock
library_write_lock = vc.library_write_lock
AppContext = vc.AppContext

# 静态资源（m1-viewer/assets/）：仅服务白名单静态类型；路径规范化后必须仍落在该目录内。
ASSET_DIR = HERE / "assets"
_ASSET_ROOT = ASSET_DIR.resolve()
ASSET_TYPES = {
    ".css": "text/css; charset=utf-8",
    ".js": "text/javascript; charset=utf-8",
    ".svg": "image/svg+xml; charset=utf-8",
    ".ico": "image/x-icon",
    ".png": "image/png",
}

_DEFAULT_CTX = vc.AppContext()


def _watch_import(paths: list, ctx: vc.AppContext | None = None) -> dict:
    return (ctx or _DEFAULT_CTX).watch_import(paths)


# ---------- 单实例：端口占用探测 ----------
def _probe_host(host: str) -> str:
    """把绑定地址换成「用来连自己」的地址：0.0.0.0 → 127.0.0.1、:: → ::1。"""
    h = (host or "").strip()
    if h in ("", "0.0.0.0"):
        return "127.0.0.1"
    if h in ("::", "[::]", "0:0:0:0:0:0:0:0"):
        return "::1"
    return h


def port_free(host: str, port: int) -> bool:
    """端口现在是不是真的没人用：独占 bind 一次再立刻放开。"""
    h = _probe_host(host)
    fam = socket.AF_INET6 if ":" in h else socket.AF_INET
    addr = (h, port, 0, 0) if fam == socket.AF_INET6 else (h, port)
    s = socket.socket(fam, socket.SOCK_STREAM)
    try:
        if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
            s.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        elif not IS_WINDOWS:
            # POSIX 上 SO_REUSEADDR 允许跨过上一个实例留下的 TIME_WAIT，同时仍会拒绝正被 LISTEN 占用的端口
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(addr)
        return True
    except OSError:
        return False
    finally:
        s.close()


def probe_local_server(host: str, port: int, timeout: float = 1.0):
    """本机端口上如果已经有 Trove 服务，返回它的 /api/stats；否则 None。"""
    h = _probe_host(host)
    url = "http://%s:%d/api/stats" % (("[%s]" % h) if ":" in h else h, port)
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return json.loads(r.read().decode("utf-8"))
    except Exception:
        return None


# ---------- 优雅退出 ----------
def _install_stop_handlers(srv) -> None:
    """Ctrl+C / SIGTERM 都走优雅关闭：停 accept 循环 → 在途请求收尾 → 关存活连接。"""
    def _bye(signum, _frame):
        print("\n[m1] 收到信号 %s，正在停止…" % signum, file=sys.stderr)
        threading.Thread(target=srv.shutdown, daemon=True).start()
    sigs = [signal.SIGINT, signal.SIGTERM, getattr(signal, "SIGBREAK", None)]
    for sig in sigs:
        if sig is None:
            continue
        try:
            signal.signal(sig, _bye)
        except (ValueError, OSError, AttributeError):
            pass


class ThreadingHTTPServer(_ThreadingHTTPServer):
    """标准库线程服务器 + 显式 AppContext + 优雅关闭。

    keep-alive 下「已在服务中的连接」活在自己的线程里：server.shutdown() 只停 accept
    循环，server_close() 主动断开存活连接以使服务端尽快退出。
    """

    request_queue_size = 128

    def __init__(self, *args, ctx: vc.AppContext | None = None, **kwargs):
        self.ctx: vc.AppContext = ctx if ctx is not None else _DEFAULT_CTX
        super().__init__(*args, **kwargs)
        self._live_conns = set()
        self._live_lock = threading.Lock()

    def server_close(self) -> None:
        with self._live_lock:
            conns = list(self._live_conns)
        for c in conns:
            try:
                c.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                c.close()
            except OSError:
                pass
        super().server_close()


class Handler(BaseHTTPRequestHandler):
    server_version = SERVER_ID
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True
    timeout = 30
    _headers_sent = False

    ERROR_CODES = {400: "bad_request", 403: "forbidden", 404: "not_found", 500: "server_error"}
    EXT_SCHEMES = ("chrome-extension", "moz-extension", "safari-web-extension")
    LOCK_FREE_GET_PREFIXES = ("/assets/", "/thumb/", "/file/")
    LOCK_FREE_POSTS = frozenset(r.path for r in api_routes.ROUTES
                                if r.method == "POST" and r.lock_free)

    _ASSET_CACHE: dict[str, tuple[int, int, bytes, str]] = {}
    _ASSET_CACHE_LOCK = threading.Lock()

    @property
    def ctx(self) -> vc.AppContext:
        srv = getattr(self, "server", None)
        c = getattr(srv, "ctx", None) if srv is not None else None
        return c if c is not None else _DEFAULT_CTX

    # ---- 兼容实例属性（委托给 self.ctx；禁止定义名为 setup 的属性以防覆盖 BaseHTTPRequestHandler.setup）----
    @property
    def lib(self): return self.ctx.lib
    @property
    def thumbs(self): return self.ctx.thumbs
    @property
    def atlas(self): return self.ctx.atlas
    @property
    def face(self): return self.ctx.face
    @property
    def face_setup(self): return self.ctx.face_setup
    @property
    def semantic(self): return self.ctx.semantic
    @property
    def semantic_root(self): return self.ctx.semantic_root
    @property
    def backup(self): return self.ctx.backup
    @property
    def watch(self): return self.ctx.watch
    @property
    def journal_dir(self): return self.ctx.journal_dir
    @property
    def index_cache_dir(self): return self.ctx.index_cache_dir
    @property
    def pack_export_dir(self): return self.ctx.pack_export_dir
    @property
    def phash_cache_dir(self): return self.ctx.phash_cache_dir
    @property
    def collect_rules_file(self): return self.ctx.collect_rules_file
    @property
    def library_file(self): return self.ctx.library_file
    @property
    def write_enabled(self): return self.ctx.write_enabled
    @property
    def quiet(self): return self.ctx.quiet
    @property
    def allowed_hosts(self): return self.ctx.allowed_hosts

    # ---- 本机来源校验 ----
    def _host_ok(self) -> bool:
        allowed = self.ctx.allowed_hosts
        if allowed is None:
            return True
        raw = (self.headers.get("Host") or "").strip()
        if not raw:
            return True
        if raw.startswith("["):
            host = raw.split("]", 1)[0] + "]"
        elif ":" in raw:
            host = raw.rsplit(":", 1)[0]
        else:
            host = raw
        return host.lower() in allowed

    def _origin_ok(self, strict_site: bool = False) -> bool:
        allowed = self.ctx.allowed_hosts
        raw = (self.headers.get("Origin") or "").strip()
        if raw and allowed is not None:
            u = urlparse(raw)
            if (u.scheme or "").lower() not in self.EXT_SCHEMES:
                if (u.hostname or "").lower() not in allowed:
                    return False
                if u.port and u.port != self.server.server_address[1]:
                    return False
        if strict_site and (self.headers.get("Sec-Fetch-Site") or "").strip().lower() == "cross-site":
            return False
        return True

    def _guard_local(self, strict_site: bool = False) -> bool:
        """请求必须来自本机。不通过时已经回过 403，返回 False。"""
        if not self._host_ok():
            self.close_connection = True
            self.send_error_json(403, "只服务本机地址：Host 不是 127.0.0.1 / localhost / ::1")
            return False
        if not self._origin_ok(strict_site):
            self.send_error_json(403, "拒绝跨站请求：来源必须是本机页面或浏览器扩展")
            return False
        return True

    @staticmethod
    def _err_text(e: BaseException) -> str:
        """500 的对外文案：只回异常消息，不回类型名；细节进 stderr。"""
        print(f"[m1] 500 {type(e).__name__}: {e}", file=sys.stderr)
        return str(e).strip() or "服务器内部错误"

    def log_message(self, fmt, *args):  # noqa: A003
        if not self.ctx.quiet:
            sys.stderr.write("[%s] %s\n" % (self.log_date_time_string(), fmt % args))

    def setup(self) -> None:
        super().setup()
        srv = self.server
        if isinstance(srv, ThreadingHTTPServer):
            with srv._live_lock:
                srv._live_conns.add(self.connection)

    def finish(self) -> None:
        srv = self.server
        if isinstance(srv, ThreadingHTTPServer):
            with srv._live_lock:
                srv._live_conns.discard(self.connection)
        super().finish()

    def handle_one_request(self) -> None:
        self._headers_sent = False
        self._body_read = False
        try:
            super().handle_one_request()
        except (ConnectionResetError, ConnectionAbortedError, BrokenPipeError):
            self.close_connection = True

    def end_headers(self) -> None:
        self._headers_sent = True
        super().end_headers()

    # ---- 单次写缓冲响应工具 ----
    def _write_response(
        self,
        code: int,
        headers,
        body: bytes = b"",
        cache_control: str | None = None,
    ) -> None:
        if self._headers_sent:
            self.close_connection = True
            return
        if not self.ctx.quiet:
            self.log_request(code, len(body))
        msg = self.responses.get(code, ("", ""))[0]
        parts = [f"{self.protocol_version} {code} {msg}\r\n".encode("latin-1")]
        has_server = has_date = has_conn = has_cc = False
        for k, v in headers:
            lk = k.lower()
            if lk == "server":
                has_server = True
            elif lk == "date":
                has_date = True
            elif lk == "connection":
                has_conn = True
            elif lk == "cache-control":
                has_cc = True
            parts.append(f"{k}: {v}\r\n".encode("latin-1"))
        if not has_server:
            parts.append(f"Server: {self.version_string()}\r\n".encode("latin-1"))
        if not has_date:
            parts.append(f"Date: {self.date_time_string()}\r\n".encode("latin-1"))
        if cache_control and not has_cc:
            parts.append(f"Cache-Control: {cache_control}\r\n".encode("latin-1"))
        if not has_conn and self.close_connection:
            parts.append(b"Connection: close\r\n")
        parts.append(b"\r\n")
        head = b"".join(parts)
        self._headers_sent = True
        if self.command == "HEAD" or not body:
            self.wfile.write(head)
        else:
            self.wfile.write(head + body)

    def _check_etag_304(self, etag: str) -> bool:
        """比对 If-None-Match；命中时写 304 Not Modified 并返回 True。"""
        inm = (self.headers.get("If-None-Match") or "").strip()
        if not inm:
            return False
        want = etag[2:] if etag.startswith("W/") else etag
        matched = False
        if inm == "*":
            matched = True
        else:
            for part in inm.split(","):
                tok = part.strip()
                if not tok:
                    continue
                if tok == etag or (tok[2:] if tok.startswith("W/") else tok) == want:
                    matched = True
                    break
        if not matched:
            return False
        self._write_response(
            304,
            (("ETag", etag), ("Cache-Control", "no-cache")),
            b"",
        )
        return True

    def send_json(
        self,
        obj,
        code: int = 200,
        *,
        etag: str | None = None,
        cache_control: str = "no-store",
    ) -> None:
        if self._headers_sent:
            self.close_connection = True
            return
        body = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        hdrs = [
            ("Content-Type", "application/json; charset=utf-8"),
            ("Content-Length", str(len(body))),
            ("Cache-Control", cache_control),
            ("X-Content-Type-Options", "nosniff"),
        ]
        if etag:
            hdrs.append(("ETag", etag))
        self._write_response(code, hdrs, body)

    def send_error_json(self, code: int, msg: str, err_code: str | None = None) -> None:
        self.send_json({"status": "error",
                        "code": err_code or self.ERROR_CODES.get(code, "error"),
                        "message": msg}, code)

    def send_file(self, path: Path, cache: str | None = None) -> None:
        """发一个文件。支持 Range / HEAD / 零拷贝 sendfile；cache 覆盖默认 Cache-Control。"""
        if self._headers_sent:
            self.close_connection = True
            return
        try:
            f = path.open("rb")
            size = os.fstat(f.fileno()).st_size
        except OSError as e:
            self.send_error_json(404, f"文件不可读：{e}")
            return
        with f:
            head = f.read(16)
            f.seek(0)
            mime = sniff_mime(head, mimetypes.guess_type(path.name)[0]
                              or "application/octet-stream")
            rng = self.headers.get("Range")
            start, end, code = 0, max(0, size - 1), 200
            if rng and rng.startswith("bytes="):
                try:
                    a, _, b = rng[6:].split(",")[0].strip().partition("-")
                    start = int(a) if a else max(0, size - int(b))
                    end = int(b) if (a and b) else (size - 1)
                    if size == 0 or start >= size:
                        self._write_response(
                            416,
                            (("Content-Range", f"bytes */{size}"), ("Content-Length", "0")),
                            b"",
                        )
                        return
                    end = min(end, size - 1)
                    if start > end:
                        raise ValueError
                    code = 206
                except Exception:
                    start, end, code = 0, max(0, size - 1), 200
            length = 0 if (code == 200 and size == 0) else (end - start + 1)
            hdrs = [
                ("Content-Type", mime),
                ("Content-Length", str(length)),
                ("Accept-Ranges", "bytes"),
                ("X-Content-Type-Options", "nosniff"),
                ("Cache-Control", cache or "public, max-age=3600"),
            ]
            if code == 206:
                hdrs.append(("Content-Range", f"bytes {start}-{end}/{size}"))

            if self.command == "HEAD" or length == 0:
                self._write_response(code, hdrs, b"")
                return

            if length < 65536:
                f.seek(start)
                body = f.read(length)
                if len(body) != length:
                    hdrs[1] = ("Content-Length", str(len(body)))
                self._write_response(code, hdrs, body)
                return

            self._write_response(code, hdrs, b"")
            self.wfile.flush()
            sent = 0
            try:
                sent = self.connection.sendfile(f, offset=start, count=length)
            except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
                raise
            except (AttributeError, NotImplementedError, OSError):
                sent = 0
            if sent < length:
                f.seek(start + sent)
                remaining = length - sent
                while remaining > 0:
                    chunk = f.read(min(1 << 20, remaining))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    remaining -= len(chunk)

    # ---- 请求体读取与排空 ----
    def _read_json(self) -> dict:
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            raise ValueError("Content-Length 非法")
        if n <= 0 or n > 4 * 1024 * 1024:
            self.close_connection = True
            if 0 < n <= 4 * 1024 * 1024:
                try:
                    self.rfile.read(n)
                except OSError:
                    pass
            raise ValueError("请求体为空或过大")
        raw = self.rfile.read(n)
        self._body_read = True
        return json.loads(raw.decode("utf-8"))

    def _drain_body(self) -> None:
        """读完并丢弃请求体（不解析）。keep-alive 下必须排空，否则下一个请求错位。"""
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            self.close_connection = True
            return
        if n <= 0:
            return
        if n > 4 * 1024 * 1024:
            self.close_connection = True
            return
        try:
            self.rfile.read(n)
        except OSError:
            self.close_connection = True

    # ---- 上下文与锁辅助 ----
    def _write_state(self) -> dict:
        return self.ctx.write_state()

    def library_lock(self) -> vc._LibraryLock:
        return vc.library_write_lock(self.ctx.lib.path)

    def library_read_lock(self):
        return vc.library_write_lock(self.ctx.lib.path).read()

    def _sf_conditions(
        self, sf_id: str | None, *, lib: Library | None = None
    ) -> tuple[list | None, list[str], str | None]:
        """sf=<id> → 这个智能文件夹的条件树。返回 (conditions, notes, err)。"""
        if not sf_id:
            return None, [], None
        cur_lib = lib if lib is not None else self.ctx.lib
        sf = cur_lib.smartfolder(sf_id)
        if not sf:
            return None, [], f"智能文件夹不存在：{sf_id}"
        conds = sf.get("conditions") or []
        return conds, vc.condition_notes(conds), None

    def _merged_conditions(
        self, sf_cond: list | None, raw_cond: str | None, sf_notes: list[str]
    ) -> tuple[list | None, list[str]]:
        """智能文件夹条件 + 手写 conditions 参数，按 AND 合并。"""
        extra = vc.parse_conditions(raw_cond)
        conds = (sf_cond or []) + (extra or []) or None
        notes = list(sf_notes) + vc.condition_notes(extra)
        return conds, notes

    def _guard_write(self) -> bool:
        """只读模式统一守卫。返回 True 表示允许写，False 时已经回过 403。"""
        if self.ctx.write_enabled:
            return True
        self.send_json({"status": "error", "code": "read_only",
                        "message": "服务以只读模式启动（--read-only），写入被禁用"}, 403)
        return False

    def _bind_face(self) -> None:
        self.ctx.sync_derived()

    def _reload(self) -> None:
        self.ctx.reload()

    def _refresh_items(self, ids) -> None:
        self.ctx.refresh_items(ids)

    def _reload_meta(self) -> None:
        self.ctx.reload_meta()

    def _remember_library_file(self, target: Path) -> None:
        self.ctx.remember_library_file(target)

    # ---- 静态资源 ----
    def _asset_path(self, rel: str):
        """`/assets/<rel>` → 磁盘路径；任何越界写法一律返回 None。"""
        rel = unquote(rel)
        if not rel or rel.startswith("/") or "\\" in rel:
            return None
        parts = rel.split("/")
        if any((not s) or s in (".", "..") or ":" in s or "\x00" in s for s in parts):
            return None
        if os.path.splitext(parts[-1])[1].lower() not in ASSET_TYPES:
            return None
        p = (_ASSET_ROOT / Path(*parts)).resolve()
        try:
            p.relative_to(_ASSET_ROOT)
        except ValueError:
            return None
        return p

    def _serve_cached_asset(
        self, p: Path, content_type: str, extra_headers: tuple = ()
    ) -> None:
        key = str(p)
        try:
            st = os.stat(key)
        except OSError:
            self.send_error_json(404, "资源不存在")
            return
        if not stat.S_ISREG(st.st_mode):
            self.send_error_json(404, "资源不存在")
            return
        mtime_ns = st.st_mtime_ns
        size = st.st_size
        with self._ASSET_CACHE_LOCK:
            cached = self._ASSET_CACHE.get(key)
        if cached is not None and cached[0] == mtime_ns and cached[1] == size:
            _, _, data, etag = cached
        else:
            try:
                data = p.read_bytes()
            except (FileNotFoundError, IsADirectoryError, OSError):
                self.send_error_json(404, "资源不存在")
                return
            etag = f'W/"{mtime_ns:x}-{size:x}"'
            with self._ASSET_CACHE_LOCK:
                self._ASSET_CACHE[key] = (mtime_ns, size, data, etag)
        if self._check_etag_304(etag):
            return
        hdrs = [
            ("Content-Type", content_type),
            ("Content-Length", str(len(data))),
            ("ETag", etag),
            ("Cache-Control", "no-cache"),
        ]
        if extra_headers:
            hdrs.extend(extra_headers)
        self._write_response(200, hdrs, data)

    def _serve_asset(self, rel: str) -> None:
        p = self._asset_path(rel)
        if p is None:
            self.send_error_json(400, "非法资源路径")
            return
        self._serve_cached_asset(
            p,
            ASSET_TYPES[p.suffix.lower()],
            extra_headers=(("X-Content-Type-Options", "nosniff"),),
        )

    # ---- HTTP 路由分派 ----
    def do_POST(self) -> None:  # noqa: N802
        p = urlparse(self.path).path
        try:
            if not self._guard_local(strict_site=True):
                return
            route, params = api_routes.match("POST", p)
            if route is None:
                self.send_error_json(404, "未知路径")
                return
            if route.needs_write and not route.allow_dry_run and not self._guard_write():
                return
            if route.lock_free:
                route.handler(self, **params)
            else:
                with self.library_lock():
                    route.handler(self, **params)
        except ew.WriteRefused as e:
            self.send_json({"status": "error", "code": "write_refused", "message": str(e)}, 409)
        except ew.UndoRefused as e:
            self.send_json({"status": "error", "code": "undo_refused", "message": str(e)}, 409)
        except RuntimeError as e:
            self.send_json({"status": "error", "code": "server_error",
                            "message": self._err_text(e)}, 500)
        except FileNotFoundError as e:
            msg = str(e)
            if "日志" in msg and getattr(e, "filename", None) is None:
                self.send_json({"status": "error", "code": "no_journal", "message": msg}, 404)
            elif getattr(e, "filename", None) is None:
                self.send_json({"status": "error", "code": "not_found", "message": msg}, 404)
            else:
                self.send_json({"status": "error", "code": "server_error",
                                "message": self._err_text(e)}, 500)
        except (ValueError, KeyError, TypeError, AttributeError) as e:
            self.send_json({"status": "error", "code": "bad_request", "message": str(e)}, 400)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            self.close_connection = True
        except Exception as e:
            try:
                self.send_json({"status": "error", "code": "server_error",
                                "message": self._err_text(e)}, 500)
            except Exception:
                pass
        finally:
            if not getattr(self, "_body_read", True):
                self._drain_body()

    def _route_post(self) -> None:
        p = urlparse(self.path).path
        route, params = api_routes.match("POST", p)
        if route is None:
            self.send_error_json(404, "未知路径")
            return
        route.handler(self, **params)

    def _route(self, p: str | None = None) -> None:
        if p is None:
            p = urlparse(self.path).path
        route, params = api_routes.match("GET", p)
        if route is None:
            self.send_error_json(404, "未知路径")
            return
        if route.lock_free:
            route.handler(self, **params)
        else:
            with self.library_read_lock():
                route.handler(self, **params)

    def _handle_read_request(self) -> None:
        p = urlparse(self.path).path
        try:
            if not self._guard_local():
                return
            self._route(p)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            self.close_connection = True
        except (ValueError, KeyError, TypeError, AttributeError) as e:
            try:
                self.send_error_json(400, str(e))
            except Exception:
                pass
        except Exception as e:
            try:
                self.send_error_json(500, self._err_text(e))
            except Exception:
                pass

    def do_GET(self) -> None:  # noqa: N802
        self._handle_read_request()

    def do_HEAD(self) -> None:  # noqa: N802
        self._handle_read_request()


def bind_face(face_base, lib_path, ctx: vc.AppContext | None = None) -> FaceIndex:
    """把人脸索引绑到指定库：委托 AppContext.bind_face。"""
    return (ctx or _DEFAULT_CTX).bind_face(face_base, lib_path)


def bind_semantic(root, lib_path, ctx: vc.AppContext | None = None) -> SemanticIndex:
    """把语义索引绑到指定库：委托 AppContext.bind_semantic。"""
    c = ctx or _DEFAULT_CTX
    sem = c.bind_semantic(root, lib_path)
    c.semantic = sem
    return sem


def main() -> int:
    global STATE_DIR
    ap = argparse.ArgumentParser(description="M1：Eagle 库只读浏览器")
    ap.add_argument("library", help=".library 目录路径")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8770)
    ap.add_argument("--thumb-cache", default=None,
                    help="库外缩略图缓存目录（默认 <--state-dir>/thumbcache）")
    ap.add_argument("--no-generate", action="store_true", help="完全不生成缩略图（纯只读）")
    ap.add_argument("--cache-max-mb", type=int, default=1024,
                    help="库外缓存（缩略图 + 图集）上限 MB，超了按最旧开始删；0 = 不限")
    ap.add_argument("--face-cache", default=None,
                    help="库外人脸索引缓存目录（默认 <--state-dir>/facecache）")
    ap.add_argument("--no-face", action="store_true",
                    help="完全关闭人脸能力（不建索引；人脸路由统一返回 available:false）")
    ap.add_argument("--semantic-cache", default=None,
                    help="库外语义索引缓存目录（默认 <--state-dir>/semantic；CLIP 模型在 <它>/models）")
    ap.add_argument("--no-semantic", action="store_true",
                    help="完全关闭语义检索（不建索引；语义路由统一返回 available:false）")
    ap.add_argument("--read-only", action="store_true",
                    help="禁用所有写入 API（默认允许写入，但仍受' Eagle 正开着该库 '守卫限制）")
    ap.add_argument("--snapshot-dir", default=None,
                    help="库级快照目录（默认 <--state-dir>/snapshots，必须在库外）")
    ap.add_argument("--no-backup", action="store_true",
                    help="关闭库级快照（/api/snapshot/* 一律返回 no_root）")
    ap.add_argument("--journal-dir", default=None,
                    help="撤销日志目录（默认 <--state-dir>/m2-journal）")
    ap.add_argument("--library-file", default=str(_default_library_file()),
                    help="记住'当前库'的文件；切库时写回这里，外壳下次启动用它")
    ap.add_argument("--no-index-cache", action="store_true",
                    help="不读也不写库外索引缓存（默认用 <--state-dir>/libindex 加速冷启动）")
    ap.add_argument("--collect-rules", default=None,
                    help="采集站点规则文件（JSON；默认 <--state-dir>/collect-rules.json）。"
                         "用户规则排在内置两条之前，同站点以用户规则为准")
    ap.add_argument("--state-dir", default=str(STATE_DIR),
                    help="库外状态目录（最近库列表 / 缩略图 / 人脸 / 快照 / 撤销日志的根）")
    ap.add_argument("--no-open", action="store_true")
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    _state_root = Path(args.state_dir)
    args.thumb_cache = args.thumb_cache or str(_state_root / "thumbcache")
    args.face_cache = args.face_cache or str(_state_root / "facecache")
    args.semantic_cache = args.semantic_cache or str(_state_root / "semantic")
    args.snapshot_dir = args.snapshot_dir or str(_state_root / "snapshots")
    args.journal_dir = args.journal_dir or str(_state_root / "m2-journal")
    _index_cache = None if args.no_index_cache else _state_root / "libindex"
    _collect_rules = Path(args.collect_rules) if args.collect_rules else _state_root / "collect-rules.json"

    if not str(args.library).strip():
        print("[x] 库路径为空", file=sys.stderr)
        return 2
    lib_path = Path(args.library).expanduser().resolve()
    if not lib_path.is_dir():
        print(f"[x] 库路径不存在：{lib_path}", file=sys.stderr)
        return 2

    if not port_free(args.host, args.port):
        _holder = probe_local_server(args.host, args.port)
        if _holder is not None:
            _other = str(((_holder.get("data") or {}).get("path")) or "")
            if _other and _norm_path(_other) == _norm_path(lib_path):
                print("[m1] 该库已有服务在运行：http://%s:%d/（无需再起一个）"
                      % (_probe_host(args.host), args.port), file=sys.stderr)
                return 0
            print("[x] 端口 %d 上已有另一个 Trove 服务（库：%s）；换端口用 --port，"
                  "或先停止它" % (args.port, _other or "未知"), file=sys.stderr)
            return 2
        print("[x] 端口 %d 已被其它程序占用；换端口用 --port" % args.port, file=sys.stderr)
        return 2

    ctx = vc.AppContext()
    STATE_DIR = _state_root
    vc.STATE_DIR = _state_root
    ctx.state_dir = _state_root

    _face_base = None if args.no_face else Path(args.face_cache)
    ctx.bind_face(_face_base, lib_path)
    if _face_base:
        threading.Thread(target=ctx.face.probe, daemon=True).start()

    t0 = time.time()
    lib = Library(lib_path, index_cache_dir=_index_cache)
    thumbs = ThumbProvider(None if args.no_generate else Path(args.thumb_cache),
                           generate=not args.no_generate,
                           max_bytes=max(0, args.cache_max_mb) * 1024 * 1024)
    dt = time.time() - t0
    print(f"[m1] 库：{lib.name}  ({lib_path})")
    print(f"[m1] 条目 {len(lib.order)} · 文件夹 {len(lib.flat_folders())} · "
          f"标签 {len(lib.tags)} · 索引 {dt*1000:.0f} ms")
    if lib.cache_hit:
        print("[m1] 索引来自缓存（强制重扫用 --no-index-cache）")
    if lib.corrupt:
        print(f"[m1] 警告：{len(lib.corrupt)} 个元数据无法解析，已跳过（示例：{lib.corrupt[0]}）")
    print(f"[m1] 库目录只读；缩略图缓存：{thumbs.cache_dir if thumbs.generate else '已关闭'}")
    _fav = ctx.face.status()
    print("[m1] 人脸索引：%s（%s）" % (
        "已就绪" if _fav.get("available") else (_fav.get("reason") or "未就绪"),
        (ctx.face.cache_dir if ctx.face.cache_dir else "已关闭")))

    lib.derived = ctx.face
    lib.refresh_derived()
    ctx.lib = lib
    ctx.thumbs = thumbs
    ctx.quiet = not args.verbose
    ctx.atlas = AtlasStore(thumbs.cache_dir if thumbs.generate else None, thumbs)
    ctx.atlas.prebuild(warm_atlas_order(lib), lib.items)
    ctx.backup = BackupStore(None if args.no_backup else Path(args.snapshot_dir))
    ctx.journal_dir = Path(args.journal_dir)
    ctx.index_cache_dir = _index_cache
    _exports = _state_root / "exports"
    ctx.pack_export_dir = _exports
    ctx.phash_cache_dir = _state_root / "phash"
    ctx.semantic_root = None if args.no_semantic else Path(args.semantic_cache)
    ctx.semantic = bind_semantic(ctx.semantic_root, lib_path, ctx=ctx)
    ctx.collect_rules_file = _collect_rules
    if _exports.resolve() not in [Path(r).resolve() for r in REVEAL_EXTRA_ROOTS]:
        REVEAL_EXTRA_ROOTS.append(_exports)
    ctx.library_file = Path(args.library_file) if args.library_file else None
    remember_library(lib_path, _state_root)
    ctx.write_enabled = not args.read_only
    ctx.watch = Watcher(WatchStore(_state_root / "watch.json"),
                        import_fn=lambda paths: ctx.watch_import(paths),
                        log_fn=lambda m: print(f"[m1] 监视文件夹：{m}", file=sys.stderr))
    ctx.watch.start()
    ws = ctx.write_state()
    print(f"[m1] 写入 API：{'已启用' if ctx.write_enabled else '已禁用（--read-only）'}"
          + ("；⚠ Eagle 正打开本库，写入会被守卫拒绝" if ws["blockedByEagle"] else ""))
    if str(args.host).strip().lower() in ("127.0.0.1", "localhost", "::1"):
        ctx.allowed_hosts = {"127.0.0.1", "localhost", "::1", "[::1]"}
    else:
        ctx.allowed_hosts = None
        print(f"[m1] 警告：服务绑在 {args.host}，Host / Origin 校验已关闭", file=sys.stderr)
    try:
        srv = ThreadingHTTPServer((args.host, args.port), Handler, ctx=ctx)
    except OSError as e:
        print("[x] 无法绑定 %s:%d（%s）；换端口用 --port" % (args.host, args.port, e),
              file=sys.stderr)
        return 2
    url = f"http://{args.host}:{args.port}/"
    print(f"[m1] 打开：{url}   (Ctrl+C 退出)")
    _install_stop_handlers(srv)
    if not args.no_open:
        threading.Thread(target=lambda: (time.sleep(0.6), webbrowser.open(url)), daemon=True).start()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        print(f"\n[m1] 已停止。缩略图缓存命中 {thumbs.hits} / 新生成 {thumbs.generated} / "
              f"失败 {thumbs.failed}。库未被修改。")
        for _l in (lib, ctx.lib):
            if _l is not None:
                try:
                    _l.write_index_cache()
                except Exception:
                    pass
        for _comp, _m in ((ctx.watch, "stop"),
                          (ctx.face, "scan_cancel"),
                          (ctx.semantic, "build_cancel")):
            fn = getattr(_comp, _m, None) if _comp is not None else None
            if callable(fn):
                try:
                    fn()
                except Exception:
                    pass
        srv.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
