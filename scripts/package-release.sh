#!/usr/bin/env bash
set -euo pipefail

# Build, sign, optionally notarize & staple, and package Folio release artifacts (DMG, ZIP, SHA256SUMS.txt).
#
# Usage:
#   ./scripts/package-release.sh [options] [VERSION] [BUILD_NUM]
#
# Options:
#   --notarize       Require Developer ID signing + Apple Notarization + Stapling (official release mode)
#   --no-notarize    Skip Apple Notarization (still signs with Developer ID if installed)
#   --universal      Build a Universal Binary (arm64 + x86_64)
#   --ad-hoc         Force ad-hoc signature and skip notarization (quick local test package)
#   --clean          On successful final commit, remove other architectures' .dmg/.zip artifacts
#                    for this version (failures never remove existing artifacts)
#   -h, --help       Show this help message
#
# Artifacts for one version live in dist/v<VERSION>/. Build, sign, notarization, stapling, DMG
# creation, codesign and spctl validation all run inside an isolated staging directory under a
# temp dir. The version directory is touched only by the final transactional commit, which:
# acquires `.folio-release-commit.lock` (atomic mkdir; a held lock fails immediately without
# touching anything), backs up every file it will replace/remove into a hidden same-volume backup
# directory, stages the current architecture's `.dmg`/`.zip` and a new SHA256SUMS.txt (aggregating
# the staged files + existing other-arch `.dmg`/`.zip`) as hidden temp files, then renames them
# into place. If any publish or `--clean` removal step fails, the commit rolls back: old
# artifacts/checksum and removed other-arch files are restored byte-identically, newly created
# files are removed, and all hidden temp/backup/lock artifacts are cleaned. `--clean` removes
# other-architecture artifacts only after the new artifacts and checksum are published, and a
# failure rolls everything back.
# The app bundle is assembled in a per-invocation temp directory under `$WORK_TMP` (never
# `build/Folio.app`), so concurrent arm64/x86_64 package-release runs in the same workspace use
# isolated bundles; only the final artifact commits are serialized by the version directory lock.
#
# Environment variables:
#   FOLIO_SIGN_IDENTITY        "auto" (default), "-" (ad-hoc), or explicit "Developer ID Application: ..."
#                              Explicit identities are verified against the Keychain before building.
#   FOLIO_TEAM_ID              Optional Team ID filter (e.g. Z977ZC8MXN)
#   FOLIO_NOTARIZE             "auto" (default), "1" (require), or "0" (skip)
#   FOLIO_NOTARY_PROFILE       Keychain profile created via `xcrun notarytool store-credentials` (default: folio-notary)
#   APPLE_API_KEY_PATH         Optional alternative to keychain profile: path to AuthKey_*.p8
#   APPLE_API_KEY_ID           App Store Connect API Key ID (with APPLE_API_KEY_PATH)
#   APPLE_API_ISSUER_ID        App Store Connect Issuer UUID (with APPLE_API_KEY_PATH)
#   FOLIO_ARCH                 arm64 | x86_64 | universal (default: host arch)
#   FOLIO_GITHUB_REPO          GitHub owner/repo (default: 15674852801/Folio)
#   FOLIO_APP_BUNDLE_PATH      Override the app bundle path (default: isolated temp
#                              `$WORK_TMP/Folio.app`; passed to build-app for this build).
#                              Validated before build: must be an absolute '<name>.app' path;
#                              symlinks, `/`, `$HOME`, the repo root, ordinary/non-Folio `.app`
#                              directories are rejected before compiling (existing targets are
#                              only allowed when verified as the Folio bundle).
#   FOLIO_BUNDLE_ID            CFBundleIdentifier expected when verifying an existing
#                              FOLIO_APP_BUNDLE_PATH (default: com.folio.filemanager)
#   FOLIO_BUILD_APP_BIN        Override build-app script (default: scripts/build-app.sh)
#   FOLIO_PLUTIL_BIN           Override plutil (default: /usr/bin/plutil)
#   FOLIO_PLISTBUDDY_BIN       Override PlistBuddy for app-bundle verification
#                              (default: /usr/libexec/PlistBuddy)
#   FOLIO_LIPO_BIN             Override lipo (default: CLT lipo or /usr/bin/lipo)
#   FOLIO_DITTO_BIN            Override ditto (default: /usr/bin/ditto)
#   FOLIO_HDIUTIL_BIN          Override hdiutil (default: /usr/bin/hdiutil)
#   FOLIO_CODESIGN_BIN         Override codesign (default: /usr/bin/codesign)
#   FOLIO_SPCTL_BIN            Override spctl (default: /usr/sbin/spctl)
#   FOLIO_MV_BIN / FOLIO_RM_BIN / FOLIO_CP_BIN / FOLIO_LN_BIN
#                              Optional overrides for transactional commit commands
#                              (defaults: /bin/mv, /bin/rm, /bin/cp, /bin/ln)
#   FOLIO_ROLLBACK_CP_BIN / FOLIO_ROLLBACK_MV_BIN
#                              Optional overrides for transactional rollback restore commands
#                              (defaults: /bin/cp, /bin/mv)
#   FOLIO_SECURITY_BIN / FOLIO_NOTARYTOOL_BIN / FOLIO_STAPLER_BIN / FOLIO_XCODE_DEVELOPER_DIR
#                              Optional tool path overrides (defaults: real macOS tools)

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

