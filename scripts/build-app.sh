#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="MinimalAD"
BUNDLE_ID="com.xyufr.MinimalAD"
VERSION="${RELEASE_VERSION:-1.0.10}"
BUILD_CONFIG="${1:-release}"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"

echo "==> Building $APP_NAME ($BUILD_CONFIG)..."
cd "$ROOT_DIR"

SWIFT_FLAGS=(build -c "$BUILD_CONFIG")
if [[ -n "${SWIFT_SCRATCH_PATH:-}" ]]; then
    SWIFT_FLAGS+=(--scratch-path "$SWIFT_SCRATCH_PATH")
fi
if [[ -n "${SWIFT_EXTRA_FLAGS:-}" ]]; then
    # shellcheck disable=SC2206
    SWIFT_FLAGS+=($SWIFT_EXTRA_FLAGS)
fi

swift "${SWIFT_FLAGS[@]}" --product "$APP_NAME"

BIN_DIR="$(swift "${SWIFT_FLAGS[@]}" --show-bin-path)"
BINARY_PATH="$BIN_DIR/$APP_NAME"

if [[ ! -x "$BINARY_PATH" ]]; then
    echo "Error: Built binary not found at $BINARY_PATH" >&2
    exit 1
fi

echo "==> Packaging $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BINARY_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

if [[ ! -f "$ROOT_DIR/Resources/AppIcon.icns" || ! -f "$ROOT_DIR/Resources/AppLogo.png" ]]; then
    echo "==> Generating AppIcon.icns and AppLogo.png..."
    swift "$ROOT_DIR/scripts/generate-icon.swift" "$ROOT_DIR/Resources"
fi
cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
cp "$ROOT_DIR/Resources/AppLogo.png" "$APP_BUNDLE/Contents/Resources/AppLogo.png"

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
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
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>MinimalAD needs Screen &amp; System Audio Recording permission to capture screenshots, record screen videos with system audio, and sample screen colors.</string>
</dict>
</plist>
EOF

SIGN_ID="${SIGN_IDENTITY:--}"
echo "==> Code signing $APP_BUNDLE (identity: $SIGN_ID)..."
codesign --force --deep --sign "$SIGN_ID" "$APP_BUNDLE"

echo "==> Done! App bundle created at: $APP_BUNDLE"
echo "    Launch with: open \"$APP_BUNDLE\""
