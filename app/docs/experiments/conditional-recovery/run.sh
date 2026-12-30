#!/bin/bash
set -euo pipefail

# Build and optionally run the offline P1 conditional-recovery experiment.
# Zero hardcoded user paths; pass --five-dir (read-only) and --out-dir (scratch).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(cd "$SCRIPT_DIR/../../.." && pwd)"

FIVE_DIR=""
DERIVED_DATA=""
MODEL_LIB=""
SILERO_MODEL=""
TRANSCRIBE_DIR=""
OUT_DIR=""
BUILD_ONLY=0
SKIP_HOLDOUT=0

usage() {
  cat <<'EOF'
Usage: run.sh --five-dir <path> --out-dir <path> [options]

Options:
  --five-dir <path>       Read-only path to existing latency-drain-v8/five directory
  --out-dir <path>        Writable scratch directory for compiled binary, cache, and CSVs
  --derived-data <path>   Override DerivedData dir (default: <five-dir>/../DD)
  --model-lib <path>      Override Parakeet models dir (default: <repo>/Models)
  --silero-model <path>   Override silero.gguf path (default: <five-dir>/../silero.gguf)
  --transcribe-dir <path> Override transcribe.cpp root (default: <five-dir>/..)
  --build-only            Compile and run self-test only
  --skip-holdout          Skip holdout gate and decode runs
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --five-dir) FIVE_DIR="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --derived-data) DERIVED_DATA="$2"; shift 2 ;;
    --model-lib) MODEL_LIB="$2"; shift 2 ;;
    --silero-model) SILERO_MODEL="$2"; shift 2 ;;
    --transcribe-dir) TRANSCRIBE_DIR="$2"; shift 2 ;;
    --build-only) BUILD_ONLY=1; shift ;;
    --skip-holdout) SKIP_HOLDOUT=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown flag: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$FIVE_DIR" || -z "$OUT_DIR" ]]; then
  echo "error: --five-dir and --out-dir are required" >&2
  usage >&2
  exit 2
fi

if [[ -z "$DERIVED_DATA" ]]; then DERIVED_DATA="$FIVE_DIR/../DD"; fi
if [[ -z "$MODEL_LIB" ]]; then MODEL_LIB="$APP_DIR/../Models"; fi
if [[ -z "$SILERO_MODEL" ]]; then SILERO_MODEL="$FIVE_DIR/../silero.gguf"; fi
if [[ -z "$TRANSCRIBE_DIR" ]]; then TRANSCRIBE_DIR="$FIVE_DIR/.."; fi

mkdir -p "$OUT_DIR/cache"

RELEASE_DIR="$DERIVED_DATA/Build/Products/Release"
FLUID_SRC="$DERIVED_DATA/SourcePackages/checkouts/FluidAudio/Sources"
SUPPORT_SWIFT="$OUT_DIR/Support.swift"
BIN="$OUT_DIR/conditional-recovery"

{
  echo 'import Foundation'
  echo 'enum KalamDiagnosticFlags { static let verboseAudio = false }'
  sed -n '/^extension Array where Element == Float {$/,/^}$/p; /^struct CaptureStats:/,/^}$/p' \
    "$APP_DIR/Kalam/Services/AudioRecorder.swift"
} >"$SUPPORT_SWIFT"

CLANG_RES="$(xcrun clang -print-resource-dir)"
PROFILE_LIB="$CLANG_RES/lib/darwin/libclang_rt.profile_osx.a"
EXTRA_LIBS=()
if [[ -f "$PROFILE_LIB" ]]; then
  EXTRA_LIBS+=("$PROFILE_LIB")
fi

