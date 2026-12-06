#!/usr/bin/env bash
set -euo pipefail

nemo_dir="${1:?Pass the macos-arm64_x86_64 directory from NemoTextProcessing.xcframework}"
nemo_dir="$(cd "$nemo_dir" && pwd)"
baseline="${2:-4bc6902}"
iterations="${3:-40}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app_dir="$(cd "$script_dir/../../.." && pwd)"
scratch_dir="$(mktemp -d)"
trap 'rm -rf "$scratch_dir"' EXIT
mkdir -p "$scratch_dir/before" "$scratch_dir/after" "$scratch_dir/modules"

git -C "$app_dir/.." archive "$baseline" app/Packages/KalamTextEngine/Sources app/Kalam/NemoTextProcessing.swift app/Kalam/Services/TranscriptPostProcessor.swift |
    tar -x -C "$scratch_dir/before"

build() {
    local variant="$1"
    local source_app="$2"
    shift 2
    local products="$scratch_dir/$variant"
    local common=(-swift-version 6 -O -whole-module-optimization -module-cache-path "$scratch_dir/modules")
    xcrun swiftc "${common[@]}" -parse-as-library -emit-module -emit-library -static \
        -module-name KalamTextEngine -emit-module-path "$products/KalamTextEngine.swiftmodule" \
        "$source_app"/Packages/KalamTextEngine/Sources/KalamTextEngine/*.swift \
        -o "$products/libKalamTextEngine.a"
    xcrun swiftc "${common[@]}" "$@" -I "$products" -I "$nemo_dir/Headers" \
        "$products/libKalamTextEngine.a" "$nemo_dir/libtext_processing_rs.a" \
        "$source_app/Kalam/NemoTextProcessing.swift" "$source_app/Kalam/Services/TranscriptPostProcessor.swift" \
        "$script_dir/Probe.swift" -o "$products/probe"
}

build before "$scratch_dir/before/app" -D LEGACY
build after "$app_dir"
printf 'run,variant,chunks,characters,tail_pending,iterations,p50_ms,p95_ms\n'
for trial in 1 2 3 4 5 6 7; do
    order=(before after)
    if ((trial % 2 == 0)); then order=(after before); fi
    for variant in "${order[@]}"; do
        "$scratch_dir/$variant/probe" "$iterations" | sed "s/^/$trial,$variant,/"
    done
done
