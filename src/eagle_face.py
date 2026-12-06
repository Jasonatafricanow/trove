#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_face —— 人脸索引的**元数据侧**（库外派生缓存，纯标准库）

与 ThumbProvider（src/eagle_thumb.py）同构：缓存目录由 server.py 注入（--face-cache），
库内一个字节都不写，随时可清。

职责边界（决策 50）：
    eagle_face.py   索引的读 / 查询 / 命名 / 状态 / 进度 / 起停 worker —— **只用标准库**
    face_worker.py  检测 / 对齐 / 嵌入 / 聚类 / 合并 / 拆分 —— 唯一 import numpy 与
                    onnxruntime 的地方，跑在独立子进程里

为什么这么切：主服务（server.py）零第三方依赖是项目铁律，缺运行时必须是「能力整体
降级」而不是启动即崩；DirectML 实测会在动态尺寸上静默崩溃，进程隔离才杀得掉。

缓存布局（全部在库外）：
    <cache>/index.json            条目 / 人脸 / 人物 / assign（人可读，主服务读它）
    <cache>/embs.npy              [N 脸; P 质心] x dim 的 float32（只有 worker 读）
    <cache>/crops/<pid>.webp      人物封面
    <cache>/runtime/deps/         pip install --target 的 onnxruntime + numpy
    <cache>/runtime/models/       onnx 模型 + models.json 清单

对外（server.py 只碰这些）：
    FaceIndex.available()      运行时 / 模型 / 索引三层就绪状态（带原因）
    FaceIndex.people_of(iid)   条目 -> 人物标签列表（喂给条件 DSL 的 _people 字段）
    FaceIndex.people()         人物清单
    FaceIndex.item_faces(iid)  条目 -> 人脸框 + 人物
    FaceIndex.status()         /api/face/status 的载荷
    FaceIndex.scan_start / scan_cancel / scan_progress
    FaceIndex.rename_person / merge_people / split_person
    FaceIndex.crop_path / cache_stats / cache_clear
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path

from eagle_worker_client import (
    build_worker_cmd,
    resolve_worker_python,
    run_worker_json,
    terminate_worker_proc,
    worker_env,
)

HERE = Path(__file__).resolve().parent

# 人物默认标签：没起名的人也要能在条件里被选中，用稳定序号当名字
DEFAULT_LABEL = "人物 %d"

# 能力探测快照的保鲜期（秒）：装完运行时 / 模型后最多这么久就能自愈，
# 不再像以前那样一个进程内永远读第一次的快照。
_PROBE_TTL = 5.0
# scan_start 的启动占位：Popen 在锁外（可能阻塞），先占位才不会让两个并发请求各起一个 worker
_STARTING = object()


def _norm_lib(p) -> str:
    """库路径比较用：委托 eagle_platform.norm_path。"""
    from eagle_platform import norm_path
    return norm_path(p)


def library_key(path) -> str:
    """一个库一个索引目录名（sha1 前 12 位）：换库/改名都不会串到别的库。"""
    from eagle_platform import library_key as _lib_key
    return _lib_key(path, length=12)


