#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

APP_NAME="Floating-Char"
EXECUTABLE_NAME="FloatingCharApp"
BUNDLE_ID="com.floatingchar.app"

VERSION="$(sed -n 's/.*marketing = "\([^"]*\)".*/\1/p' Sources/FloatingCharCore/AppVersion.swift | head -n 1)"
BUILD_NUMBER="$(sed -n 's/.*build = "\([^"]*\)".*/\1/p' Sources/FloatingCharCore/AppVersion.swift | head -n 1)"
VERSION="${VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"

DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
DMG_STAGING="$DIST_DIR/dmg-staging"
DMG_PATH="$DIST_DIR/${APP_NAME}-${VERSION}.dmg"
ICONSET_DIR="$DIST_DIR/AppIcon.iconset"
ICON_BASE_PNG="$DIST_DIR/AppIcon-1024.png"

echo "==> Building ${APP_NAME} v${VERSION} (${BUILD_NUMBER}) in release mode..."
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="$BIN_DIR/$EXECUTABLE_NAME"
RESOURCE_BUNDLE="$BIN_DIR/FloatingChar_FloatingCharRenderer.bundle"
SHADER_PATH="$RESOURCE_BUNDLE/ASCIIShader.metal"

if [[ ! -f "$BIN_PATH" ]]; then
    echo "error: Missing release binary at $BIN_PATH" >&2
    exit 1
fi
if [[ ! -f "$SHADER_PATH" ]]; then
    # Nested bundle fallback
    SHADER_PATH="$RESOURCE_BUNDLE/Contents/Resources/ASCIIShader.metal"
fi
if [[ ! -f "$SHADER_PATH" ]]; then
    echo "error: Missing ASCIIShader.metal in $RESOURCE_BUNDLE" >&2
    exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE" "$DMG_STAGING" "$DMG_PATH" "$ICONSET_DIR" "$ICON_BASE_PNG"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$EXECUTABLE_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$EXECUTABLE_NAME"
cp "$SHADER_PATH" "$APP_BUNDLE/Contents/Resources/ASCIIShader.metal"

for ASSET in anime_open.png anime_closed.png; do
    ASSET_PATH="$RESOURCE_BUNDLE/$ASSET"
    if [[ ! -f "$ASSET_PATH" ]]; then
        ASSET_PATH="$RESOURCE_BUNDLE/Contents/Resources/$ASSET"
    fi
    if [[ ! -f "$ASSET_PATH" ]]; then
        echo "error: Missing bundled resource $ASSET in $RESOURCE_BUNDLE" >&2
        exit 1
    fi
    cp "$ASSET_PATH" "$APP_BUNDLE/Contents/Resources/$ASSET"
done

echo "==> Generating AppIcon.icns from vector BrandLogo motif..."
swift - <<'SWIFT' "$ICON_BASE_PNG"
import AppKit
import CoreGraphics
import Foundation

let outputURL = URL(fileURLWithPath: CommandLine.arguments[1])
let size: CGFloat = 1024
let px = Int(size)

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: px,
    pixelsHigh: px,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .calibratedRGB,
    bytesPerRow: px * 4,
    bitsPerPixel: 32
) else {
    fatalError("Failed to allocate icon bitmap")
}

NSGraphicsContext.saveGraphicsState()
let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = nsCtx
let ctx = nsCtx.cgContext
let rect = CGRect(x: 0, y: 0, width: size, height: size)
ctx.clear(rect)

let inset = size * 0.08
let squircleRect = rect.insetBy(dx: inset, dy: inset)
let radius = size * 0.21
let path = NSBezierPath(roundedRect: squircleRect, xRadius: radius, yRadius: radius)

ctx.saveGState()
path.addClip()
let bgColors = [
    NSColor(calibratedRed: 0.05, green: 0.06, blue: 0.16, alpha: 1.0).cgColor,
    NSColor(calibratedRed: 0.12, green: 0.08, blue: 0.28, alpha: 1.0).cgColor,
    NSColor(calibratedRed: 0.04, green: 0.22, blue: 0.34, alpha: 1.0).cgColor
] as CFArray
if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: bgColors, locations: [0.0, 0.55, 1.0]) {
    ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: squircleRect.minX, y: squircleRect.maxY),
        end: CGPoint(x: squircleRect.maxX, y: squircleRect.minY),
        options: []
    )
}

let glyphs: [(String, CGFloat, CGFloat, CGFloat, NSColor)] = [
    ("#", 0.20, 0.28, 0.44, NSColor(calibratedRed: 0.16, green: 0.92, blue: 1.0, alpha: 0.95)),
    ("*", 0.58, 0.48, 0.30, NSColor(calibratedRed: 1.0, green: 0.28, blue: 0.72, alpha: 0.95)),
    ("+", 0.60, 0.21, 0.24, NSColor(calibratedRed: 1.0, green: 0.78, blue: 0.28, alpha: 0.92)),
    (".", 0.30, 0.69, 0.22, NSColor(calibratedRed: 0.55, green: 0.96, blue: 0.85, alpha: 0.85))
]
for (ch, rx, ry, rSize, color) in glyphs {
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: size * rSize, weight: .bold),
        .foregroundColor: color
    ]
    (ch as NSString).draw(at: NSPoint(x: size * rx, y: size * ry), withAttributes: attrs)
}
ctx.restoreGState()

path.lineWidth = size * 0.015
NSColor.white.withAlphaComponent(0.22).setStroke()
path.stroke()
NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("Failed to encode PNG")
}
try png.write(to: outputURL)
SWIFT

mkdir -p "$ICONSET_DIR"
for sz in 16 32 128 256 512; do
    sips -z "$sz" "$sz" "$ICON_BASE_PNG" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
    sz2=$((sz * 2))
    sips -z "$sz2" "$sz2" "$ICON_BASE_PNG" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET_DIR" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET_DIR" "$ICON_BASE_PNG"

echo "==> Writing Info.plist..."
cat > "$APP_BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleExecutable</key>
    <string>${EXECUTABLE_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
PLIST

echo -n "APPL????" > "$APP_BUNDLE/Contents/PkgInfo"

SIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
echo "==> Signing app bundle (identity: ${SIGN_IDENTITY})..."
codesign --force --deep --sign "$SIGN_IDENTITY" --timestamp=none "$APP_BUNDLE"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

echo "==> Creating DMG installer at ${DMG_PATH}..."
mkdir -p "$DMG_STAGING"
cp -R "$APP_BUNDLE" "$DMG_STAGING/"
ln -s /Applications "$DMG_STAGING/Applications"

hdiutil create \
    -volname "$APP_NAME" \
    -srcfolder "$DMG_STAGING" \
    -ov \
    -format UDZO \
    "$DMG_PATH"

rm -rf "$DMG_STAGING"

echo ""
echo "==> Done!"
echo "    App: ${APP_BUNDLE}"
echo "    DMG: ${DMG_PATH}"
ls -lh "$DMG_PATH"
shasum -a 256 "$DMG_PATH"
