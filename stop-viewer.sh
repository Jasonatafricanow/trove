#!/bin/sh
# 停止 Trove 本地服务（macOS / Linux，对应 stop-viewer.cmd）
set -e
ROOT="$(cd "$(dirname "$0")" && pwd)"
PY=""
for cand in \
  "${EAGLE_M1_PYTHON:-}" \
  /Library/Frameworks/Python.framework/Versions/Current/bin/python3 \
  /opt/homebrew/bin/python3 \
  /opt/homebrew/bin/python3.12 \
  /usr/local/bin/python3 \
  python3
do
  [ -n "$cand" ] || continue
  if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' >/dev/null 2>&1; then
    PY="$cand"
    break
  fi
done
if [ -z "$PY" ]; then
  PY=python3
fi
exec "$PY" -X utf8 "$ROOT/tools/stop_viewer.py" "$@"