NOTARIZE_MODE="${FOLIO_NOTARIZE:-auto}"
REQUIRE_DEVELOPER_ID="${FOLIO_REQUIRE_DEVELOPER_ID:-0}"
SIGN_IDENTITY_REQ="${FOLIO_SIGN_IDENTITY:-auto}"
NOTARY_PROFILE="${FOLIO_NOTARY_PROFILE:-folio-notary}"
FOLIO_GITHUB_REPO="${FOLIO_GITHUB_REPO:-15674852801/Folio}"
TARGET_ARCH="${FOLIO_ARCH:-$(/usr/bin/uname -m)}"
CLEAN_OUT_DIR=0

POSITIONAL_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --notarize)
      NOTARIZE_MODE="1"
      REQUIRE_DEVELOPER_ID="1"
      shift
      ;;
    --no-notarize|--skip-notarize)
      NOTARIZE_MODE="0"
      shift
      ;;
    --universal)
      TARGET_ARCH="universal"
      shift
      ;;
    --ad-hoc)
      SIGN_IDENTITY_REQ="-"
      NOTARIZE_MODE="0"
      REQUIRE_DEVELOPER_ID="0"
      shift
      ;;
    --clean)
      CLEAN_OUT_DIR="1"
      shift
      ;;
    -h|--help)
      cat <<'USAGE'
Build, sign, optionally notarize & staple, and package Folio release artifacts (DMG, ZIP, SHA256SUMS.txt).

Usage:
  ./scripts/package-release.sh [options] [VERSION] [BUILD_NUM]

Options:
  --notarize       Require Developer ID signing + Apple Notarization + Stapling (official release mode)
  --no-notarize    Skip Apple Notarization (still signs with Developer ID if installed)
  --universal      Build a Universal Binary (arm64 + x86_64)
  --ad-hoc         Force ad-hoc signature and skip notarization (quick local test package)
  --clean          On successful final commit, remove other architectures' .dmg/.zip artifacts
                   for this version (failures never remove existing artifacts)
  -h, --help       Show this help message

Artifacts for one version live in dist/v<VERSION>/. Build, sign, notarization, stapling, DMG
creation, codesign and spctl validation all run inside an isolated staging directory under a
temp dir. The version directory is touched only by the final transactional commit, which:
acquires `.folio-release-commit.lock` (atomic mkdir; a held lock fails immediately without
touching anything), backs up every file it will replace/remove into a hidden same-volume backup
directory, stages the current architecture's `.dmg`/`.zip` and a new SHA256SUMS.txt (aggregating
the staged files + existing other-arch `.dmg`/`.zip`) as hidden temp files, then renames them
into place. If any publish or `--clean` removal step fails, the commit rolls back: old
artifacts/checksum and removed other-arch files are restored byte-identically, newly created
files are removed, and all hidden temp/backup/lock artifacts are cleaned. `--clean` removes
other-architecture artifacts only after the new artifacts and checksum are published, and a
failure rolls everything back.
The app bundle is assembled in a per-invocation temp directory under `$WORK_TMP` (never
`build/Folio.app`), so concurrent arm64/x86_64 package-release runs in the same workspace use
isolated bundles; only the final artifact commits are serialized by the version directory lock.

