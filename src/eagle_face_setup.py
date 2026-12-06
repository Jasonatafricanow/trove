#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_face_setup —— 人脸运行时的**首启安装器**（纯标准库）

为什么存在（决策 50 的配套）：
    eagle_face.py 只读索引，face_worker.py 才是唯一 import onnxruntime 的进程。
    「缺运行时 = 能力整体降级」是项目铁律，所以主服务不能自己 pip。这个模块把
    「把运行时和模型装到库外缓存」这件重活收进来，只用标准库，可以安全地被
    server.py import，不需要额外进程或第三方包。

装什么、装到哪（全部在库外，删目录即卸载）：
    <cache>/runtime/deps/              pip install --target 的 onnxruntime-directml + numpy
    <cache>/runtime/models/            onnx 模型
    <cache>/runtime/models/models.json 清单；**只在本文件不存在时写**，手工配好的绝不覆盖

对外（server.py 只碰这几个）：
    FaceSetup(cache_dir).status()               运行时 / 模型两层就绪 + 进度
    FaceSetup(cache_dir).install_runtime()      后台 pip（幂等；已在跑返回 busy）
    FaceSetup(cache_dir).install_models(pack)   后台下载模型（urls 可注入，便于测试）

网络坑（实测，务必记住）：
    * 本机 DNS 把域名解析到 198.18.0.128（代理放行），urllib 能正常出网。
    * raw.githubusercontent.com 返回的是 Git LFS 指针（131 字节），**不能**拿它下模型；
      buffalo_l 走 GitHub release 的 zip，sface 走 media.githubusercontent / huggingface。
    * 下载一律先落同目录临时文件，校验字节数 > 1MB 再 os.replace 到目标名；任何一步
      失败都删临时文件 —— 目标名上永远不会出现半截文件。
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
import zipfile
from pathlib import Path

# 模型文件最小合理体积（1MB）：比这小的多半是错误页 / LFS 指针 / 半截下载
MIN_BYTES = 1 << 20

# 有些 CDN（huggingface / media.githubusercontent）对空 UA 会 403
UA = "Trove-FaceSetup/1.0"

# 内置清单：缓存目录里没有 models.json 时写它。形状与现有 models.json 一致
# （active + packs，每个包含 label/license/dim/detType/files/source）。
DEFAULT_PACKS = {
    "buffalo_l": {
        "label": "buffalo_l（SCRFD-10GF + ArcFace R50）",
        "license": "non-commercial",
        "dim": 512,
        "detType": "scrfd",
        "files": {"det": "det_10g.onnx", "rec": "w600k_r50.onnx"},
        "source": {"kind": "zip",
                   "url": "https://github.com/deepinsight/insightface/releases/download/v0.7/buffalo_l.zip"},
    },
    "sface": {
        "label": "SFace（YuNet + SFace，可商用）",
        "license": "commercial",
        "dim": 128,
        "detType": "yunet",
        "files": {"det": "yunet.onnx", "rec": "sface.onnx"},
        "source": {"kind": "files", "urls": {
            "yunet.onnx": "https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/face_detection_yunet/face_detection_yunet_2023mar.onnx",
            "sface.onnx": "https://huggingface.co/opencv/face_recognition_sface/resolve/main/face_recognition_sface_2021dec.onnx"}},
    },
}


class _SetupError(Exception):
    """带对外 code 的安装错误（只在本模块内部流转）。"""

    def __init__(self, code, message):
        super().__init__(message)
        self.code = code
        self.message = message


