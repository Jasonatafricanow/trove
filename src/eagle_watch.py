#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_watch —— 监视文件夹（轮询式自动导入）的配置与后台扫描器。

职责
    WatchStore  监视配置（目录列表 / 扫描间隔 / 开关）的 JSON 原子读写。
    Watcher     后台线程：每 interval 秒递归扫描全部监视目录，把「上一轮扫描
                之后新增或 mtime 变化的、扩展名在白名单里的文件」交给注入的
                import_fn 入库。

设计边界（刻意的，不要「顺手」放宽）
    * **默认关闭**：配置文件不存在 / 坏掉时一律回落成 enabled=False、dirs=[]。
      必须由用户显式添加目录并打开开关，模块绝不自动启用任何目录。
    * **一轮只跑一次扫描**：单线程 + 非阻塞扫描锁；上一次没结束就直接跳过这一轮，
      不排队、不重叠。
    * **import_fn 抛异常不会让线程死**：异常记进 lastError，线程继续下一轮；
      并且这一轮**不推进基线**，失败的候选文件下一轮还会重试，不会静默丢文件。
    * **只认扩展名白名单**：白名单就是 eagle_types.EXT_CLASS（项目唯一那张扩展名
      表，不另建第二张）。临时后缀（.part / .crdownload / .tmp 等）不在表里，
      因此天然被排除。
    * **第一轮会把目录里已有的文件导入一次**：基线为空时所有匹配文件都算「没见过」。
      之后只有新增或 mtime 变化的文件会被再次交给 import_fn。

局限（如实告知，不要假装它是实时的）
    1. 轮询不是实时：文件最长要等一个扫描间隔才被发现（默认 30 秒）。
    2. 两次扫描之间「出现又消失」的短命临时文件会被漏掉——这正是用轮询而不是
       文件系统监听必须承认的代价（README:486-489、方案 §4.7①）。
    3. 只按 mtime 判定改动：mtime 被改回旧值、或内容变了但 mtime 不变的文件不会
       被发现。
    4. 不同文件系统的 mtime 精度不同，极快连续写入可能只算一次改动。

用法（由 server 侧接线）：
    store = WatchStore(state_dir / "watch.json")
    w = Watcher(store, import_fn=some_import)   # import_fn(paths) -> int | dict
    w.start()                                   # 线程守护，stop() 干净退出
    w.status()                                  # {enabled, dirs, interval, ...}
