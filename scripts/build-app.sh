#!/usr/bin/env bash
set -euo pipefail

# Build and sign Folio.app (non-sandboxed macOS app bundle).
#
# Usage:
#   ./scripts/build-app.sh [debug|release]
#
# Optional environment variables:
#   FOLIO_VERSION               App marketing version (default: 1.4.2)
#   FOLIO_BUILD                 App build number (default: 10)
#   FOLIO_BUNDLE_ID             CFBundleIdentifier (default: com.folio.filemanager)
#   FOLIO_GITHUB_REPO           GitHub owner/repo for in-app updater (default: 15674852801/Folio)
#   FOLIO_ARCH                  Build architecture: native arch (default), arm64, x86_64, or universal
#   FOLIO_SIGN_IDENTITY         "auto" (default), "-" (force ad-hoc), or an explicit codesign identity
#                               In "auto" mode:
#                                 - release builds automatically use the first valid "Developer ID Application:" cert
#                                   (falling back to ad-hoc unless FOLIO_REQUIRE_DEVELOPER_ID=1)
#                                 - debug builds use ad-hoc ("-") for fast local iteration
#                               An explicit identity is verified against the Keychain
#                               (`security find-identity -v -p codesigning`) before building;
#                               missing/invalid identities fail fast.
#   FOLIO_TEAM_ID               Optional Team ID filter when auto-detecting Developer ID cert (e.g. Z977ZC8MXN)
#   FOLIO_REQUIRE_DEVELOPER_ID  Set to 1 to fail if no Developer ID Application certificate is installed
#   FOLIO_ENTITLEMENTS          Path to entitlements plist (default: scripts/Folio.entitlements)
#   FOLIO_SKIP_LSREGISTER       Set to 1 to skip LaunchServices registration (used during release packaging)
#   FOLIO_SECURITY_BIN          Optional override for `security` (default: /usr/bin/security)
#   FOLIO_APP_BUNDLE_PATH       Output `.app` bundle path (default: build/Folio.app under the repo
#                               root). Must be an absolute '<name>.app' path; an existing target
#                               is only replaced when it is a verified Folio bundle (matching
#                               CFBundleIdentifier/CFBundleExecutable). Symlinks, ordinary/other
#                               directories, `/`, `$HOME`, and the repo root are rejected before
#                               compiling and re-checked immediately before removal.
#                               package-release.sh passes an isolated per-invocation temp path so
#                               concurrent arm64/x86_64 packaging never shares a bundle.
#   FOLIO_SWIFT_BIN / FOLIO_ICONUTIL_BIN / FOLIO_CODESIGN_BIN / FOLIO_XATTR_BIN
#                               Optional tool path overrides for build/test harnesses
#                               (defaults: real macOS toolchain tools)
#   FOLIO_PLISTBUDDY_BIN        Plist reader used to verify an existing bundle
#                               (default: /usr/libexec/PlistBuddy; FOLIO_PLUTIL_BIN fallback)

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_CONFIG="${1:-debug}"
if [[ "$BUILD_CONFIG" != "debug" && "$BUILD_CONFIG" != "release" ]]; then
  echo "Usage: $0 [debug|release]" >&2
  exit 1
fi

HOST_ARCH="$(/usr/bin/uname -m)"
TARGET_ARCH="${FOLIO_ARCH:-$HOST_ARCH}"
case "$TARGET_ARCH" in
  arm64|x86_64|universal) ;;
  *)
    echo "ERROR: Unsupported FOLIO_ARCH '$TARGET_ARCH' (expected arm64, x86_64, or universal)" >&2
    exit 1
    ;;
esac

# shellcheck source=lib/signing.sh
source "$ROOT_DIR/scripts/lib/signing.sh"
# shellcheck source=lib/release-artifacts.sh
source "$ROOT_DIR/scripts/lib/release-artifacts.sh"