Environment variables:
  FOLIO_SIGN_IDENTITY        "auto" (default), "-" (ad-hoc), or explicit "Developer ID Application: ..."
                             Explicit identities are verified against the Keychain before building.
  FOLIO_TEAM_ID              Optional Team ID filter (e.g. Z977ZC8MXN)
  FOLIO_NOTARIZE             "auto" (default), "1" (require), or "0" (skip)
  FOLIO_NOTARY_PROFILE       Keychain profile created via `xcrun notarytool store-credentials` (default: folio-notary)
  APPLE_API_KEY_PATH         Optional alternative to keychain profile: path to AuthKey_*.p8
  APPLE_API_KEY_ID           App Store Connect API Key ID (with APPLE_API_KEY_PATH)
  APPLE_API_ISSUER_ID        App Store Connect Issuer UUID (with APPLE_API_KEY_PATH)
  FOLIO_ARCH                 arm64 | x86_64 | universal (default: host arch)
  FOLIO_GITHUB_REPO          GitHub owner/repo (default: 15674852801/Folio)
  FOLIO_APP_BUNDLE_PATH      Override the app bundle path (default: isolated temp
                             `$WORK_TMP/Folio.app`; passed to build-app for this build).
                             Validated before build: must be an absolute '<name>.app' path;
                             symlinks, `/`, `$HOME`, the repo root, ordinary/non-Folio `.app`
                             directories are rejected before compiling (existing targets are
                             only allowed when verified as the Folio bundle).
  FOLIO_BUNDLE_ID            CFBundleIdentifier expected when verifying an existing
                             FOLIO_APP_BUNDLE_PATH (default: com.folio.filemanager)
  FOLIO_BUILD_APP_BIN        Override build-app script (default: scripts/build-app.sh)
  FOLIO_PLUTIL_BIN           Override plutil (default: /usr/bin/plutil)
  FOLIO_PLISTBUDDY_BIN       Override PlistBuddy for app-bundle verification
                             (default: /usr/libexec/PlistBuddy)
  FOLIO_LIPO_BIN             Override lipo (default: CLT lipo or /usr/bin/lipo)
  FOLIO_DITTO_BIN            Override ditto (default: /usr/bin/ditto)
  FOLIO_HDIUTIL_BIN          Override hdiutil (default: /usr/bin/hdiutil)
  FOLIO_CODESIGN_BIN         Override codesign (default: /usr/bin/codesign)
  FOLIO_SPCTL_BIN            Override spctl (default: /usr/sbin/spctl)
  FOLIO_MV_BIN / FOLIO_RM_BIN / FOLIO_CP_BIN / FOLIO_LN_BIN
                             Optional overrides for transactional commit commands
                             (defaults: /bin/mv, /bin/rm, /bin/cp, /bin/ln)
  FOLIO_ROLLBACK_CP_BIN / FOLIO_ROLLBACK_MV_BIN
                             Optional overrides for transactional rollback restore commands
                             (defaults: /bin/cp, /bin/mv)
  FOLIO_SECURITY_BIN / FOLIO_NOTARYTOOL_BIN / FOLIO_STAPLER_BIN / FOLIO_XCODE_DEVELOPER_DIR
                             Optional tool path overrides (defaults: real macOS tools)
USAGE
      exit 0
      ;;
    -*)
      echo "ERROR: Unknown option: $1 (use --help for usage)" >&2
      exit 1
      ;;
    *)
      POSITIONAL_ARGS+=("$1")
      shift
      ;;
  esac
done

