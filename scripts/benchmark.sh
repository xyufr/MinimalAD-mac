#!/usr/bin/env bash
# Measures the Rust version, and the Swift version beside it when its sources and an app are there.
#
#   scripts/benchmark.sh                 all short scenarios (about 3 minutes)
#   scripts/benchmark.sh launch idle     only these: launch telemetry disk stitch shot ocr record idle
#   IDLE_SECONDS=600                     length of the idle scenario (default 60)
#   SWIFT_APP=/path/MinimalAD.app        the original app (default /Applications/MinimalAD.app, if it is version 1.0)
#   BENCH_DIR=/path                      for test files and builds (default target/benchmark); 1.1 million files
#
# Both apps run with settings of their own in BENCH_DIR, so an installed copy and its settings are not touched.
# "shot" and "record" need the screen recording permission for the terminal, and "record" shows a small moving
# window. Close other programs first, and compare only numbers from the same run.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
dir="${BENCH_DIR:-target/benchmark}"
mkdir -p "$dir"
dir="$(cd "$dir" && pwd)"
steps=("$@")
[[ ${#steps[@]} -gt 0 ]] || steps=(launch telemetry disk stitch shot ocr record idle)

[[ -d target/package/$(uname -m)/MinimalAD.app ]] || scripts/build.sh
rust_app="target/package/$(uname -m)/MinimalAD.app"
cargo build --quiet --release -p minimalad-benchmarks
cargo build --quiet --release -p minimalad-platform-macos --example telemetry
cargo build --quiet --release -p minimalad-config --example devconfig
rust=target/release/minimalad-bench
swift_app="${SWIFT_APP:-/Applications/MinimalAD.app}"
swift=""
if [[ -f Package.swift ]] && command -v swift >/dev/null; then
    swift build -c release --package-path benchmarks/swift-baseline --scratch-path "$dir/swift" >"$dir/swift.log" 2>&1 ||
        { tail -20 "$dir/swift.log"; exit 1; }
    swift="$dir/swift/release/SwiftBaseline"
fi
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$swift_app/Contents/Info.plist" 2>/dev/null || true)"
[[ "$version" == 1.0.* ]] || swift_app=""

config="$dir/rust-config" home="$dir/swift-home"
cargo run --quiet --release -p minimalad-config --example devconfig "$config" >/dev/null
mkdir -p "$home/Library/Application Support/MinimalAD"
sed 's/"keyCode": 122/"keyCode": 99/; s/"keyCode": 120/"keyCode": 118/' "$config/config.json" \
    >"$home/Library/Application Support/MinimalAD/config.json"
export MINIMALAD_CONFIG_DIR="$config"

both() { # name, runs, arguments
    local name="$1" runs="$2"
    shift 2
    for ((i = 0; i < runs; i++)); do
        printf 'rust   %s\n' "$("$rust" "$@" 2>/dev/null | tail -1)"
        [[ -z "$swift" ]] || printf 'swift  %s\n' "$("$swift" "$@" 2>/dev/null | tail -1)"
    done
}

launch() {
    rm -rf "$dir/fresh" && mkdir "$dir/fresh"
    ditto "$rust_app" "$dir/fresh/Rust.app" # a new copy has never been checked or cached by macOS
    printf 'rust   %s\n' "$("$rust" launch "$dir/fresh/Rust.app/Contents/MacOS/MinimalAD" 11)"
    [[ -n "$swift_app" ]] || return 0
    ditto "$swift_app" "$dir/fresh/Swift.app"
    printf 'swift  %s\n' "$(CFFIXED_USER_HOME="$home" "$rust" launch "$dir/fresh/Swift.app/Contents/MacOS/MinimalAD" 11)"
}

telemetry() {
    local tool
    tool="$(find target/release -name telemetry -type f -perm +111 | head -1)"
    echo "rust"; "$tool"
    [[ -z "$swift" ]] || { echo "swift"; "$swift" telemetry; }
}

disk() {
    [[ -d "$dir/tree/100k" ]] || "$rust" make-tree "$dir/tree/100k" 100000
    [[ -d "$dir/tree/1m" ]] || "$rust" make-tree "$dir/tree/1m" 1000000
    for size in 100k 1m; do
        "$rust" disk "$dir/tree/$size" >/dev/null # fills the cache of the file system for both
        both disk 3 disk "$dir/tree/$size"
    done
}

record() {
    "$rust" stage 33 1920 1080 & local stage=$!
    sleep 1
    rm -f "$dir"/record.mp4*
    printf 'rust   %s\n' "$("$rust" record "$dir/record.mp4" 12 1920 1080 | tail -1)"
    rm -f "$dir"/record.mp4*
    [[ -z "$swift" ]] || printf 'swift  %s\n' "$("$swift" record "$dir/record.mp4" 12 1920 1080 2>/dev/null | tail -1)"
    wait $stage
    rm -f "$dir"/record.mp4*
}

cpu_seconds() { ps -o cputime= -p "$1" | awk -F'[:]' '{ s = 0; for (i = 1; i <= NF; i++) s = s * 60 + $i; print s }'; }
memory() { footprint "$1" 2>/dev/null | sed -n 's/.*Footprint: \([0-9.]* [KMG]B\).*/\1/p' | head -1; }
idle() {
    local seconds="${IDLE_SECONDS:-60}" names=(rust) pids=() before=() start=()
    "$rust_app/Contents/MacOS/MinimalAD" --minimized >/dev/null 2>&1 & pids+=($!)
    if [[ -n "$swift_app" ]]; then
        CFFIXED_USER_HOME="$home" "$swift_app/Contents/MacOS/MinimalAD" --minimized >/dev/null 2>&1 & pids+=($!)
        names+=(swift)
    fi
    sleep 10
    for p in "${pids[@]}"; do before+=("$(cpu_seconds "$p")"); start+=("$(memory "$p")"); done
    sleep "$seconds"
    for i in "${!pids[@]}"; do
        printf '%-6s idle: %s%% CPU over %d s, footprint %s at first, %s at the end\n' "${names[$i]}" \
            "$(echo "scale=3; ($(cpu_seconds "${pids[$i]}") - ${before[$i]}) * 100 / $seconds" | bc | sed 's/^\./0./')" \
            "$seconds" "${start[$i]}" "$(memory "${pids[$i]}")"
    done
    kill "${pids[@]}"
    wait "${pids[@]}" 2>/dev/null || true
}

echo "$(sysctl -n machdep.cpu.brand_string), macOS $(sw_vers -productVersion), $(date +%F)"
for step in "${steps[@]}"; do
    case "$step" in
        launch | telemetry | disk | record | idle) "$step" ;;
        stitch) both stitch 1 stitch 1600 1200 30000; both stitch 1 stitch 2880 1800 60000 ;;
        shot) both shot 2 shot ;;
        ocr) both ocr 1 ocr docs/images/performance.png ;;
        *) echo "unknown scenario: $step" >&2; exit 2 ;;
    esac
done