APP_NAME="Folio"
BUNDLE_ID="${FOLIO_BUNDLE_ID:-com.folio.filemanager}"
FOLIO_VERSION="${FOLIO_VERSION:-1.4.2}"
FOLIO_BUILD="${FOLIO_BUILD:-10}"
FOLIO_GITHUB_REPO="${FOLIO_GITHUB_REPO:-15674852801/Folio}"
ENTITLEMENTS_PATH="${FOLIO_ENTITLEMENTS:-$ROOT_DIR/scripts/Folio.entitlements}"
SIGN_IDENTITY_REQ="${FOLIO_SIGN_IDENTITY:-auto}"
REQUIRE_DEVELOPER_ID="${FOLIO_REQUIRE_DEVELOPER_ID:-0}"

APP_BUNDLE="${FOLIO_APP_BUNDLE_PATH:-$ROOT_DIR/build/${APP_NAME}.app}"
PLUTIL_BIN="${FOLIO_PLUTIL_BIN:-/usr/bin/plutil}"
ICONUTIL_BIN="${FOLIO_ICONUTIL_BIN:-/usr/bin/iconutil}"
CODESIGN_BIN="${FOLIO_CODESIGN_BIN:-/usr/bin/codesign}"
XATTR_BIN="${FOLIO_XATTR_BIN:-/usr/bin/xattr}"

# Fail fast before any compile or destructive operation: never `rm -rf` an arbitrary directory or
# a non-Folio `.app` supplied via FOLIO_APP_BUNDLE_PATH.
if ! folio_validate_app_bundle_path "$APP_BUNDLE" "$BUNDLE_ID" "$APP_NAME" "$ROOT_DIR"; then
  exit 1
fi

CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

# Resolve signing identity up front (verified against the Keychain) so missing/invalid
# identities fail fast before compiling.
RESOLVED_SIGN_IDENTITY="-"
SIGNING_MODE="ad-hoc"

if [[ "$SIGN_IDENTITY_REQ" == "-" ]]; then
  if [[ "$REQUIRE_DEVELOPER_ID" == "1" ]]; then
    echo "ERROR: FOLIO_REQUIRE_DEVELOPER_ID=1 conflicts with FOLIO_SIGN_IDENTITY='-'." >&2
    exit 1
  fi
  RESOLVED_SIGN_IDENTITY="-"
  SIGNING_MODE="ad-hoc"
elif [[ "$SIGN_IDENTITY_REQ" == "auto" ]]; then
  if [[ "$BUILD_CONFIG" == "release" || "$REQUIRE_DEVELOPER_ID" == "1" ]]; then
    DETECTED_DEV_ID="$(folio_find_developer_id_identity "${FOLIO_TEAM_ID:-}")"
    if [[ -n "$DETECTED_DEV_ID" ]]; then
      RESOLVED_SIGN_IDENTITY="$DETECTED_DEV_ID"
      SIGNING_MODE="developer-id"
    elif [[ "$REQUIRE_DEVELOPER_ID" == "1" ]]; then
      echo "ERROR: No 'Developer ID Application' certificate found in Keychain." >&2
      echo "       Run './scripts/check-signing.sh' for setup instructions." >&2
      exit 1
    else
      echo "==> Warning: No 'Developer ID Application' certificate found; falling back to ad-hoc signature."
      RESOLVED_SIGN_IDENTITY="-"
      SIGNING_MODE="ad-hoc"
    fi
  else
    RESOLVED_SIGN_IDENTITY="-"
    SIGNING_MODE="ad-hoc"
  fi
else
  # Explicit FOLIO_SIGN_IDENTITY: verify it actually exists and is valid in the Keychain.
  if folio_verify_explicit_identity "$SIGN_IDENTITY_REQ"; then
    RESOLVED_SIGN_IDENTITY="$FOLIO_IDENTITY_CN"
    SIGNING_MODE="developer-id"
  else
    case "$FOLIO_IDENTITY_STATUS" in
      not-developer-id)
        if [[ "$REQUIRE_DEVELOPER_ID" == "1" ]]; then
          echo "ERROR: FOLIO_REQUIRE_DEVELOPER_ID=1 requires a 'Developer ID Application' identity, got: $SIGN_IDENTITY_REQ" >&2
          exit 1
        fi
        RESOLVED_SIGN_IDENTITY="${FOLIO_IDENTITY_CN:-$SIGN_IDENTITY_REQ}"
        SIGNING_MODE="custom"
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

