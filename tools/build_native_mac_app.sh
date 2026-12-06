#!/bin/sh
# ============================================================
#  构建纯原生 macOS App：dist/TroveNative.app（及可选验证产物 TroveVerify）
#  Rust (libtrove_ffi.a) + Swift (AppKit/SwiftUI/Metal/ImageIO)
# ============================================================
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
OUT="$ROOT/dist"
BUILD_APP=1
BUILD_VERIFY=0
FAST_VERIFY=0
SKIP_RUST=0
SKIP_SIGN=0
REPACK_ICONS=0
OUT_SET=0
ICON_VARIANT="f1"
ARCH_OVERRIDE="${TROVE_ARCH:-}"
MIN_OS_OVERRIDE="${TROVE_MIN_OS:-}"
LEGACY_INTEL=0
APPLY_ICLOUD_APP=""
APPLY_ICLOUD_PROFILE=""
RENDER_ICLOUD_PROFILE=""
RENDER_ICLOUD_OUT=""

# 体积守卫预算（单位 KiB）：25.0 MiB 软预算预警；默认无硬阻断（显式设 TROVE_MAX_APP_KB > 0 可启用硬上限）
WARN_SIZE_KB=25600
MAX_SIZE_KB="${TROVE_MAX_APP_KB:-0}"

usage() {
  echo "Usage: $0 [--with-verify | --verify-only | --repack-icons] [--fast-verify] [--skip-rust] [--skip-sign] [--arch arm64|x86_64] [--min-os VER] [--legacy-intel] [--icon-variant f1|f3] [OUT_DIR]"
  echo "       $0 --apply-icloud-profile <APP> <PROFILE>"
  echo "       $0 --render-icloud-entitlements <PROFILE> <OUT_PLIST>"
}

apply_icloud_profile_to_app() {
  _tapp="$1"
  _prof="$2"
  _tplist="$_tapp/Contents/Info.plist"
  [ -f "$_prof" ] || { echo "Error: TROVE_PROVISIONING_PROFILE 文件不存在：$_prof" >&2; exit 1; }
  [ -f "$_tplist" ] || { echo "Error: 缺少 Info.plist：$_tplist" >&2; exit 1; }
  if command -v security >/dev/null 2>&1; then
    security cms -D -i "$_prof" >/dev/null
  fi
  cp "$_prof" "$_tapp/Contents/embedded.provisionprofile"
  for _cmd in \
    "Add :NSUbiquitousContainers dict" \
    "Add :NSUbiquitousContainers:iCloud.com.trove.native dict" \
    "Add :NSUbiquitousContainers:iCloud.com.trove.native:NSUbiquitousContainerIsDocumentScopePublic bool true" \
    "Add :NSUbiquitousContainers:iCloud.com.trove.native:NSUbiquitousContainerName string Trove" \
    "Add :NSUbiquitousContainers:iCloud.com.trove.native:NSUbiquitousContainerSupportedFolderLevels string Any"
  do
    /usr/libexec/PlistBuddy -c "$_cmd" "$_tplist" 2>/dev/null || true
  done
  plutil -lint "$_tplist" >/dev/null
}

render_icloud_entitlements() {
  _prof="$1"
  _out_plist="$2"
  _tpl="$ROOT/tools/entitlements.icloud.plist"
  [ -f "$_tpl" ] || { echo "Error: 缺少 iCloud entitlements 模板：$_tpl" >&2; exit 1; }
  plutil -lint "$_tpl" >/dev/null
  [ -n "$_out_plist" ] || { echo "Error: 缺少渲染输出路径" >&2; exit 1; }
  command -v python3 >/dev/null 2>&1 || { echo "Error: 渲染 iCloud entitlements 需要 python3" >&2; exit 1; }

  python3 -X utf8 - "$_tpl" "$_prof" "$_out_plist" "${TROVE_TEAM_ID:-}" <<'PY'
import pathlib, plistlib, re, shutil, subprocess, sys

tpl_path, prof_path, out_path, env_team = sys.argv[1:5]
env_team = env_team.strip().rstrip(".")
prof_team = ""

if prof_path:
    pp = pathlib.Path(prof_path)
    if not pp.is_file():
        sys.exit(f"Error: provisioning profile 不存在：{prof_path}")
    raw_bytes = None
    cms_err = ""
    if shutil.which("security"):
        p = subprocess.run(["security", "cms", "-D", "-i", str(pp)], capture_output=True)
        if p.returncode == 0 and p.stdout:
            raw_bytes = p.stdout
        else:
            cms_err = (p.stderr or b"").decode("utf-8", "replace").strip() or str(p.returncode)
    if raw_bytes is None:
        # Fallback: extract embedded XML plist block if profile is an unsigned XML test fixture
        raw = pp.read_bytes()
        s_idx, e_idx = raw.find(b"<?xml"), raw.rfind(b"</plist>")
        if s_idx >= 0 and e_idx > s_idx:
            raw_bytes = raw[s_idx : e_idx + len(b"</plist>")]
        elif cms_err and not env_team:
            sys.exit(f"Error: security cms -D 解析描述文件失败：{cms_err}")
    if raw_bytes:
        try:
            doc = plistlib.loads(raw_bytes)
        except Exception as exc:
            if not env_team:
                sys.exit(f"Error: 无法解析描述文件 plist：{exc}")
            doc = {}
        ent = doc.get("Entitlements") if isinstance(doc, dict) else None
        if isinstance(ent, dict) and isinstance(ent.get("com.apple.developer.team-identifier"), str):
            prof_team = ent["com.apple.developer.team-identifier"].strip().rstrip(".")
        if not prof_team and isinstance(doc, dict):
            for key in ("TeamIdentifier", "ApplicationIdentifierPrefix"):
                val = doc.get(key)
                if isinstance(val, list) and val and isinstance(val[0], str) and val[0].strip():
                    prof_team = val[0].strip().rstrip(".")
                    break

if prof_team and env_team and prof_team != env_team:
    sys.exit(f"Error: TROVE_TEAM_ID ({env_team}) 与描述文件 Team ID ({prof_team}) 不一致，拒绝签名以防 AMFI SIGKILL")

team_id = prof_team or env_team
if not team_id:
    sys.exit("Error: 无法从 embedded.provisionprofile 或 TROVE_TEAM_ID 提取 Team ID，拒绝使用未展开的 $(TeamIdentifierPrefix)")
if not re.fullmatch(r"[A-Za-z0-9]{4,32}", team_id):
    sys.exit(f"Error: 非法 Team ID 格式：{team_id!r}（仅允许字母与数字）")

prefix = f"{team_id}."
tpl_text = pathlib.Path(tpl_path).read_text(encoding="utf-8")
# Strip template comments so the rendered plist has zero literal "$(" anywhere
tpl_clean = re.sub(r"<!--.*?-->\s*", "", tpl_text, flags=re.S)
rendered = tpl_clean.replace("$(TeamIdentifierPrefix)", prefix).replace("$(AppIdentifierPrefix)", prefix)

if "$(" in rendered:
    sys.exit("Error: 渲染后的 iCloud entitlements 仍残留未展开宏 '$('，已中止签名")

parsed = plistlib.loads(rendered.encode("utf-8"))
kv = parsed.get("com.apple.developer.ubiquity-kvstore-identifier")
expected_kv = f"{prefix}com.trove.native"
if kv != expected_kv:
    sys.exit(f"Error: 渲染后 ubiquity-kvstore-identifier={kv!r} != {expected_kv!r}")

out_p = pathlib.Path(out_path)
out_p.parent.mkdir(parents=True, exist_ok=True)
out_p.write_text(rendered, encoding="utf-8")
PY
  plutil -lint "$_out_plist" >/dev/null
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --with-verify) BUILD_APP=1; BUILD_VERIFY=1 ;;
    --verify-only) BUILD_APP=0; BUILD_VERIFY=1 ;;
    --fast-verify) FAST_VERIFY=1 ;;
    --skip-rust) SKIP_RUST=1 ;;
    --skip-sign) SKIP_SIGN=1 ;;
    --repack-icons) BUILD_APP=1; REPACK_ICONS=1 ;;
    --arch)
      shift; [ "$#" -gt 0 ] || { echo "Missing value for --arch (expected: arm64 or x86_64)" >&2; exit 2; }
      ARCH_OVERRIDE="$1" ;;
    --arch=*) ARCH_OVERRIDE="${1#--arch=}" ;;
    --min-os)
      shift; [ "$#" -gt 0 ] || { echo "Missing value for --min-os (e.g. 15.0 or 13.0)" >&2; exit 2; }
      MIN_OS_OVERRIDE="$1" ;;
    --min-os=*) MIN_OS_OVERRIDE="${1#--min-os=}" ;;
    --legacy-intel)
      LEGACY_INTEL=1
      ARCH_OVERRIDE="x86_64"
      [ -n "$MIN_OS_OVERRIDE" ] || MIN_OS_OVERRIDE="13.0" ;;
    --apply-icloud-profile)
      [ "$#" -ge 3 ] || { usage >&2; exit 2; }
      APPLY_ICLOUD_APP="$2"; APPLY_ICLOUD_PROFILE="$3"; shift 2 ;;
    --render-icloud-entitlements)
      [ "$#" -ge 3 ] || { usage >&2; exit 2; }
      RENDER_ICLOUD_PROFILE="$2"; RENDER_ICLOUD_OUT="$3"; shift 2 ;;
    --icon-variant)
      shift; [ "$#" -gt 0 ] || { echo "Missing value for --icon-variant (expected: f1 or f3)" >&2; exit 2; }
      ICON_VARIANT="$1" ;;
    --icon-variant=*) ICON_VARIANT="${1#--icon-variant=}" ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)
      [ "$OUT_SET" -eq 0 ] || { echo "Unexpected extra argument: $1" >&2; exit 2; }
      OUT="$1"; OUT_SET=1 ;;
  esac
  shift
