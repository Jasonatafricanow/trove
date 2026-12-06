"""M1 浏览器版启动器：检测端口 -> 启动服务 -> 等就绪 -> 打开浏览器。

用法：python -X utf8 tools/start_viewer.py [--port 8770] [--lib <库路径>] [--no-open]
"""
import argparse
import os
import socket
import subprocess
import sys
import time
import urllib.request
import webbrowser
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))
from eagle_platform import detached_popen_kwargs  # noqa: E402


# 不内置任何真实库路径：优先 --lib，其次环境变量 EAGLE_REAL_LIB
def resolve_lib(arg):
    # 解析成绝对路径：父进程按 cwd 校验、子进程 cwd=ROOT 打开，不 resolve 会各看各的
    if arg:
        return Path(arg).expanduser().resolve()
    env = os.environ.get("EAGLE_REAL_LIB")
    return Path(env).expanduser().resolve() if env else None


def port_open(port: int) -> bool:
    s = socket.socket()
    s.settimeout(1.5)
    try:
        s.connect(("127.0.0.1", port))
        return True
    except Exception:
        return False
    finally:
        s.close()


def wait_ready(port: int, secs: float = 45.0, proc: subprocess.Popen | None = None) -> bool:
    end = time.time() + secs
    while time.time() < end:
        if proc is not None and proc.poll() is not None:
            return False
        try:
            with urllib.request.urlopen("http://127.0.0.1:%d/api/stats" % port, timeout=5) as r:
                if r.status == 200:
                    return True
        except Exception:
            pass
        time.sleep(0.35)
    return False


def _running_library(port: int) -> str | None:
    import json
    try:
        with urllib.request.urlopen("http://127.0.0.1:%d/api/stats" % port, timeout=2.0) as r:
            if r.status == 200:
                data = json.loads(r.read().decode("utf-8"))
                return str(((data.get("data") or {}).get("path")) or "")
    except Exception:
        return None
    return None


def main() -> int:
    # 版本门槛（N-5）：Electron 外壳与 macOS 启动脚本都验过 3.10，浏览器这条路以前是裸 python，
    # 旧解释器会在 import 阶段抛出难以理解的语法错误。这里先说人话。
    if sys.version_info < (3, 10):
        dl = ("https://www.python.org/downloads/macos/" if sys.platform == "darwin"
              else "https://www.python.org/downloads/")
        print("需要 Python 3.10 或更高（当前 %d.%d）。下载：%s"
              % (sys.version_info[0], sys.version_info[1], dl))
        return 2
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8770)
    ap.add_argument("--lib", default=None)
    ap.add_argument("--no-open", action="store_true")
    a = ap.parse_args()
    lib = resolve_lib(a.lib)
    if lib is None:
        print("未指定库：请用 --lib <库路径>，或先设置环境变量 EAGLE_REAL_LIB")
        return 2
    url = "http://127.0.0.1:%d/" % a.port
    if not lib.is_dir():
        print("库不存在或不是目录：", lib)
        return 1
    if port_open(a.port):
        got = _running_library(a.port)
        if got is None:
            print(f"端口 {a.port} 已被其它程序占用（非 Trove 服务），请使用 --port 换个端口", file=sys.stderr)
            return 2
        from eagle_platform import same_path
        if got and not same_path(got, lib):
            print(f"端口 {a.port} 上已有另一个库的服务在运行：{got}（请使用 --port 或先停止它）", file=sys.stderr)
            return 2
        print("服务已在 %d 运行，直接打开浏览器" % a.port)
        if not a.no_open:
            webbrowser.open(url)
        return 0
    logdir = ROOT / "work" / "logs"
    logdir.mkdir(parents=True, exist_ok=True)
    logpath = logdir / ("viewer-%d.log" % a.port)
    with open(logpath, "a", encoding="utf-8") as logf:
        logf.write("\n==== %s start %s ====\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), lib))
        logf.flush()
        # 脱离父进程：Windows DETACHED_PROCESS|CREATE_NEW_PROCESS_GROUP，POSIX setsid
        proc = subprocess.Popen(
            [sys.executable, "-X", "utf8", str(ROOT / "src" / "m1-viewer" / "server.py"), str(lib),
             "--port", str(a.port), "--no-open"],
            cwd=str(ROOT), stdout=logf, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
            **detached_popen_kwargs(),
        )
    print("服务启动中，等待就绪…")
    if wait_ready(a.port, proc=proc):
        print("就绪：", url)
        if not a.no_open:
            webbrowser.open(url)
        return 0
    if proc.poll() is not None:
        print("服务启动后提前退出（code=%s）。日志：%s" % (proc.returncode, logpath), file=sys.stderr)
        return 2
    # 超时：结束刚起的子进程，否则它会在后台占着端口（下次启动会误判「已在运行」）
    print("启动超时，结束子进程。日志：", logpath)
    proc.terminate()
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=5)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