if [[ "$SIGNING_MODE" != "ad-hoc" ]]; then
  if [[ ! -f "$ENTITLEMENTS_PATH" ]]; then
    echo "ERROR: Entitlements file not found at $ENTITLEMENTS_PATH" >&2
    exit 1
  fi
  "$PLUTIL_BIN" -lint "$ENTITLEMENTS_PATH" >/dev/null
fi

# Resolve Swift toolchain (prefer CommandLineTools Swift where present; keep DEVELOPER_DIR scoped to swift calls
# so codesign / xcrun / Xcode tooling remain unaffected).
SWIFT_DEVELOPER_DIR=""
SWIFT_BIN=""
if [[ -n "${FOLIO_SWIFT_BIN:-}" ]]; then
  SWIFT_BIN="$FOLIO_SWIFT_BIN"
elif [[ -x "/Library/Developer/CommandLineTools/usr/bin/swift" ]]; then
  SWIFT_DEVELOPER_DIR="/Library/Developer/CommandLineTools"
  SWIFT_BIN="/Library/Developer/CommandLineTools/usr/bin/swift"
else
  SWIFT_BIN="$(/usr/bin/xcrun --find swift 2>/dev/null || command -v swift || true)"
fi
if [[ -z "$SWIFT_BIN" || ! -x "$SWIFT_BIN" ]]; then
  echo "ERROR: Swift toolchain not found. Install Xcode or Command Line Tools." >&2
  exit 1
fi

run_swift() {
  if [[ -n "$SWIFT_DEVELOPER_DIR" ]]; then
    DEVELOPER_DIR="$SWIFT_DEVELOPER_DIR" "$SWIFT_BIN" "$@"
  else
    "$SWIFT_BIN" "$@"
  fi
}

echo "==> Building FolioApp ($BUILD_CONFIG, v${FOLIO_VERSION} build ${FOLIO_BUILD}, arch=${TARGET_ARCH})..."
cd "$ROOT_DIR"

if [[ "$TARGET_ARCH" == "universal" ]]; then
  run_swift build -c "$BUILD_CONFIG" --arch arm64 --arch x86_64 --product FolioApp
  BIN_DIR="$(run_swift build -c "$BUILD_CONFIG" --arch arm64 --arch x86_64 --show-bin-path)"
elif [[ "$TARGET_ARCH" != "$HOST_ARCH" ]]; then
  run_swift build -c "$BUILD_CONFIG" --arch "$TARGET_ARCH" --product FolioApp
  BIN_DIR="$(run_swift build -c "$BUILD_CONFIG" --arch "$TARGET_ARCH" --show-bin-path)"
else
  run_swift build -c "$BUILD_CONFIG" --product FolioApp
  BIN_DIR="$(run_swift build -c "$BUILD_CONFIG" --show-bin-path)"
fi

EXECUTABLE_SRC="$BIN_DIR/FolioApp"
if [[ ! -f "$EXECUTABLE_SRC" ]]; then
  echo "ERROR: Built executable not found at $EXECUTABLE_SRC" >&2
  exit 1
fi

echo "==> Assembling non-sandboxed app bundle at $APP_BUNDLE..."
# Defensive re-check immediately before the only `rm -rf` of the bundle: an invalid target that
# appeared during compilation must never be deleted.
if ! folio_validate_app_bundle_path "$APP_BUNDLE" "$BUNDLE_ID" "$APP_NAME" "$ROOT_DIR"; then
  exit 1
fi
mkdir -p "$(dirname "$APP_BUNDLE")"
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$EXECUTABLE_SRC" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"

