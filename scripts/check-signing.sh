#!/usr/bin/env bash
set -euo pipefail

# Diagnostic helper for Folio Developer ID signing & Apple Notarization readiness.
# Usage:
#   ./scripts/check-signing.sh
#   FOLIO_NOTARY_PROFILE=folio-notary FOLIO_TEAM_ID=Z977ZC8MXN ./scripts/check-signing.sh
#
# Tool path overrides (defaults are the real macOS tools; intended for tests/CI):
#   FOLIO_SECURITY_BIN, FOLIO_XCRUN_BIN, FOLIO_XCODE_SELECT_BIN,
#   FOLIO_NOTARYTOOL_BIN, FOLIO_STAPLER_BIN, FOLIO_XCODE_DEVELOPER_DIR

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/signing.sh
source "$ROOT_DIR/scripts/lib/signing.sh"

ENTITLEMENTS_PATH="${FOLIO_ENTITLEMENTS:-$ROOT_DIR/scripts/Folio.entitlements}"
NOTARY_PROFILE="${FOLIO_NOTARY_PROFILE:-folio-notary}"
TEAM_ID_FILTER="${FOLIO_TEAM_ID:-}"

echo "============================================================"
echo " Folio Apple Developer ID 签名 & 公证环境自检"
echo "============================================================"
echo ""

READY=1
NOTARY_AUTH_OK=0
NOTARYTOOL_PATH=""
STAPLER_PATH=""
NOTARY_VER=""

# 1. notarytool / stapler — probed independently so a missing stapler is never reported as available.
NOTARYTOOL_PATH="$(folio_probe_notarytool || true)"
STAPLER_PATH="$(folio_probe_stapler || true)"
if [[ -n "$NOTARYTOOL_PATH" ]]; then
  NOTARY_VER="$(folio_notarytool --version 2>/dev/null | /usr/bin/head -n 1 || true)"
fi

if [[ -n "$NOTARYTOOL_PATH" && -n "$STAPLER_PATH" ]]; then
  XCODE_DEV_DIR="$(folio_resolve_xcode_developer_dir || true)"
  if [[ -n "$XCODE_DEV_DIR" ]]; then
    echo "[OK]   Xcode 公证工具链就绪：$XCODE_DEV_DIR"
  else
    echo "[OK]   Xcode 公证工具链就绪（使用环境变量覆盖的工具路径）"
  fi
  echo "       notarytool: ${NOTARY_VER:-available} | stapler: available"
elif [[ -n "$NOTARYTOOL_PATH" ]]; then
  echo "[OK]   notarytool: ${NOTARY_VER:-available}（${NOTARYTOOL_PATH}）"
  echo "[FAIL] 未找到 stapler（需要完整版 Xcode，或设置 FOLIO_STAPLER_BIN 指向可执行文件）"
  READY=0
elif [[ -n "$STAPLER_PATH" ]]; then
  echo "[FAIL] 未找到 notarytool（需要完整版 Xcode，或设置 FOLIO_NOTARYTOOL_BIN 指向可执行文件）"
  echo "[OK]   stapler: available（${STAPLER_PATH}）"
  READY=0
else
  echo "[FAIL] 未找到 notarytool（需要完整版 Xcode，或设置 FOLIO_NOTARYTOOL_BIN 指向可执行文件）"
  echo "[FAIL] 未找到 stapler（需要完整版 Xcode，或设置 FOLIO_STAPLER_BIN 指向可执行文件）"
  echo "       请安装完整版 Xcode 并执行：sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
  READY=0
fi

# 2. Entitlements file
if [[ -f "$ENTITLEMENTS_PATH" ]] && /usr/bin/plutil -lint "$ENTITLEMENTS_PATH" >/dev/null 2>&1; then
  echo "[OK]   Entitlements 校验通过：$ENTITLEMENTS_PATH"
else
  echo "[FAIL] Entitlements 缺失或格式无效：$ENTITLEMENTS_PATH"
  READY=0
fi

# 3. Developer ID Application certificate
DEV_ID_CERT=""
EXPLICIT_IDENTITY="${FOLIO_SIGN_IDENTITY:-}"