VERSION="${POSITIONAL_ARGS[0]:-1.4.2}"
BUILD_NUM="${POSITIONAL_ARGS[1]:-10}"

OUT_DIR="$ROOT_DIR/dist/v${VERSION}"
ZIP_NAME="Folio-v${VERSION}-macos-${TARGET_ARCH}.zip"
DMG_NAME="Folio-v${VERSION}-macos-${TARGET_ARCH}.dmg"
CHECKSUM_PATH="$OUT_DIR/SHA256SUMS.txt"

WORK_TMP="$(mktemp -d)"
trap 'rm -rf "$WORK_TMP"' EXIT
APP_BUNDLE="${FOLIO_APP_BUNDLE_PATH:-$WORK_TMP/Folio.app}"
RELEASE_STAGE="$WORK_TMP/release-stage"
STAGED_ZIP_PATH="$RELEASE_STAGE/$ZIP_NAME"
STAGED_DMG_PATH="$RELEASE_STAGE/$DMG_NAME"

# shellcheck source=lib/signing.sh
source "$ROOT_DIR/scripts/lib/signing.sh"
# shellcheck source=lib/release-artifacts.sh
source "$ROOT_DIR/scripts/lib/release-artifacts.sh"

# Tool commands used by the release pipeline. Every one defaults to the production path and can
# be overridden with an environment variable so end-to-end tests can inject deterministic mocks.
BUILD_APP_BIN="${FOLIO_BUILD_APP_BIN:-$ROOT_DIR/scripts/build-app.sh}"
PLUTIL_BIN="${FOLIO_PLUTIL_BIN:-/usr/bin/plutil}"
DITTO_BIN="${FOLIO_DITTO_BIN:-/usr/bin/ditto}"
HDIUTIL_BIN="${FOLIO_HDIUTIL_BIN:-/usr/bin/hdiutil}"
CODESIGN_BIN="${FOLIO_CODESIGN_BIN:-/usr/bin/codesign}"
SPCTL_BIN="${FOLIO_SPCTL_BIN:-/usr/sbin/spctl}"

run_lipo() {
  if [[ -n "${FOLIO_LIPO_BIN:-}" ]]; then
    "$FOLIO_LIPO_BIN" "$@"
  elif [[ -x /Library/Developer/CommandLineTools/usr/bin/lipo ]]; then
    DEVELOPER_DIR=/Library/Developer/CommandLineTools /Library/Developer/CommandLineTools/usr/bin/lipo "$@"
  else
    /usr/bin/lipo "$@"
  fi
}

# Validate the app bundle output path before any compile or build-app invocation: never allow an
# externally supplied FOLIO_APP_BUNDLE_PATH to point at an unverified directory that build-app
# would replace. The default isolated `$WORK_TMP/Folio.app` does not exist and passes.
APP_BUNDLE_ID="${FOLIO_BUNDLE_ID:-com.folio.filemanager}"
if ! folio_validate_app_bundle_path "$APP_BUNDLE" "$APP_BUNDLE_ID" "Folio" "$ROOT_DIR"; then
  exit 1
fi

# Resolve signing identity so we know early whether Developer ID + notarization will run.
# Explicit identities are verified against the Keychain (existence, validity, certificate type)
# before any build/packaging work so a bad identity fails fast.
RESOLVED_SIGN_IDENTITY="-"
IS_DEVELOPER_ID=0

if [[ "$SIGN_IDENTITY_REQ" == "-" ]]; then
  if [[ "$REQUIRE_DEVELOPER_ID" == "1" || "$NOTARIZE_MODE" == "1" ]]; then
    echo "ERROR: Cannot notarize or require Developer ID with --ad-hoc / FOLIO_SIGN_IDENTITY='-'." >&2
    exit 1
  fi
