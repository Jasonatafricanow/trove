#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_semantic —— 自然语言找图的元数据侧（库外派生缓存，纯标准库）。

它是什么
    一个**可选、默认关闭**的能力：把库内缩略图嵌成向量落一份库外索引，查询时把
    自然语言编进同一个空间，点积排序（向量已 L2 归一，点积即余弦）。索引与模型
    都在库外，库里一个字节都不写；Eagle 自己的 vector-db/ 我们不读（未公开格式）。

依赖边界（与 eagle_face 同构，但更薄）
    本模块只 import 标准库。numpy / onnxruntime / PIL 只出现在 semantic_worker.py
    里，而且是函数内可选 import；缺任何一层 → available() 报 unavailable + 原因，
    搜索路由回 503，既有筛选 / 列表 / 排序行为零变化。

缓存布局（与 libindex / phash / facecache 同级；键口径照 eagle_phash）
    <base>/<sha1(normcase(normpath(库绝对路径)))[:12]>/index.json
        条目 → [size, mtime, 行号]（size/mtime 取条目 metadata.json 的同名字段，与
        eagle_library 装配进条目的值同源），另记 version / library / backend / dim
    <base>/<key>/embs.npy
        float32 矩阵（行 = 条目，列 = 维度），已 L2 归一
    <base>/models/
        CLIP ONNX + vocab.json + merges.txt（运行时下载，绝不提交进仓）

嵌入后端可注入
    embedder=callable(text) -> list[float] 供测试 / 其它后端；索引里记 backend=fake|clip。
    backend=fake 的索引（离线测试 / 冒烟）查询在父进程用 fake_vec 算，不需要任何运行时；
    backend=clip 的查询交给 worker（矩阵乘在子进程里用 numpy 做）。

键与失效
    (id, size, mtime)：两个值都取条目 metadata.json 的字段（**不是**文件 stat —— 本机实测
    Eagle 记的毫秒精度 mtime 与 NTFS 上 st_mtime 的秒级值 60 条抽样 60 条对不齐），
    size / mtime 变了就是过期。ensure() 只做内存比对、不读文件；
    真读文件只发生在 worker 的 build 里。缓存只负责快，对不对由「键不匹配就重算」保证。

降级
    cache_dir=None 的实例（--no-semantic）每个方法都按降级返回 —— 照 server.py 里
    FaceIndex(None) 的先例，路由不必判 None。