class FaceIndex:
    """一个人脸索引实例 = 一个缓存目录。线程安全（ThreadingHTTPServer 一个请求一线程）。"""

    def __init__(self, cache_dir, worker_py=None, base_dir=None, library=None) -> None:
        # cache_dir = 这个库自己的索引目录（index.json / embs.npy / crops）
        # base_dir  = 共用根（runtime/deps + runtime/models 几百 MB，不按库复制）
        self.cache_dir = Path(cache_dir).expanduser().resolve() if cache_dir else None
        self.base_dir = (Path(base_dir).expanduser().resolve() if base_dir
                         else self.cache_dir)
        self.library = str(library) if library else None
        self._other_library = None
        self.worker = Path(worker_py) if worker_py else HERE / "face_worker.py"
        self._lock = threading.RLock()
        self._data = None
        self._data_mtime = 0.0
        self._checked_at = 0.0
        self._labels = {}
        self._person_items: dict[str, list[str]] = {}
        self._person_counts: dict[str, int] = {}
        self._person_faces: dict[str, list[dict]] = {}
        self._probe = None
        self._probe_at = 0.0
        self._stats = None            # cache_stats 的结果（见那里的 TTL 说明）
        self._stats_at = 0.0
        self._proc = None
        self._reader = None
        self._stderr = []
        self._progress = {"running": False, "done": 0, "total": 0, "faces": 0,
                          "phase": "idle", "startedAt": 0.0, "error": None}

    # ---- 路径 ----
    @property
    def index_path(self) -> Path:
        return self.cache_dir / "index.json" if self.cache_dir else None

    @property
    def deps_dir(self) -> Path:
        return self.base_dir / "runtime" / "deps" if self.base_dir else None

    @property
    def models_dir(self) -> Path:
        return self.base_dir / "runtime" / "models" if self.base_dir else None

    @property
    def crops_dir(self) -> Path:
        return self.cache_dir / "crops" if self.cache_dir else None

    def crop_path(self, pid: str):
        """人物封面文件路径（可能不存在 —— 前端退回条目缩略图）。"""
        if not self.crops_dir:
            return None
        p = self.crops_dir / ("%s.webp" % pid)
        return p if p.is_file() else None

    # ---- 子进程（委托 eagle_worker_client）----
    def _env(self) -> dict:
        return worker_env(self.deps_dir)

    def _worker_py(self) -> str:
        """跑 face_worker 的解释器：EAGLE_FACE_PYTHON → <base>/runtime/python.txt → 当前解释器。"""
        return resolve_worker_python(self.base_dir, "EAGLE_FACE_PYTHON")

    def _cmd(self, args) -> list:
        return build_worker_cmd(self._worker_py(), self.worker, args)

    def _run(self, args, timeout: float = 120.0):
        """跑一次短命令（probe / edit），返回最后一行 JSON 事件。"""
        if not self.cache_dir:
            return {"t": "error", "code": "no_cache", "message": "没有配置人脸缓存目录"}
        return run_worker_json(self._cmd(args), env=self._env(), cwd=HERE, timeout=timeout)

    def probe(self, refresh: bool = False) -> dict:
        """运行时能力探测（_PROBE_TTL 秒内复用快照；refresh=True 强制重探）。

        TTL 是「装完运行时 / 模型」的自愈窗口：以前快照一个进程内永不失效，装好了
        也一直报 runtime_missing；--face-cache 变更后仍可由调用方 refresh。
        """
        with self._lock:
            if (self._probe is not None and not refresh
                    and time.time() - self._probe_at < _PROBE_TTL):
                return self._probe
        ev = self._run(["probe", "--cache", str(self.base_dir),
                        "--models", str(self.models_dir)], timeout=60)
        with self._lock:
            self._probe = ev
            self._probe_at = time.time()
        return ev

    # ---- 可用性 ----
    def available(self, refresh: bool = False) -> dict:
        """三层就绪：运行时（deps + onnxruntime）→ 模型 → 索引。任何一层缺都带原因。

        refresh=True 强制重探运行时（装完运行时 / 模型后不必重启进程）；
        默认调用与返回形状不变。
        """
        if not self.cache_dir:
            return {"ok": False, "reason": "no_cache", "message": "未配置人脸缓存目录"}
        ev = self.probe(refresh=refresh)
        if not ev.get("ok"):
            return {"ok": False, "reason": "runtime_missing",
                    "message": "人脸运行时未安装（%s）" % (ev.get("reason") or "onnxruntime 不可用"),
                    "deps": str(self.deps_dir), "depsReady": self.deps_dir.is_dir()}
        if not ev.get("modelsReady"):
            return {"ok": False, "reason": "model_missing",
                    "message": "模型文件缺失（%s）" % (ev.get("pack") or ""),
                    "models": str(self.models_dir), "pack": ev.get("pack")}
        if not self.index_path.is_file():
            return {"ok": False, "reason": "index_missing", "message": "人脸索引还没有建立",
                    "pack": ev.get("pack"), "providers": ev.get("providers") or []}
        if not self.load() and self._other_library:
            return {"ok": False, "reason": "index_other_library",
                    "message": "这个库还没有人脸索引（目录里的索引属于 %s）" % self._other_library,
                    "pack": ev.get("pack"), "providers": ev.get("providers") or []}
        return {"ok": True, "reason": None, "pack": ev.get("pack"),
                "providers": ev.get("providers") or [], "ort": ev.get("ort")}

    # ---- 读索引 ----
    def load(self, force: bool = False) -> dict:
        """读 index.json（按 mtime 失效）。文件不存在返回空壳，不抛。"""
        p = self.index_path
        now = time.time()
        # TTL 判断必须排在 is_file/stat **之前**：people_of 是热路径（每条目一次），
        # 怨那 10265 条就是 20542 次文件系统调用（本机每次 ≈105µs，合计 2.1s）。
        # 先打文件系统再判 TTL 等于白打 —— 挪到前面之后 refresh_derived 从 2.07s 到 0.03s。
        # _checked_at 的含义是「最后一次真正打过文件系统的时间」，这里不更新它，
        # 否则连续调用会把窗口一直往后推，等于永不过期。
        with self._lock:
            if not force and now - self._checked_at < 1.0:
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
                # 索引没变：这次已经打过文件系统，记下时间让后面 1 秒走快路径。
                self._checked_at = now
                return self._data
        try:
            data = json.loads(p.read_text(encoding="utf-8"))
        except Exception:
            with self._lock:
                self._checked_at = now   # 坏文件也别每条目重读重解一遍
            return {}
        if not isinstance(data, dict):
            with self._lock:
                self._checked_at = now
            return {}
        other = data.get("library")
        if self.library and other and _norm_lib(other) != _norm_lib(self.library):
            # 索引是别的库的（手工指错目录 / 换库）：当没有索引，绝不把别人的人物数报上来。
            # 这里也要记 _checked_at：people_of 是热路径（每条目一次），不记就会每条目
            # 重读重解一遍 index.json（真库 1502 条 × 1.5MB 实测 28.4s）。
            with self._lock:
                self._data = None
                self._other_library = str(other)
                self._checked_at = now
            return {}
        with self._lock:
            self._other_library = None
        labels = {}
        for pl in data.get("people") or []:
            if isinstance(pl, dict) and pl.get("id"):
                labels[str(pl["id"])] = self.label(pl)
        # 一次性预建人物反查表，让 people() / person_items() / item_faces() / person_faces() 均 O(1)
        p_items: dict[str, list[str]] = {}
        for iid, pids in (data.get("assign") or {}).items():
            siid = str(iid)
            for pid in pids:
                p_items.setdefault(str(pid), []).append(siid)
        p_counts = {pid: len(lst) for pid, lst in p_items.items()}
        p_faces: dict[str, list[dict]] = {}
        for r, f in enumerate(data.get("faces") or []):
            pid = str(f.get("p"))
            p_faces.setdefault(pid, []).append({
                "row": r, "item": f.get("i"), "box": f.get("b"),
                "score": f.get("q"), "width": f.get("w"),
                "cover": bool(f.get("cover")),
            })
        with self._lock:
            self._data = data
            self._labels = labels
            self._person_items = p_items
            self._person_counts = p_counts
            self._person_faces = p_faces
            self._data_mtime = mt
            self._checked_at = time.time()
        return data

    @staticmethod
    def label(person: dict) -> str:
        """人物的展示标签：起过名就用名字，否则用稳定序号。"""
        name = str(person.get("name") or "").strip()
        return name or (DEFAULT_LABEL % int(person.get("seq") or 0))

    def ready(self) -> bool:
        return bool(self.load())

    # ---- 查询 ----
    def people_of(self, iid: str) -> list:
        """条目 -> 人物标签列表。**热路径**：Library.load_items 每条都要调，必须 O(1)。"""
        data = self.load()
        if not data:
            return []
        pids = (data.get("assign") or {}).get(iid)
        if not pids:
            return []
        labels = self._labels
        return [labels.get(str(p), str(p)) for p in pids]

    def person_items(self, pid: str) -> list:
        """人物 -> 条目 id 列表（按索引顺序）。O(1) 命中预建反查表。"""
        if not self.load():
            return []
        return list(self._person_items.get(str(pid), ()))

    def people(self, sort: str = "count") -> list:
        """人物清单：id / 名字 / 标签 / 张数 / 封面（含封面所在条目 id）。"""
        data = self.load()
        if not data:
            return []
        faces = data.get("faces") or []
        counts = self._person_counts
        # 单次 scandir 列出 crops/ 已有封面集合，替代对 1500+ 人物逐个 is_file() stat
        crop_set: set[str] = set()
        cdir = self.crops_dir
        if cdir and cdir.is_dir():
            try:
                with os.scandir(cdir) as it:
                    for e in it:
                        if e.name.endswith(".webp") and e.is_file():
                            crop_set.add(e.name[:-5])
            except OSError:
                pass
        out = []
        for pl in data.get("people") or []:
            pid = str(pl.get("id"))
            cover = int(pl.get("cover") or 0)
            out.append({"id": pid, "name": str(pl.get("name") or ""),
                        "label": self.label(pl), "seq": int(pl.get("seq") or 0),
                        "faces": int(pl.get("n") or 0),
                        "items": counts.get(pid, 0),
                        "coverItem": faces[cover]["i"] if 0 <= cover < len(faces) else None,
                        "coverRow": cover,
                        "hasCrop": pid in crop_set})
        if sort == "name":
            out.sort(key=lambda p: (p["label"], -p["items"]))
        else:
            out.sort(key=lambda p: (-p["items"], p["seq"]))
        return out

    def item_faces(self, iid: str) -> list:
        """条目 -> 人脸框（含行号，供合并/拆分与检查器叠加）。O(该图人脸数)。"""
        data = self.load()
        if not data:
            return []
        rec = (data.get("items") or {}).get(iid) or {}
        faces = data.get("faces") or []
        labels = self._labels
        counts = self._person_counts
        out = []
        for r in rec.get("r") or []:
            if 0 <= r < len(faces):
                f = faces[r]
                pid = str(f.get("p"))
                out.append({"row": r, "box": f.get("b"), "score": f.get("q"),
                            "width": f.get("w"), "person": f.get("p"),
                            "label": labels.get(pid, ""),
                            "items": counts.get(pid, 0)})
        return out

    def person_faces(self, pid: str) -> list:
        """某个人物的全部人脸（拆分 UI 用）：条目 id + 行号 + 框 + 分数。O(1) 命中预建表。"""
        if not self.load():
            return []
        return [dict(r) for r in self._person_faces.get(str(pid), ())]

    def status(self) -> dict:
        """给 /api/face/status 的完整载荷（可用性 + 索引摘要 + 进度 + 缓存占用）。"""
        av = self.available()
        # 索引内容与运行时能力是两件事：运行时没了，已经建好的索引照样能筛能分组，
        # 所以这里不按 available 去屏蔽 index 块（否则降级时前端连「有多少人」都看不到）。
        data = self.load()
        counts = (data.get("counts") or {}) if data else {}
        return {
            "available": bool(av.get("ok")),
            "reason": av.get("reason"),
            "message": av.get("message"),
            "pack": av.get("pack"),
            "providers": av.get("providers") or [],
            "index": {
                "built": data.get("built"),
                "library": data.get("library"),
                "model": data.get("model") or {},
                "params": data.get("params") or {},
                "counts": counts,
                "timing": data.get("timing") or {},
            } if data else None,
            "progress": self.scan_progress(),
            "cache": self.cache_stats(),
        }

    # ---- 扫描（后台子进程 + 进度）----
    def scan_progress(self) -> dict:
        with self._lock:
            p = dict(self._progress)
            if p.get("running") and p.get("startedAt"):
                p["elapsed"] = round(time.time() - p["startedAt"], 1)
            return p

    def _scan_busy(self) -> bool:
        """是否有扫描在跑（含 scan_start 的启动占位）。调用方需持有 self._lock。"""
        p = self._proc
        if p is None:
            return False
        if p is _STARTING:
            return True
        try:
            return p.poll() is None
        except OSError:
            return False

    def _start_slot_release(self) -> None:
        """释放 scan_start 的启动占位（只在占位还是自己时释放）。"""
        with self._lock:
            if self._proc is _STARTING:
                self._proc = None

    def scan_start(self, lib, limit: int = 0, force: bool = False,
                   device: str = "auto", on_done=None) -> dict:
        """起一个后台扫描。同一时刻只允许一个（重复调用返回已在跑的那个）。"""
        with self._lock:
            if self._scan_busy():
                return {"ok": False, "code": "busy", "message": "扫描已经在跑",
                        "progress": dict(self._progress)}
            # 占位：Popen 在锁外（可能阻塞），没有它两个并发请求会各起一个 worker
            self._proc = _STARTING
        av = self.available()
        if not av.get("ok") and av.get("reason") == "runtime_missing":
            self._start_slot_release()
            return {"ok": False, "code": "runtime_missing", "message": av.get("message")}
        if not self.cache_dir:
            self._start_slot_release()
            return {"ok": False, "code": "no_cache", "message": "未配置人脸缓存目录"}
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        args = ["scan", "--lib", str(lib), "--cache", str(self.cache_dir),
                "--models", str(self.models_dir)]
        if limit:
            args += ["--limit", str(int(limit))]
        if force:
            args += ["--force"]
        if device and device != "auto":
            args += ["--device", str(device)]
        try:
            proc = subprocess.Popen(self._cmd(args), stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, text=True, encoding="utf-8",
                                    errors="replace", env=self._env(), cwd=str(HERE),
                                    bufsize=1)
        except OSError as e:
            self._start_slot_release()
            return {"ok": False, "code": "spawn_failed",
                    "message": "%s: %s" % (type(e).__name__, e)}
        with self._lock:
            self._proc = proc
            self._stderr = []
            self._progress = {"running": True, "done": 0, "total": 0, "faces": 0,
                              "phase": "starting", "startedAt": time.time(), "error": None,
                              "library": str(lib), "elapsed": 0.0}
        self._reader = threading.Thread(target=self._read_scan, args=(proc, on_done),
                                        daemon=True)
        self._reader.start()
        return {"ok": True, "started": True}

    def _read_scan(self, proc, on_done=None) -> None:
        """读 worker 的 stdout JSON Lines，滚动更新进度；进程结束后重载索引。

        on_done：扫描成功后回调（server 用它把新的 _people 刷进已加载的库，
        不必重读 1500+ 个 metadata.json）。
        """
        try:
            for line in proc.stdout:
                line = line.strip()
                if not line.startswith("{"):
                    continue
                try:
                    ev = json.loads(line)
                except ValueError:
                    continue
                t = ev.get("t")
                with self._lock:
                    if t == "start":
                        self._progress.update(phase="scanning", total=ev.get("todo") or 0,
                                              reuse=ev.get("reuse") or 0, done=0, faces=0)
                    elif t == "progress":
                        self._progress.update(phase="scanning", done=ev.get("done") or 0,
                                              total=ev.get("total") or 0,
                                              faces=ev.get("faces") or 0)
                    elif t == "skip":
                        self._progress.setdefault("skipped", []).append(ev.get("id"))
                    elif t == "error":
                        self._progress.update(error=ev.get("message") or ev.get("code"))
                    elif t == "done":
                        self._progress.update(phase="done", done=ev.get("scanned") or 0,
                                              total=ev.get("scanned") or 0,
                                              faces=ev.get("faces") or 0,
                                              people=ev.get("people") or 0)
        except Exception:
            pass
        try:
            err = proc.stderr.read() or ""
        except Exception:
            err = ""
        code = proc.wait()
        with self._lock:
            self._progress.update(running=False,
                                  phase="done" if code == 0 else "failed",
                                  code=code,
                                  error=self._progress.get("error") or (err.strip()[-400:] or None),
                                  elapsed=round(time.time() - (self._progress.get("startedAt") or time.time()), 1))
            if self._proc is proc:      # 别清掉后起的那个扫描
                self._proc = None
        if code == 0:
            self.load(force=True)
            with self._lock:
                self._probe = None      # 索引变了，能力快照作废
            if callable(on_done):
                try:
                    on_done()
                except Exception:
                    pass

    def scan_cancel(self) -> dict:
        with self._lock:
            proc = self._proc
        if proc is None or proc is _STARTING or proc.poll() is not None:
            return {"ok": False, "code": "not_running", "message": "没有在跑的扫描"}
        terminate_worker_proc(proc)
        return {"ok": True, "cancelled": True}

    # ---- 改名 / 合并 / 拆分 ----
    def rename_person(self, pid: str, name: str) -> dict:
        """给人物起名（只写库外索引，不动库 —— 决策 53）。空名 = 恢复默认标签。"""
        pid = str(pid or "")
        name = str(name or "").strip()
        if len(name) > 60:
            return {"ok": False, "code": "bad_request", "message": "名字太长（上限 60 字）"}
        data = self.load()
        if not data:
            return {"ok": False, "code": "no_index", "message": "人脸索引还没建立"}
        hit = None
        for pl in data.get("people") or []:
            if str(pl.get("id")) == pid:
                hit = pl
                break
        if hit is None:
            return {"ok": False, "code": "not_found", "message": "没有这个人物：%s" % pid}
        hit["name"] = name
        if not self._write_index(data):
            return {"ok": False, "code": "write_failed", "message": "索引写入失败"}
        self.load(force=True)
        return {"ok": True, "id": pid, "name": name, "label": self.label(hit)}

    def _write_index(self, data: dict) -> bool:
        """原子替换 index.json（复用 eagle_atomic 的写锁与重试）。"""
        try:
            from eagle_atomic import atomic_write_json
            atomic_write_json(data, self.index_path)
            return True
        except Exception:
            return False

    def merge_people(self, src: str, dst: str) -> dict:
        ev = self._run(["edit", "--cache", str(self.cache_dir), "--op", "merge",
                        "--src", str(src), "--dst", str(dst)], timeout=120)
        if ev.get("t") == "done":
            self.load(force=True)
            return {"ok": True, "people": ev.get("people")}
        return {"ok": False, "code": ev.get("code") or "failed",
                "message": ev.get("message") or "合并失败"}

    def split_person(self, pid: str, rows) -> dict:
        ev = self._run(["edit", "--cache", str(self.cache_dir), "--op", "split",
                        "--person", str(pid),
                        "--rows", ",".join(str(int(r)) for r in rows)], timeout=120)
        if ev.get("t") == "done":
            self.load(force=True)
            return {"ok": True, "people": ev.get("people")}
        return {"ok": False, "code": ev.get("code") or "failed",
                "message": ev.get("message") or "拆分失败"}

    def move_faces(self, pid: str, rows, dst: str) -> dict:
        """把 pid 名下选定的若干张脸改挂到 dst 名下（行级合并；索引在库外）。"""
        ev = self._run(["edit", "--cache", str(self.cache_dir), "--op", "move",
                        "--person", str(pid),
                        "--rows", ",".join(str(int(r)) for r in rows),
                        "--dst", str(dst)], timeout=120)
        if ev.get("t") == "done":
            self.load(force=True)
            return {"ok": True, "people": ev.get("people")}
        return {"ok": False, "code": ev.get("code") or "failed",
                "message": ev.get("message") or "移动失败"}

    # ---- 缓存占用 ----
    def cache_stats(self, ttl: float = 30.0) -> dict:
        """缓存占用。

        deps 里是 onnxruntime 的几千个文件，遍历一次要 1 秒以上 —— 而 /api/face/status
        会被人物面板按秒轮询，每轮都重算会让面板一卡一卡。所以结果带 TTL 缓存；
        清缓存 / 装完运行时这类会改变占用的动作自己调 cache_stats(ttl=0) 重算。
        """
        with self._lock:
            if self._stats is not None and ttl > 0 and time.time() - self._stats_at < ttl:
                return dict(self._stats)
        out = {"dir": str(self.cache_dir) if self.cache_dir else None,
               "indexBytes": 0, "embsBytes": 0, "cropsBytes": 0, "crops": 0,
               "depsBytes": 0, "modelsBytes": 0}
        if not self.cache_dir:
            return out
        def _size(p):
            try:
                return p.stat().st_size
            except OSError:
                return 0
        def _dir_size(d):
            """os.scandir 递归：Windows 上比 Path.rglob + is_file 快一个量级
            （后者每个条目都额外 stat 一次，而且会把目录也当成候选）。"""
            total = 0
            stack = [str(d)]
            while stack:
                try:
                    with os.scandir(stack.pop()) as it:
                        for e in it:
                            try:
                                if e.is_dir(follow_symlinks=False):
                                    stack.append(e.path)
                                elif e.is_file(follow_symlinks=False):
                                    total += e.stat(follow_symlinks=False).st_size
                            except OSError:
                                pass
                except OSError:
                    pass
            return total
        out["indexBytes"] = _size(self.index_path)
        out["embsBytes"] = _size(self.cache_dir / "embs.npy")
        if self.crops_dir and self.crops_dir.is_dir():
            out["crops"] = sum(1 for _ in self.crops_dir.glob("*.webp"))
            out["cropsBytes"] = _dir_size(self.crops_dir)
        if self.deps_dir and self.deps_dir.is_dir():
            out["depsBytes"] = _dir_size(self.deps_dir)
        if self.models_dir and self.models_dir.is_dir():
            out["modelsBytes"] = _dir_size(self.models_dir)
        out["totalBytes"] = (out["indexBytes"] + out["embsBytes"] + out["cropsBytes"]
                             + out["depsBytes"] + out["modelsBytes"])
        with self._lock:
            self._stats = out
            self._stats_at = time.time()
        return dict(out)

    def cache_clear(self, keep_runtime: bool = True) -> dict:
        """清掉索引与封面。默认保留运行时与模型（那是几百 MB 的下载）。"""
        if not self.cache_dir:
            return {"ok": False, "code": "no_cache", "message": "未配置人脸缓存目录"}
        with self._lock:
            if self._scan_busy():
                return {"ok": False, "code": "busy", "message": "扫描进行中，先取消再清"}
        freed = 0
        for p in (self.index_path, self.cache_dir / "embs.npy"):
            try:
                freed += p.stat().st_size
                p.unlink()
            except OSError:
                pass
        if self.crops_dir and self.crops_dir.is_dir():
            for f in self.crops_dir.glob("*.webp"):
                try:
                    freed += f.stat().st_size
                    f.unlink()
                except OSError:
                    pass
        if not keep_runtime:
            for d in (self.deps_dir, self.models_dir):
                if d and d.is_dir():
                    try:
                        shutil.rmtree(d, ignore_errors=True)
                    except OSError:
                        pass
        self.load(force=True)
        with self._lock:
            self._data = None
            self._labels = {}
            self._probe = None
            self._stats = None          # 占用变了，别让 TTL 缓存把旧数字端出去
        return {"ok": True, "freedBytes": freed,
                "cache": self.cache_stats(ttl=0), "keepRuntime": bool(keep_runtime)}