elif [[ "$SIGN_IDENTITY_REQ" == "auto" ]]; then
  DETECTED_DEV_ID="$(folio_find_developer_id_identity "${FOLIO_TEAM_ID:-}")"
  if [[ -n "$DETECTED_DEV_ID" ]]; then
    RESOLVED_SIGN_IDENTITY="$DETECTED_DEV_ID"
    IS_DEVELOPER_ID=1
  elif [[ "$REQUIRE_DEVELOPER_ID" == "1" || "$NOTARIZE_MODE" == "1" ]]; then
    echo "ERROR: No 'Developer ID Application' certificate found in Keychain." >&2
    echo "       Run './scripts/check-signing.sh' for setup instructions." >&2
    exit 1
  fi
else
  if folio_verify_explicit_identity "$SIGN_IDENTITY_REQ"; then
    RESOLVED_SIGN_IDENTITY="$FOLIO_IDENTITY_CN"
    IS_DEVELOPER_ID=1
  else
    case "$FOLIO_IDENTITY_STATUS" in
      not-developer-id)
        if [[ "$REQUIRE_DEVELOPER_ID" == "1" || "$NOTARIZE_MODE" == "1" ]]; then
          echo "ERROR: Apple Notarization requires a 'Developer ID Application' certificate, got: $SIGN_IDENTITY_REQ" >&2
          exit 1
        fi
        RESOLVED_SIGN_IDENTITY="${FOLIO_IDENTITY_CN:-$SIGN_IDENTITY_REQ}"
        IS_DEVELOPER_ID=0
        ;;
      invalid)
        echo "ERROR: FOLIO_SIGN_IDENTITY exists in Keychain but is not valid (untrusted or expired): $SIGN_IDENTITY_REQ" >&2
        echo "       Run './scripts/check-signing.sh' for setup instructions." >&2
        exit 1
        ;;
      *)
        echo "ERROR: FOLIO_SIGN_IDENTITY not found in Keychain (security find-identity -v -p codesigning): $SIGN_IDENTITY_REQ" >&2
        echo "       Run './scripts/check-signing.sh' for setup instructions." >&2
        exit 1
        ;;
    esac
  fi
fi

# Determine whether notarization should execute and validate credentials up front
SHOULD_NOTARIZE=0
NOTARY_AUTH_MODE=""
NOTARYTOOL_PATH="$(folio_probe_notarytool || true)"
STAPLER_PATH="$(folio_probe_stapler || true)"

if [[ "$NOTARIZE_MODE" == "0" ]]; then
  SHOULD_NOTARIZE=0
elif [[ "$IS_DEVELOPER_ID" -eq 1 ]]; then
  if [[ -z "$NOTARYTOOL_PATH" || -z "$STAPLER_PATH" ]]; then
    if [[ "$NOTARIZE_MODE" == "1" ]]; then
      echo "ERROR: Full Xcode (with notarytool and stapler) is required for notarization." >&2
      [[ -n "$NOTARYTOOL_PATH" ]] || echo "       notarytool: not found" >&2
      [[ -n "$STAPLER_PATH" ]] || echo "       stapler: not found" >&2
      echo "       Run './scripts/check-signing.sh' for exact setup commands." >&2
      exit 1
    else
      echo "==> Notice: Xcode notarytool/stapler not found; skipping notarization."
    fi
  elif [[ -n "${APPLE_API_KEY_PATH:-}" || -n "${APPLE_API_KEY_ID:-}" || -n "${APPLE_API_ISSUER_ID:-}" ]]; then
    # App Store Connect API Key mode: a credential file merely existing is not enough —
    # authenticate against Apple's notary service before claiming notarization is ready.
    if [[ -z "${APPLE_API_KEY_PATH:-}" || -z "${APPLE_API_KEY_ID:-}" || -z "${APPLE_API_ISSUER_ID:-}" ]]; then
      echo "ERROR: Incomplete App Store Connect API Key environment variables (need APPLE_API_KEY_PATH, APPLE_API_KEY_ID and APPLE_API_ISSUER_ID together)." >&2
      exit 1
    fi
    if [[ ! -f "$APPLE_API_KEY_PATH" ]]; then
      echo "ERROR: APPLE_API_KEY_PATH not found: $APPLE_API_KEY_PATH" >&2
      exit 1
    fi
    if ! folio_notarytool history \
      --key "$APPLE_API_KEY_PATH" \
      --key-id "$APPLE_API_KEY_ID" \
      --issuer "$APPLE_API_ISSUER_ID" >/dev/null 2>&1; then
      echo "ERROR: App Store Connect API Key credentials failed verification (notarytool history)." >&2
      echo "       Run './scripts/check-signing.sh' for exact setup commands." >&2
      exit 1
    fi
    NOTARY_AUTH_MODE="api-key"
    SHOULD_NOTARIZE=1
  elif folio_notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    NOTARY_AUTH_MODE="keychain-profile"
    SHOULD_NOTARIZE=1
  else
    if [[ "$NOTARIZE_MODE" == "1" ]]; then
      echo "ERROR: Apple Notarization requested, but Keychain profile '$NOTARY_PROFILE' is not configured or invalid." >&2
      echo "       Run './scripts/check-signing.sh' for exact setup commands." >&2
      exit 1
    else
      echo "==> Notice: Developer ID certificate found, but notarytool profile '$NOTARY_PROFILE' is not configured."
      echo "    Skipping notarization for this build (run './scripts/check-signing.sh' to enable notarization)."
    fi
  fi
