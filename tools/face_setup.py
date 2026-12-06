#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""人脸运行时的安装/修复（纯标准库，独立脚本，不属于产品运行路径）。

为什么需要它：`<cache>/runtime/deps` 里的 numpy / onnxruntime-directml 是
**按某个 Python 版本编译**的（wheel tag cpXY），换个解释器 import 就失败。
所以这里做三件事：
  1. 选一个解释器（--python / EAGLE_FACE_PYTHON / python3.12 / py -3.12 / python）
  2. 确保 deps 里有 onnxruntime-directml + numpy（缺就 pip install --target）
  3. 把该解释器的绝对路径写进 <cache>/runtime/python.txt，并跑一次 probe 验证

`eagle_face.FaceIndex._worker_py()` 会读这个文件，用同一个解释器跑 face_worker，
因此服务端用哪个 python 起都不影响人脸能力。

用法：
  python -X utf8 tools/face_setup.py --cache work/facecache
  python -X utf8 tools/face_setup.py --cache work/facecache --python C:/path/to/python3.12.exe
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
WORKER = ROOT / "src" / "face_worker.py"
PKGS = ("onnxruntime-directml" if os.name == "nt" else "onnxruntime", "numpy", "pillow")


def _norm(p):
    return Path(p).expanduser().resolve()


def _stamp_value(argv):
    """写进 python.txt 的绝对解释器路径；无法确认是可执行文件时返回 None。

    py -3.12 这类「启动器 + 版本参数」不能把 argv[0] 直接写进 stamp：消费端
    （eagle_face.FaceIndex._worker_py）只按单个可执行路径启动，写 "py" 会丢掉
    -3.12 且不是绝对路径。所以这里先问解释器自己 sys.executable 再落盘。
    """
    if len(argv) > 1:
        try:
            cp = subprocess.run(argv + ["-c", "import sys;print(sys.executable)"],
                                capture_output=True, text=True, encoding="utf-8",
                                errors="replace", timeout=30)
        except (OSError, subprocess.TimeoutExpired):
            return None
        lines = [x.strip() for x in (cp.stdout or "").splitlines() if x.strip()]
        if cp.returncode != 0 or not lines:
            return None
        p = Path(lines[-1]).expanduser()
    else:
        p = Path(argv[0]).expanduser()
        if not p.is_absolute():
            w = shutil.which(argv[0])
            if not w:
                return None
            p = Path(w)
    try:
        p = p.resolve()
    except OSError:
        return None
    return str(p) if p.is_file() else None


def _candidates(explicit, env_py):
    """(标签, argv 前缀) 列表，按优先级排。"""
    out = []
    seen = set()

    def add(label, argv):
        key = tuple(argv)
        if key not in seen:
            seen.add(key)
            out.append((label, argv))

    for label, val in (("--python", explicit), ("EAGLE_FACE_PYTHON", env_py)):
        if val:
            add(label, [val])
    for cand in ("python3.12", "python3.13", "python3.11", "python3.14", "python3"):
        w = shutil.which(cand)
        if w:
            add(cand, [w])
    if os.name != "nt":
        for fw in (
            "/opt/homebrew/bin/python3.12",
            "/opt/homebrew/bin/python3.13",
            "/opt/homebrew/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
            "/usr/local/bin/python3",
        ):
            if os.path.isfile(fw):
                add(fw, [fw])
    if shutil.which("py"):
        add("py -3.12", ["py", "-3.12"])
    if shutil.which("python"):
        add("python", [shutil.which("python")])
    if sys.executable:
        add("当前解释器", [sys.executable])
    return out


