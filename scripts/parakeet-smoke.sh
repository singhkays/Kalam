#!/bin/bash
# Run the offline CoreML smoke suite with the committed synthetic fixture.
# Exit 0 when at least one case passed and none failed, 1 for failures,
# 2 when the build succeeded but no smoke case ran (e.g. missing models).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
cd "$ROOT" || exit 1
export TEST_RUNNER_KALAM_MODEL_LIBRARY="${KALAM_MODEL_LIBRARY:-$ROOT/Models}"

# Count completed cases only. A suite containing only skips also says "passed".
# Keep pipefail so a compiler, test host or formatter error wins over any pass.
xcodebuild test -project app/Kalam.xcodeproj -scheme Kalam \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO \
  -parallel-testing-enabled NO -only-testing:KalamTests/RealModelSmokeTests "$@" 2>&1 |
awk '
  /^Test [Cc]ase / && /[.\[]RealModelSmokeTests[ .]|^Test case .RealModelSmokeTests\./ {
    if (/\047 passed /) passed++
    if (/\047 failed /) failed++
    if (/\047 skipped /) skipped++
    print
    next
  }
  /TEST (FAILED|SUCCEEDED)|error:/ {print}
  END {
    printf "smoke results: passed=%d failed=%d skipped=%d\n", passed, failed, skipped
    if (failed) exit 1
    if (!passed) exit 2
  }
'
status=("${PIPESTATUS[@]}")
if (( status[0] != 0 || status[1] == 1 )); then
  echo "FAIL: xcodebuild=${status[0]} reporting=${status[1]}" >&2
  exit 1
fi
if (( status[1] == 2 )); then
  echo "NO SMOKE TESTS RAN: check models and fixture" >&2
  exit 2
fi
exit "${status[1]}"
