#!/bin/bash
set -euo pipefail
ulimit -c 0

here=$(cd "$(dirname "$0")" && pwd)
app=$(cd "$here/../../.." && pwd)
repo=$(cd "$app/.." && pwd)

derived="${KALAM_DERIVED_DATA:-}"
model_dir="${KALAM_MODEL_DIR:-}"
model_version="ultra"
original_dir="${KALAM_ENDING_ORIGINAL_DIR:-}"
normalized_dir="${KALAM_ENDING_NORMALIZED_DIR:-}"
references="${KALAM_ENDING_REFERENCES:-}"
configuration="Release"
target="${KALAM_SWIFT_TARGET:-}"
cuts="40,80,160,320"
pad_ms="300"
output="$PWD/ending-replay-results.csv"
baseline=""
fail_on_regression=0
no_score=0
build_only=0
benchmark=0
check_sources=0

usage() {
    cat <<'EOF'
Usage: replay.sh [options]

Required (unless overridden by env var):
  --derived-data <dir>      Xcode DerivedData containing built FluidAudio objects (KALAM_DERIVED_DATA)
  --original-dir <dir>      Directory of 001.wav..NNN.wav at original level (KALAM_ENDING_ORIGINAL_DIR)
  --normalized-dir <dir>    Directory of matching 001.wav..NNN.wav at normalized level (KALAM_ENDING_NORMALIZED_DIR)

Options:
  --model-dir <dir>         Local Parakeet model directory (KALAM_MODEL_DIR; default: <KALAM_MODEL_LIBRARY|$repo/Models>/<model>)
  --model-version <v>       ultra (default) or v2
  --references <file>       TSV file with reference text in column 2 (default: <original-dir>/selection.tsv)
  --configuration <cfg>     Release (default) or Debug
  --target <triple>         Optional Swift target triple (KALAM_SWIFT_TARGET; default: host native)
  --cuts <csv>              Comma-separated positive cut offsets in ms (default: 40,80,160,320)
  --pad-ms <int>            SilenceTrimmer padMs (default: 300)
  --output <file>           CSV output path (default: ./ending-replay-results.csv)
  --baseline <file>         Baseline CSV forwarded to score.py --baseline
  --fail-on-regression      Forward --fail-on-regression to score.py
  --benchmark               Require id, spoken and written TSV columns and emit extended metrics
  --no-score                Skip running score.py after replay
  --check-sources           Typecheck shared production Swift sources without DerivedData
  --build-only              Compile the replay binary into a temp dir and exit 0
  -h, --help                Show this help and exit
EOF
}

require_value() {
    if [ "$#" -lt 2 ]; then
        echo "error: missing value for $1" >&2
        usage >&2
        exit 2
    fi
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --derived-data) require_value "$@"; derived="$2"; shift 2 ;;
        --model-dir) require_value "$@"; model_dir="$2"; shift 2 ;;
        --model-version) require_value "$@"; model_version="$2"; shift 2 ;;
        --original-dir) require_value "$@"; original_dir="$2"; shift 2 ;;
        --normalized-dir) require_value "$@"; normalized_dir="$2"; shift 2 ;;
        --references) require_value "$@"; references="$2"; shift 2 ;;
        --configuration) require_value "$@"; configuration="$2"; shift 2 ;;
        --target) require_value "$@"; target="$2"; shift 2 ;;
        --cuts) require_value "$@"; cuts="$2"; shift 2 ;;
        --pad-ms) require_value "$@"; pad_ms="$2"; shift 2 ;;
        --output) require_value "$@"; output="$2"; shift 2 ;;
        --baseline) require_value "$@"; baseline="$2"; shift 2 ;;
        --fail-on-regression) fail_on_regression=1; shift ;;
        --benchmark) benchmark=1; shift ;;
        --no-score) no_score=1; shift ;;
        --check-sources) check_sources=1; shift ;;
        --build-only) build_only=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

case "$model_version" in
    ultra) default_model_name="parakeet-ultra" ;;
    v2) default_model_name="parakeet-tdt-0.6b-v2" ;;
    *) echo "error: invalid --model-version '$model_version' (expected ultra or v2)" >&2; exit 2 ;;
esac

case "$configuration" in
    Release|Debug) ;;
    *) echo "error: invalid --configuration '$configuration' (expected Release or Debug)" >&2; exit 2 ;;
esac

work=$(mktemp -d "${TMPDIR:-/tmp}/kalam-ending-replay.XXXXXXXX")
tmp_output=""
cleanup() {
    rm -rf "$work"
    if [ -n "$tmp_output" ] && [ -f "$tmp_output" ]; then
        rm -f "$tmp_output"
    fi
}
trap cleanup EXIT

{
    echo 'import Darwin'
    echo 'import Foundation'
    echo 'enum KalamDiagnosticFlags { static let verboseAudio = false }'
    sed -n '/^extension Array where Element == Float {$/,/^}$/p; /^struct CaptureStats:/,/^}$/p' \
        "$app/Kalam/Services/AudioRecorder.swift" "$app/Kalam/Services/AudioCapturePolicy.swift"
} > "$work/Support.swift"

swift_flags=(-swift-version 6 -O -whole-module-optimization -module-cache-path "$work/cache")
if [ -n "$target" ]; then
    swift_flags+=(-target "$target")
fi

