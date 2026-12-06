#!/bin/sh
# ============================================================
#  TroveNative.app 公开发行流水线：Developer ID 签名 + Hardened Runtime
#  + Apple 公证（notarytool）+ Staple + Gatekeeper 校验 + 标准化 DMG
#  + SHA-256 + 签名 appcast.json + 校验和 Homebrew Cask（trove.rb）
#
#  环境变量（正式发行必填，--dry-run 可省略）：
#    TROVE_CODESIGN_IDENTITY
#    TROVE_NOTARY_PROFILE（或 TROVE_APPLE_ID + TROVE_TEAM_ID + TROVE_APP_PASSWORD）
#    TROVE_RELEASE_BASE_URL（例如 https://github.com/<owner>/<repo>/releases，或分别提供 TROVE_DOWNLOAD_BASE_URL / TROVE_RELEASE_NOTES_URL）
#  可选环境变量：
#    TROVE_APPCAST_URL / TROVE_UPDATE_PUBKEY / TROVE_APPCAST_SIGN_KEY
#    TROVE_PROVISIONING_PROFILE / TROVE_TEAM_ID / TROVE_BUILD_NUMBER
# ============================================================
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
OUT="$ROOT/dist/release"
APP="$ROOT/dist/TroveNative.app"
ENTITLEMENTS="$HERE/entitlements.plist"
USE_ICLOUD_PROFILE=0
if [ -n "${TROVE_PROVISIONING_PROFILE:-}" ]; then
  [ -f "$TROVE_PROVISIONING_PROFILE" ] || { echo "Error: TROVE_PROVISIONING_PROFILE 文件不存在：$TROVE_PROVISIONING_PROFILE" >&2; exit 1; }
  ENTITLEMENTS="$HERE/entitlements.icloud.plist"
  USE_ICLOUD_PROFILE=1
fi
DRY_RUN=0
ADHOC=0
SKIP_BUILD=0
UPDATE_CASK=0
VERSION_OVERRIDE=""
DOWNLOAD_BASE_URL="${TROVE_DOWNLOAD_BASE_URL:-}"
RELEASE_NOTES_URL="${TROVE_RELEASE_NOTES_URL:-}"
RELEASE_BASE_URL="${TROVE_RELEASE_BASE_URL:-}"
APPCAST_URL="${TROVE_APPCAST_URL:-}"
ARCH="$(uname -m)"

usage() {
  cat <<EOF
Usage: $0 [OPTIONS]
  --dry-run                 Validate full release pipeline without Developer ID / notary credentials
  --adhoc                   Build a real ad-hoc signed community DMG (skips Developer ID & Apple notarization)
  --skip-build              Reuse existing TroveNative.app instead of rebuilding
  --app PATH                Path to TroveNative.app (default: dist/TroveNative.app)
  --out DIR                 Output directory for DMG/SHA256/appcast.json/trove.rb (default: dist/release)
  --version VER             Override version string (default: Info.plist CFBundleShortVersionString)
  --release-base-url URL    Base releases URL (e.g. https://github.com/<owner>/<repo>/releases)
  --download-base-url URL   Base download URL for appcast.json (overrides --release-base-url/download)
  --release-notes-url URL   Release notes URL for appcast.json (overrides --release-base-url)
  --appcast-url URL         Public appcast.json URL (also forwarded to build_native_mac_app.sh Info.plist)
  --update-cask             Also stamp tools/trove.rb in-place with version, URLs, and DMG SHA-256
  -h, --help                Show this help
EOF
}

need_val() { [ "$2" -gt 1 ] || { echo "Missing value for $1" >&2; exit 2; }; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --adhoc) ADHOC=1 ;;
    --skip-build) SKIP_BUILD=1 ;;
    --update-cask) UPDATE_CASK=1 ;;
    --app) need_val "$1" "$#"; APP="$2"; shift ;;
    --out) need_val "$1" "$#"; OUT="$2"; shift ;;
    --version) need_val "$1" "$#"; VERSION_OVERRIDE="$2"; shift ;;
    --release-base-url) need_val "$1" "$#"; RELEASE_BASE_URL="$2"; shift ;;
    --download-base-url) need_val "$1" "$#"; DOWNLOAD_BASE_URL="$2"; shift ;;
    --release-notes-url) need_val "$1" "$#"; RELEASE_NOTES_URL="$2"; shift ;;
    --appcast-url) need_val "$1" "$#"; APPCAST_URL="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

