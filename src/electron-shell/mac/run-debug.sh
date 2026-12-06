#!/bin/sh
# ============================================================
#  同 run.sh，但额外打开 Chrome DevTools Protocol（9333），
#  便于 tools/cdp_*.js 确定性地驱动与测量渲染进程（对应 Windows 的 run-debug.cmd）。
#
#  用法：  ./run-debug.sh ["/Users/you/Pictures/xxx.library"]
# ============================================================
set -e
EXTRA_FLAGS="--remote-debugging-port=9333"
export EXTRA_FLAGS
exec "$(dirname "$0")/run.sh" "$@"