if [[ -f "$ROOT_DIR/CHANGELOG.md" ]]; then
  cp "$ROOT_DIR/CHANGELOG.md" "$RESOURCES_DIR/CHANGELOG.md"
fi

# Generate multi-resolution macOS AppIcon.icns using native AppKit/CoreGraphics + iconutil
ICON_TMP="$(mktemp -d)"
trap 'rm -rf "$ICON_TMP"' EXIT
ICONSET_DIR="$ICON_TMP/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"

cat > "$ICON_TMP/gen_icon.swift" <<'SWIFT'
import AppKit
import CoreGraphics

let iconsetPath = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

func renderIcon(px: Int) -> Data? {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: px, height: px)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return nil }

    let s = CGFloat(px)
    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225

    // Outer macOS squircle backdrop gradient (Liquid Glass deep sky blue -> indigo)
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bgColors = [
        CGColor(srgbRed: 0.16, green: 0.56, blue: 1.00, alpha: 1.0),
        CGColor(srgbRed: 0.07, green: 0.34, blue: 0.88, alpha: 1.0),
        CGColor(srgbRed: 0.12, green: 0.22, blue: 0.62, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
    }

    // Subtle specular glass arc at top
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.16))
    ctx.fillEllipse(in: CGRect(x: rect.minX - rect.width * 0.1, y: rect.midY + rect.height * 0.12, width: rect.width * 1.2, height: rect.height * 0.7))
    ctx.restoreGState()

    // Inner translucent folder silhouette (back tab)
    let fW = rect.width * 0.64
    let fH = rect.height * 0.46
    let fX = rect.midX - fW / 2
    let fY = rect.midY - fH / 2 - rect.height * 0.04

    let backTab = CGMutablePath()
    let tabW = fW * 0.42
    let tabH = fH * 0.22
    let r = s * 0.045
    backTab.addRoundedRect(in: CGRect(x: fX, y: fY + fH * 0.68, width: tabW, height: tabH + r), cornerWidth: r * 0.85, cornerHeight: r * 0.85)
    backTab.addRoundedRect(in: CGRect(x: fX, y: fY + fH * 0.12, width: fW, height: fH * 0.84), cornerWidth: r, cornerHeight: r)
    ctx.setFillColor(CGColor(srgbRed: 0.82, green: 0.92, blue: 1.0, alpha: 0.82))
    ctx.addPath(backTab)
    ctx.fillPath()

    // Front glass folder plate with dual-pane split motif
    let frontRect = CGRect(x: fX, y: fY, width: fW, height: fH * 0.78)
    let frontPath = CGPath(roundedRect: frontRect, cornerWidth: r, cornerHeight: r, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.015), blur: s * 0.04, color: CGColor(srgbRed: 0.02, green: 0.08, blue: 0.25, alpha: 0.32))
    ctx.setFillColor(CGColor(srgbRed: 0.97, green: 0.99, blue: 1.0, alpha: 0.95))
    ctx.addPath(frontPath)
    ctx.fillPath()
    ctx.restoreGState()

    // Crisp dual-pane divider line inside front plate (Folio signature)
    ctx.setStrokeColor(CGColor(srgbRed: 0.12, green: 0.44, blue: 0.94, alpha: 0.35))
    ctx.setLineWidth(max(1.0, s * 0.014))
    ctx.move(to: CGPoint(x: frontRect.midX, y: frontRect.minY + frontRect.height * 0.20))
    ctx.addLine(to: CGPoint(x: frontRect.midX, y: frontRect.maxY - frontRect.height * 0.20))
    ctx.strokePath()

    // Inner glass rim highlight
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.45))
    ctx.setLineWidth(max(1.0, s * 0.012))
    ctx.addPath(bgPath)
    ctx.strokePath()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

for (px, filename) in sizes {
    if let data = renderIcon(px: px) {
        let outURL = URL(fileURLWithPath: iconsetPath).appendingPathComponent(filename)
        try? data.write(to: outURL)
    }
}
SWIFT