# Derive release URLs without ever falling back to the dead github.com/trove-app/trove placeholder
if [ -n "$RELEASE_BASE_URL" ]; then
  _norm_rel="${RELEASE_BASE_URL%/}"
  [ -n "$DOWNLOAD_BASE_URL" ] || case "$_norm_rel" in
    */download) DOWNLOAD_BASE_URL="$_norm_rel" ;;
    *) DOWNLOAD_BASE_URL="${_norm_rel}/download" ;;
  esac
  [ -n "$RELEASE_NOTES_URL" ] || RELEASE_NOTES_URL="${_norm_rel%/download}"
  [ -n "$APPCAST_URL" ] || APPCAST_URL="${_norm_rel%/download}/latest/download/appcast.json"
fi
if [ -n "$DOWNLOAD_BASE_URL" ] && [ -z "$RELEASE_NOTES_URL" ]; then
  RELEASE_NOTES_URL="${DOWNLOAD_BASE_URL%/}"
  RELEASE_NOTES_URL="${RELEASE_NOTES_URL%/download}"
fi
if [ -n "$DOWNLOAD_BASE_URL" ] && [ -z "$APPCAST_URL" ]; then
  APPCAST_URL="${DOWNLOAD_BASE_URL%/}"
  APPCAST_URL="${APPCAST_URL%/download}/latest/download/appcast.json"
fi

if [ "$DRY_RUN" -eq 0 ]; then
  if [ -z "$DOWNLOAD_BASE_URL" ]; then
    echo "Error: 正式发布必须设置 TROVE_RELEASE_BASE_URL（或 TROVE_DOWNLOAD_BASE_URL / --download-base-url），禁止回退占位仓库地址" >&2
    exit 1
  fi
  for _u in "$DOWNLOAD_BASE_URL" "$RELEASE_NOTES_URL" "$APPCAST_URL"; do
    case "$_u" in
      *github.com/trove-app/trove*)
        echo "Error: 检测到占位发布地址（github.com/trove-app/trove），请配置真实仓库 URL：$_u" >&2
        exit 1 ;;
      "") ;;
      https://*) ;;
      *)
        echo "Error: 正式发布 URL 必须使用 https://：$_u" >&2
        exit 1 ;;
    esac
  done
  if [ -n "$APPCAST_URL" ]; then
    export TROVE_APPCAST_URL="$APPCAST_URL"
  fi
else
  if [ -z "$DOWNLOAD_BASE_URL" ]; then
    DOWNLOAD_BASE_URL="https://dry-run.invalid/trove/releases/download"
    RELEASE_NOTES_URL="https://dry-run.invalid/trove/releases"
    APPCAST_URL="https://dry-run.invalid/trove/releases/latest/download/appcast.json"
    echo "[dry-run] 未配置 TROVE_RELEASE_BASE_URL / TROVE_DOWNLOAD_BASE_URL，使用本地演练地址（正式发布必填真实 HTTPS 地址）"
  fi
fi

if [ "$SKIP_BUILD" -eq 0 ]; then
  echo "==> [Release 1/6] 构建生产版 TroveNative.app"
  if [ "$DRY_RUN" -eq 0 ] && [ "$ADHOC" -eq 0 ]; then
    "$HERE/build_native_mac_app.sh" --skip-sign "$(dirname "$APP")"
  else
    "$HERE/build_native_mac_app.sh" "$(dirname "$APP")"
  fi
else
  echo "==> [Release 1/6] 跳过构建，复用 $APP"
fi

[ -d "$APP" ] && [ -x "$APP/Contents/MacOS/TroveNative" ] || { echo "Error: 未找到有效的生产包：$APP" >&2; exit 1; }
[ -f "$ENTITLEMENTS" ] || { echo "Error: 缺少 entitlements 文件：$ENTITLEMENTS" >&2; exit 1; }
plutil -lint "$ENTITLEMENTS" >/dev/null
PLIST="$APP/Contents/Info.plist"
[ -f "$PLIST" ] || { echo "Error: 缺少 Info.plist：$PLIST" >&2; exit 1; }
plutil -lint "$PLIST" >/dev/null