"""

from __future__ import annotations

import ast
import hashlib
import json
import math
import os
import struct
import subprocess
import sys
import threading
import time
from array import array
from pathlib import Path

from eagle_worker_client import (
    build_worker_cmd,
    resolve_worker_python,
    run_worker_json,
    terminate_worker_proc,
    worker_env,
)

HERE = Path(__file__).resolve().parent
WORKER = HERE / "semantic_worker.py"

INDEX_V = 1
# CLIP ViT-B/32 的投影维度（图像 / 文本编码器的输出宽度）
CLIP_DIM = 512
# 假向量的维度：只要父与 worker 一致即可，取小值让离线路径便宜
FAKE_DIM = 64
# 单次查询最多返回多少条（路由再夹一次）
SEARCH_LIMIT_MAX = 500
SEARCH_LIMIT_DEFAULT = 60
# 查询串最长多少字符（超出截断：CLIP 只吃 77 个 token，长串没有额外信息）
TEXT_MAX = 200
# 探测结果缓存秒数（装完运行时 / 模型后的自愈窗口，照 eagle_face._PROBE_TTL）
_PROBE_TTL = 5.0
# index.json 的 mtime 复查窗口（照 eagle_face.load 的 1.0s）
_LOAD_TTL = 1.0
# 并发起 worker 的占位（照 eagle_face._STARTING）
_STARTING = object()
# 假向量最多看多少字节（大图只采样头部：确定性、且不把 CPU 花在纯测试路径上）
_FAKE_SAMPLE = 65536


def _norm_lib(p) -> str:
    from eagle_platform import norm_path
    return norm_path(p)


def library_key(path) -> str:
    """库绝对路径 → 12 位十六进制键（与 eagle_face.library_key 同一口径）。"""
    from eagle_platform import library_key as _lib_key
    return _lib_key(path, length=12)


def fake_vec(data: bytes, dim: int = FAKE_DIM) -> list:
    """确定性伪嵌入：字节值直方图分箱 + L2 归一。

    父进程（查询串的 UTF-8 字节）与 worker（--fake 时的图片文件字节）共用这一份实现，
    所以同一个字节串必得同一个向量 —— 离线测试能真起 worker 跑通「建索引 → 查询 → 排序」，
    且不依赖 numpy / onnxruntime / 模型 / 网络。
    """
    v = [0.0] * dim
    if data:
        sample = data[:_FAKE_SAMPLE]
        for b in sample:
            v[b % dim] += 1.0
    n = math.sqrt(sum(x * x for x in v))
    if n <= 0.0:
        return v
    return [x / n for x in v]


_NPY_MAGIC = b"\x93NUMPY"


def write_npy(path, rows, dim: int) -> int:
    """把 float32 矩阵写成 .npy（v1.0 / C 序）—— 只用 array('f')，不依赖 numpy。

    numpy 的 v1.0 头部：magic(6) + 版本(2) + HEADER_LEN(2, LE) + 头部字符串，
    且「10 + 头部长度」必须对齐到 64 字节、头部以 \n 结尾。返回写出的字节数。
    """
    a = array("f")
    for r in rows:
        if len(r) != dim:
            raise ValueError("行宽 %d != dim %d" % (len(r), dim))
        a.extend(r)
    n = len(a) // dim if dim else 0
    head = "{'descr': '<f4', 'fortran_order': False, 'shape': (%d, %d), }" % (n, dim)
    pad = (64 - ((10 + len(head) + 1) % 64)) % 64
    head = head + " " * pad + "\n"
    body = a.tobytes()
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_name(f".{p.name}.tmp-{os.getpid()}-{os.urandom(4).hex()}")
    try:
        with open(tmp, "wb") as f:
            f.write(_NPY_MAGIC)
            f.write(bytes((1, 0)))
            f.write(struct.pack("<H", len(head)))
            f.write(head.encode("latin-1"))
            f.write(body)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, p)
    except BaseException:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    return 10 + len(head) + len(body)


def load_npy(path):
    """读 .npy 的 float32 矩阵 → (array('f') | None, rows, dim)。

    只认 C 序的 f4（我们自己写的形状）；坏文件 / 别的 dtype 一律 (None, 0, 0)，
    由调用方当成「没有索引」，绝不把半截数据当成向量。
    """
    try:
        raw = Path(path).read_bytes()
    except OSError:
        return None, 0, 0
    if len(raw) < 12 or raw[:6] != _NPY_MAGIC:
        return None, 0, 0
    major = raw[6]
    if major == 1:
        hlen = struct.unpack("<H", raw[8:10])[0]
        off = 10
    elif major in (2, 3):
        hlen = struct.unpack("<I", raw[8:12])[0]
        off = 12
    else:
        return None, 0, 0
    try:
        meta = ast.literal_eval(raw[off:off + hlen].decode("latin-1", "replace").strip())
    except Exception:
        return None, 0, 0
    if not isinstance(meta, dict):
        return None, 0, 0
    descr = str(meta.get("descr") or "")
    if "f4" not in descr or meta.get("fortran_order"):
        return None, 0, 0
    shape = meta.get("shape") or ()
    if len(shape) != 2:
        return None, 0, 0
    try:
        rows, dim = int(shape[0]), int(shape[1])
    except (TypeError, ValueError):
        return None, 0, 0
    body = raw[off + hlen:]
    need = rows * dim * 4
    if rows < 0 or dim <= 0 or len(body) < need:
        return None, 0, 0
    a = array("f")
    a.frombytes(body[:need])
    if descr.startswith(">"):
        a.byteswap()
    return a, rows, dim


def _numpy():
    """父进程侧的可选加速：有 numpy 就用它做矩阵乘，没有就走纯 Python 点积。"""
    try:
        import numpy as np
        return np
    except Exception:
        return None


def topk(qvec, embs, row_ids, dim: int, limit: int) -> list:
    """点积排序（向量都已 L2 归一 → 点积即余弦）。返回 [{"id","score"}]。"""
    rows = len(row_ids)
    if dim <= 0 or not qvec or len(qvec) != dim or rows <= 0 or limit <= 0:
        return []
    np = _numpy()
    if np is not None:
        try:
            # 零拷贝视图直接读 array('f') 缓冲区（免去每次查询复制整份 20MB 字节）
            m = np.frombuffer(embs, dtype="<f4").reshape(rows, dim)
            q = np.asarray(qvec, dtype="<f4")
            s = m @ q
            k = min(limit, rows)
            if k < rows:
                idx = np.argpartition(-s, k - 1)[:k]
                order = idx[np.argsort(-s[idx])]
            else:
                order = np.argsort(-s)
            return [{"id": row_ids[int(i)], "score": float(s[int(i)])}
                    for i in order if row_ids[int(i)] is not None]
        except Exception:
            pass   # numpy 有但形状/接口不对：退回纯 Python，别让查询整个失败
    import heapq
    import math
    sumprod = getattr(math, "sumprod", None)
    qv = tuple(float(x) for x in qvec)
    mv = memoryview(embs)
    if sumprod is not None:
        scores = (
            (sumprod(mv[r * dim:(r + 1) * dim], qv), row_ids[r])
            for r in range(rows) if row_ids[r] is not None
        )
    else:
        scores = (
            (sum(a * b for a, b in zip(mv[r * dim:(r + 1) * dim], qv)), row_ids[r])
            for r in range(rows) if row_ids[r] is not None
        )
    top = heapq.nlargest(limit, scores, key=lambda t: t[0])
    return [{"id": i, "score": float(s)} for s, i in top]


class SemanticIndex:
    """一个库的语义索引（库外缓存 + 可选子进程）。

    cache_dir=None → 整体降级（每个方法都返回「没有缓存目录」），路由不必判 None。
    base_dir 是状态根下的 semantic/（模型与运行时共用一份，不按库复制）；
    cache_dir 是 <base>/<library_key>/（索引按库分目录）。
    """

    def __init__(self, cache_dir=None, worker_py=None, base_dir=None,
                 library=None, embedder=None) -> None:
        self.cache_dir = Path(cache_dir) if cache_dir else None
        self.base_dir = Path(base_dir) if base_dir else None
        self.library = str(library) if library else None
        self.worker = Path(worker_py) if worker_py else WORKER
        # 可注入的文本编码器：测试 / 其它后端。给了它就不碰子进程。
        self.embedder = embedder
        self._lock = threading.RLock()
        self._data = None            # index.json 解析结果
        self._data_mtime = 0.0
        self._checked_at = 0.0
        self._other_library = None   # 目录里的索引属于别的库时记下来（status 用）
        self._probe = None
        self._probe_at = 0.0
        self._embs = None            # array('f')
        self._dim = 0
        self._rows = 0
        self._embs_mtime = 0.0
        self._proc = None
        self._reader = None
        self._progress = {"building": False, "phase": "idle", "done": 0, "total": 0,
                          "skipped": 0, "cached": 0, "startedAt": 0.0, "error": None,
                          "fake": False, "limit": 0}
        self._stats = {"searches": 0, "lastMs": 0.0, "lastError": None}
        self._build_lock = threading.Lock()

    # ---- 路径 ----
    @property
    def index_path(self):
        return self.cache_dir / "index.json" if self.cache_dir else None

    @property
    def embs_path(self):
        return self.cache_dir / "embs.npy" if self.cache_dir else None

    @property
    def models_dir(self):
        return self.base_dir / "models" if self.base_dir else None

    @property
    def deps_dir(self):
        return self.base_dir / "runtime" / "deps" if self.base_dir else None

    # ---- 子进程（委托 eagle_worker_client）----
    def _env(self) -> dict:
        return worker_env(self.deps_dir)

    def _worker_py(self) -> str:
        """跑 worker 的解释器：EAGLE_SEMANTIC_PYTHON → <base>/runtime/python.txt → 当前解释器。"""
        return resolve_worker_python(self.base_dir, "EAGLE_SEMANTIC_PYTHON")

    def _cmd(self, args) -> list:
        return build_worker_cmd(self._worker_py(), self.worker, args)

    def _run(self, args, timeout: float = 120.0):
        """跑一次短命令（probe / search / fetch），返回最后一行 JSON 事件。"""
        if not self.cache_dir:
            return {"t": "error", "code": "no_cache", "message": "没有配置语义缓存目录"}
        return run_worker_json(self._cmd(args), env=self._env(), cwd=HERE, timeout=timeout)

    def probe(self, refresh: bool = False) -> dict:
        """运行时能力探测（_PROBE_TTL 秒内复用；refresh=True 强制重探）。"""
        if not self.cache_dir:
            return {"t": "error", "code": "no_cache", "message": "没有配置语义缓存目录"}
        with self._lock:
            if (self._probe is not None and not refresh
                    and time.time() - self._probe_at < _PROBE_TTL):
                return self._probe
        ev = self._run(["probe", "--base", str(self.base_dir or "")], timeout=60)
        with self._lock:
            self._probe = ev
            self._probe_at = time.time()
        return ev

    # ---- 可用性 ----
    def available(self, refresh: bool = False) -> dict:
        """三层就绪：运行时（numpy/PIL/onnxruntime）→ 模型 → 索引。任何一层缺都带原因。

        例外：backend=fake 的索引（离线测试 / 冒烟）与注入了 embedder 的实例不需要运行时，
        索引存在即可用 —— 否则离线路径没法端到端验证。
        """
        if not self.cache_dir:
            return {"ok": False, "reason": "no_cache", "message": "未配置语义缓存目录",
                    "backend": None, "count": 0}
        data = self.load()
        items = data.get("items") or {}
        backend = data.get("backend")
        if self.embedder is not None:
            if not items:
                return {"ok": False, "reason": "index_missing",
                        "message": "这个库还没有语义索引（先 POST /api/semantic/build）",
                        "backend": "injected", "count": 0}
            return {"ok": True, "reason": None, "backend": "injected", "count": len(items)}
        if backend == "fake":
            if not items:
                return {"ok": False, "reason": "index_missing",
                        "message": "这个库还没有语义索引（先 POST /api/semantic/build）",
                        "backend": "fake", "count": 0}
            return {"ok": True, "reason": None, "backend": "fake", "count": len(items)}
        ev = self.probe(refresh=refresh)
        if not ev.get("ok"):
            return {"ok": False, "reason": "runtime_missing",
                    "message": "语义运行时未安装（%s）" % (ev.get("reason") or "缺少依赖"),
                    "backend": backend, "count": len(items),
                    "deps": ev.get("deps") or {}, "depsDir": str(self.deps_dir or "")}
        if not ev.get("modelsReady"):
            return {"ok": False, "reason": "model_missing",
                    "message": "CLIP 模型文件缺失（%s）" % (ev.get("missing") or ""),
                    "backend": backend, "count": len(items),
                    "models": str(self.models_dir or ""), "missing": ev.get("missing") or []}
        if self._other_library:
            # 顺序在 index_missing 之前：别的库的索引会被 load() 当成「没有」，先报真正的原因
            return {"ok": False, "reason": "index_other_library",
                    "message": "这个库还没有语义索引（目录里的索引属于 %s）" % self._other_library,
                    "backend": backend, "count": 0}
        if not items:
            return {"ok": False, "reason": "index_missing",
                    "message": "这个库还没有语义索引（先 POST /api/semantic/build）",
                    "backend": backend, "count": 0,
                    "providers": ev.get("providers") or []}
        return {"ok": True, "reason": None, "backend": backend, "count": len(items),
                "providers": ev.get("providers") or []}

    # ---- 读索引 ----
    def load(self, force: bool = False) -> dict:
        """读 index.json（按 mtime + TTL 失效）。文件不存在返回空壳，不抛。"""
        p = self.index_path
        now = time.time()
        with self._lock:
            if not force and now - self._checked_at < _LOAD_TTL:
                return self._data or {}
        if not p or not p.is_file():
            with self._lock:
                self._data = None
                self._checked_at = now
            return {}
        try:
            mt = p.stat().st_mtime
        except OSError:
            mt = 0.0
        with self._lock:
            if self._data is not None and not force and mt == self._data_mtime:
                self._checked_at = now
                return self._data
        try:
            data = json.loads(p.read_text(encoding="utf-8"))
        except Exception:
            with self._lock:
                self._checked_at = now
            return {}
        if not isinstance(data, dict) or int(data.get("version") or 0) != INDEX_V:
            with self._lock:
                self._checked_at = now
            return {}
        other = data.get("library")
        if self.library and other and _norm_lib(other) != _norm_lib(self.library):
            # 索引是别的库的（指错目录 / 换库）：当没有索引，绝不把别人的向量报上来。
            with self._lock:
                self._data = None
                self._data_mtime = mt
                self._checked_at = now
                self._other_library = str(other)
            return {}
        items = data.get("items")
        if not isinstance(items, dict):
            items = {}
            data["items"] = items
        with self._lock:
            self._data = data
            self._data_mtime = mt
            self._checked_at = now
            self._other_library = None
        return data

    def _ensure_embs(self):
        """惰性读 embs.npy（按 mtime 失效一次）。返回 (array, rows, dim) 或 (None,0,0)。"""
        p = self.embs_path
        if not p:
            return None, 0, 0
        try:
            mt = p.stat().st_mtime
        except OSError:
            return None, 0, 0
        with self._lock:
            if self._embs is not None and mt == self._embs_mtime:
                return self._embs, self._rows, self._dim
        a, rows, dim = load_npy(p)
        with self._lock:
            self._embs, self._rows, self._dim = a, rows, dim
            self._embs_mtime = mt
        return a, rows, dim

    def row_ids(self, data=None, rows: int = 0) -> list:
        """行号 → 条目 id（index.json 的 items 里记了行号；越界行留 None）。"""
        data = data if data is not None else self.load()
        out = [None] * rows
        for iid, v in (data.get("items") or {}).items():
            try:
                r = int(v[2])
            except (IndexError, TypeError, ValueError):
                continue
            if 0 <= r < rows:
                out[r] = iid
        return out

    # ---- 增量比对（纯内存，不读文件）----
    def ensure(self, items=None, order=None) -> dict:
        """统计「索引里没有 / 已过期」的条目数。只做内存比对，不碰文件系统。"""
        data = self.load()
        have = data.get("items") or {}
        order = list(order or (items.keys() if items else []))
        missing = stale = 0
        for iid in order:
            m = items.get(iid) if items else None
            v = have.get(iid)
            if v is None:
                missing += 1
                continue
            if m is None:
                continue
            try:
                size = int(m.get("size") or 0)
                mt = int(m.get("mtime") or 0)
            except (TypeError, ValueError):
                continue
            if int(v[0]) != size or int(v[1]) != mt:
                stale += 1
        return {"total": len(order), "indexed": len(order) - missing,
                "missing": missing, "stale": stale, "backend": data.get("backend"),
                "dim": int(data.get("dim") or 0)}

    # ---- 查询 ----
    def search(self, query, limit: int = SEARCH_LIMIT_DEFAULT) -> dict:
        """自然语言查询 → {"ok":True,"hits":[{"id","score"}],"backend","ms"}。

        任何一层缺都不抛：返回 {"ok":False,"code","message"}，由路由翻成 503。
        """
        q = str(query or "").strip()[:TEXT_MAX]
        if not q:
            return {"ok": False, "code": "bad_request", "message": "q 不能为空"}
        t0 = time.time()
        data = self.load()
        items = data.get("items") or {}
        if not items:
            av = self.available()
            return {"ok": False, "code": av.get("reason") or "index_missing",
                    "message": av.get("message") or "还没有语义索引"}
        backend = data.get("backend") or "clip"
        dim = int(data.get("dim") or 0)
        if self.embedder is not None:
            try:
                qvec = list(self.embedder(q))
            except Exception as e:
                return {"ok": False, "code": "embed_failed",
                        "message": "%s: %s" % (type(e).__name__, e)}
        elif backend == "fake":
            qvec = fake_vec(q.encode("utf-8"), dim or FAKE_DIM)
        else:
            ev = self._run(["search", "--cache", str(self.cache_dir), "--base",
                            str(self.base_dir or ""), "--text", q, "--limit", str(limit)],
                           timeout=120)
            if ev.get("t") != "ok":
                code = ev.get("code") or "search_failed"
                msg = ev.get("message") or "语义查询失败"
                with self._lock:
                    self._stats["lastError"] = msg
                return {"ok": False, "code": code, "message": msg}
            hits = [h for h in (ev.get("hits") or []) if isinstance(h, dict) and h.get("id")]
            ms = round((time.time() - t0) * 1000.0, 1)
            with self._lock:
                self._stats["searches"] += 1
                self._stats["lastMs"] = ms
                self._stats["lastError"] = None
            return {"ok": True, "hits": hits[:limit], "backend": backend, "ms": ms}
        embs, rows, edim = self._ensure_embs()
        if embs is None or rows <= 0:
            return {"ok": False, "code": "index_missing", "message": "向量文件缺失或损坏"}
        hits = topk(qvec, embs, self.row_ids(data, rows), edim, limit)
        ms = round((time.time() - t0) * 1000.0, 1)
        with self._lock:
            self._stats["searches"] += 1
            self._stats["lastMs"] = ms
            self._stats["lastError"] = None
        return {"ok": True, "hits": hits, "backend": backend, "ms": ms}

    # ---- 统计 ----
    def _bytes(self, p) -> int:
        try:
            return int(Path(p).stat().st_size)
        except OSError:
            return 0

    def stats(self) -> dict:
        data = self.load()
        items = data.get("items") or {}
        return {"cacheDir": str(self.cache_dir or ""),
                "indexPath": str(self.index_path or ""),
                "embsPath": str(self.embs_path or ""),
                "modelsDir": str(self.models_dir or ""),
                "backend": data.get("backend"),
                "dim": int(data.get("dim") or 0),
                "count": len(items),
                "indexBytes": self._bytes(self.index_path) if self.index_path else 0,
                "embsBytes": self._bytes(self.embs_path) if self.embs_path else 0,
                "library": self.library,
                "searches": self._stats["searches"],
                "lastMs": self._stats["lastMs"],
                "lastError": self._stats["lastError"]}

    def status(self, items=None, order=None) -> dict:
        """GET /api/semantic/status 的 data：可用性 + 索引统计 + 建索引进度。

        building / progress 必须先取：建索引线程收尾时是「load(force=True) → 放开
        building」，而 status 里可用性和进度是两次独立读取 —— 反过来读会跨在收尾两侧，
        出现 available:false 配 building:false（轮询方据此认为结果可读，读到空壳）。
        另外若索引文件已落地、TTL 缓存里却还是空壳（同一竞态的另一种表现），强制重读一次。
        """
        with self._lock:
            building = bool(self._progress.get("building"))
            prog = dict(self._progress)
        data = self.load()
        if (not building and not (data.get("items") or {})
                and self.index_path and self.index_path.is_file()):
            data = self.load(force=True)
        av = self.available()
        st = self.stats()
        inc = self.ensure(items, order) if items else {"total": 0, "indexed": 0,
                                                       "missing": 0, "stale": 0}
        out = dict(st)
        out.update({"available": bool(av.get("ok")), "reason": av.get("reason"),
                    "message": av.get("message") or "",
                    "count": av.get("count", st.get("count")),
                    "backend": av.get("backend") or st.get("backend"),
                    "items": inc,
                    "building": building,
                    "progress": prog,
                    "worker": {"python": self._worker_py(), "script": str(self.worker)},
                    "depsDir": str(self.deps_dir or "")})
        return out

    # ---- 建索引（后台子进程）----
    def build_progress(self) -> dict:
        return dict(self._progress)

    def build_start(self, limit: int = 0, force: bool = False, fake: bool = False) -> dict:
        """起 worker 建 / 增量更新索引（后台线程读它的 JSON 行事件）。"""
        if not self.cache_dir:
            return {"ok": False, "code": "no_cache", "message": "未配置语义缓存目录"}
        with self._build_lock:
            if self._progress.get("building"):
                return {"ok": False, "code": "busy", "message": "已经在建索引"}
            try:
                self.cache_dir.mkdir(parents=True, exist_ok=True)
            except OSError as e:
                return {"ok": False, "code": "cache_unwritable",
                        "message": "%s: %s" % (type(e).__name__, e)}
            args = ["build", "--lib", str(self.library or ""), "--cache", str(self.cache_dir),
                    "--base", str(self.base_dir or ""), "--limit", str(int(limit or 0))]
            if force:
                args.append("--force")
            if fake:
                args.append("--fake")
            if not fake:
                ev = self.probe()
                if not ev.get("ok"):
                    return {"ok": False, "code": "runtime_missing",
                            "message": "语义运行时未安装（%s）" % (ev.get("reason") or "缺少依赖")}
                if not ev.get("modelsReady"):
                    return {"ok": False, "code": "model_missing",
                            "message": "CLIP 模型文件缺失（%s）" % (ev.get("missing") or "")}
            try:
                proc = subprocess.Popen(self._cmd(args), stdout=subprocess.PIPE,
                                        stderr=subprocess.DEVNULL, text=True,
                                        encoding="utf-8", errors="replace",
                                        env=self._env(), cwd=str(HERE))
            except OSError as e:
                return {"ok": False, "code": "spawn_failed",
                        "message": "%s: %s" % (type(e).__name__, e)}
            with self._lock:
                self._proc = proc
                self._progress = {"building": True, "phase": "starting", "done": 0,
                                  "total": 0, "skipped": 0, "cached": 0,
                                  "startedAt": time.time(), "error": None,
                                  "fake": bool(fake), "limit": int(limit or 0)}
            t = threading.Thread(target=self._read_build, args=(proc,), daemon=True)
            self._reader = t
            t.start()
            return {"ok": True, "pid": proc.pid, "fake": bool(fake),
                    "progress": self.build_progress()}

    def _read_build(self, proc) -> None:
        """读 worker 的 JSON 行：progress 事件更新进度，done/error 收尾并重载索引。

        `building` 要等 load(force=True) 之后才置 False：轮询方（/api/semantic/status）
        一旦看到 building:false 就认为结果可读，若此时索引还没重载，它会读到空表并
        探到 runtime_missing，把刚建好的索引误报成不可用（实测过这个竞态）。
        """
        ended = None            # worker 自报的收尾事件：done / error
        try:
            for line in proc.stdout or ():
                line = line.strip()
                if not line.startswith("{"):
                    continue
                try:
                    ev = json.loads(line)
                except ValueError:
                    continue
                t = ev.get("t")
                if t == "progress":
                    with self._lock:
                        self._progress.update(
                            {"phase": ev.get("phase") or "scan",
                             "done": int(ev.get("done") or 0),
                             "total": int(ev.get("total") or 0),
                             "skipped": int(ev.get("skipped") or 0),
                             "cached": int(ev.get("cached") or 0)})
                elif t == "done":
                    ended = "done"
                    with self._lock:
                        self._progress.update(
                            {"phase": "done",
                             "done": int(ev.get("count") or 0),
                             "total": int(ev.get("total") or 0),
                             "skipped": int(ev.get("skipped") or 0),
                             "cached": int(ev.get("cached") or 0),
                             "error": None, "seconds": ev.get("seconds")})
                elif t == "error":
                    ended = "error"
                    with self._lock:
                        self._progress.update({"phase": "error",
                                               "error": ev.get("message") or ev.get("code")})
        finally:
            try:
                proc.stdout.close()
            except Exception:
                pass
            try:
                proc.wait(timeout=5)
            except Exception:
                pass
            # 先重载索引，再放开 building（顺序即语义：building:false ⇒ 结果可读）。
            self.load(force=True)
            self._ensure_embs()
            with self._lock:
                self._proc = None
                self._progress["building"] = False
                if ended is None and self._progress.get("phase") != "cancelled":
                    self._progress.update({"phase": "exited",
                                           "error": self._progress.get("error") or "子进程提前退出"})

    def build_cancel(self) -> dict:
        with self._lock:
            proc = self._proc
        if proc is None or proc.poll() is not None:
            return {"ok": False, "code": "not_running", "message": "没有在跑的建索引任务"}
        ok, err = terminate_worker_proc(proc)
        if not ok:
            return {"ok": False, "code": "kill_failed", "message": err or "终止失败"}
        with self._lock:
            self._progress.update({"building": False, "phase": "cancelled",
                                   "error": None})
        return {"ok": True}


if __name__ == "__main__":   # 手工检查用：python -X utf8 src/eagle_semantic.py <库> [状态根]
    import argparse
    ap = argparse.ArgumentParser(description="语义索引状态速查")
    ap.add_argument("library")
    ap.add_argument("--base", default=None)
    ap.add_argument("--fake", action="store_true", help="只查假索引路径")
    a = ap.parse_args()
    base = Path(a.base) if a.base else None
    sem = SemanticIndex(base / library_key(a.library) if base else None,
                        base_dir=base, library=a.library)
    print(json.dumps(sem.status(), ensure_ascii=False, indent=2))
