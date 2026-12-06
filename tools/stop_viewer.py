"""停止 M1 浏览器版服务：先请它自己优雅退出，请不动再按端口找进程强杀。

用法：python -X utf8 tools/stop_viewer.py [--port 8770]
"""
import argparse
import json
import sys
import time
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))
from eagle_platform import listening_pids as _listening_pids  # noqa: E402
from eagle_platform import terminate_pids  # noqa: E402
from eagle_version import SERVER_ID  # noqa: E402


def listening_pids(port: int) -> set:
    """监听该端口的 PID 集合（netstat / lsof 的差异收口在 eagle_platform）。"""
    return set(_listening_pids(port))


def _is_trove_server(host: str, port: int, timeout: float = 1.5) -> bool:
    h = ("[%s]" % host) if ":" in host else host
    try:
        with urllib.request.urlopen("http://%s:%d/api/stats" % (h, port), timeout=timeout) as r:
            if r.status != 200:
                return False
            data = json.loads(r.read().decode("utf-8"))
            d = data.get("data") or {}
            srv = d.get("server")
            return srv == SERVER_ID or ("items" in d and "path" in d)
    except Exception:
        return False


def request_stop(host: str, port: int, timeout: float = 3.0) -> bool:
    """POST /api/shutdown：让服务走正常退出路径（断开存活连接 + 打收尾统计）。"""
    h = ("[%s]" % host) if ":" in host else host
    req = urllib.request.Request("http://%s:%d/api/shutdown" % (h, port), data=b"{}",
                                 headers={"Content-Type": "application/json"}, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status == 200
    except Exception:
        return False


def wait_gone(port: int, timeout: float = 5.0) -> bool:
    """等服务真的把监听套接字放掉 —— 优雅退出是异步的，立刻查端口会误判成失败。"""
    t0 = time.time()
    while time.time() - t0 < timeout:
        if not listening_pids(port):
            return True
        time.sleep(0.2)
    return False


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8770)
    ap.add_argument("--force", action="store_true", help="即使无法确认是否为 Trove 也强制结束端口进程")
    a = ap.parse_args()
    pids = listening_pids(a.port)
    if not pids:
        print("端口 %d 上没有服务在跑" % a.port)
        return 0
    is_trove = _is_trove_server(a.host, a.port)
    if request_stop(a.host, a.port) and wait_gone(a.port):
        print("已优雅停止端口 %d 上的服务（pid %s）"
              % (a.port, "、".join(str(p) for p in sorted(pids))))
        return 0
    if not is_trove and not a.force:
        print("端口 %d 上的进程无法确认为 Trove 服务（pid %s），拒绝误杀；确认后可加 --force"
              % (a.port, "、".join(str(p) for p in sorted(pids))), file=sys.stderr)
        return 2
    # 优雅路径不通（旧版本服务 / 连接卡住）→ 退回强杀（带进程树清理子 Worker）。
    print("优雅停止未成功，改为强杀", file=sys.stderr)
    pids = listening_pids(a.port) or pids
    failed = 0
    for pid in sorted(pids):
        errs = terminate_pids([pid], force=True, tree=True)
        ok = not errs
        if not ok:
            failed += 1
        print(("已停止 pid %d" % pid) if ok else ("停止 pid %d 失败：%s" % (pid, "；".join(errs))))
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