VERSION="$VERSION_OVERRIDE"
[ -n "$VERSION" ] || VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST" 2>/dev/null || true)"
[ -n "$VERSION" ] || { echo "Error: 无法确定发布版本号" >&2; exit 1; }
BUILD_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST" 2>/dev/null || echo "$VERSION")"

MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST" 2>/dev/null || echo '15.0')"
DMG_NAME="Trove-${VERSION}-${ARCH}.dmg"
DMG_PATH="$OUT/$DMG_NAME"
SHA_PATH="$DMG_PATH.sha256"
APPCAST_PATH="$OUT/appcast.json"
CASK_OUT_PATH="$OUT/trove.rb"
STAGE_DIR="$OUT/.dmg_stage_$$"
ENT_TMP_DIR=""

mkdir -p "$OUT"
rm -rf "$STAGE_DIR"
trap 'rm -rf "$STAGE_DIR" "${ENT_TMP_DIR:-}"' EXIT INT TERM

SIGN_ENTITLEMENTS="$ENTITLEMENTS"
if [ "$USE_ICLOUD_PROFILE" -eq 1 ]; then
  ENT_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/trove-release-entitlements.XXXXXX")"
  SIGN_ENTITLEMENTS="$ENT_TMP_DIR/entitlements.icloud.plist"
  "$HERE/build_native_mac_app.sh" --render-icloud-entitlements "$TROVE_PROVISIONING_PROFILE" "$SIGN_ENTITLEMENTS"
fi

echo "==> [Release 2/6] 代码签名与 Hardened Runtime 校验（version=${VERSION}, build=${BUILD_VER}, arch=${ARCH}）"
if [ "$DRY_RUN" -eq 1 ]; then
  echo "[dry-run] 校验现有包体签名：codesign --verify --deep --strict \"$APP\""
  codesign --verify --deep --strict "$APP"
  if [ "$USE_ICLOUD_PROFILE" -eq 1 ]; then
    echo "[dry-run] 已检测到 TROVE_PROVISIONING_PROFILE=${TROVE_PROVISIONING_PROFILE}，已预演渲染无宏 entitlements：${SIGN_ENTITLEMENTS}"
  fi
  echo "[dry-run] 将执行：codesign --force --deep --options runtime --timestamp --entitlements \"$SIGN_ENTITLEMENTS\" --sign \"\${TROVE_CODESIGN_IDENTITY}\" \"$APP\""
elif [ "$ADHOC" -eq 1 ]; then
  echo "[adhoc] 校验社区自签名包体：codesign --verify --deep --strict \"$APP\""
  xattr -cr "$APP" 2>/dev/null || true
  codesign --force --deep --sign - "$APP"
  codesign --verify --deep --strict "$APP"
else
  [ -n "${TROVE_CODESIGN_IDENTITY:-}" ] || { echo "Error: 正式发布必须设置环境变量 TROVE_CODESIGN_IDENTITY（或使用 --adhoc / --dry-run）" >&2; exit 1; }
  if [ "$USE_ICLOUD_PROFILE" -eq 1 ]; then
    "$HERE/build_native_mac_app.sh" --apply-icloud-profile "$APP" "$TROVE_PROVISIONING_PROFILE"
  fi
  xattr -cr "$APP" 2>/dev/null || true
  codesign --force --deep --options runtime --timestamp --entitlements "$SIGN_ENTITLEMENTS" --sign "$TROVE_CODESIGN_IDENTITY" "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"
fi

echo "==> [Release 3/6] 准备标准化 DMG 暂存目录（含 Trove.app 与 Applications 软链）"
mkdir -p "$STAGE_DIR"
if [ "$DRY_RUN" -eq 1 ]; then
  ln -s "$APP" "$STAGE_DIR/Trove.app"
else
  ditto "$APP" "$STAGE_DIR/Trove.app"