"""

from __future__ import annotations

import os
import threading
from pathlib import Path

from eagle_atomic import atomic_write_json, jload, now_ms
from eagle_platform import is_junk_name
from eagle_types import EXT_CLASS, norm_ext

__all__ = ["WatchStore", "Watcher", "WATCH_EXTS",
           "DEFAULT_INTERVAL", "MIN_INTERVAL", "MAX_INTERVAL"]

# 扫描间隔（秒）：默认 30，允许 5..3600。前端不暴露 interval，改配置文件即可。
DEFAULT_INTERVAL = 30
MIN_INTERVAL = 5
MAX_INTERVAL = 3600

# 白名单 = eagle_types 的唯一扩展名表；认不出的扩展名（含临时后缀）不进监视。
WATCH_EXTS = frozenset(EXT_CLASS)


class WatchStore:
    """监视配置的原子读写。文件不存在 / 坏掉 → 默认（关闭、空目录）。"""

    @staticmethod
    def defaults() -> dict:
        return {"enabled": False, "dirs": [], "interval": DEFAULT_INTERVAL}

    def __init__(self, prefs_path):
        # prefs_path 为空 = 「没有配置文件」的空实例（与 FaceIndex(None) /
        # BackupStore(None) 同口径）：一律回默认配置，且**一个字节都不写盘**。
        # 所以 handler 里不必判 None，测试不设它也不会 AttributeError。
        self.path = Path(prefs_path) if prefs_path else None
        self._lock = threading.Lock()
        self._cache: dict | None = None
        self._cache_mtime_ns: int | None = None
        self._listeners: list = []

    def add_listener(self, fn) -> None:
        with self._lock:
            self._listeners.append(fn)

    def _notify(self) -> None:
        with self._lock:
            cbs = list(self._listeners)
        for fn in cbs:
            try:
                fn()
            except Exception:
                pass

    @staticmethod
    def _normalize(raw) -> dict:
        if not isinstance(raw, dict):
            raw = {}
        raw_dirs = raw.get("dirs")
        dirs = []
        for d in (raw_dirs if isinstance(raw_dirs, (list, tuple)) else []):
            s = str(d or "").strip()
            if s and s not in dirs:
                dirs.append(s)
        try:
            iv = int(raw.get("interval") or 0)
        except (TypeError, ValueError):
            iv = 0
        if iv <= 0:
            iv = DEFAULT_INTERVAL
        iv = max(MIN_INTERVAL, min(MAX_INTERVAL, iv))
        return {"enabled": bool(raw.get("enabled")), "dirs": dirs, "interval": iv}

    def _load_locked(self) -> dict:
        if self.path is None:
            return self.defaults()
        try:
            mt = self.path.stat().st_mtime_ns
        except OSError:
            self._cache = None
            self._cache_mtime_ns = None
            return self.defaults()
        if self._cache is not None and self._cache_mtime_ns == mt:
            return {"enabled": self._cache["enabled"],
                    "dirs": list(self._cache["dirs"]),
                    "interval": self._cache["interval"]}
        try:
            raw = jload(self.path)
        except Exception:
            return self.defaults()
        norm = self._normalize(raw)
        self._cache = norm
        self._cache_mtime_ns = mt
        return {"enabled": norm["enabled"], "dirs": list(norm["dirs"]), "interval": norm["interval"]}

    def _write_locked(self, norm: dict) -> dict:
        if self.path is not None:
            atomic_write_json(norm, self.path)
            try:
                self._cache_mtime_ns = self.path.stat().st_mtime_ns
            except OSError:
                self._cache_mtime_ns = None
            self._cache = norm
        return {"enabled": norm["enabled"], "dirs": list(norm["dirs"]), "interval": norm["interval"]}

    def load(self) -> dict:
        with self._lock:
            return self._load_locked()

    def save(self, cfg) -> dict:
        """整体覆盖写入（原子）。返回规范化后的配置。"""
        with self._lock:
            out = self._write_locked(self._normalize(cfg))
        self._notify()
        return out

    def update(self, **kw) -> dict:
        """读-改-写在同一把锁内完成，避免并发丢更新。"""
        with self._lock:
            cfg = self._load_locked()
            cfg.update(kw)
            out = self._write_locked(self._normalize(cfg))
        self._notify()
        return out

    def add_dir(self, path) -> dict:
        s = str(path or "").strip()
        with self._lock:
            cfg = self._load_locked()
            if s and s not in cfg["dirs"]:
                cfg["dirs"].append(s)
            out = self._write_locked(self._normalize(cfg))
        self._notify()
        return out

    def remove_dir(self, path) -> dict:
        s = str(path or "").strip()
        with self._lock:
            cfg = self._load_locked()
            cfg["dirs"] = [d for d in cfg["dirs"] if d != s]
            out = self._write_locked(self._normalize(cfg))
        self._notify()
        return out

    def set_enabled(self, enabled) -> dict:
        return self.update(enabled=bool(enabled))


class Watcher:
    """后台轮询扫描器。线程是守护线程，stop() 后干净退出。"""

    def __init__(self, store: WatchStore, import_fn, log_fn=None):
        self.store = store
        self.import_fn = import_fn
        self.log_fn = log_fn
        self._thread = None
        self._stop = threading.Event()
        self._wake = threading.Event()
        self._scan_lock = threading.Lock()   # 一次只允许一个扫描（不重叠）
        self._state_lock = threading.Lock()
        self._seen = None                    # abs path -> mtime_ns；None = 还没扫过
        self._state = {"lastScanAt": None, "lastImported": 0,
                       "lastError": None, "scanning": False}
        if hasattr(store, "add_listener"):
            store.add_listener(self._wake.set)

    # ------------------------------------------------------------------ 对外
    def status(self) -> dict:
        cfg = self.store.load()
        with self._state_lock:
            st = dict(self._state)
        return {"enabled": bool(cfg["enabled"]),
                "dirs": list(cfg["dirs"]),
                "interval": cfg["interval"],
                "lastScanAt": st["lastScanAt"],
                "lastImported": st["lastImported"],
                "lastError": st["lastError"],
                "scanning": st["scanning"]}

    def start(self) -> bool:
        """启动后台线程；已经在跑就返回 False。"""
        if self._thread is not None and self._thread.is_alive():
            return False
        self._stop.clear()
        self._thread = threading.Thread(target=self._loop, name="eagle-watch",
                                        daemon=True)
        self._thread.start()
        return True

    def stop(self, timeout: float = 5.0) -> bool:
        """请求退出并等待线程结束；返回线程是否已停。"""
        self._stop.set()
        self._wake.set()
        t = self._thread
        if t is not None and t.is_alive():
            t.join(timeout)
        stopped = not (t is not None and t.is_alive())
        if stopped:
            self._thread = None      # 没停就别清引用，否则 start() 会再起一个线程
        with self._state_lock:
            self._state["scanning"] = False
        return stopped

    def scan_once(self) -> dict:
        """同步跑一次扫描（线程每轮调它，也可手动触发）。

        占用中（上一次还没结束）直接跳过，返回 skipped 说明——绝不重叠。
        import_fn 的异常在这里被吞掉并记进 lastError，不会冒泡打断线程。
        """
        if not self._scan_lock.acquire(blocking=False):
            return {"imported": 0, "error": None,
                    "skipped": "上一次扫描还在进行"}
        try:
            with self._state_lock:
                self._state["scanning"] = True
            n, err = 0, None
            try:
                cfg = self.store.load()
                n, err = self._scan(cfg)
            except Exception as e:            # 扫描 / import_fn 出错都不让线程死
                err = "%s: %s" % (type(e).__name__, e)
            with self._state_lock:
                self._state["lastScanAt"] = now_ms()
                self._state["scanning"] = False
                if err:
                    self._state["lastError"] = err
                else:
                    self._state["lastImported"] = n
                    self._state["lastError"] = None
            if err and self.log_fn:
                try:
                    self.log_fn(err)
                except Exception:
                    pass
            return {"imported": n, "error": err, "skipped": None}
        finally:
            self._scan_lock.release()

    # ------------------------------------------------------------------ 内部
    def _loop(self):
        while not self._stop.is_set():
            self._wake.clear()
            # 默认关闭态长休眠（30s），被 set_enabled / add_dir / stop 立即唤醒，
            # 避免空闲时每秒醒来反复读盘解析 watch.json。
            wait = 30.0
            try:
                cfg = self.store.load()
                if cfg["enabled"]:
                    self.scan_once()
                    wait = cfg["interval"]
            except Exception:
                wait = 5.0
            if self._stop.is_set():
                break
            self._wake.wait(max(0.2, float(wait)))

    def _scan(self, cfg):
        """一轮扫描：返回 (imported, error)。error 恒为 None（异常向外冒泡）。"""
        found = self._walk(cfg["dirs"])
        prev = self._seen or {}
        cands = sorted(p for p, m in found.items() if prev.get(p) != m)
        if not cands:
            self._seen = found
            return 0, None
        # import_fn 抛异常时基线不推进：失败的候选下一轮还会重试。
        # import_fn 正常返回但把某些候选报成 skipped 的，同样不能记为已见，
        # 否则那些文件会被永久静默丢弃。
        n, failed = self._call_import(cands)
        seen = dict(found)
        for p in failed:
            if p in prev:
                seen[p] = prev[p]    # 保留旧基线 → 下一轮仍是候选
            else:
                seen.pop(p, None)
        self._seen = seen
        return n, None

    def _call_import(self, paths):
        """调 import_fn 并归一返回 (导入数, 失败路径集合)。

        import_files 返回 dict（含 skipped 明细），探针可能返回 int/bool。
        """
        if self.import_fn is None:      # 空实例（没接线）不导入任何东西
            return 0, set()
        res = self.import_fn(list(paths))
        if isinstance(res, bool):
            return (len(paths) if res else 0), (set() if res else set(paths))
        if isinstance(res, int):
            return res, set()
        if isinstance(res, dict):
            n = res.get("imported")
            if n is None:
                n = res.get("count")
            try:
                n = int(n or 0)
            except (TypeError, ValueError):
                n = 0
            failed = set()
            for s in (res.get("skipped") or []):
                p = s.get("path") if isinstance(s, dict) else s
                if p:
                    failed.add(str(p))
            return n, failed
        return len(paths), set()

    @staticmethod
    def _walk(dirs) -> dict:
        """递归收集白名单文件 → {绝对路径: mtime_ns}。使用 os.scandir 避免额外 stat。"""
        found = {}
        stack = []
        for d in dirs:
            s = str(d)
            if os.path.isdir(s):
                stack.append(s)
        while stack:
            cur = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                stack.append(entry.path)
                                continue
                            if not entry.is_file(follow_symlinks=True):
                                continue
                            if is_junk_name(entry.name):
                                continue
                            _, dot_ext = os.path.splitext(entry.name)
                            if norm_ext(dot_ext) not in WATCH_EXTS:
                                continue
                            found[entry.path] = entry.stat().st_mtime_ns
                        except OSError:
                            continue
            except OSError:
                continue
        return found
