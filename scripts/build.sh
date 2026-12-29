#!/usr/bin/env bash
# Builds MinimalAD.app: scripts/build.sh [arm64]
# Releases are for Apple silicon only. x86_64 and universal still build, but are neither tested nor released.
#
#   SIGN_IDENTITY  code signing identity; locally auto-uses a single valid Keychain identity,
#                  or ad-hoc ("-") when unset in CI or when none/multiple are present
#   BUNDLE_ID      another bundle identifier, for test builds beside an installed copy
#   OUT_DIR        where to put it; default target/package
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
arch="${1:-arm64}"
out="${OUT_DIR:-target/package}/$arch"
app="$out/MinimalAD.app"
version="$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)"
export MACOSX_DEPLOYMENT_TARGET=14.0

compile() {
    local target="$1" flags=()
    if [[ ! -d "$(rustc --print sysroot)/lib/rustlib/$target/lib" ]]; then
        if command -v rustup >/dev/null; then
            rustup target add "$target"
        else
            # A Rust from Homebrew has only its own architecture, but also the sources of the standard library.
            echo "==> No standard library for $target, building it from source"
            export RUSTC_BOOTSTRAP=1
            flags=(-Zbuild-std=std,panic_unwind)
        fi
    fi
    # Otherwise the program contains the home folder of whoever builds it.
    export RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=/cargo --remap-path-prefix=$PWD=/minimalad"
    cargo build --release --locked -p minimalad --target "$target" ${flags[@]+"${flags[@]}"}
}

case "$arch" in
    arm64) targets=(aarch64-apple-darwin) ;;
    x86_64) targets=(x86_64-apple-darwin) ;;
    universal) targets=(aarch64-apple-darwin x86_64-apple-darwin) ;;
    *) echo "unknown architecture: $arch" >&2; exit 2 ;;
esac
binaries=()
for target in "${targets[@]}"; do
    (compile "$target")
    binaries+=("target/$target/release/minimalad")
done

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
lipo -create "${binaries[@]}" -output "$app/Contents/MacOS/MinimalAD"
cp Resources/rust/AppIcon.icns "$app/Contents/Resources/"
# Finder and System Settings show the languages of these folders. The texts are in the program itself.
for language in en fr zh-Hans; do mkdir "$app/Contents/Resources/$language.lproj"; done
cp app/Info.plist "$app/Contents/Info.plist"
set_plist() { /usr/libexec/PlistBuddy -c "Set :$1 $2" "$app/Contents/Info.plist"; }
set_plist CFBundleShortVersionString "$version"
set_plist CFBundleVersion "$version"
set_plist CFBundleIdentifier "${BUNDLE_ID:-com.xyufr.MinimalAD}"
printf 'APPL????' > "$app/Contents/PkgInfo"

sign=(--force --options runtime --entitlements app/MinimalAD.entitlements)
if [[ -z "${SIGN_IDENTITY+x}" && -z "${CI:-}" ]]; then
    # Auto-use a single valid local signing identity so macOS keeps TCC permissions across rebuilds.
    ids="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/^ *[0-9]*) [0-9A-F]\{40\} "\(.*\)"$/\1/p' || true)"
    if [[ -n "$ids" && "$(printf '%s\n' "$ids" | wc -l | tr -d ' ')" == "1" ]]; then
        SIGN_IDENTITY="$ids"
    fi
fi
if [[ -n "${SIGN_IDENTITY:-}" && "$SIGN_IDENTITY" != "-" ]]; then
    [[ "$SIGN_IDENTITY" == "Developer ID"* ]] && sign+=(--timestamp)
    codesign "${sign[@]}" --sign "$SIGN_IDENTITY" "$app"
    signed_as="$SIGN_IDENTITY"
else
    codesign "${sign[@]}" --sign - "$app"
    signed_as="ad-hoc"
fi
codesign --verify --strict --deep "$app"
echo "==> $app $version ($(lipo -archs "$app/Contents/MacOS/MinimalAD")), $(du -sk "$app" | cut -f1) KB [$signed_as]"
