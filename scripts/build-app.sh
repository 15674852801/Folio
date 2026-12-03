#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_CONFIG="${1:-debug}"
if [[ "$BUILD_CONFIG" != "debug" && "$BUILD_CONFIG" != "release" ]]; then
  echo "Usage: $0 [debug|release]" >&2
  exit 1
fi

export DEVELOPER_DIR="/Library/Developer/CommandLineTools"
SWIFT_BIN="/Library/Developer/CommandLineTools/usr/bin/swift"

APP_NAME="Folio"
BUNDLE_ID="com.folio.filemanager"
FOLIO_VERSION="${FOLIO_VERSION:-1.2.2}"
FOLIO_BUILD="${FOLIO_BUILD:-6}"
FOLIO_GITHUB_REPO="${FOLIO_GITHUB_REPO:-15674852801/Folio}"
APP_BUNDLE="$ROOT_DIR/build/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Building FolioApp ($BUILD_CONFIG, v${FOLIO_VERSION} build ${FOLIO_BUILD}) via CommandLineTools Swift..."
cd "$ROOT_DIR"
"$SWIFT_BIN" build -c "$BUILD_CONFIG" --product FolioApp

BIN_DIR="$("$SWIFT_BIN" build -c "$BUILD_CONFIG" --show-bin-path)"
EXECUTABLE_SRC="$BIN_DIR/FolioApp"
if [[ ! -f "$EXECUTABLE_SRC" ]]; then
  echo "ERROR: Built executable not found at $EXECUTABLE_SRC" >&2
  exit 1
fi

echo "==> Assembling non-sandboxed app bundle at $APP_BUNDLE..."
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
"$SWIFT_BIN" "$ICON_TMP/gen_icon.swift" "$ICONSET_DIR"
/usr/bin/iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"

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

if command -v codesign >/dev/null 2>&1; then
  echo "==> Applying ad-hoc code signature (non-sandboxed)..."
  codesign --force --deep --sign - "$APP_BUNDLE" 2>&1 || true
fi

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ "${FOLIO_SKIP_LSREGISTER:-0}" != "1" && -x "$LSREGISTER" ]]; then
  echo "==> Registering app bundle with LaunchServices..."
  "$LSREGISTER" -f "$APP_BUNDLE" >/dev/null 2>&1 || true
fi

echo "==> Done! App bundle created at: $APP_BUNDLE"
