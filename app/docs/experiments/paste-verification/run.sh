#!/bin/bash
set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 3 ]; then
    echo "Usage: $0 baseline-revision [shared|copy|appkit] [samples-per-fixture]" >&2
    exit 2
fi
baseline=$1
mode=${2:-shared}
samples=${3:-120}
case "$mode" in
    shared|copy|appkit) ;;
    *) echo "Unknown probe mode: $mode" >&2; exit 2 ;;
esac
if ! [[ "$samples" =~ ^[1-9][0-9]*$ ]]; then
    echo "Sample count must be a positive integer" >&2
    exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
app=$(cd "$here/../../.." && pwd)
out=$(mktemp -d "${TMPDIR:-/tmp}/kalam-paste-probe.XXXXXXXX")
echo "Probe outputs: $out"
git -C "$app" show "$baseline:app/Kalam/Services/PasteService.swift" > "$out/baseline.swift"
cat > "$out/DiagnosticFlags.swift" <<'SWIFT'
import Foundation

typealias SessionID = UUID

enum KalamDiagnosticFlags {
    static let verboseAudio = false
}
SWIFT

for arm in baseline candidate; do
    paste="$out/baseline.swift"
    if [ "$arm" = candidate ]; then
        paste="$app/Kalam/Services/PasteService.swift"
    fi
    xcrun swiftc -swift-version 6 -O -whole-module-optimization -module-cache-path "$out/cache" \
        "$paste" "$app/Kalam/Services/"{AppQuirks,PasteKeyboardLayout,SecureInput}.swift \
        "$app/Kalam/AccessibilityFocusResolver.swift" "$out/DiagnosticFlags.swift" "$here/Probe.swift" \
        -o "$out/$arm"
done

for run in baseline-1 candidate-1 candidate-2 baseline-2; do
    "$out/${run%-*}" "$mode" "$samples" > "$out/$run.csv"
    echo "$run"
    cat "$out/$run.csv"
done
