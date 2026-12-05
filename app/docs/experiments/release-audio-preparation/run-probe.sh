#!/bin/bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
app=$(cd "$here/../../.." && pwd)
baseline=${1:-e9d99e3}
out=$(mktemp -d "${TMPDIR:-/tmp}/kalam-release-audio.XXXXXXXX")
trap 'rm -rf "$out"' EXIT

for name in SilenceTrimmer PostRollDecision; do
    git -C "$app" show "$baseline:app/Kalam/Services/$name.swift" |
        sed -e 's/SilenceTrimmer/BaselineSilenceTrimmer/g' -e 's/PostRollDecision/BaselinePostRollDecision/g' \
        > "$out/Baseline$name.swift"
done
python3 - "$app" "$baseline" "$out" <<'PY'
from pathlib import Path
import re
import subprocess
import sys

app, baseline, out = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
relative = "Kalam/Services/AudioRecorder.swift"
current = (app / relative).read_text()
previous = subprocess.check_output(
    ["git", "-C", str(app), "show", f"{baseline}:app/{relative}"], text=True
)
pattern = r"    private static func countNonZeroSamples\(.*?\n    }"
wipe = re.search(r"extension Array where Element == Float \{.*?\n}", current, re.S).group()
parts = ["import Foundation", wipe]
for label, source in [("baselineCount", previous), ("currentCount", current)]:
    function = re.search(pattern, source, re.S).group()
    parts.append("@inline(never)\n" + function.replace("    private static func countNonZeroSamples", f"func {label}", 1))
(out / "RecorderHelpers.swift").write_text("\n\n".join(parts))
PY

CLANG_MODULE_CACHE_PATH="$out/cache" xcrun swiftc -swift-version 6 -target arm64-apple-macosx14.6 \
    -module-cache-path "$out/cache" -O -whole-module-optimization \
    "$app/Kalam/Services/SilenceTrimmer.swift" "$app/Kalam/Services/PostRollDecision.swift" \
    "$out/BaselineSilenceTrimmer.swift" "$out/BaselinePostRollDecision.swift" "$out/RecorderHelpers.swift" \
    "$here/Probe.swift" -o "$out/probe"
"$out/probe" "$app/../fixtures/dictation_fixture.wav"
