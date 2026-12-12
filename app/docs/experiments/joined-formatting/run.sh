#!/usr/bin/env bash
set -euo pipefail

nemo_dir="${1:?Pass the macos-arm64_x86_64 directory from NemoTextProcessing.xcframework}"
nemo_dir="$(cd "$nemo_dir" && pwd)"
mode="${2:-20}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app_dir="$(cd "$script_dir/../../.." && pwd)"
scratch_dir="$(mktemp -d)"
trap 'rm -rf "$scratch_dir"' EXIT

common=(-swift-version 6 -O -whole-module-optimization -j 2 -module-cache-path "$scratch_dir/modules")
xcrun swiftc "${common[@]}" -parse-as-library -emit-module -emit-library -static \
    -module-name KalamTextEngine -emit-module-path "$scratch_dir/KalamTextEngine.swiftmodule" \
    "$app_dir"/Packages/KalamTextEngine/Sources/KalamTextEngine/*.swift \
    -o "$scratch_dir/libKalamTextEngine.a"

build() {
    local product="$1"
    shift
    xcrun swiftc "${common[@]}" "$@" -I "$scratch_dir" -I "$nemo_dir/Headers" \
        "$scratch_dir/libKalamTextEngine.a" "$nemo_dir/libtext_processing_rs.a" \
        "$app_dir/Kalam/NemoTextProcessing.swift" "$app_dir/Kalam/MonotonicClockSupport.swift" \
        "$app_dir/Kalam/Services/TranscriptPostProcessor.swift" \
        "$script_dir/Candidate.swift" "$script_dir/Probe.swift" -o "$scratch_dir/$product"
}

if [[ "$mode" == "--release-only" ]]; then
    build release-only -D RELEASE_ONLY
    "$scratch_dir/release-only" --check-ready
else
    build probe
    "$scratch_dir/probe" "$mode"
fi
