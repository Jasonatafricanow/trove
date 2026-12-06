#!/bin/sh
# ============================================================
#  Trove Electron 外壳的 macOS 启动器（对应 Windows 的 run.cmd）
#
#  用法：  ./run.sh ["/Users/you/Pictures/xxx.library"]
#          不给库路径时由 main.js 回退读 library.txt 或弹原生目录选择框
#
#  可覆盖的环境变量：
#          EAGLE_M1_PYTHON   指定 python3 解释器
#          EAGLE_M1_PORT     本地服务端口（默认 8770）
#
#  解释器按候选顺序探测并要求 >=3.10（候选列表与 main.js 保持一致）。
# ============================================================
set -e
cd "$(dirname "$0")/.."
DIR="$(pwd)"
ELECTRON="$DIR/node_modules/electron/dist/Electron.app/Contents/MacOS/Electron"

# 某些环境（含部分沙箱）会设 ELECTRON_RUN_AS_NODE=1，把 Electron 变成纯 Node：
# require('electron') 返回路径字符串、app 是 undefined。必须清掉。
unset ELECTRON_RUN_AS_NODE

if [ ! -x "$ELECTRON" ]; then
  echo "没有找到 Electron：$ELECTRON" >&2
  echo "先在 $DIR 里跑 pnpm install" >&2
  exit 2
fi

if [ -z "$EAGLE_M1_PORT" ]; then
  EAGLE_M1_PORT=8770
  export EAGLE_M1_PORT
fi

_py_ok() {
  "$1" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' >/dev/null 2>&1
}

if [ -n "$EAGLE_M1_PYTHON" ]; then
  if ! _py_ok "$EAGLE_M1_PYTHON"; then
    echo "指定的 EAGLE_M1_PYTHON 不可用或版本低于 3.10：$EAGLE_M1_PYTHON" >&2
    exit 2
  fi
else
  for cand in \
    /Library/Frameworks/Python.framework/Versions/Current/bin/python3 \
    /Library/Frameworks/Python.framework/Versions/3.14/bin/python3 \
    /Library/Frameworks/Python.framework/Versions/3.13/bin/python3 \
    /Library/Frameworks/Python.framework/Versions/3.12/bin/python3 \
    /Library/Frameworks/Python.framework/Versions/3.11/bin/python3 \
    /Library/Frameworks/Python.framework/Versions/3.10/bin/python3 \
    /opt/homebrew/bin/python3 \
    /opt/homebrew/bin/python3.14 \
    /opt/homebrew/bin/python3.13 \
    /opt/homebrew/bin/python3.12 \
    /opt/homebrew/bin/python3.11 \
    /opt/homebrew/bin/python3.10 \
    /usr/local/bin/python3 \
    /usr/local/bin/python3.14 \
    /usr/local/bin/python3.13 \
    /usr/local/bin/python3.12 \
    /usr/local/bin/python3.11 \
    /usr/local/bin/python3.10 \
    python3
  do
    if command -v "$cand" >/dev/null 2>&1 && _py_ok "$cand"; then
      EAGLE_M1_PYTHON="$cand"
      export EAGLE_M1_PYTHON
      break
    fi
  done
  if [ -z "$EAGLE_M1_PYTHON" ] && [ -d /Library/Developer/CommandLineTools ] && _py_ok /usr/bin/python3; then
    EAGLE_M1_PYTHON=/usr/bin/python3
    export EAGLE_M1_PYTHON
  fi
fi

if [ -z "$EAGLE_M1_PYTHON" ]; then
  echo "没有找到 Python 3.10+（已检查 python.org Framework / Homebrew / /usr/local / PATH）" >&2
  echo "已装的话用 EAGLE_M1_PYTHON 指路，例如：" >&2
  echo "  EAGLE_M1_PYTHON=/opt/homebrew/bin/python3.12 ./src/electron-shell/mac/run.sh" >&2
  exit 2
fi

FLAGS=""
if [ -n "$EXTRA_FLAGS" ]; then
  FLAGS="$EXTRA_FLAGS"
fi

# shellcheck disable=SC2086
exec "$ELECTRON" $FLAGS "$DIR/." "$@"
