#!/usr/bin/env bash
# Builds the downloads: scripts/package.sh [arm64] [x86_64] [universal]   (default: all three)
# Result: target/package/MinimalAD-mac-<arch>.dmg and .zip, and SHA256SUMS.txt.
#
#   SIGN_IDENTITY   see build.sh; Apple only notarizes apps signed with a "Developer ID Application" certificate
#   NOTARY_PROFILE  keychain profile from `xcrun notarytool store-credentials`; without it nothing is notarized
#   SKIP_BUILD=1    use the apps that are already there
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="${OUT_DIR:-target/package}"
archs=("$@")
[[ ${#archs[@]} -gt 0 ]] || archs=(arm64 x86_64 universal)
work="$(mktemp -d)"
trap 'hdiutil detach -quiet "$work/mount" 2>/dev/null || true; rm -rf "$work"' EXIT

notarize() { # file to upload, file to staple
    [[ -n "${NOTARY_PROFILE:-}" ]] || return 0
    xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$2"
}

cargo run --quiet --release -p minimalad --example artwork "$work"
cargo build --quiet --release -p minimalad --example dmg_layout
layout="$(cargo build --quiet --release -p minimalad --example dmg_layout --message-format json \
    | sed -n 's/.*"executable":"\([^"]*dmg_layout[^"]*\)".*/\1/p' | tail -1)"
tiffutil -cathidpicheck "$work/dmg.png" "$work/dmg@2x.png" -out "$work/dmg.tiff" 2>/dev/null

for arch in "${archs[@]}"; do
    app="$out/$arch/MinimalAD.app"
    [[ "${SKIP_BUILD:-0}" == 1 && -d "$app" ]] || scripts/build.sh "$arch"
    name="MinimalAD-mac-$arch"
    zip="$out/$name.zip" dmg="$out/$name.dmg"
    rm -f "$zip" "$dmg"
    pack() { ditto -c -k --norsrc --noextattr --keepParent "$app" "$zip"; }
    pack
    if [[ -n "${NOTARY_PROFILE:-}" ]]; then
        notarize "$zip" "$app"
        pack # now with the ticket
    fi

    size=$(($(du -sm "$app" | cut -f1) + 12))
    hdiutil create -quiet -size "${size}m" -fs HFS+ -volname MinimalAD -ov "$work/image.dmg"
    mkdir -p "$work/mount"
    hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$work/mount" "$work/image.dmg"
    ditto "$app" "$work/mount/MinimalAD.app"
    ln -s /Applications "$work/mount/Applications"
    mkdir "$work/mount/.background"
    cp "$work/dmg.tiff" "$work/mount/.background/"
    "$layout" "$work/mount"
    hdiutil detach -quiet "$work/mount"
    hdiutil convert -quiet "$work/image.dmg" -format ULFO -o "$dmg"
    rm "$work/image.dmg"
    [[ -z "${SIGN_IDENTITY:-}" ]] || codesign --sign "$SIGN_IDENTITY" "$dmg"
    notarize "$dmg" "$dmg"
done
(cd "$out" && shasum -a 256 MinimalAD-mac-*.zip MinimalAD-mac-*.dmg > SHA256SUMS.txt)
ls -l "$out"/MinimalAD-mac-* | awk '{printf "%8.2f MB  %s\n", $5 / 1e6, $9}'
[[ -n "${NOTARY_PROFILE:-}" ]] || echo "Not notarized: see README.md for how to open the app the first time."
