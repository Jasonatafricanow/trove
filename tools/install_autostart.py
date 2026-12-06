"""把启动脚本加进当前用户的开机启动项（可选，随时可撤销）。

用法：python -X utf8 tools/install_autostart.py [--remove]

各平台的落点与写法收口在 eagle_platform（Windows .lnk / macOS LaunchAgent / Linux .desktop）。
macOS 的启动目标是 src/electron-shell/mac/run.sh（P2 交付的 Electron 外壳启动器）；
按决策 D-MAC-7，macOS 默认不装自启 —— 想装得自己显式跑本脚本。
"""
import argparse
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))
from eagle_platform import IS_APPLE, IS_WINDOWS, autostart_install, autostart_remove  # noqa: E402

NAME = "trove"
LABEL = "Trove"


def target_args():
    if IS_WINDOWS:
        return ROOT / "start-viewer.cmd", ("--no-open",)
    if IS_APPLE:
        return ROOT / "src" / "electron-shell" / "mac" / "run.sh", ()
    return ROOT / "start-viewer.sh", ("--no-open",)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--remove", action="store_true")
    a = ap.parse_args()
    if a.remove:
        ok, msg = autostart_remove(NAME)
        print(msg if ok else ("移除失败：" + msg))
        return 0 if ok else 1
    target, args = target_args()
    if not IS_WINDOWS:
        # 从 git / zip 出来的 .sh 常常没有可执行位，launchd 会直接拒绝启动；装上可执行位再登记。
        try:
            target.chmod(target.stat().st_mode | 0o111)
        except OSError as e:
            print(f"警告：无法给 {target} 加可执行位（{type(e).__name__}: {e}）")
    ok, msg = autostart_install(target, args, name=NAME, label=LABEL, cwd=ROOT)
    if ok:
        print(msg)
        print("撤销：python -X utf8 tools/install_autostart.py --remove")
        return 0
    print("安装失败：", msg)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