fi

notary_submit_and_wait() {
  local artifact_path="$1"
  local label="$2"
  local json_out="$WORK_TMP/notary-response.json"

  echo "==> Submitting ${label} to Apple Notarization service..."
  set +e
  if [[ "$NOTARY_AUTH_MODE" == "api-key" ]]; then
    folio_notarytool submit "$artifact_path" \
      --key "$APPLE_API_KEY_PATH" \
      --key-id "$APPLE_API_KEY_ID" \
      --issuer "$APPLE_API_ISSUER_ID" \
      --wait \
      --output-format json > "$json_out"
    local submit_rc=$?
  else
    folio_notarytool submit "$artifact_path" \
      --keychain-profile "$NOTARY_PROFILE" \
      --wait \
      --output-format json > "$json_out"
    local submit_rc=$?
  fi
  set -e

  local sub_id=""
  local sub_status=""
  if [[ -s "$json_out" ]]; then
    sub_id="$("$PLUTIL_BIN" -extract id raw "$json_out" 2>/dev/null || true)"
    sub_status="$("$PLUTIL_BIN" -extract status raw "$json_out" 2>/dev/null || true)"
  fi

  echo "    Submission ID: ${sub_id:-unknown}"
  echo "    Status:        ${sub_status:-error (exit $submit_rc)}"

  if [[ "$submit_rc" -ne 0 || "$sub_status" != "Accepted" ]]; then
    echo "ERROR: Apple Notarization failed for ${label}!" >&2
    if [[ -n "$sub_id" ]]; then
      echo "==> Fetching detailed Apple notarization log for submission $sub_id..." >&2
      if [[ "$NOTARY_AUTH_MODE" == "api-key" ]]; then
        folio_notarytool log "$sub_id" \
          --key "$APPLE_API_KEY_PATH" \
          --key-id "$APPLE_API_KEY_ID" \
          --issuer "$APPLE_API_ISSUER_ID" >&2 || true
      else
        folio_notarytool log "$sub_id" \
          --keychain-profile "$NOTARY_PROFILE" >&2 || true
      fi
    elif [[ -s "$json_out" ]]; then
      cat "$json_out" >&2
    fi
    exit 1
  fi
}

echo "==> Packaging Folio v${VERSION} (build ${BUILD_NUM}, arch=${TARGET_ARCH})..."
if [[ "$IS_DEVELOPER_ID" -eq 1 ]]; then
  echo "    Signing:      $RESOLVED_SIGN_IDENTITY (Hardened Runtime)"
else
  echo "    Signing:      $RESOLVED_SIGN_IDENTITY"
fi
if [[ "$SHOULD_NOTARIZE" -eq 1 ]]; then
  echo "    Notarization: ENABLED ($NOTARY_AUTH_MODE)"
else
  echo "    Notarization: disabled"
fi

