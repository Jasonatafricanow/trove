#!/bin/sh
# ============================================================
#  Trove 分级验证门禁统一入口（零 Legacy 冻结栈依赖）
#  用法：./tools/gate.sh <fast|swift|rust|release> [--suite SPEC] [--with-app] [--full-opt] [--out PATH] [--with-day0] [--with-500k]
# ============================================================
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
export PATH="$HOME/.cargo/bin:$PATH"

TIER="${1:-fast}"
if [ "$#" -gt 0 ]; then shift; fi

SUITE=""
WITH_APP=0
FULL_OPT=0
WITH_DAY0=0
WITH_500K=0
E2E_OUT="/tmp/trove_e2e_report.json"

usage() {
  cat <<EOF
Usage: $0 <fast|swift|rust|release> [OPTIONS]
  fast                  Static lint (tools/ + extension/) + SSoT & redline gate (~1s)
  swift                 fast + fast TroveVerify (--skip-rust --verify-only) + E2E (default: core, ~1 min)
  rust                  fast + cargo test --workspace + cargo build --release -p trove-ffi + fast TroveVerify + E2E (default: core)
  release               fast + full Rust release workspace + TroveNative.app + -O TroveVerify + E2E all + DMG dry-run

Options:
  --suite <SPEC>        Override TroveVerify --e2e-suite --suite (e.g. core, fast, assets, all, storage,icloud)
  --with-app            Also build & verify dist/TroveNative.app (-Osize) in swift/rust tiers
  --full-opt            Compile TroveVerify with -O instead of -Onone in swift/rust tiers
  --out <PATH>          Output path for E2E JSON report (default: /tmp/trove_e2e_report.json)
  --with-day0           Also run TroveVerify --live-ui-test --day0 (GUI focus)
  --with-500k           Also run TroveVerify --scale-500k-stress (500k realistic stress probe)
  -h, --help            Show this help
EOF
}

case "$TIER" in
  -h|--help) usage; exit 0 ;;
  fast|swift|rust|release) ;;
  *) echo "Unknown gate tier: $TIER" >&2; usage >&2; exit 2 ;;
esac

while [ "$#" -gt 0 ]; do
  case "$1" in
    --suite) shift; [ "$#" -gt 0 ] || { echo "Missing value for --suite" >&2; exit 2; }; SUITE="$1" ;;
    --suite=*) SUITE="${1#--suite=}" ;;
    --out) shift; [ "$#" -gt 0 ] || { echo "Missing value for --out" >&2; exit 2; }; E2E_OUT="$1" ;;
    --with-app) WITH_APP=1 ;;
    --full-opt) FULL_OPT=1 ;;
    --with-day0) WITH_DAY0=1 ;;
    --with-500k) WITH_500K=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

VERIFY_BIN="$ROOT/native/TroveMac/.build/release/TroveVerify"

run_fast_gate() {
  echo "==> [Gate:fast] 活跃工具语法、扩展语法与全仓 SSoT 红线校验"
  python3 -X utf8 -m compileall -q "$ROOT/tools"
  sh -n "$ROOT/tools/build_native_mac_app.sh" "$ROOT/tools/release_mac_dmg.sh" "$ROOT/tools/gate.sh"
  node -e '
    const fs = require("fs"), vm = require("vm");
    let n = 0;
    for (const f of process.argv.slice(1)) {
      if (!fs.existsSync(f)) continue;
      new vm.Script(fs.readFileSync(f, "utf8"), { filename: f });
      n++;
    }
    if (!n) { console.error("No extension JS files checked"); process.exit(1); }
  ' "$ROOT"/extension/*.js "$ROOT"/extension/sites/*.js
  if [ "$WITH_APP" -eq 1 ] || [ "$TIER" = "release" ]; then
    python3 -X utf8 "$ROOT/tools/check_ssot.py" --strict --skip-app
  else
    python3 -X utf8 "$ROOT/tools/check_ssot.py" --strict
  fi
}

build_dev_verify() {
  _flags="--skip-rust --verify-only"
  if [ "$WITH_APP" -eq 1 ]; then _flags="--skip-rust --with-verify"; fi
  if [ "$FULL_OPT" -eq 0 ] && [ "$WITH_500K" -eq 0 ]; then _flags="$_flags --fast-verify"; fi
  # shellcheck disable=SC2086
  "$ROOT/tools/build_native_mac_app.sh" $_flags
  if [ "$WITH_APP" -eq 1 ]; then
    python3 -X utf8 "$ROOT/tools/check_ssot.py" --strict --require-app
  fi
}

run_e2e_suite() {
  _suite="${SUITE:-$2}"
  echo "==> [Gate:$1] 运行 TroveVerify E2E (--suite $_suite)"
  "$VERIFY_BIN" --e2e-suite --suite "$_suite" --out "$E2E_OUT" >/dev/null
  echo "==> [Gate:$1] E2E PASS -> $E2E_OUT"
}

run_fast_gate
case "$TIER" in
  fast) ;;
  swift)
    build_dev_verify
    run_e2e_suite swift core
    ;;
  rust)
    echo "==> [Gate:rust] Rust 工作区单测 + 仅编译 trove-ffi (--release)"
    (cd "$ROOT/trove-rs" && cargo test --workspace && cargo build --release -p trove-ffi)
    build_dev_verify
    run_e2e_suite rust core
    ;;
  release)
    echo "==> [Gate:release] Rust 全量单测与全仓 Release 构建"
    (cd "$ROOT/trove-rs" && cargo test --workspace && cargo build --release --workspace)
    "$ROOT/tools/build_native_mac_app.sh" --skip-rust --with-verify
    python3 -X utf8 "$ROOT/tools/check_ssot.py" --strict --require-app
    run_e2e_suite release all
    "$ROOT/tools/release_mac_dmg.sh" --dry-run --skip-build --out /tmp/trove_release_dryrun
    ;;
esac

if [ "$WITH_DAY0" -eq 1 ]; then
  echo "==> [Gate] 运行 Day-0 Live UI 巡检"
  "$VERIFY_BIN" --live-ui-test --day0 /tmp/trove_day0_ui
fi
if [ "$WITH_500K" -eq 1 ]; then
  echo "==> [Gate] 运行 500k 原生规模压测"
  "$VERIFY_BIN" --scale-500k-stress --out /tmp/trove_scale_500k.json
fi
echo "==> [Gate:$TIER] 全部校验通过"