class FaceSetup:
    """一个缓存目录对应一个安装器。线程安全：ThreadingHTTPServer 一个请求一线程。"""

    def __init__(self, cache_dir, python_exe=None):
        self.cache_dir = Path(cache_dir).expanduser().resolve() if cache_dir else None
        self.python_exe = str(python_exe or sys.executable)
        self._lock = threading.RLock()
        self._thread = None
        self._status_ttl = 5.0
        self._status_cache: tuple[float, dict | None] = (0.0, None)
        self._progress = {"running": False, "phase": "idle", "message": "",
                          "done": 0, "total": 0, "startedAt": 0.0, "error": None}

    def _invalidate_status_cache(self) -> None:
        with self._lock:
            self._status_cache = (0.0, None)

    # ---- 路径 ----
    @property
    def deps_dir(self) -> Path:
        return self.cache_dir / "runtime" / "deps" if self.cache_dir else None

    @property
    def models_dir(self) -> Path:
        return self.cache_dir / "runtime" / "models" if self.cache_dir else None

    @property
    def manifest_path(self) -> Path:
        return self.models_dir / "models.json" if self.cache_dir else None

    # ---- 进度 ----
    def _set(self, **kw):
        with self._lock:
            self._progress.update(kw)

    def progress(self) -> dict:
        with self._lock:
            p = dict(self._progress)
            if p.get("running") and p.get("startedAt"):
                p["elapsed"] = round(time.time() - p["startedAt"], 1)
            return p

    def _start(self, target, phase) -> dict:
        """起一个后台安装线程。同一时刻只允许一个（runtime / models 共用一个槽）。"""
        with self._lock:
            if self._thread is not None and self._thread.is_alive():
                return {"ok": False, "code": "busy", "message": "安装已经在跑",
                        "progress": dict(self._progress)}
            self._progress = {"running": True, "phase": phase, "message": "启动中",
                              "done": 0, "total": 0, "startedAt": time.time(),
                              "error": None}
            t = threading.Thread(target=target, daemon=True)
            self._thread = t
            t.start()
        return {"ok": True, "started": True}

    def _fail(self, message):
        msg = (str(message or "").strip() or "安装失败")[-400:]
        self._set(running=False, phase="error", error=msg, message=msg)

    def _env(self, with_deps: bool) -> dict:
        """子进程环境。with_deps=True 时注入 PYTHONPATH=deps（探测/运行时用）。"""
        env = dict(os.environ)
        env["PYTHONIOENCODING"] = "utf-8"
        if with_deps and self.deps_dir:
            old = env.get("PYTHONPATH") or ""
            env["PYTHONPATH"] = str(self.deps_dir) + (os.pathsep + old if old else "")
        return env

    # ---- 就绪探测 ----
    def _probe_runtime(self):
        """真起子进程 import onnxruntime，返回 (ok, 失败原因)。原因要留下来给 status() ——
        「装过 deps 却起不来」最常见的原因是解释器版本与 deps 不匹配（依赖是按某个
        Python 版本编的），把子进程 stderr 带出去，用户才知道该换解释器而不是重装。"""
        if not self.cache_dir or not self.deps_dir.is_dir():
            return False, "deps 目录不存在：%s" % (self.deps_dir,)
        try:
            cp = subprocess.run([self.python_exe, "-c", "import onnxruntime"],
                                capture_output=True, timeout=60, env=self._env(True))
        except (OSError, subprocess.SubprocessError) as e:
            return False, "%s: %s" % (type(e).__name__, e)
        if cp.returncode == 0:
            return True, ""
        err = (cp.stderr or b"").decode("utf-8", "replace").strip()
        return False, (err[-300:] or ("import onnxruntime 退出码 %d" % cp.returncode))

    def runtime_ready(self) -> bool:
        """deps 里能不能 import onnxruntime（真起子进程，把 deps 塞进 PYTHONPATH）。"""
        return self._probe_runtime()[0]

    def models_ready(self, pack: str = "buffalo_l") -> bool:
        """清单里这个包声明的每个文件都在，且都 > 1MB。"""
        if not self.cache_dir:
            return False
        cfg = (self._read_manifest().get("packs") or {}).get(pack)
        files = cfg.get("files") if isinstance(cfg, dict) else None
        if not files:
            return False
        for name in files.values():
            try:
                if (self.models_dir / name).stat().st_size <= MIN_BYTES:
                    return False
            except OSError:
                return False
        return True

    # ---- 清单 ----
    def _read_manifest(self) -> dict:
        p = self.manifest_path
        if not p or not p.is_file():
            return {}
        try:
            data = json.loads(p.read_text(encoding="utf-8"))
        except Exception:
            return {}
        return data if isinstance(data, dict) else {}

    def _ensure_manifest(self) -> None:
        """只在文件不存在时写内置清单 —— 已经手工配好的 models.json 绝不覆盖。"""
        p = self.manifest_path
        if p.is_file():
            return
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(json.dumps({"active": "buffalo_l", "packs": DEFAULT_PACKS},
                                ensure_ascii=False, indent=2), encoding="utf-8")

    # ---- 状态 ----
    def status(self, refresh: bool = False) -> dict:
        if not self.cache_dir:
            return {"ok": False, "code": "no_cache", "message": "未配置人脸缓存目录",
                    "cacheDir": None,
                    "runtime": {"ready": False, "depsBytes": 0, "python": self.python_exe,
                                "error": "未配置人脸缓存目录"},
                    "models": {"ready": False, "pack": None, "packs": [], "files": {}},
                    "installing": False, "progress": self.progress()}
        with self._lock:
            ts, cached = self._status_cache
            if (not refresh and cached is not None
                    and not self._progress.get("running")
                    and (time.monotonic() - ts) < self._status_ttl):
                out = dict(cached)
                out["installing"] = False
                out["progress"] = self.progress()
                return out
        manifest = self._read_manifest()
        packs = sorted((manifest.get("packs") or {}).keys())
        pack = manifest.get("active") or (packs[0] if packs else None)
        files = {}
        cfg = (manifest.get("packs") or {}).get(pack)
        if isinstance(cfg, dict):
            for name in (cfg.get("files") or {}).values():
                files[name] = self._size(self.models_dir / name)
        # code：给「为什么没就绪」一个机器可读的说法，词表与 eagle_face.available() 的
        # reason 一致（runtime_missing / model_missing）；两层都就绪时才是 None。
        # 有了它，「装过 deps 但解释器版本不对」和「根本没装」在 UI 与门禁里能分开。
        rt_ok, rt_err = self._probe_runtime()
        md_ok = self.models_ready(pack) if pack else False
        code = None if (rt_ok and md_ok) else ("runtime_missing" if not rt_ok else "model_missing")
        if code == "runtime_missing":
            message = ("当前解释器 %s 里 import onnxruntime 失败：%s；依赖装在 %s。"
                       "依赖是按某个 Python 版本编的，若启动服务的解释器版本不同，"
                       "请用同一个解释器启动（环境变量 EAGLE_M1_PYTHON=<python解释器路径>）。"
                       % (self.python_exe, rt_err, self.deps_dir))
        elif code == "model_missing":
            message = "模型文件还没下全（%s）：%s" % (pack, ", ".join(sorted(files)) or "清单为空")
        else:
            message = None
        snap = {
            "ok": True, "code": code, "message": message,
            "cacheDir": str(self.cache_dir),
            "runtime": {"ready": rt_ok,
                        "depsBytes": self._dir_size(self.deps_dir),
                        "python": self.python_exe, "error": rt_err or None},
            "models": {"ready": md_ok,
                       "pack": pack, "packs": packs, "files": files},
            "installing": bool(self._progress.get("running")),
            "progress": self.progress(),
        }
        with self._lock:
            self._status_cache = (time.monotonic(), dict(snap))
        return snap

    # ---- 安装运行时 ----
    def install_runtime(self, force: bool = False) -> dict:
        """后台跑 pip。已经能 import onnxruntime 且 not force 时直接跳过（幂等）。"""
        if not self.cache_dir:
            return {"ok": False, "code": "no_cache", "message": "未配置人脸缓存目录"}
        if not force and self.runtime_ready():
            return {"ok": True, "skipped": True}
        with self._lock:
            self._status_cache = (0.0, None)
        return self._start(self._run_runtime, "deps")

    def _run_runtime(self) -> None:
        try:
            deps = self.deps_dir
            deps.mkdir(parents=True, exist_ok=True)
            ort_pkg = "onnxruntime-directml" if os.name == "nt" else "onnxruntime"
            cmd = [self.python_exe, "-m", "pip", "install", "--target", str(deps),
                   "--upgrade", ort_pkg, "numpy", "pillow"]
            # pip 这步**不注入** PYTHONPATH：否则 deps 自己会被当成搜索路径，
            # pip 可能认为包已经在，从而不装。
            proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                    text=True, encoding="utf-8", errors="replace",
                                    env=self._env(False), bufsize=1)
            tail = []
            lines = 0
            for line in proc.stdout:
                line = line.rstrip()
                lines += 1
                tail.append(line)
                if len(tail) > 40:
                    tail.pop(0)
                if line.strip():
                    self._set(done=lines, message=line.strip()[-200:])
            code = proc.wait()
            if code != 0:
                raise _SetupError("pip_failed",
                                  "\n".join(tail).strip()[-400:] or ("pip 退出码 %d" % code))
            try:
                stamp = self.cache_dir / "runtime" / "python.txt"
                stamp.parent.mkdir(parents=True, exist_ok=True)
                stamp.write_text(str(Path(self.python_exe).expanduser().resolve()), encoding="utf-8")
            except OSError:
                pass
            self._set(running=False, phase="done", done=lines, message="运行时就绪")
            self._invalidate_status_cache()
        except _SetupError as e:
            self._fail(e.message)
            self._invalidate_status_cache()
        except Exception as e:
            self._fail("%s: %s" % (type(e).__name__, e))
            self._invalidate_status_cache()

    # ---- 安装模型 ----
    def install_models(self, pack: str = "buffalo_l", urls=None) -> dict:
        """后台下载某个包的模型。urls 是 文件名->URL 的覆盖（测试用 file:// 注入）。"""
        if not self.cache_dir:
            return {"ok": False, "code": "no_cache", "message": "未配置人脸缓存目录"}
        self._invalidate_status_cache()
        return self._start(lambda: self._run_models(pack, urls), "models")

    def _run_models(self, pack, urls) -> None:
        try:
            self._ensure_manifest()
            cfg = (self._read_manifest().get("packs") or {}).get(pack)
            if not isinstance(cfg, dict):
                raise _SetupError("unknown_pack", "清单里没有这个包：%s" % pack)
            wanted = list((cfg.get("files") or {}).values())
            if not wanted:
                raise _SetupError("bad_pack", "包 %s 没有声明模型文件" % pack)
            self.models_dir.mkdir(parents=True, exist_ok=True)
            self._set(total=len(wanted), message="准备下载 %s" % pack)
            if urls:
                # 注入模式：urls 直接按文件名给地址，不碰 source（测试缝）
                for name in wanted:
                    url = urls.get(name)
                    if not url:
                        raise _SetupError("bad_url", "没有给 %s 的下载地址" % name)
                    self._fetch_file(url, name)
            else:
                src = cfg.get("source")
                if isinstance(src, str):
                    # 兼容手工写的旧清单（source 直接是一个 URL 字符串）
                    src = ({"kind": "zip", "url": src} if src.lower().endswith(".zip")
                           else {"kind": "url", "url": src})
                if isinstance(src, dict) and src.get("kind") == "zip":
                    self._fetch_zip(src.get("url"), wanted)
                elif isinstance(src, dict) and src.get("kind") == "files":
                    src_urls = src.get("urls") or {}
                    for name in wanted:
                        url = src_urls.get(name)
                        if not url:
                            raise _SetupError("bad_url", "清单里没有 %s 的地址" % name)
                        self._fetch_file(url, name)
                else:
                    raise _SetupError("bad_source", "包 %s 没有可用的下载来源" % pack)
            self._set(running=False, phase="done", message="模型就绪：%s" % pack)
        except _SetupError as e:
            self._fail(e.message)
        except Exception as e:
            self._fail("%s: %s" % (type(e).__name__, e))

    # ---- 下载（先临时文件，校验后原子替换）----
    def _fetch_file(self, url, name) -> None:
        target = self.models_dir / name
        fd, tmp = tempfile.mkstemp(prefix=".dl-", suffix=".part", dir=str(self.models_dir))
        os.close(fd)
        try:
            n = self._download(url, tmp, name)
            if n <= MIN_BYTES:
                raise _SetupError("too_small", "%s 只有 %d 字节，不像模型文件" % (name, n))
            os.replace(tmp, target)
        except Exception:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
        self._bump(name)

    def _fetch_zip(self, url, wanted) -> None:
        """下载 zip，只解出 wanted 里列的文件，其余成员丢弃。"""
        fd, tmp = tempfile.mkstemp(prefix=".dl-", suffix=".zip", dir=str(self.models_dir))
        os.close(fd)
        try:
            self._download(url, tmp, os.path.basename(url) or "models.zip")
            with zipfile.ZipFile(tmp) as z:
                members = {}
                for info in z.infolist():
                    if not info.is_dir():
                        members[os.path.basename(info.filename)] = info
                for name in wanted:
                    info = members.get(name)
                    if info is None:
                        raise _SetupError("missing_in_zip", "zip 里没有 %s" % name)
                    self._extract(z, info, name)
        finally:
            try:
                os.unlink(tmp)
            except OSError:
                pass

    def _extract(self, z, info, name) -> None:
        target = self.models_dir / name
        fd, tmp = tempfile.mkstemp(prefix=".dl-", suffix=".part", dir=str(self.models_dir))
        os.close(fd)
        try:
            with z.open(info) as src, open(tmp, "wb") as dst:
                shutil.copyfileobj(src, dst, 1 << 20)
            n = os.path.getsize(tmp)
            if n <= MIN_BYTES:
                raise _SetupError("too_small", "%s 只有 %d 字节，不像模型文件" % (name, n))
            os.replace(tmp, target)
        except Exception:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
        self._bump(name)

    def _download(self, url, dest, name) -> int:
        """流式下载到 dest，返回字节数；进度按「已下载 / Content-Length」更新。"""
        req = urllib.request.Request(url, headers={"User-Agent": UA})
        got = 0
        with urllib.request.urlopen(req, timeout=60) as r:
            total = int(r.headers.get("Content-Length") or 0)
            with open(dest, "wb") as f:
                while True:
                    chunk = r.read(1 << 20)
                    if not chunk:
                        break
                    f.write(chunk)
                    got += len(chunk)
                    self._set(message="%s %d/%s" % (name, got, total or "?"))
        return got

    def _bump(self, name) -> None:
        with self._lock:
            self._progress["done"] = int(self._progress.get("done") or 0) + 1
        self._set(message="%s 就绪" % name)

    # ---- 体积 ----
    @staticmethod
    def _size(p) -> int:
        try:
            return p.stat().st_size
        except OSError:
            return 0

    def _dir_size(self, d) -> int:
        total = 0
        if d and d.is_dir():
            try:
                for f in d.rglob("*"):
                    if f.is_file():
                        total += self._size(f)
            except OSError:
                pass
        return total
