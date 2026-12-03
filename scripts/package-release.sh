#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-1.2.0}"
BUILD_NUM="${2:-4}"
FOLIO_GITHUB_REPO="${FOLIO_GITHUB_REPO:-15674852801/Folio}"
ARCH="$(uname -m)"

APP_BUNDLE="$ROOT_DIR/build/Folio.app"
OUT_DIR="$ROOT_DIR/dist/v${VERSION}"
ZIP_NAME="Folio-v${VERSION}-macos-${ARCH}.zip"
DMG_NAME="Folio-v${VERSION}-macos-${ARCH}.dmg"
ZIP_PATH="$OUT_DIR/$ZIP_NAME"
DMG_PATH="$OUT_DIR/$DMG_NAME"
CHECKSUM_PATH="$OUT_DIR/SHA256SUMS.txt"

echo "==> Packaging Folio v${VERSION} (build ${BUILD_NUM}, arch=${ARCH})..."
FOLIO_VERSION="$VERSION" \
FOLIO_BUILD="$BUILD_NUM" \
FOLIO_GITHUB_REPO="$FOLIO_GITHUB_REPO" \
FOLIO_SKIP_LSREGISTER=1 \
  "$ROOT_DIR/scripts/build-app.sh" release

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "ERROR: Expected app bundle at $APP_BUNDLE" >&2
  exit 1
fi

echo "==> Validating app bundle metadata, architecture, and signature..."
/usr/bin/plutil -lint "$APP_BUNDLE/Contents/Info.plist"
if [[ -x /Library/Developer/CommandLineTools/usr/bin/lipo ]]; then
  DEVELOPER_DIR=/Library/Developer/CommandLineTools /Library/Developer/CommandLineTools/usr/bin/lipo -archs "$APP_BUNDLE/Contents/MacOS/Folio"
else
  /usr/bin/lipo -archs "$APP_BUNDLE/Contents/MacOS/Folio"
fi
if command -v codesign >/dev/null 2>&1; then
  /usr/bin/codesign --verify --deep --strict "$APP_BUNDLE"
fi

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

echo "==> Creating auto-updater ZIP archive: $ZIP_NAME..."
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

echo "==> Preparing DMG staging directory..."
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

/usr/bin/ditto "$APP_BUNDLE" "$STAGE_DIR/Folio.app"
ln -s /Applications "$STAGE_DIR/Applications"

cat > "$STAGE_DIR/安装说明.txt" <<EOF
Folio v${VERSION} — 安装与首次打开说明
======================================

1. 安装方法
   请将左侧的 Folio.app 拖拽到右侧的「Applications（应用程序）」文件夹中完成安装。

2. 首次打开若遇到 macOS「无法验证开发者 / 已损坏」提示
   Folio 为纯开源非沙盒应用，当前发布包采用本地签名（未经过 Apple 公证）。
   如首次启动被 macOS Gatekeeper 拦截，请在「终端」中执行以下命令解除隔离属性，然后重新双击打开即可：

       xattr -dr com.apple.quarantine /Applications/Folio.app

3. 内置自动更新
   安装后可在应用内「设置 → 关于与更新」或菜单栏一键检查 GitHub Releases 新版本，
   支持自动 SHA-256 校验与原地无缝重启升级。

项目主页与最新发行版：
https://github.com/${FOLIO_GITHUB_REPO}/releases
EOF

echo "==> Creating compressed DMG installer: $DMG_NAME..."
/usr/bin/hdiutil create \
  -volname "Folio v${VERSION}" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH"

echo "==> Generating SHA256SUMS.txt..."
(
  cd "$OUT_DIR"
  /usr/bin/shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > "$CHECKSUM_PATH"
)

echo ""
echo "==> Release artifacts ready in: $OUT_DIR"
ls -lh "$DMG_PATH" "$ZIP_PATH" "$CHECKSUM_PATH"
echo ""
echo "==> SHA256SUMS.txt:"
cat "$CHECKSUM_PATH"
