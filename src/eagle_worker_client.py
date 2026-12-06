#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_worker_client —— FaceIndex 与 SemanticIndex 共用的子进程调度基础设施。

把 worker Python 解释器解析、PYTHONPATH 隔离、短命令 JSON 行 RPC 与长任务终止逻辑
收口到同一处，消除 eagle_face.py 与 eagle_semantic.py 之间的平行实现。
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys


def worker_env(deps_dir: Path | None) -> dict:
    """组装注入 runtime/deps 到 PYTHONPATH 的子进程环境变量。"""
    env = dict(os.environ)
    deps = str(deps_dir) if deps_dir else ""
    if deps:
        old = env.get("PYTHONPATH") or ""
        env["PYTHONPATH"] = deps + (os.pathsep + old if old else "")
    env["PYTHONIOENCODING"] = "utf-8"
    return env


def resolve_worker_python(base_dir: Path | None, env_var: str) -> str:
    """按 环境变量 → <base_dir>/runtime/python.txt → sys.executable 解析兼容解释器。"""
    env_py = (os.environ.get(env_var) or "").strip()
    if env_py:
        return env_py
    if base_dir:
        f = Path(base_dir) / "runtime" / "python.txt"
        try:
            s = f.read_text(encoding="utf-8").strip()
        except OSError:
            s = ""
        if s and Path(s).is_file():
            return s
    return sys.executable


def build_worker_cmd(python_exe: str, worker_script: Path, args: list) -> list[str]:
    return [python_exe, "-X", "utf8", str(worker_script)] + list(args)


def run_worker_json(cmd: list[str], *, env: dict, cwd: Path,
                    timeout: float = 120.0) -> dict:
    """运行一次短生命周期 worker 命令，返回最后一条 JSON 行事件。"""
    try:
        cp = subprocess.run(
            cmd, capture_output=True, text=True,
            encoding="utf-8", errors="replace",
            timeout=timeout, env=env, cwd=str(cwd),
        )
    except subprocess.TimeoutExpired:
        return {"t": "error", "code": "timeout", "message": "子进程超时"}
    except OSError as e:
        return {"t": "error", "code": "spawn_failed",
                "message": "%s: %s" % (type(e).__name__, e)}
    last = None
    for line in (cp.stdout or "").splitlines():
        line = line.strip()
        if line.startswith("{"):
            try:
                last = json.loads(line)
            except ValueError:
                pass
    if last is None:
        last = {"t": "error", "code": "no_output",
                "message": (cp.stderr or "").strip()[-500:] or "子进程没有输出"}
    return last


def terminate_worker_proc(proc) -> tuple[bool, str | None]:
    """安全终止正在运行的 worker 子进程。"""
    try:
        proc.terminate()
    except OSError as e:
        return False, str(e)
    return True, None