fi
ln -s /Applications "$STAGE_DIR/Applications"
[ -L "$STAGE_DIR/Applications" ] || { echo "Error: Applications 软链创建失败" >&2; exit 1; }

echo "==> [Release 4/6] 生成标准化 DMG：$DMG_PATH"
if [ "$DRY_RUN" -eq 1 ]; then
  echo "[dry-run] 已验证暂存结构：Trove.app + Applications -> /Applications"
  echo "[dry-run] 将执行：hdiutil create -volname \"Trove ${VERSION}\" -srcfolder \"$STAGE_DIR\" -ov -format UDZO \"$DMG_PATH\""
  ARTIFACT_FOR_HASH="$APP/Contents/MacOS/TroveNative"
elif [ "$ADHOC" -eq 1 ]; then
  rm -f "$DMG_PATH"
  hdiutil create -volname "Trove ${VERSION}" -srcfolder "$STAGE_DIR" -ov -format UDZO -imagekey zlib-level=9 "$DMG_PATH"
  hdiutil verify "$DMG_PATH"
  ARTIFACT_FOR_HASH="$DMG_PATH"
else
  rm -f "$DMG_PATH"
  hdiutil create -volname "Trove ${VERSION}" -srcfolder "$STAGE_DIR" -ov -format UDZO -imagekey zlib-level=9 "$DMG_PATH"
  codesign --force --timestamp --sign "$TROVE_CODESIGN_IDENTITY" "$DMG_PATH"
  codesign --verify --verbose=2 "$DMG_PATH"
  ARTIFACT_FOR_HASH="$DMG_PATH"
fi
ARTIFACT_BYTES="$(stat -f%z "$ARTIFACT_FOR_HASH")"
ARTIFACT_SHA256="$(shasum -a 256 "$ARTIFACT_FOR_HASH" | awk '{print $1}')"

echo "==> [Release 5/6] Apple 公证（notarytool）、装订（stapler）与 Gatekeeper 校验"
if [ "$DRY_RUN" -eq 1 ]; then
  echo "[dry-run] 将执行：xcrun notarytool submit \"$DMG_PATH\" --keychain-profile \"\${TROVE_NOTARY_PROFILE}\" --wait"
  echo "[dry-run] 将执行：xcrun stapler staple \"$DMG_PATH\" && xcrun stapler validate \"$DMG_PATH\""
  echo "[dry-run] 将执行：spctl --assess --type open --context context:primary-signature -v \"$DMG_PATH\""
elif [ "$ADHOC" -eq 1 ]; then
  echo "[adhoc] 跳过 Apple 公证（notarytool）与 Gatekeeper 校验（社区自签名 DMG）"
else
  if [ -n "${TROVE_NOTARY_PROFILE:-}" ]; then
    xcrun notarytool submit "$DMG_PATH" --keychain-profile "$TROVE_NOTARY_PROFILE" --wait
  elif [ -n "${TROVE_APPLE_ID:-}" ] && [ -n "${TROVE_TEAM_ID:-}" ] && [ -n "${TROVE_APP_PASSWORD:-}" ]; then
    xcrun notarytool submit "$DMG_PATH" --apple-id "$TROVE_APPLE_ID" --team-id "$TROVE_TEAM_ID" --password "$TROVE_APP_PASSWORD" --wait
  else
    echo "Error: 必须提供 TROVE_NOTARY_PROFILE，或同时提供 TROVE_APPLE_ID / TROVE_TEAM_ID / TROVE_APP_PASSWORD" >&2
    exit 1
  fi
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"
  # Fail-closed Gatekeeper verification on Developer ID signed + notarized DMG
  spctl --assess --type open --context context:primary-signature -v "$DMG_PATH"
fi

echo "==> [Release 6/6] 生成 SHA-256、签名 appcast.json 与 Homebrew Cask"
printf '%s  %s\n' "$ARTIFACT_SHA256" "$DMG_NAME" > "$SHA_PATH"