FOLIO_VERSION="$VERSION" \
FOLIO_BUILD="$BUILD_NUM" \
FOLIO_ARCH="$TARGET_ARCH" \
FOLIO_GITHUB_REPO="$FOLIO_GITHUB_REPO" \
FOLIO_SIGN_IDENTITY="$RESOLVED_SIGN_IDENTITY" \
FOLIO_REQUIRE_DEVELOPER_ID="$REQUIRE_DEVELOPER_ID" \
FOLIO_APP_BUNDLE_PATH="$APP_BUNDLE" \
FOLIO_BUNDLE_ID="$APP_BUNDLE_ID" \
FOLIO_SKIP_LSREGISTER=1 \
  "$BUILD_APP_BIN" release

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "ERROR: Expected app bundle at $APP_BUNDLE" >&2
  exit 1
fi

echo "==> Validating app bundle metadata, architecture, and signature..."
"$PLUTIL_BIN" -lint "$APP_BUNDLE/Contents/Info.plist"
run_lipo -archs "$APP_BUNDLE/Contents/MacOS/Folio"
"$CODESIGN_BIN" --verify --deep --strict --verbose=2 "$APP_BUNDLE"

# Everything from here on is staged inside $WORK_TMP (never in $OUT_DIR). The version directory
# is only touched by the final folio_release_artifacts_commit call after every check passed.
mkdir -p "$RELEASE_STAGE"
echo "==> Staging release artifacts in isolated temp directory..."

# Step 1: Notarize & staple Folio.app BEFORE creating the final auto-updater ZIP and DMG
#         so both offline ZIP updates and DMG installs contain the stapled notarization ticket.
if [[ "$SHOULD_NOTARIZE" -eq 1 ]]; then
  APP_NOTARY_ZIP="$WORK_TMP/Folio-notary-upload.zip"
  echo "==> Archiving Folio.app for Apple Notarization..."
  "$DITTO_BIN" -c -k --keepParent "$APP_BUNDLE" "$APP_NOTARY_ZIP"

  notary_submit_and_wait "$APP_NOTARY_ZIP" "Folio.app"

  echo "==> Stapling notarization ticket to Folio.app..."
  folio_stapler staple "$APP_BUNDLE"
  folio_stapler validate "$APP_BUNDLE"
fi

# Step 2: Create auto-updater ZIP from the finalized (and stapled) Folio.app
echo "==> Creating auto-updater ZIP archive: $ZIP_NAME..."
"$DITTO_BIN" -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$STAGED_ZIP_PATH"

# Step 3: Stage and create DMG
echo "==> Preparing DMG staging directory..."
STAGE_DIR="$WORK_TMP/dmg-stage"
mkdir -p "$STAGE_DIR"

"$DITTO_BIN" "$APP_BUNDLE" "$STAGE_DIR/Folio.app"
ln -s /Applications "$STAGE_DIR/Applications"

if [[ "$SHOULD_NOTARIZE" -eq 1 ]]; then
  cat > "$STAGE_DIR/安装说明.txt" <<EOF
Folio v${VERSION} — 安装与使用说明
==================================

1. 安装方法
   请将左侧的 Folio.app 拖拽到右侧的「Applications（应用程序）」文件夹中完成安装。

2. Apple Developer ID 签名与官方公证
   本安装包已通过 Apple Developer ID 正式签名与 Apple Notarization 公证，
   拖拽安装后可直接双击打开，无需解除隔离属性。

3. 完全磁盘访问权限与内置自动更新
   - 如需浏览外置磁盘、~/Library 等受保护目录，可在应用内按引导授予「完全磁盘访问权限」。
   - 若 macOS 提示未获得完全磁盘访问权限，或更新后系统授权状态发生变化，请前往
     「系统设置 → 隐私与安全性 → 完全磁盘访问权限」，先在列表中移除旧的 Folio 条目，
     再重新添加当前的 /Applications/Folio.app 并开启开关；完成后如仍被提示，请退出并重新打开 Folio。
   - 内置更新支持自动 SHA-256 校验与原地无缝重启升级。

