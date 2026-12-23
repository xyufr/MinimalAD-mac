#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="MinimalAD"
VERSION="${RELEASE_VERSION:-1.0.5}"
ARCH="$(uname -m)"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
DMG_NAME="${APP_NAME}-${VERSION}-${ARCH}.dmg"
ZIP_NAME="${APP_NAME}-${VERSION}-${ARCH}.zip"
DMG_PATH="$DIST_DIR/$DMG_NAME"
ZIP_PATH="$DIST_DIR/$ZIP_NAME"

cd "$ROOT_DIR"

if [[ "${SKIP_BUILD:-0}" != "1" || ! -d "$APP_BUNDLE" ]]; then
    "$ROOT_DIR/scripts/build-app.sh" release
fi

echo "==> Creating ZIP archive: $ZIP_PATH"
rm -f "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

echo "==> Creating DMG installer: $DMG_PATH"
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/minimalad-dmg.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT
cp -R "$APP_BUNDLE" "$STAGE_DIR/${APP_NAME}.app"
ln -s /Applications "$STAGE_DIR/Applications"

rm -f "$DMG_PATH"
hdiutil create \
    -volname "$APP_NAME" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH"

echo "==> Writing SHA256SUMS.txt"
(
    cd "$DIST_DIR"
    shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt
)

cat "$DIST_DIR/SHA256SUMS.txt"
echo "==> Release artifacts ready in $DIST_DIR"