done

if [ -n "$APPLY_ICLOUD_APP" ]; then
  apply_icloud_profile_to_app "$APPLY_ICLOUD_APP" "$APPLY_ICLOUD_PROFILE"
  exit 0
fi

if [ -n "$RENDER_ICLOUD_OUT" ]; then
  render_icloud_entitlements "$RENDER_ICLOUD_PROFILE" "$RENDER_ICLOUD_OUT"
  exit 0
fi

case "$ICON_VARIANT" in
  f1|f3) ;;
  *) echo "Invalid --icon-variant: $ICON_VARIANT (expected: f1 or f3)" >&2; exit 2 ;;
esac

HOST_ARCH="$(uname -m)"
ARCH="${ARCH_OVERRIDE:-$HOST_ARCH}"
case "$ARCH" in
  arm64|x86_64) ;;
  *) echo "Invalid --arch: $ARCH (expected: arm64 or x86_64)" >&2; exit 2 ;;
esac

if [ -n "$MIN_OS_OVERRIDE" ]; then
  MIN_OS="$MIN_OS_OVERRIDE"
elif [ "$ARCH" = "x86_64" ]; then
  MIN_OS="13.0"
else
  MIN_OS="15.0"
fi
case "$MIN_OS" in
  *[!0-9.]*|""|.*|*.)
    echo "Invalid --min-os: $MIN_OS (expected numeric macOS version, e.g. 15.0 or 13.0)" >&2; exit 2 ;;
esac
MIN_OS_MAJOR="${MIN_OS%%.*}"

if [ "$LEGACY_INTEL" -eq 1 ] && [ "$OUT_SET" -eq 0 ]; then
  OUT="$ROOT/dist/x86_64"
fi

# Per-arch build directories so arm64 (default host 15.0) and x86_64 never clobber each other
if [ "$ARCH" = "$HOST_ARCH" ] && [ "$ARCH" = "arm64" ] && [ "$MIN_OS" = "15.0" ]; then
  RUST_TRIPLE=""
  RUST_TARGET_DIR="$ROOT/trove-rs/target/release"
  BUILD_REL="$ROOT/native/TroveMac/.build/release"
elif [ "$ARCH" = "x86_64" ]; then
  RUST_TRIPLE="x86_64-apple-darwin"
  RUST_TARGET_DIR="$ROOT/trove-rs/target/x86_64-apple-darwin/release"
  BUILD_REL="$ROOT/native/TroveMac/.build/release-x86_64"
else
  RUST_TRIPLE="aarch64-apple-darwin"
  RUST_TARGET_DIR="$ROOT/trove-rs/target/aarch64-apple-darwin/release"
  BUILD_REL="$ROOT/native/TroveMac/.build/release-arm64"
fi

APP="$OUT/TroveNative.app"
BIN_PATH="$BUILD_REL/TroveNative"
VERIFY_BIN="$BUILD_REL/TroveVerify"
CLI_REL_BIN="$RUST_TARGET_DIR/trove"
FFI_LIB_PATH="$RUST_TARGET_DIR/libtrove_ffi.a"
SRC_PROD="$ROOT/native/TroveMac/Sources/TroveNative"
SRC_VERIFY="$ROOT/native/TroveMac/Verify"
export PATH="$HOME/.cargo/bin:$PATH"

sync_if_changed() {
  if [ ! -f "$2" ] || ! cmp -s "$1" "$2"; then
    mkdir -p "$(dirname "$2")"
    cp "$1" "$2"
  fi
}

read_cargo_workspace_version() {
  [ -f "$1" ] || return 0
  awk '
    /^\[workspace\.package\][[:space:]]*$/ { in_ws=1; next }
    /^\[/ { in_ws=0 }
    in_ws && /^[[:space:]]*version[[:space:]]*=[[:space:]]*"[^"]+"/ {
      sub(/^[^"]*"/, ""); sub(/".*$/, ""); print; exit
    }
  ' "$1"
}

SDK_PATH="$(xcrun --show-sdk-path)"
SDK_VER="$(xcrun --show-sdk-version 2>/dev/null || echo '15.0')"
SDK_MAJOR="${SDK_VER%%.*}"
case "$SDK_MAJOR" in
  *[!0-9]*|"") SDK_MAJOR=15 ;;
esac