xcrun swiftc -O -whole-module-optimization -swift-version 6 \
  -module-cache-path "$OUT_DIR/cache" \
  -I "$RELEASE_DIR" \
  -I "$RELEASE_DIR/include/CNemoTextProcessing" \
  -I "$FLUID_SRC/MachTaskSelfWrapper/include" \
  -I "$FLUID_SRC/FastClusterWrapper/include" \
  "$RELEASE_DIR/FluidAudio.o" \
  "$RELEASE_DIR/FastClusterWrapper.o" \
  "$RELEASE_DIR/MachTaskSelfWrapper.o" \
  "$RELEASE_DIR/LuxTtsG2pResources.o" \
  "$RELEASE_DIR/libtext_processing_rs.a" \
  "${EXTRA_LIBS[@]}" \
  -import-objc-header "$TRANSCRIBE_DIR/src/include/transcribe/vad.h" \
  -I "$TRANSCRIBE_DIR/src/include" \
  "$TRANSCRIBE_DIR/build/src/libtranscribe.a" \
  "$TRANSCRIBE_DIR/build/ggml/src/libggml.a" \
  "$TRANSCRIBE_DIR/build/ggml/src/libggml-cpu.a" \
  "$TRANSCRIBE_DIR/build/ggml/src/libggml-base.a" \
  -lc++ -framework Accelerate \
  "$SUPPORT_SWIFT" \
  "$APP_DIR/Kalam/Services/SpeechQualityGuard.swift" \
  "$APP_DIR/Kalam/Services/SilenceTrimmer.swift" \
  "$APP_DIR/KalamTests/SileroFixtures.swift" \
  "$FIVE_DIR/Corpus.swift" \
  "$FIVE_DIR/Detector.swift" \
  "$SCRIPT_DIR/RecoveryRules.swift" \
  "$SCRIPT_DIR/ConditionalRecoveryBench.swift" \
  -o "$BIN"

export LLVM_PROFILE_FILE=/dev/null
export NSUnbufferedIO=YES

"$BIN" --mode self-test --five-dir "$FIVE_DIR" --silero-model "$SILERO_MODEL"

if [[ "$BUILD_ONLY" -eq 1 ]]; then
  exit 0
fi

# Gate benchmarks (5 rotating passes each)
"$BIN" --mode gate --suite main --five-dir "$FIVE_DIR" --silero-model "$SILERO_MODEL" >"$OUT_DIR/main-gate.tmp"
mv "$OUT_DIR/main-gate.tmp" "$OUT_DIR/main-gate.csv"

"$BIN" --mode gate --suite stress --five-dir "$FIVE_DIR" --silero-model "$SILERO_MODEL" >"$OUT_DIR/stress-gate.tmp"
mv "$OUT_DIR/stress-gate.tmp" "$OUT_DIR/stress-gate.csv"

# Fresh ASR decodes for main and stress (both models)
for model in ultra v2; do
  folder="$MODEL_LIB/parakeet-ultra"
  if [[ "$model" == "v2" ]]; then folder="$MODEL_LIB/parakeet-tdt-0.6b-v2"; fi
  "$BIN" --mode decode --suite main --decode-scope all --five-dir "$FIVE_DIR" --silero-model "$SILERO_MODEL" --model "$model" --model-dir "$folder" >"$OUT_DIR/main-$model.tmp" 2>/dev/null
  mv "$OUT_DIR/main-$model.tmp" "$OUT_DIR/main-$model.csv"
  "$BIN" --mode decode --suite stress --decode-scope all --five-dir "$FIVE_DIR" --silero-model "$SILERO_MODEL" --model "$model" --model-dir "$folder" >"$OUT_DIR/stress-$model.tmp" 2>/dev/null
  mv "$OUT_DIR/stress-$model.tmp" "$OUT_DIR/stress-$model.csv"
done

if [[ "$SKIP_HOLDOUT" -eq 1 ]]; then
  exit 0
fi

# Holdout gate (5 rotating passes) + rejected-only decodes (both models)
"$BIN" --mode gate --suite holdout --five-dir "$FIVE_DIR" --silero-model "$SILERO_MODEL" >"$OUT_DIR/holdout-gate.tmp"
mv "$OUT_DIR/holdout-gate.tmp" "$OUT_DIR/holdout-gate.csv"

for model in ultra v2; do
  folder="$MODEL_LIB/parakeet-ultra"
  if [[ "$model" == "v2" ]]; then folder="$MODEL_LIB/parakeet-tdt-0.6b-v2"; fi
  "$BIN" --mode decode --suite holdout --decode-scope rejected-only --five-dir "$FIVE_DIR" --silero-model "$SILERO_MODEL" --model "$model" --model-dir "$folder" >"$OUT_DIR/holdout-$model.tmp" 2>/dev/null
  mv "$OUT_DIR/holdout-$model.tmp" "$OUT_DIR/holdout-$model.csv"
done