SIGNATURE=""
SIGN_ALG=""
if [ -n "${TROVE_APPCAST_SIGN_KEY:-}" ]; then
  [ -f "$TROVE_APPCAST_SIGN_KEY" ] || { echo "Error: TROVE_APPCAST_SIGN_KEY 文件不存在：$TROVE_APPCAST_SIGN_KEY" >&2; exit 1; }
  command -v openssl >/dev/null 2>&1 || { echo "Error: 签名 appcast.json 需要 openssl" >&2; exit 1; }
  SIGNATURE="$(printf '%s' "$ARTIFACT_SHA256" | openssl dgst -sha256 -sign "$TROVE_APPCAST_SIGN_KEY" | openssl base64 -A)"
  SIGN_ALG="sha256-pem-base64"
fi

PUB_DATE="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
DOWNLOAD_URL="${DOWNLOAD_BASE_URL%/}/v${VERSION}/${DMG_NAME}"

python3 -X utf8 - "$APPCAST_PATH" "$VERSION" "$BUILD_VER" "$ARCH" "$MIN_OS" "$DOWNLOAD_URL" \
  "$RELEASE_NOTES_URL" "$ARTIFACT_BYTES" "$ARTIFACT_SHA256" "$PUB_DATE" \
  "$SIGNATURE" "$SIGN_ALG" "$DRY_RUN" <<'PY'
import json, sys
from pathlib import Path
out, ver, build_ver, arch, min_os, url, notes, blen, sha, pub, sig, alg, dry = sys.argv[1:14]
payload = {
    "schemaVersion": 1,
    "app": "Trove",
    "bundleId": "com.trove.native",
    "latest": {
        "version": ver,
        "build": build_ver,
        "pubDate": pub,
        "minimumSystemVersion": min_os,
        "arch": arch,
        "url": url,
        "releaseNotesUrl": notes,
        "length": int(blen),
        "sha256": sha,
        "signature": sig or None,
        "signatureAlgorithm": alg or None,
        "dryRun": dry == "1",
    },
}
Path(out).write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
PY

if [ -f "$HERE/trove.rb" ]; then
  python3 -X utf8 - "$HERE/trove.rb" "$CASK_OUT_PATH" "$VERSION" "$ARTIFACT_SHA256" \
    "$DOWNLOAD_BASE_URL" "$RELEASE_NOTES_URL" "$APPCAST_URL" "$UPDATE_CASK" <<'PY'
import re, sys
from pathlib import Path

src_p, out_p, ver, sha, dl_base, notes_url, appcast_url, update_in_place = sys.argv[1:9]
rel_base = notes_url.rstrip("/")
homepage = re.sub(r"/releases$", "", rel_base)
dl_base_norm = dl_base.rstrip("/")
stamped = f'''cask "trove" do
  arch arm: "arm64"

  # Stamped by tools/release_mac_dmg.sh
  version "{ver}"
  sha256 "{sha}"

  url "{dl_base_norm}/v#{{version}}/Trove-#{{version}}-#{{arch}}.dmg"
  name "Trove"
  desc "Native Apple Silicon visual asset manager with Metal 120Hz canvas and local AI"
  homepage "{homepage}"

  livecheck do
    url "{appcast_url}"
    strategy :json do |json|
      json.dig("latest", "version")
    end
  end

  auto_updates false
  depends_on macos: ">= :sequoia"
  depends_on arch: :arm64

  app "Trove.app"

  zap trash: [
    "~/Library/Application Support/Trove",
    "~/Library/Caches/com.trove.native",
    "~/Library/Preferences/com.trove.native.plist",
    "~/Library/Saved Application State/com.trove.native.savedState",
  ]
end
'''
Path(out_p).write_text(stamped, encoding="utf-8")
if update_in_place == "1":
    Path(src_p).write_text(stamped, encoding="utf-8")
PY
fi

echo "==> 发布产物就绪："
echo "    SHA-256: $SHA_PATH ($ARTIFACT_SHA256)"
echo "    Appcast: $APPCAST_PATH"
[ -f "$CASK_OUT_PATH" ] && echo "    Cask:    $CASK_OUT_PATH"
if [ "$DRY_RUN" -eq 0 ]; then
  echo "    DMG:     $DMG_PATH"
else
  echo "    [dry-run 完成：未实际写入 DMG / 未上传公证，全部本地前置校验通过]"
fi