项目主页与最新发行版：
https://github.com/${FOLIO_GITHUB_REPO}/releases
EOF
else
  cat > "$STAGE_DIR/安装说明.txt" <<EOF
Folio v${VERSION} — 安装与首次打开说明
======================================

1. 安装方法
   请将左侧的 Folio.app 拖拽到右侧的「Applications（应用程序）」文件夹中完成安装。

2. 首次打开若遇到 macOS「无法验证开发者 / 已损坏」提示
   当前构建为本地开发/未公证安装包。
   如首次启动被 macOS Gatekeeper 拦截，请在「终端」中执行以下命令解除隔离属性，然后重新双击打开即可：

       xattr -dr com.apple.quarantine /Applications/Folio.app

3. 完全磁盘访问权限
   如需浏览外置磁盘、~/Library 等受保护目录，可在应用内按引导授予「完全磁盘访问权限」。
   若 macOS 提示未获得该权限，可前往「系统设置 → 隐私与安全性 → 完全磁盘访问权限」，
   移除旧的 Folio 条目后重新添加当前的 /Applications/Folio.app 并开启开关。

4. 内置自动更新
   安装后可在应用内「设置 → 关于与更新」或菜单栏一键检查 GitHub Releases 新版本，
   支持自动 SHA-256 校验与原地无缝重启升级。

项目主页与最新发行版：
https://github.com/${FOLIO_GITHUB_REPO}/releases
EOF
fi

echo "==> Creating compressed DMG installer: $DMG_NAME..."
"$HDIUTIL_BIN" create \
  -volname "Folio v${VERSION}" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$STAGED_DMG_PATH"

# Step 4: Sign, notarize & staple the DMG itself
if [[ "$IS_DEVELOPER_ID" -eq 1 ]]; then
  echo "==> Signing DMG with Developer ID..."
  "$CODESIGN_BIN" --force --timestamp --sign "$RESOLVED_SIGN_IDENTITY" "$STAGED_DMG_PATH"
  "$CODESIGN_BIN" --verify --verbose=2 "$STAGED_DMG_PATH"
fi

if [[ "$SHOULD_NOTARIZE" -eq 1 ]]; then
  notary_submit_and_wait "$STAGED_DMG_PATH" "$DMG_NAME"

  echo "==> Stapling notarization ticket to $DMG_NAME..."
  folio_stapler staple "$STAGED_DMG_PATH"
  folio_stapler validate "$STAGED_DMG_PATH"

  echo "==> Running Gatekeeper assessment (spctl)..."
  "$SPCTL_BIN" --assess --type execute --verbose=4 "$APP_BUNDLE"
  "$SPCTL_BIN" --assess --type open --context context:primary-signature --verbose=4 "$STAGED_DMG_PATH"
fi

# Step 5: Atomic publish. Only now is $OUT_DIR touched: the staged current-arch DMG/ZIP are
#         renamed into place and SHA256SUMS.txt is regenerated from the staged files plus all
#         existing other-arch artifacts. `--clean` removes other-arch artifacts only after this
#         commit succeeds; any earlier failure leaves the previous artifacts and checksum intact.
echo "==> Committing staged artifacts to: $OUT_DIR"
if [[ "$CLEAN_OUT_DIR" == "1" ]]; then
  echo "    --clean: other architectures' artifacts will be removed after the new artifacts and checksum are in place."
  folio_release_artifacts_commit "$RELEASE_STAGE" "$OUT_DIR" "$DMG_NAME" "$ZIP_NAME" --clean
else
  folio_release_artifacts_commit "$RELEASE_STAGE" "$OUT_DIR" "$DMG_NAME" "$ZIP_NAME"
fi

echo ""
echo "==> Release artifacts ready in: $OUT_DIR"
while IFS= read -r artifact_name; do
  [[ -n "$artifact_name" ]] || continue
  /bin/ls -lh "$OUT_DIR/$artifact_name"
done < <(folio_release_artifact_names "$OUT_DIR")
/bin/ls -lh "$CHECKSUM_PATH"
echo ""
echo "==> SHA256SUMS.txt:"
cat "$CHECKSUM_PATH"