check_rust_symbol_floor() {
  if [ "$MIN_OS_MAJOR" -ge 15 ]; then
    return 0
  fi
  command -v nm >/dev/null 2>&1 || return 0
  _forbidden_re='ISOGainMap|EncodeRequest|EncodeToISOHDR|EncodeToISOGainmap|DecodeRequest|DecodeToHDR|sqlite3_is_interrupted|sqlite3_set_clientdata|sqlite3_get_clientdata|sqlite3_set_errmsg'
  for _bin in "$@"; do
    [ -f "$_bin" ] || continue
    _hits="$(nm -u "$_bin" 2>/dev/null | grep -E "$_forbidden_re" || true)"
    if [ -n "$_hits" ]; then
      echo "Error: $_bin 包含高于 macOS ${MIN_OS} 基线的强链接符号：" >&2
      printf '%s\n' "$_hits" | head -n 20 >&2
      return 1
    fi
  done
  echo "==> [Rust] macOS ${MIN_OS} 符号地板校验通过（0 个 macOS 14/15 ImageIO 或 SQLite 3.41+ 强符号）"
}

compile_swift_target() {
  _out_bin="$1"
  _extra_flag="$2"
  shift 2

  _src_list=""
  for _dir in "$@"; do
    [ -d "$_dir" ] || { echo "Error: Swift source directory not found: $_dir" >&2; return 1; }
    _found="$(find "$_dir" -type f -name '*.swift' | sort)"
    if [ -n "$_found" ]; then
      _src_list="${_src_list:+${_src_list}
}${_found}"
    fi
  done
  [ -n "$_src_list" ] || { echo "Error: no .swift sources found in: $*" >&2; return 1; }

  mkdir -p "$(dirname "$_out_bin")"
  set -f
  _old_ifs="${IFS:-}"
  IFS='
'
  # shellcheck disable=SC2086
  set -- $_src_list
  IFS="$_old_ifs"
  set +f

  if [ "$SDK_MAJOR" -ge 27 ]; then
    set -- -DTROVE_SDK_27 "$@"
  fi
  if [ "$SDK_MAJOR" -ge 26 ]; then
    set -- -DTROVE_SDK_26 "$@"
  fi

  _jobs="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
  if [ -n "$_extra_flag" ]; then
    if [ "$FAST_VERIFY" -eq 1 ]; then
      set -- -Onone -j"$_jobs" "$_extra_flag" -ltrove_ffi "$@"
    else
      set -- -O -whole-module-optimization -num-threads "$_jobs" "$_extra_flag" -ltrove_ffi "$@"
    fi
  else
    _fe_help="$(swiftc -frontend -help-hidden 2>&1 || true)"
    if printf '%s\n' "$_fe_help" | grep -Fq -- "-sil-inline-caller-benefit-reduction-factor"; then
      set -- -Xfrontend -sil-inline-caller-benefit-reduction-factor -Xfrontend 4 "$@"
    fi
    if printf '%s\n' "$_fe_help" | grep -Fq -- "-internalize-at-link"; then
      set -- -Xfrontend -internalize-at-link "$@"
    fi
    if printf '%s\n' "$_fe_help" | grep -Fq -- "-conditional-runtime-records"; then
      set -- -Xfrontend -conditional-runtime-records "$@"
    fi
    if printf '%s\n' "$_fe_help" | grep -Fq -- "-mergeable-traps"; then
      set -- -Xfrontend -mergeable-traps "$@"
    fi
    if [ "$ARCH" = "arm64" ]; then
      set -- -Xllvm -aarch64-enable-global-merge "$@"
    fi
    set -- \
      -Osize -whole-module-optimization -gline-tables-only \
      -Xllvm -enable-machine-outliner=always -Xllvm -machine-outliner-reruns=2 \
      -Xllvm -enable-linkonceodr-outlining -Xllvm -enable-merge-functions \
      -Xllvm -mergefunc-use-aliases \
      -Xlinker -dead_strip -Xlinker -dead_strip_dylibs -Xlinker -hidden-ltrove_ffi \
      "$@"
  fi

  swiftc \
    -sdk "$SDK_PATH" -target "${ARCH}-apple-macos${MIN_OS}" \
    -I "$ROOT/native/TroveMac/Sources/CTroveFFI/include" -L "$RUST_TARGET_DIR" \
    -lsqlite3 -liconv -lcompression \
    -framework AppKit -framework SwiftUI -framework Metal -framework MetalKit \
    -framework ImageIO -framework QuickLookUI -framework QuickLookThumbnailing -framework AVFoundation -framework AVKit \
    -framework QuartzCore -framework CoreGraphics -framework CoreImage -framework CoreVideo -framework CoreText -framework UniformTypeIdentifiers \
    -framework Security -framework CoreFoundation -framework Vision -framework Accelerate -framework CoreServices -framework CoreML \
    -framework PDFKit -framework SceneKit -framework ModelIO -framework WebKit -framework Speech -framework SoundAnalysis \
    -framework LocalAuthentication -framework ServiceManagement -framework Photos \
    -framework CoreSpotlight -framework Carbon \
    "$@" -o "$_out_bin"
}

build_optional_metallib() {
  _out_lib="$1/TroveWall.metallib"
  if ! xcrun --find metal >/dev/null 2>&1 || ! xcrun --find metallib >/dev/null 2>&1; then
    echo "==> [Metal] 未检测到 xcrun metal/metallib（纯 CLT 环境），跳过 .metallib 预编译，运行时将自动回退 makeLibrary(source:)"
    return 0
  fi

  _tmp_dir="$OUT/.metallib_tmp"
  rm -rf "$_tmp_dir" && mkdir -p "$_tmp_dir"
  _air_list=""
  _shader_swift="$SRC_PROD/Render/MetalWallShaders.swift"
  if [ -f "$_shader_swift" ] && command -v python3 >/dev/null 2>&1; then
    if python3 - "$_shader_swift" "$_tmp_dir/TroveWall.metal" <<'PY'
import re, sys
m = re.search(r'let\s+kMetalWallShaderSource\s*=\s*"""\n(.*?)\n"""', open(sys.argv[1], encoding="utf-8").read(), re.S)
if not m: sys.exit(1)
open(sys.argv[2], "w", encoding="utf-8", newline="\n").write(m.group(1) + "\n")
PY
    then
      if xcrun metal -c -O2 -mmacosx-version-min="${MIN_OS}" "$_tmp_dir/TroveWall.metal" -o "$_tmp_dir/TroveWall.air" 2>/dev/null; then
        _air_list="$_tmp_dir/TroveWall.air"
      else
        echo "==> [Metal][WARN] 预编译 TroveWall.metal 失败，已优雅跳过（运行时回退 makeLibrary(source:)）" >&2
      fi
    fi
  fi

  _extra_metals="$(find "$SRC_PROD/Render" -maxdepth 2 -type f -name '*.metal' 2>/dev/null | sort || true)"
  _idx=0
  for _mf in $_extra_metals; do
    _idx=$((_idx + 1))
    _air="$_tmp_dir/extra_${_idx}.air"
    if xcrun metal -c -O2 -mmacosx-version-min="${MIN_OS}" "$_mf" -o "$_air" 2>/dev/null; then
      _air_list="$_air_list $_air"
    else
      echo "==> [Metal][WARN] 预编译 $_mf 失败，已跳过" >&2
    fi
  done

  if [ -n "$_air_list" ]; then
    # shellcheck disable=SC2086
    if xcrun metallib $_air_list -o "$_out_lib" 2>/dev/null; then
      echo "==> [Metal] 已预编译 $(basename "$_out_lib") ($(du -sh "$_out_lib" | awk '{print $1}'))"
    else
      rm -f "$_out_lib"
      echo "==> [Metal][WARN] metallib 链接失败，运行时将回退 makeLibrary(source:)" >&2
    fi
  else
    echo "==> [Metal] 无可预编译的着色器单元，跳过 .metallib 生成"
  fi
  rm -rf "$_tmp_dir"
}