if [[ "$EXPLICIT_IDENTITY" == "-" ]]; then
  echo "[FAIL] FOLIO_SIGN_IDENTITY='-' 表示 ad-hoc 签名，不能用于正式 Developer ID 签名与公证发布"
  READY=0
elif [[ -n "$EXPLICIT_IDENTITY" && "$EXPLICIT_IDENTITY" != "auto" ]]; then
  # Explicit identity: actually verify it against the Keychain instead of trusting the string.
  if folio_verify_explicit_identity "$EXPLICIT_IDENTITY"; then
    DEV_ID_CERT="$FOLIO_IDENTITY_CN"
    echo "[OK]   FOLIO_SIGN_IDENTITY 指定的签名身份已在钥匙串中校验通过："
    echo "       $DEV_ID_CERT"
    echo "       指纹：$FOLIO_IDENTITY_HASH"
  else
    case "$FOLIO_IDENTITY_STATUS" in
      not-developer-id)
        echo "[FAIL] FOLIO_SIGN_IDENTITY 指定的签名身份存在且有效，但不是 Developer ID Application 证书："
        echo "       $EXPLICIT_IDENTITY"
        echo "       钥匙串中匹配到的证书：$FOLIO_IDENTITY_CN"
        ;;
      invalid)
        echo "[FAIL] FOLIO_SIGN_IDENTITY 指定的签名身份存在但无效（不受信任或已过期）：$EXPLICIT_IDENTITY"
        echo "       匹配证书：${FOLIO_IDENTITY_CN}（未出现在 security find-identity -v -p codesigning 的有效列表中）"
        ;;
      *)
        echo "[FAIL] FOLIO_SIGN_IDENTITY 指定的签名身份不存在：$EXPLICIT_IDENTITY"
        echo "       未在 security find-identity -v -p codesigning 中找到匹配的证书。"
        ;;
    esac
    echo "       当前钥匙串中的有效代码签名身份："
    folio_security_valid_identities | /usr/bin/sed 's/^/       /' || true
    READY=0
  fi
else
  DEV_ID_CERT="$(folio_find_developer_id_identity "$TEAM_ID_FILTER")"
  if [[ -n "$DEV_ID_CERT" ]]; then
    echo "[OK]   已检测到 Developer ID Application 证书："
    echo "       $DEV_ID_CERT"
  else
    echo "[MISS] 本机钥匙串中尚未安装「Developer ID Application」证书"
    echo "       当前钥匙串中的有效代码签名身份："
    folio_security_valid_identities | /usr/bin/sed 's/^/       /' || true
    echo ""
    echo "       👉 安装方法（约 30 秒）："
    echo "          1) 打开 Xcode → Settings (⌘,) → Accounts"
    echo "          2) 选中你的 Apple 账号 → 选中对应 Team → 点击「Manage Certificates…」"
    echo "          3) 点击左下角「+」→ 选择「Developer ID Application」即可自动签发并导入本机钥匙串"
    echo ""
    READY=0
  fi
fi

# 4. Apple Notarization credentials — only "actually verified" counts as ready.
if [[ -z "$NOTARYTOOL_PATH" ]]; then
  echo "[FAIL] 无法验证 Apple 公证凭据：notarytool 不可用"
  READY=0
