#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""打一个 Windows 能直接用的绿色包（N-4）。

Windows 侧原来一个分发产物都没有（dist/ 只有 Trove-mac-*.zip），Windows 用户要自己
装 Python、手改 src/electron-shell/run.cmd 里写死的开发机路径才能跑起来。这个脚本只用
标准库（zipfile），产物是一个自包含的源码包 + 双击即用的启动脚本：

    python -X utf8 tools/build_win_zip.py [--out dist]

产物 dist/Trove-win-<VERSION>.zip，解压后：

    Trove/start-trove.cmd   双击：检查 Python >= 3.10 → 问库路径 → 起服务 → 开浏览器
    Trove/README-Windows.md 三步说明 + 常见问题
    Trove/src/              全部 Python 源码（零第三方依赖）
    Trove/tools/            启动器 start_viewer.py
    Trove/extension/        Chrome 扩展（可选安装）

包里**不含 Python 解释器**：带上官方 embeddable 包会让产物从 ~2MB 涨到 ~15MB，而且
得联网下载。启动脚本会把「需要 Python 3.10+」和下载地址说清楚。
版本号来自 src/eagle_version.py（单点，见 N-15）。
"""

from __future__ import annotations

import argparse
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))
import eagle_version as EV  # noqa: E402

PREFIX = "Trove"
# 不发进包的东西：缓存 / 依赖 / 版本库 / 产物 / 用户数据 / 内部文档
SKIP_DIRS = {"__pycache__", "node_modules", ".git", "dist", "work", "docs"}
SKIP_SUFFIX = {".pyc", ".pyo"}
PACK_DIRS = ("src", "tools", "extension")

LAUNCHER = r"""@echo off
rem Trove launcher (Windows). Needs Python 3.10+ (this zip does not include one).
setlocal
chcp 65001 >nul
cd /d "%~dp0"

set "PY="
where py >nul 2>nul && set "PY=py -3"
if not defined PY where python >nul 2>nul && set "PY=python"
if not defined PY goto nopython

%PY% -c "import sys;raise SystemExit(0 if sys.version_info>=(3,10) else 1)" >nul 2>nul
if errorlevel 1 goto oldpython

set "LIB=%~1"
if not "%LIB%"=="" goto run
echo.
echo Trove needs a .library folder.
echo   * drag a .library folder into this window and press Enter, or
echo   * press Enter alone to reuse the library you opened last time.
echo.
set /p "LIB=Library path: "
if "%LIB%"=="" goto nolib

:run
%PY% -X utf8 "%~dp0tools\start_viewer.py" --lib "%LIB%" %2 %3 %4 %5 %6 %7 %8 %9
echo.
pause
exit /b 0

:nopython
echo [X] Python not found. Install Python 3.10+ and tick "Add python.exe to PATH":
echo     https://www.python.org/downloads/windows/
pause
exit /b 1

:oldpython
echo [X] Your Python is too old. Trove needs 3.10 or newer.
%PY% -V
echo     https://www.python.org/downloads/windows/
pause
exit /b 1

:nolib
echo [X] No library given. Nothing to open.
pause
exit /b 1
"""

README = """# Trove %(ver)s (Windows)

Trove 是本地看图/整理工具：直接打开 Eagle 的 .library 库来浏览、搜索、预览和整理。
**库目录全程只读** —— Trove 一个字节都不写进 .library（生成的缩略图、快照、撤销日志
都在 work/ 里，随时可删）。

## 先装 Python（只需一次）

1. 打开 https://www.python.org/downloads/windows/ 下载 Python 3.10 或更高。
2. 安装时**务必勾选 “Add python.exe to PATH”**（不勾的话启动脚本会报「找不到 Python」）。

## 三步用起来

1. 把整个 Trove 文件夹解压出来（别只拖某个文件）。
2. 双击 `start-trove.cmd`：把 .library 文件夹拖进黑窗口后回车；直接回车则用上次打开的库。
3. 浏览器会自动打开 http://127.0.0.1:8770/ 。关掉那个黑窗口就等于关掉服务。

换端口：`start-trove.cmd C:\\path\\to\\xxx.library --port 8771`。

## 可选：浏览器扩展

Chrome → chrome://extensions → 打开右上角「开发者模式」→「加载已解压的扩展程序」→
选本包的 `extension/` 目录。装好后可以在网页上右键采集图片到当前库。

## 数据放在哪

- `work/`：缩略图缓存、图集缓存、快照、撤销日志、最近打开的库。全是派生数据，删了会自动重建。
- 库本身（.library）：只读。

## 常见问题

- **找不到 Python**：重装 Python 并勾上 Add to PATH；或改用 `py -3` 手动跑 `tools/start_viewer.py`。
- **Python 版本太老**：需要 3.10+。
- **端口被占**：`start-trove.cmd <库> --port 8771`。
- **版本**：%(ver)s（与界面、HTTP 头一致；版本号单点在 src/eagle_version.py）。
"""


def _iter_files(base: Path):
    for p in sorted(base.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(ROOT)
        if any(part in SKIP_DIRS for part in rel.parts):
            continue
        if p.suffix in SKIP_SUFFIX:
            continue
        yield p, rel


def build(out_dir: Path) -> Path:
    """把包写进 out_dir，返回产物路径。已存在就覆盖。"""
    out_dir.mkdir(parents=True, exist_ok=True)
    target = out_dir / ("Trove-win-%s.zip" % EV.VERSION)
    with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as z:
        for name in PACK_DIRS:
            base = ROOT / name
            if not base.is_dir():
                continue
            for p, rel in _iter_files(base):
                z.write(p, "%s/%s" % (PREFIX, rel.as_posix()))
        z.writestr("%s/start-trove.cmd" % PREFIX, LAUNCHER)
        z.writestr("%s/README-Windows.md" % PREFIX, README % {"ver": EV.VERSION})
    return target


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="打 Windows 绿色包（Trove-win-<版本>.zip）")
    ap.add_argument("--out", default=str(ROOT / "dist"), help="产物目录，默认 dist/")
    a = ap.parse_args(argv[1:])
    target = build(Path(a.out).expanduser().resolve())
    n = 0
    with zipfile.ZipFile(target) as z:
        n = len(z.namelist())
    print("已生成：%s（%d 个文件，%.1f MB）" % (target, n, target.stat().st_size / 1048576.0))
    print("解压后双击 start-trove.cmd；需要系统里已有 Python 3.10+。")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