package_optional_localizations() {
  _dest_res="$1"
  _lproj_count=0
  for _res_root in "$ROOT/native/TroveMac/Resources" "$SRC_PROD/Resources"; do
    [ -d "$_res_root" ] || continue
    for _lproj in "$_res_root"/*.lproj; do
      [ -d "$_lproj" ] || continue
      _dst_lproj="$_dest_res/$(basename "$_lproj")"
      mkdir -p "$_dst_lproj"
      for _f in "$_lproj"/*; do
        [ -f "$_f" ] || continue
        _dst_file="$_dst_lproj/$(basename "$_f")"
        case "$_f" in
          *.strings)
            if command -v plutil >/dev/null 2>&1 && plutil -lint "$_f" >/dev/null 2>&1; then
              plutil -convert binary1 -o "$_dst_file" "$_f" >/dev/null 2>&1 || cp "$_f" "$_dst_file"
            else
              cp "$_f" "$_dst_file"
            fi ;;
          *) cp "$_f" "$_dst_file" ;;
        esac
      done
      _lproj_count=$((_lproj_count + 1))
    done
  done
  if [ "$_lproj_count" -gt 0 ]; then
    echo "==> [L10n] 已打包 ${_lproj_count} 个本地化资源目录 (.lproj)"
  else
    echo "==> [L10n] 未发现 .lproj 资源目录，跳过本地化打包"
  fi
}

package_bundled_extension() {
  _dest_res="$1"
  _ext_src="$ROOT/extension"
  [ -f "$_ext_src/manifest.json" ] || { echo "==> [Extension][WARN] 未发现 $_ext_src/manifest.json，跳过浏览器扩展打包" >&2; return 0; }
  mkdir -p "$_dest_res"
  _dest_zip="$(cd "$_dest_res" && pwd)/TroveExtension.zip"
  _ext_stage="$OUT/.trove_ext_stage_$$"
  rm -rf "$_ext_stage" "$_dest_zip"
  mkdir -p "$_ext_stage/extension"
  cp -R "$_ext_src/." "$_ext_stage/extension/"
  rm -f "$_ext_stage/extension/README.md"
  find "$_ext_stage/extension" -name '.DS_Store' -delete 2>/dev/null || true
  find "$_ext_stage/extension" -type d -name '__MACOSX' -exec rm -rf {} + 2>/dev/null || true
  xattr -cr "$_ext_stage/extension" 2>/dev/null || true
  if [ -x /usr/bin/zip ]; then
    (cd "$_ext_stage" && /usr/bin/zip -rq -9 "$_dest_zip" extension -x '*/README.md' '*/.DS_Store' '*/__MACOSX/*' '__MACOSX/*')
  else
    /usr/bin/ditto -c -k --norsrc --keepParent "$_ext_stage/extension" "$_dest_zip"
  fi
  rm -rf "$_ext_stage"
  [ -f "$_dest_zip" ] || { echo "Error: 生成 $_dest_zip 失败" >&2; return 1; }
  echo "==> [Extension] 已打包 TroveExtension.zip ($(du -sk "$_dest_zip" | awk '{print $1}') KiB)"
}

package_bundled_cli() {
  _dest_app="$1"
  _dest_cli="$_dest_app/Contents/MacOS/trove"
  if [ "$REPACK_ICONS" -eq 1 ] && [ -x "$_dest_cli" ] && [ ! -f "$CLI_REL_BIN" ]; then
    echo "==> [CLI] --repack-icons 保留已有单包伴生 CLI：Contents/MacOS/trove"
    return 0
  fi
  if [ -f "$CLI_REL_BIN" ]; then
    mkdir -p "$_dest_app/Contents/MacOS"
    cp "$CLI_REL_BIN" "$_dest_cli"
    strip -S "$_dest_cli" 2>/dev/null || true
    strip -x "$_dest_cli" 2>/dev/null || true
    chmod +x "$_dest_cli"
    _cli_kb="$(du -sk "$_dest_cli" | awk '{print $1}')"
    _cli_mib="$(awk "BEGIN {printf \"%.2f\", $_cli_kb / 1024}")"
    echo "==> [CLI] 已内置单包伴生 CLI：Contents/MacOS/trove (${_cli_mib} MiB / ${_cli_kb} KiB)"
  elif [ "$SKIP_RUST" -eq 1 ] && [ "${TROVE_REQUIRE_BUNDLED_CLI:-0}" != "1" ]; then
    echo "==> [CLI][WARN] --skip-rust 且未发现 ${CLI_REL_BIN}，跳过内置 trove CLI（完整构建将自动编译并打包）" >&2
  else
    _cargo_hint="cargo build --release -p trove-migrate --bin trove"
    if [ -n "$RUST_TRIPLE" ]; then
      _cargo_hint="cargo build --release --target ${RUST_TRIPLE} -p trove-migrate --bin trove"
    fi
    echo "Error: 未找到发布版 trove CLI 二进制：${CLI_REL_BIN}（请运行 ${_cargo_hint}）" >&2
    return 1
  fi
}

check_app_size_guard() {
  _kb="$(du -sk "$1" | awk '{print $1}')"
  _mib="$(awk "BEGIN {printf \"%.2f\", $_kb / 1024}")"
  _breakdown=""
  if [ -f "$1/Contents/MacOS/TroveNative" ]; then
    _main_mib="$(awk "BEGIN {printf \"%.2f\", $(du -sk "$1/Contents/MacOS/TroveNative" | awk '{print $1}') / 1024}")"
    if [ -f "$1/Contents/MacOS/trove" ]; then
      _cli_mib="$(awk "BEGIN {printf \"%.2f\", $(du -sk "$1/Contents/MacOS/trove" | awk '{print $1}') / 1024}")"
      _breakdown="；含主进程 TroveNative ${_main_mib} MiB + 同级伴生 CLI trove ${_cli_mib} MiB"
    else
      _breakdown="；含主进程 TroveNative ${_main_mib} MiB"
    fi
  fi
  if [ "$MAX_SIZE_KB" -gt 0 ] && [ "$_kb" -gt "$MAX_SIZE_KB" ]; then
    _max_mib="$(awk "BEGIN {printf \"%.2f\", $MAX_SIZE_KB / 1024}")"
    echo "ERROR: $1 体积 ${_mib} MiB (${_kb} KiB${_breakdown}) 超过显式上限 ${_max_mib} MiB (${MAX_SIZE_KB} KiB)！" >&2
    return 1
  elif [ "$_kb" -gt "$WARN_SIZE_KB" ]; then
    echo "WARN: $1 体积 ${_mib} MiB (${_kb} KiB${_breakdown}) 超过软预算预警线 25.0 MiB（仅提示，不阻断构建）" >&2
  else
    echo "==> [Size] $1 体积 ${_mib} MiB（软预算预警线 <= 25.0 MiB，无硬阻断${_breakdown}）"
  fi
}

build_icns_from_png() {
  _src_png="$1"
  _dest_icns="$2"
  _iconset="$OUT/native_icon_tmp.iconset"
  rm -rf "$_iconset" && mkdir -p "$_iconset"
  _pids=""
  for _spec in "16:icon_16x16.png" "32:icon_32x32.png" "64:icon_32x32@2x.png" "128:icon_128x128.png" "256:icon_256x256.png" "512:icon_512x512.png"; do
    sips -z "${_spec%%:*}" "${_spec%%:*}" "$_src_png" --out "$_iconset/${_spec#*:}" >/dev/null &
    _pids="$_pids $!"
  done
  if [ "$(sips -g pixelWidth -g pixelHeight "$_src_png" 2>/dev/null | awk '/pixel(Width|Height):/{printf "%s ", $2}')" = "1024 1024 " ]; then
    cp "$_src_png" "$_iconset/icon_512x512@2x.png"
  else
    sips -z 1024 1024 "$_src_png" --out "$_iconset/icon_512x512@2x.png" >/dev/null &
    _pids="$_pids $!"
  fi
  for _pid in $_pids; do wait "$_pid"; done
  # Deduplicated iconset: 16/32/64/128/256/512/1024 px unique resolutions (avoids verbatim duplicate PNG chunks in .icns)
  iconutil -c icns "$_iconset" -o "$_dest_icns"
  rm -rf "$_iconset"
  # 无损重压 .icns 内 PNG 块（zlib level 9，保留全部色彩/透明块，100% 像素无损）
  if command -v python3 >/dev/null 2>&1 && [ -f "$_dest_icns" ]; then
    python3 - "$_dest_icns" <<'PY' || true
import pathlib, struct, sys, zlib
p = pathlib.Path(sys.argv[1])
src = p.read_bytes()
if len(src) < 8 or src[:4] != b"icns": sys.exit(0)
KEEP = {b"IHDR", b"PLTE", b"tRNS", b"sRGB", b"gAMA", b"cHRM", b"iCCP", b"IEND"}
PNG_SIG = b"\x89PNG\r\n\x1a\n"
def recomp(png: bytes) -> bytes:
    if len(png) < 16 or png[:8] != PNG_SIG: return png
    off, chunks, idat = 8, [], bytearray()
    while off + 8 <= len(png):
        ln, ct = struct.unpack(">I", png[off:off+4])[0], png[off+4:off+8]
        end = off + 8 + ln
        if end + 4 > len(png): return png
        cd, off = png[off+8:end], end + 4
        if ct == b"IDAT": idat.extend(cd)
        elif ct in KEEP: chunks.append((ct, cd))
    if not idat or not any(ct == b"IEND" for ct, _ in chunks): return png
    best = zlib.compress(zlib.decompress(bytes(idat)), 9)
    out = bytearray(PNG_SIG)
    for ct, cd in chunks:
        if ct == b"IEND":
            out.extend(struct.pack(">I", len(best)) + b"IDAT" + best + struct.pack(">I", zlib.crc32(b"IDAT" + best) & 0xFFFFFFFF))
        out.extend(struct.pack(">I", len(cd)) + ct + cd + struct.pack(">I", zlib.crc32(ct + cd) & 0xFFFFFFFF))
    return bytes(out) if len(out) < len(png) else png
out, off, changed = bytearray(b"icns\x00\x00\x00\x00"), 8, False
while off + 8 <= len(src):
    tag, sz = src[off:off+4], struct.unpack(">I", src[off+4:off+8])[0]
    if sz < 8 or off + sz > len(src): sys.exit(0)
    body = src[off+8:off+sz]
    if body[:8] == PNG_SIG:
        rc = recomp(body)
        if len(rc) < len(body): body, changed = rc, True
    out.extend(tag + struct.pack(">I", 8 + len(body)) + body)
    off += sz
if changed and len(out) < len(src):
    out[4:8] = struct.pack(">I", len(out))
    p.write_bytes(bytes(out))
PY
  fi
}

if [ "$REPACK_ICONS" -eq 0 ]; then
  if [ "$SKIP_RUST" -eq 1 ] && [ -f "$FFI_LIB_PATH" ]; then
    echo "==> [Rust] --skip-rust 复用已有 libtrove_ffi.a (${FFI_LIB_PATH})"
  else
    _rust_flags="${RUSTFLAGS:-}"
    if [ "$ARCH" = "x86_64" ]; then
      case " $_rust_flags " in
        *"target-feature=+sse4.2,+popcnt"*) ;;
        *) _rust_flags="${_rust_flags:+${_rust_flags} }-C target-feature=+sse4.2,+popcnt" ;;
      esac
    fi
    echo "==> [Rust] 编译 C-ABI 静态库 (trove-ffi --release, arch=${ARCH}, minOS=${MIN_OS}) 并按需同步头文件"
    if [ -n "$RUST_TRIPLE" ]; then
      (cd "$ROOT/trove-rs" && MACOSX_DEPLOYMENT_TARGET="$MIN_OS" LIBSQLITE3_SYS_USE_PKG_CONFIG=0 RUSTFLAGS="$_rust_flags" cargo build --release --target "$RUST_TRIPLE" -p trove-ffi)
    else
      (cd "$ROOT/trove-rs" && MACOSX_DEPLOYMENT_TARGET="$MIN_OS" LIBSQLITE3_SYS_USE_PKG_CONFIG=0 RUSTFLAGS="$_rust_flags" cargo build --release -p trove-ffi)
    fi
    if [ "$BUILD_APP" -eq 1 ]; then
      echo "==> [Rust] 编译单包伴生 CLI (trove-migrate --bin trove --release, arch=${ARCH}, minOS=${MIN_OS})"
      if [ -n "$RUST_TRIPLE" ]; then
        (cd "$ROOT/trove-rs" && MACOSX_DEPLOYMENT_TARGET="$MIN_OS" LIBSQLITE3_SYS_USE_PKG_CONFIG=0 RUSTFLAGS="$_rust_flags" cargo build --release --target "$RUST_TRIPLE" -p trove-migrate --bin trove)
      else
        (cd "$ROOT/trove-rs" && MACOSX_DEPLOYMENT_TARGET="$MIN_OS" LIBSQLITE3_SYS_USE_PKG_CONFIG=0 RUSTFLAGS="$_rust_flags" cargo build --release -p trove-migrate --bin trove)
      fi
    fi
  fi
  if [ "$BUILD_APP" -eq 1 ] && [ -f "$CLI_REL_BIN" ]; then
    check_rust_symbol_floor "$FFI_LIB_PATH" "$CLI_REL_BIN"
  else
    check_rust_symbol_floor "$FFI_LIB_PATH"
  fi
  sync_if_changed "$ROOT/trove-rs/crates/trove-ffi/include/trove_ffi.h" "$ROOT/native/TroveMac/Sources/CTroveFFI/include/trove_ffi.h"
  sync_if_changed "$ROOT/trove-rs/crates/trove-ffi/include/module.modulemap" "$ROOT/native/TroveMac/Sources/CTroveFFI/include/module.modulemap"
fi

if [ "$BUILD_APP" -eq 1 ]; then
  if [ "$REPACK_ICONS" -eq 1 ]; then
    [ -x "$APP/Contents/MacOS/TroveNative" ] || { echo "Error: --repack-icons requires existing binary at $APP/Contents/MacOS/TroveNative" >&2; exit 1; }
    echo "==> [App 1/2] 复用已有可执行文件，仅刷新图标 (${ICON_VARIANT})、资源与 Info.plist"
    rm -f "$APP/Contents/Resources/icon.icns" "$APP/Contents/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon-Dark.icns" "$APP/Contents/Resources/Assets.car"
    mkdir -p "$APP/Contents/Resources"
  else
    echo "==> [App 1/3] 编译纯生产 Swift + Metal 可执行文件 (TroveNative --release, target=${ARCH}-apple-macos${MIN_OS}, sdk=${SDK_VER})"
    rm -rf "${BIN_PATH}.dSYM"
    compile_swift_target "$BIN_PATH" "" "$SRC_PROD"
    echo "==> [App 2/3] 归档 .dSYM 符号表并组装 $APP"
    DSYM_OUT="$OUT/TroveNative.app.dSYM"
    rm -rf "$DSYM_OUT"
    mkdir -p "$OUT"
    if [ -d "${BIN_PATH}.dSYM" ]; then
      cp -R "${BIN_PATH}.dSYM" "$DSYM_OUT"
      echo "==> [dSYM] 已归档符号表至 $DSYM_OUT ($(du -sh "$DSYM_OUT" | awk '{print $1}')，不计入 .app 包体)"
    elif command -v dsymutil >/dev/null 2>&1; then
      if dsymutil "$BIN_PATH" -o "$DSYM_OUT" >/dev/null 2>&1 && [ -d "$DSYM_OUT" ]; then
        echo "==> [dSYM] 已通过 dsymutil 归档符号表至 $DSYM_OUT ($(du -sh "$DSYM_OUT" | awk '{print $1}')，不计入 .app 包体)"
      else
        rm -rf "$DSYM_OUT"
        echo "==> [dSYM][WARN] dsymutil 未产出符号表，已跳过" >&2
      fi
    fi
    rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
    cp "$BIN_PATH" "$APP/Contents/MacOS/TroveNative"
    strip -S "$APP/Contents/MacOS/TroveNative" 2>/dev/null || true
    strip -N "$APP/Contents/MacOS/TroveNative" 2>/dev/null || strip -x "$APP/Contents/MacOS/TroveNative"
    chmod +x "$APP/Contents/MacOS/TroveNative"
  fi

  ICON_F1_PNG="$ROOT/assets/icons/icon.png"
  ICON_F3_PNG="$ROOT/assets/icons/icon-dark.png"
  PRIMARY_ICON_PNG="$ICON_F1_PNG"
  if [ "$ICON_VARIANT" = "f3" ] && [ -f "$ICON_F3_PNG" ]; then PRIMARY_ICON_PNG="$ICON_F3_PNG"; fi

  HAS_ICON=0
  HAS_ASSETS_CAR=0
  if [ -f "$PRIMARY_ICON_PNG" ] && command -v sips >/dev/null 2>&1 && command -v iconutil >/dev/null 2>&1; then
    build_icns_from_png "$PRIMARY_ICON_PNG" "$APP/Contents/Resources/AppIcon.icns"
    HAS_ICON=1
  fi

  if [ "$HAS_ICON" -eq 1 ] && [ -f "$ICON_F1_PNG" ] && [ -f "$ICON_F3_PNG" ] && xcrun --find actool >/dev/null 2>&1; then
    _xcassets="$OUT/native_appicon_tmp.xcassets"
    _appiconset="$_xcassets/AppIcon.appiconset"
    rm -rf "$_xcassets" && mkdir -p "$_appiconset"
    cp "$ICON_F1_PNG" "$_appiconset/icon-f1-1024.png"
    cp "$ICON_F3_PNG" "$_appiconset/icon-f3-1024.png"
    printf '{ "info": { "author": "xcode", "version": 1 } }\n' > "$_xcassets/Contents.json"
    cat > "$_appiconset/Contents.json" <<'JSON'
{
  "images": [
    { "filename": "icon-f1-1024.png", "idiom": "mac", "platform": "macos", "size": "512x512", "scale": "2x" },
    { "filename": "icon-f3-1024.png", "idiom": "mac", "platform": "macos", "size": "512x512", "scale": "2x", "appearances": [{ "appearance": "luminosity", "value": "dark" }] }
  ],
  "info": { "author": "xcode", "version": 1 }
}
JSON
    if xcrun actool "$_xcassets" --compile "$APP/Contents/Resources" --platform macosx --minimum-deployment-target "${MIN_OS}" \
      --app-icon AppIcon --output-partial-info-plist "$OUT/native_assetcatalog_info.plist" >/dev/null 2>&1; then
      HAS_ASSETS_CAR=1
    fi
    rm -rf "$_xcassets" "$OUT/native_assetcatalog_info.plist"
  fi

  if [ "$REPACK_ICONS" -eq 0 ]; then build_optional_metallib "$APP/Contents/Resources"; fi
  package_bundled_cli "$APP"
  package_optional_localizations "$APP/Contents/Resources"
  package_bundled_extension "$APP/Contents/Resources"

  PLIST="$APP/Contents/Info.plist"
  VERSION="0.9.5"
  CARGO_VER="$(read_cargo_workspace_version "$ROOT/trove-rs/Cargo.toml" || true)"
  if [ -n "$CARGO_VER" ]; then
    VERSION="$CARGO_VER"
  fi

  # Monotonic CFBundleVersion: explicit TROVE_BUILD_NUMBER override, or deterministic SemVer-derived numeric build
  if [ -n "${TROVE_BUILD_NUMBER:-}" ]; then
    BUILD_VERSION="$(printf '%s' "$TROVE_BUILD_NUMBER" | tr -d '[:space:]')"
    case "$BUILD_VERSION" in
      *[!0-9.]*|""|.*|*.)
        echo "Error: TROVE_BUILD_NUMBER 格式非法（仅允许数字与点，例如 900 或 900.1）：$TROVE_BUILD_NUMBER" >&2
        exit 1 ;;
    esac
  else
    BUILD_VERSION="$(printf '%s' "$VERSION" | awk -F'[.-]' '{
      if ($1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/) {
        printf "%d", ($1 * 10000) + ($2 * 100) + $3
      } else {
        print $0
      }
    }')"
  fi

  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Trove</string>
  <key>CFBundleDisplayName</key><string>Trove</string>
  <key>CFBundleExecutable</key><string>TroveNative</string>
  <key>CFBundleIdentifier</key><string>com.trove.native</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_VERSION}</string>
  <key>NSHumanReadableCopyright</key><string>Copyright © 2026 Trove. All rights reserved.</string>
  <key>LSMinimumSystemVersion</key><string>${MIN_OS}</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.graphics-design</string>
  <key>NSDesktopFolderUsageDescription</key><string>Trove needs access to your Desktop folder when you open, import, or manage asset libraries stored there or synced via iCloud Drive.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>Trove needs access to your Documents folder when you open, import, or manage asset libraries stored there or synced via iCloud Drive.</string>
  <key>NSDownloadsFolderUsageDescription</key><string>Trove needs access to your Downloads folder when you add it as a Watch Folder or drag and import assets from Downloads.</string>
  <key>NSRemovableVolumesUsageDescription</key><string>Trove needs access to external drives when you open or index asset libraries stored on removable volumes.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Trove uses on-device Apple Speech Recognition to transcribe local audio files only when explicitly requested.</string>
  <key>NSPhotoLibraryUsageDescription</key><string>Trove requests read-only access to your macOS Photos library so you can browse, organize, and search your photos without duplicating files or triggering background iCloud downloads.</string>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>CFBundleURLName</key><string>com.trove.native.url</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>trove</string>
      </array>
    </dict>
  </array>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Trove Library</string>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>LSHandlerRank</key><string>Owner</string>
      <key>LSTypeIsPackage</key><true/>
      <key>CFBundleTypeIconFile</key><string>AppIcon.icns</string>
      <key>LSItemContentTypes</key>
      <array><string>com.trove.library</string></array>
      <key>CFBundleTypeExtensions</key>
      <array><string>trovelib</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Eagle Library</string>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSTypeIsPackage</key><true/>
      <key>LSItemContentTypes</key>
      <array><string>com.trove.eagle-library</string></array>
      <key>CFBundleTypeExtensions</key>
      <array><string>library</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Trove Asset Pack</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Owner</string>
      <key>CFBundleTypeIconFile</key><string>AppIcon.icns</string>
      <key>LSItemContentTypes</key>
      <array><string>com.trove.pack</string></array>
      <key>CFBundleTypeExtensions</key>
      <array><string>trovepack</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Eagle Asset Pack</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array><string>com.trove.eagle-pack</string></array>
      <key>CFBundleTypeExtensions</key>
      <array><string>eaglepack</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Image Asset</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.image</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Video Asset</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.movie</string>
        <string>public.video</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Audio Asset</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.audio</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>PDF Document</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>com.adobe.pdf</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Font Asset</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.font</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>3D Model Asset</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.3d-content</string>
        <string>com.pixar.universal-scene-description</string>
        <string>com.pixar.universal-scene-description-mobile</string>
        <string>org.khronos.gltf</string>
        <string>org.khronos.glb</string>
        <string>public.geometry-definition-format</string>
        <string>public.standard-tesselated-geometry-format</string>
      </array>
      <key>CFBundleTypeExtensions</key>
      <array>
        <string>glb</string>
        <string>gltf</string>
        <string>usdz</string>
        <string>usd</string>
        <string>usdc</string>
        <string>usda</string>
        <string>obj</string>
        <string>fbx</string>
        <string>stl</string>
        <string>dae</string>
        <string>ply</string>
        <string>blend</string>
        <string>3mf</string>
      </array>
    </dict>
  </array>
  <key>UTExportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key><string>com.trove.library</string>
      <key>UTTypeDescription</key><string>Trove Library</string>
      <key>UTTypeIconFile</key><string>AppIcon.icns</string>
      <key>UTTypeConformsTo</key>
      <array>
        <string>com.apple.package</string>
        <string>public.directory</string>
      </array>
      <key>UTTypeTagSpecification</key>
      <dict>
        <key>public.filename-extension</key>
        <array><string>trovelib</string></array>
      </dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>com.trove.pack</string>
      <key>UTTypeDescription</key><string>Trove Asset Pack</string>
      <key>UTTypeIconFile</key><string>AppIcon.icns</string>
      <key>UTTypeConformsTo</key>
      <array>
        <string>public.zip-archive</string>
        <string>public.data</string>
      </array>
      <key>UTTypeTagSpecification</key>
      <dict>
        <key>public.filename-extension</key>
        <array><string>trovepack</string></array>
      </dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>com.trove.item-id</string>
      <key>UTTypeDescription</key><string>Trove Asset Identifier</string>
      <key>UTTypeConformsTo</key>
      <array>
        <string>public.utf8-plain-text</string>
      </array>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>com.trove.folder-id</string>
      <key>UTTypeDescription</key><string>Trove Folder Identifier</string>
      <key>UTTypeConformsTo</key>
      <array>
        <string>public.utf8-plain-text</string>
      </array>
    </dict>
  </array>
  <key>UTImportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key><string>com.trove.eagle-library</string>
      <key>UTTypeDescription</key><string>Eagle Library</string>
      <key>UTTypeConformsTo</key>
      <array>
        <string>com.apple.package</string>
        <string>public.directory</string>
      </array>
      <key>UTTypeTagSpecification</key>
      <dict>
        <key>public.filename-extension</key>
        <array><string>library</string></array>
      </dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>com.trove.eagle-pack</string>
      <key>UTTypeDescription</key><string>Eagle Asset Pack</string>
      <key>UTTypeConformsTo</key>
      <array>
        <string>public.zip-archive</string>
        <string>public.data</string>
      </array>
      <key>UTTypeTagSpecification</key>
      <dict>
        <key>public.filename-extension</key>
        <array><string>eaglepack</string></array>
      </dict>
    </dict>
  </array>
  <key>NSServices</key>
  <array>
    <dict>
      <key>NSMenuItem</key>
      <dict>
        <key>default</key><string>Collect to Trove</string>
      </dict>
      <key>NSMessage</key><string>collectToTrove</string>
      <key>NSPortName</key><string>Trove</string>
      <key>NSSendTypes</key>
      <array>
        <string>public.file-url</string>
        <string>public.url</string>
        <string>public.utf8-plain-text</string>
        <string>public.image</string>
        <string>public.png</string>
        <string>public.tiff</string>
        <string>com.adobe.pdf</string>
        <string>public.svg-image</string>
      </array>
      <key>NSSendFileTypes</key>
      <array>
        <string>public.item</string>
      </array>
    </dict>
    <dict>
      <key>NSMenuItem</key>
      <dict>
        <key>default</key><string>Collect Files to Trove</string>
      </dict>
      <key>NSMessage</key><string>collectFilesToTrove</string>
      <key>NSPortName</key><string>Trove</string>
      <key>NSSendTypes</key>
      <array>
        <string>public.file-url</string>
      </array>
      <key>NSSendFileTypes</key>
      <array>
        <string>public.item</string>
      </array>
    </dict>
    <dict>
      <key>NSMenuItem</key>
      <dict>
        <key>default</key><string>Collect URL to Trove</string>
      </dict>
      <key>NSMessage</key><string>collectURLToTrove</string>
      <key>NSPortName</key><string>Trove</string>
      <key>NSSendTypes</key>
      <array>
        <string>public.url</string>
        <string>public.utf8-plain-text</string>
      </array>
      <key>NSRequiredContext</key>
      <dict>
        <key>NSTextContent</key><string>URL</string>
      </dict>
    </dict>
    <dict>
      <key>NSMenuItem</key>
      <dict>
        <key>default</key><string>Clip Text / Prompt to Trove</string>
      </dict>
      <key>NSMessage</key><string>clipTextToTrove</string>
      <key>NSPortName</key><string>Trove</string>
      <key>NSSendTypes</key>
      <array>
        <string>public.utf8-plain-text</string>
        <string>public.plain-text</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
EOF
  if [ "$HAS_ICON" -eq 1 ]; then /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon.icns" "$PLIST"; fi
  if [ "$HAS_ASSETS_CAR" -eq 1 ]; then /usr/libexec/PlistBuddy -c "Add :CFBundleIconName string AppIcon" "$PLIST"; fi
  if [ -n "${TROVE_APPCAST_URL:-}" ] || [ -n "${TROVE_UPDATE_PUBKEY:-}" ]; then
    python3 -X utf8 - "$PLIST" "${TROVE_APPCAST_URL:-}" "${TROVE_UPDATE_PUBKEY:-}" <<'PY'
import pathlib, plistlib, sys

plist_path, appcast_url, pubkey_raw = sys.argv[1:4]
p = pathlib.Path(plist_path)
with p.open("rb") as f:
    doc = plistlib.load(f)

appcast_url = appcast_url.strip()
if appcast_url:
    low = appcast_url.lower()
    if "github.com/trove-app/trove/" in low:
        sys.exit(f"Error: 拒绝写入占位更新地址 TROVE_APPCAST_URL={appcast_url!r}")
    if not (low.startswith("https://") or low.startswith("http://127.0.0.1") or low.startswith("http://localhost")):
        sys.exit(f"Error: TROVE_APPCAST_URL 必须使用 https://（或本机回环测试地址）：{appcast_url!r}")
    doc["TroveAppcastURL"] = appcast_url

pubkey_raw = pubkey_raw.strip()
if pubkey_raw:
    pk_file = pathlib.Path(pubkey_raw)
    if pk_file.is_file():
        pubkey_val = pk_file.read_text(encoding="utf-8").strip()
    else:
        pubkey_val = pubkey_raw
    if not pubkey_val:
        sys.exit("Error: TROVE_UPDATE_PUBKEY 为空")
    doc["TroveUpdatePublicKey"] = pubkey_val

with p.open("wb") as f:
    plistlib.dump(doc, f, fmt=plistlib.FMT_XML, sort_keys=False)
PY
  fi
  plutil -lint "$PLIST"

  BASE_ENTITLEMENTS="$ROOT/tools/entitlements.plist"
  if [ "$SKIP_SIGN" -eq 1 ]; then
    echo "==> [App 3/3] 跳过签名（--skip-sign，交由 release_mac_dmg.sh 统一签名）"
  elif [ -n "${TROVE_CODESIGN_IDENTITY:-}" ] && [ -n "${TROVE_PROVISIONING_PROFILE:-}" ]; then
    [ -f "$BASE_ENTITLEMENTS" ] || { echo "Error: 缺少 Hardened Runtime entitlements 文件：$BASE_ENTITLEMENTS" >&2; exit 1; }
    plutil -lint "$BASE_ENTITLEMENTS" >/dev/null
    _ent_tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/trove-icloud-entitlements.XXXXXX")"
    _rendered_entitlements="$_ent_tmp_dir/entitlements.icloud.plist"
    trap 'rm -rf "${_ent_tmp_dir:-}"' EXIT INT TERM
    render_icloud_entitlements "$TROVE_PROVISIONING_PROFILE" "$_rendered_entitlements"
    apply_icloud_profile_to_app "$APP" "$TROVE_PROVISIONING_PROFILE"
    echo "==> [App 3/3] Developer ID + Tier 2 iCloud 由内向外签名与严格校验"
    xattr -cr "$APP" 2>/dev/null || true
    if [ -x "$APP/Contents/MacOS/trove" ]; then
      codesign --force --options runtime --timestamp --entitlements "$BASE_ENTITLEMENTS" --sign "$TROVE_CODESIGN_IDENTITY" "$APP/Contents/MacOS/trove"
    fi
    codesign --force --options runtime --timestamp --entitlements "$_rendered_entitlements" --sign "$TROVE_CODESIGN_IDENTITY" "$APP"
    rm -rf "$_ent_tmp_dir"
    _ent_tmp_dir=""
    codesign --verify --deep --strict "$APP"
    if [ -x "$APP/Contents/MacOS/trove" ]; then
      codesign --verify --strict "$APP/Contents/MacOS/trove"
    fi
  elif [ -n "${TROVE_CODESIGN_IDENTITY:-}" ]; then
    [ -f "$BASE_ENTITLEMENTS" ] || { echo "Error: 缺少 Hardened Runtime entitlements 文件：$BASE_ENTITLEMENTS" >&2; exit 1; }
    plutil -lint "$BASE_ENTITLEMENTS" >/dev/null
    echo "==> [App 3/3] Developer ID (Tier 1 Hardened Runtime) 由内向外签名与严格校验"
    xattr -cr "$APP" 2>/dev/null || true
    if [ -x "$APP/Contents/MacOS/trove" ]; then
      codesign --force --options runtime --timestamp --entitlements "$BASE_ENTITLEMENTS" --sign "$TROVE_CODESIGN_IDENTITY" "$APP/Contents/MacOS/trove"
    fi
    codesign --force --options runtime --timestamp --entitlements "$BASE_ENTITLEMENTS" --sign "$TROVE_CODESIGN_IDENTITY" "$APP"
    codesign --verify --deep --strict "$APP"
    if [ -x "$APP/Contents/MacOS/trove" ]; then
      codesign --verify --strict "$APP/Contents/MacOS/trove"
    fi
  elif [ -n "${TROVE_PROVISIONING_PROFILE:-}" ]; then
    echo "Error: 指定了 TROVE_PROVISIONING_PROFILE 但未提供 TROVE_CODESIGN_IDENTITY，拒绝回退到 Ad-hoc 签名" >&2
    exit 1
  else
    echo "==> [App 3/3] Ad-hoc 由内向外重签名与严格校验"
    xattr -cr "$APP" 2>/dev/null || true
    if [ -x "$APP/Contents/MacOS/trove" ]; then
      codesign --force --sign - "$APP/Contents/MacOS/trove"
    fi
    codesign --force --sign - "$APP"
    codesign --verify --deep --strict "$APP"
    if [ -x "$APP/Contents/MacOS/trove" ]; then
      codesign --verify --strict "$APP/Contents/MacOS/trove"
    fi
  fi

  check_app_size_guard "$APP"
  echo "==> 完成：$APP ($(du -sh "$APP" | awk '{print $1}'))"
  echo "运行方式：open \"$APP\" --args \"/path/to/xxx.trovelib\""
fi

if [ "$BUILD_VERIFY" -eq 1 ]; then
  if [ "$FAST_VERIFY" -eq 1 ]; then
    echo "==> [Verify] 快速编译验证可执行文件 (TroveVerify -DTROVE_VERIFY -Onone, target=${ARCH}-apple-macos${MIN_OS}, sdk=${SDK_VER})"
  else
    echo "==> [Verify] 编译验证/压测可执行文件 (TroveVerify -DTROVE_VERIFY -O, target=${ARCH}-apple-macos${MIN_OS}, sdk=${SDK_VER})"
  fi
  compile_swift_target "$VERIFY_BIN" "-DTROVE_VERIFY" "$SRC_PROD" "$SRC_VERIFY"
  chmod +x "$VERIFY_BIN"
  echo "==> 完成：$VERIFY_BIN ($(du -sh "$VERIFY_BIN" | awk '{print $1}'))"
fi