echo "==> Generating AppIcon.icns..."
run_swift "$ICON_TMP/gen_icon.swift" "$ICONSET_DIR"
"$ICONUTIL_BIN" -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"

echo "==> Writing Info.plist..."
cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh-Hans</string>
    <key>CFBundleDisplayName</key>
    <string>Folio</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${FOLIO_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${FOLIO_BUILD}</string>
    <key>FolioGitHubRepository</key>
    <string>${FOLIO_GITHUB_REPO}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSAutoFillRequiresTextContentTypeForOneTimeCodeOnMac</key>
    <true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Folder</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.folder</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Archive</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.zip-archive</string>
                <string>public.tar-archive</string>
                <string>org.gnu.gnu-tar-archive</string>
                <string>public.archive</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>All File System Items</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>None</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.item</string>
            </array>
        </dict>
    </array>
    <key>NSDesktopFolderUsageDescription</key>
    <string>Folio 需要访问桌面文件夹以浏览和管理您的文件。</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>Folio 需要访问文稿文件夹以浏览和管理您的文件。</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>Folio 需要访问下载文件夹以浏览和管理您的文件。</string>
    <key>NSRemovableVolumesUsageDescription</key>
    <string>Folio 需要访问外置卷宗以支持浏览与安全推出。</string>
    <key>NSNetworkVolumesUsageDescription</key>
    <string>Folio 需要访问网络卷宗以支持 SMB/NAS 文件管理。</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Folio 需要自动化权限以便在外部终端和编辑器中打开所选路径。</string>
</dict>
</plist>
EOF

echo -n "APPL????" > "$CONTENTS_DIR/PkgInfo"

# Strip Finder/provenance extended attributes so codesign never fails with "resource fork / detritus not allowed"
"$XATTR_BIN" -cr "$APP_BUNDLE" 2>/dev/null || true

if [[ "$SIGNING_MODE" == "ad-hoc" ]]; then
  echo "==> Applying ad-hoc code signature (non-sandboxed)..."
  "$CODESIGN_BIN" --force --deep --sign - "$APP_BUNDLE"
else
  echo "==> Signing Folio.app with Hardened Runtime & secure timestamp..."
  echo "    Identity:     $RESOLVED_SIGN_IDENTITY"
  echo "    Entitlements: $ENTITLEMENTS_PATH"
  # Sign inside-out (executable first, then bundle) per Apple notarization best practices
  "$CODESIGN_BIN" --force --options runtime --timestamp \
    --entitlements "$ENTITLEMENTS_PATH" \
    --sign "$RESOLVED_SIGN_IDENTITY" \
    "$MACOS_DIR/$APP_NAME"
  "$CODESIGN_BIN" --force --options runtime --timestamp \
    --entitlements "$ENTITLEMENTS_PATH" \
    --sign "$RESOLVED_SIGN_IDENTITY" \
    "$APP_BUNDLE"
fi

echo "==> Verifying code signature..."
"$CODESIGN_BIN" --verify --deep --strict --verbose=2 "$APP_BUNDLE"
if [[ "$SIGNING_MODE" != "ad-hoc" ]]; then
  SIGN_INFO="$("$CODESIGN_BIN" -dv --verbose=2 "$APP_BUNDLE" 2>&1)"
  if ! printf '%s\n' "$SIGN_INFO" | /usr/bin/grep -q "runtime"; then
    echo "ERROR: Hardened Runtime flag not found on signed bundle!" >&2
    printf '%s\n' "$SIGN_INFO" >&2
    exit 1
  fi
fi

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ "${FOLIO_SKIP_LSREGISTER:-0}" != "1" && -x "$LSREGISTER" ]]; then
  echo "==> Registering app bundle with LaunchServices..."
  "$LSREGISTER" -f "$APP_BUNDLE" >/dev/null 2>&1 || true
fi

echo "==> Done! App bundle created at: $APP_BUNDLE (signing: $SIGNING_MODE)"