sources=(
    "$app/Kalam/Services/SilenceTrimmer.swift"
    "$app/Kalam/Services/SpeechQualityGuard.swift"
    "$work/Support.swift"
)
if [ "$check_sources" -eq 1 ]; then
    xcrun swiftc "${swift_flags[@]}" -typecheck "${sources[@]}"
    exit 0
fi

if [ -z "$derived" ]; then
    echo "error: --derived-data (or KALAM_DERIVED_DATA) is required" >&2
    exit 2
fi
if [ ! -d "$derived" ]; then
    echo "error: derived data directory not found: $derived" >&2
    exit 2
fi
derived=$(cd "$derived" && pwd)

objects="$derived/Build/Products/$configuration"
fluid="$derived/SourcePackages/checkouts/FluidAudio/Sources"
if [ ! -d "$objects" ]; then
    echo "error: build products directory not found: $objects" >&2
    exit 2
fi
if [ ! -d "$fluid" ]; then
    echo "error: FluidAudio sources directory not found: $fluid" >&2
    exit 2
fi
for obj in FluidAudio.o FastClusterWrapper.o MachTaskSelfWrapper.o LuxTtsG2pResources.o; do
    if [ ! -f "$objects/$obj" ]; then
        echo "error: missing required object file: $objects/$obj" >&2
        exit 2
    fi
done

if [ "$build_only" -eq 0 ]; then
    if [ -z "$original_dir" ] || [ -z "$normalized_dir" ]; then
        echo "error: --original-dir and --normalized-dir are required (unless --build-only)" >&2
        exit 2
    fi
    if [ ! -d "$original_dir" ]; then
        echo "error: original fixtures directory not found: $original_dir" >&2
        exit 2
    fi
    if [ ! -d "$normalized_dir" ]; then
        echo "error: normalized fixtures directory not found: $normalized_dir" >&2
        exit 2
    fi
    original_dir=$(cd "$original_dir" && pwd)
    normalized_dir=$(cd "$normalized_dir" && pwd)
    if [ -z "$references" ]; then
        references="$original_dir/selection.tsv"
    fi
    if [ ! -f "$references" ]; then
        echo "error: references file not found: $references" >&2
        exit 2
    fi
    if [ -z "$model_dir" ]; then
        model_library="${KALAM_MODEL_LIBRARY:-$repo/Models}"
        model_dir="$model_library/$default_model_name"
    fi
    if [ ! -d "$model_dir" ]; then
        echo "error: model directory not found: $model_dir" >&2
        exit 2
    fi
    model_dir=$(cd "$model_dir" && pwd)
fi

swift_flags+=(-I "$objects")
if [ -d "$objects/include" ]; then
    swift_flags+=(-I "$objects/include")
fi
if [ -d "$objects/include/CNemoTextProcessing" ]; then
    swift_flags+=(-I "$objects/include/CNemoTextProcessing")
fi
swift_flags+=(
    -I "$fluid/MachTaskSelfWrapper/include"
    -I "$fluid/FastClusterWrapper/include"
)

link_inputs=(
    "$objects/FluidAudio.o"
    "$objects/FastClusterWrapper.o"
    "$objects/MachTaskSelfWrapper.o"
    "$objects/LuxTtsG2pResources.o"
)
if [ -f "$objects/libtext_processing_rs.a" ]; then
    link_inputs+=("$objects/libtext_processing_rs.a")
fi
if nm -u "$objects/FluidAudio.o" 2>/dev/null | grep -q __llvm_profile_; then
    link_inputs+=("$(xcrun clang -print-resource-dir)/lib/darwin/libclang_rt.profile_osx.a")
fi

xcrun swiftc "${swift_flags[@]}" "${link_inputs[@]}" \
    -lc++ -framework Accelerate \
    "${sources[@]}" "$here/Replay.swift" \
    -o "$work/replay"

if [ "$build_only" -eq 1 ]; then
    echo "Build succeeded: ending-replay binary compiled cleanly."
    exit 0
fi

num_clips=$(grep -c '[^[:space:]]' "$references")
if [ -z "$cuts" ]; then
    num_cuts=0
else
    num_cuts=$(awk -F',' '{ print NF }' <<< "$cuts")
fi
expected_lines=$((1 + 2 * num_clips * (1 + num_cuts)))

tmp_output="${output}.tmp"
KALAM_REPLAY_BENCHMARK=$benchmark LLVM_PROFILE_FILE=/dev/null "$work/replay" \
    --model-dir "$model_dir" \
    --model-version "$model_version" \
    --original-dir "$original_dir" \
    --normalized-dir "$normalized_dir" \
    --references "$references" \
    --cuts "$cuts" \
    --pad-ms "$pad_ms" > "$tmp_output"

actual_lines=$(wc -l < "$tmp_output" | tr -d ' ')
if [ "$actual_lines" -ne "$expected_lines" ]; then
    echo "error: expected $expected_lines CSV lines, got $actual_lines" >&2
    exit 1
fi
mv "$tmp_output" "$output"
tmp_output=""

if [ "$no_score" -eq 0 ]; then
    score_args=("$output")
    if [ -n "$baseline" ]; then
        score_args+=(--baseline "$baseline")
    fi
    if [ "$fail_on_regression" -eq 1 ]; then
        score_args+=(--fail-on-regression)
    fi
    python3 "$here/score.py" "${score_args[@]}"
fi