def _probe(argv, cache, models):
    """用给定解释器跑一次 probe（带 PYTHONPATH=deps），返回事件 dict。"""
    env = dict(os.environ)
    env["PYTHONPATH"] = str(cache / "runtime" / "deps")
    env["PYTHONIOENCODING"] = "utf-8"
    try:
        cp = subprocess.run(argv + ["-X", "utf8", str(WORKER), "probe",
                                    "--cache", str(cache), "--models", str(models)],
                            capture_output=True, text=True, encoding="utf-8",
                            errors="replace", timeout=120, env=env, cwd=str(ROOT))
    except (OSError, subprocess.TimeoutExpired) as e:
        return {"t": "error", "reason": "%s: %s" % (type(e).__name__, e)}
    last = None
    for line in (cp.stdout or "").splitlines():
        line = line.strip()
        if line.startswith("{"):
            try:
                last = json.loads(line)
            except ValueError:
                pass
    if last is None:
        return {"t": "error", "reason": (cp.stderr or "").strip()[-300:] or "无输出"}
    return last


def _install(argv, deps):
    deps.mkdir(parents=True, exist_ok=True)
    cmd = argv + ["-m", "pip", "install", "--target", str(deps), "--upgrade",
                  "--no-warn-script-location"] + list(PKGS)
    try:
        cp = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8",
                            errors="replace", timeout=1800, cwd=str(ROOT))
    except (OSError, subprocess.TimeoutExpired) as e:
        return 1, "%s: %s" % (type(e).__name__, e)
    return cp.returncode, (cp.stdout or "") + (cp.stderr or "")


def main(argv=None):
    ap = argparse.ArgumentParser(prog="face_setup", description="人脸运行时安装/修复")
    ap.add_argument("--cache", default=str(ROOT / "work" / "facecache"),
                    help="人脸缓存根（runtime/deps 在这里）")
    ap.add_argument("--python", default="", help="指定跑 face_worker 的解释器")
    ap.add_argument("--reinstall", action="store_true", help="强制重装 deps")
    a = ap.parse_args(argv)

    cache = _norm(a.cache)
    deps = cache / "runtime" / "deps"
    models = cache / "runtime" / "models"
    stamp = cache / "runtime" / "python.txt"
    cands = _candidates(a.python, os.environ.get("EAGLE_FACE_PYTHON"))
    if not cands:
        print(json.dumps({"t": "setup", "ok": False, "reason": "no_interpreter"},
                         ensure_ascii=False))
        return 1

    # ① 先用现有 deps 试：能用就直接登记，不折腾
    if not a.reinstall:
        for label, argv in cands:
            ev = _probe(argv, cache, models)
            if ev.get("ok"):
                exe = _stamp_value(argv)
                if not exe:
                    continue   # 解释器路径不可用：不登记，试下一个候选
                stamp.parent.mkdir(parents=True, exist_ok=True)
                stamp.write_text(exe, encoding="utf-8")
                print(json.dumps({"t": "setup", "ok": True, "mode": "reuse",
                                  "python": ev.get("python"), "via": label,
                                  "interpreter": exe,
                                  "ort": ev.get("ort"), "providers": ev.get("providers"),
                                  "deps": str(deps), "stamp": str(stamp)}, ensure_ascii=False))
                return 0

    # ② 装（或修）deps，用第一个候选解释器
    label, argv = cands[0]
    code, log = _install(argv, deps)
    ev = _probe(argv, cache, models)
    ok = bool(ev.get("ok"))
    exe = _stamp_value(argv) if ok else None
    if ok and exe:
        stamp.parent.mkdir(parents=True, exist_ok=True)
        stamp.write_text(exe, encoding="utf-8")
    if ok and not exe:
        ok = False
        ev = dict(ev, reason="interpreter_not_resolvable")
    print(json.dumps({"t": "setup", "ok": ok, "mode": "install", "pipExit": code,
                      "via": label, "python": ev.get("python"), "ort": ev.get("ort"),
                      "providers": ev.get("providers"), "reason": ev.get("reason"),
                      "deps": str(deps), "stamp": str(stamp) if ok else None,
                      "pipTail": (log or "").strip()[-400:] if not ok else ""},
                     ensure_ascii=False))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