elif [[ -n "${APPLE_API_KEY_PATH:-}" || -n "${APPLE_API_KEY_ID:-}" || -n "${APPLE_API_ISSUER_ID:-}" ]]; then
  # App Store Connect API Key mode.
  if [[ -z "${APPLE_API_KEY_PATH:-}" || -z "${APPLE_API_KEY_ID:-}" || -z "${APPLE_API_ISSUER_ID:-}" ]]; then
    echo "[FAIL] App Store Connect API Key 环境变量不完整（需要同时设置 APPLE_API_KEY_PATH、APPLE_API_KEY_ID、APPLE_API_ISSUER_ID）"
    READY=0
  elif [[ ! -f "${APPLE_API_KEY_PATH}" ]]; then
    echo "[FAIL] APPLE_API_KEY_PATH 文件不存在：${APPLE_API_KEY_PATH}"
    READY=0
  else
    echo "[INFO] 检测到 App Store Connect API Key 凭据文件（Key ID: ${APPLE_API_KEY_ID}，Issuer: ${APPLE_API_ISSUER_ID}）"
    echo "       文件存在不等于认证通过，正在通过 notarytool history 向 Apple 公证服务验证..."
    NOTARY_CHECK_OUT=""
    if NOTARY_CHECK_OUT="$(folio_notarytool history \
      --key "$APPLE_API_KEY_PATH" \
      --key-id "$APPLE_API_KEY_ID" \
      --issuer "$APPLE_API_ISSUER_ID" 2>&1)"; then
      echo "[OK]   App Store Connect API Key 认证验证通过（可连接 Apple 公证服务）"
      NOTARY_AUTH_OK=1
    else
      echo "[FAIL] API Key 凭据文件存在，但认证未通过（无法连接 Apple 公证服务）"
      if [[ -n "$NOTARY_CHECK_OUT" ]]; then
        printf '%s\n' "$NOTARY_CHECK_OUT" | /usr/bin/grep -v '^[[:space:]]*$' | /usr/bin/head -n 2 | /usr/bin/sed 's/^/       /' || true
      fi
      echo ""
      echo "       👉 请检查 APPLE_API_KEY_ID / APPLE_API_ISSUER_ID 与 .p8 文件是否匹配且有效（必要时在 App Store Connect 重新生成 API Key）："
      echo "          https://appstoreconnect.apple.com → 用户和访问 → 集成 → App Store Connect API"
      READY=0
    fi
  fi
else
  # Keychain profile mode.
  NOTARY_CHECK_OUT=""
  if NOTARY_CHECK_OUT="$(folio_notarytool history --keychain-profile "$NOTARY_PROFILE" 2>&1)"; then
    echo "[OK]   公证钥匙串配置「${NOTARY_PROFILE}」验证通过（可连接 Apple 公证服务）"
    NOTARY_AUTH_OK=1
  else
    echo "[MISS] 公证钥匙串配置「${NOTARY_PROFILE}」尚未配置或认证未通过"
    if [[ -n "$NOTARY_CHECK_OUT" ]]; then
      FIRST_ERR="$(printf '%s\n' "$NOTARY_CHECK_OUT" | /usr/bin/grep -v '^[[:space:]]*$' | /usr/bin/head -n 2 | /usr/bin/sed 's/^/       /')"
      echo "$FIRST_ERR"
    fi
    echo ""
    echo "       👉 配置方法（任选其一，凭据仅加密保存在本机 macOS 钥匙串中）："
    echo "          方式一（最简单：Apple ID + App 专用密码）："
    echo "            1) 前往 https://account.apple.com → 登录与安全性 → App 专用密码 → 生成一个密码"
    echo "            2) 在终端执行（按提示粘贴 App 专用密码）："
    echo "               xcrun notarytool store-credentials \"$NOTARY_PROFILE\" \\"
    echo "                 --apple-id \"你的AppleID邮箱\" \\"
    echo "                 --team-id \"${TEAM_ID_FILTER:-Z977ZC8MXN}\""
    echo ""
    echo "          方式二（适合长期自动化：App Store Connect API Key .p8）："
    echo "            1) 前往 App Store Connect → 用户和访问 → 集成 → App Store Connect API 生成密钥并下载 .p8"
    echo "            2) 在终端执行："
    echo "               xcrun notarytool store-credentials \"$NOTARY_PROFILE\" \\"
    echo "                 --key \"/path/to/AuthKey_XXXXXXXXXX.p8\" \\"
    echo "                 --key-id \"XXXXXXXXXX\" \\"
    echo "                 --issuer \"xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx\""
    echo ""
    READY=0
  fi
fi

echo "------------------------------------------------------------"
if [[ "$READY" -eq 1 && "$NOTARY_AUTH_OK" -eq 1 ]]; then
  echo "✅ 环境全部就绪！可以直接执行正式签名公证打包："
  echo "   ./scripts/package-release.sh --notarize 1.4.2 10"
  echo "   （如需 Intel + Apple Silicon 通用包，追加 --universal）"
  exit 0
else
  echo "⚠️  请先补齐上方标记为 [MISS] / [FAIL] 的项，完成后再重新运行 ./scripts/check-signing.sh"
  exit 1
fi
