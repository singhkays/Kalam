#!/bin/bash
# Preserve the first failure. Serial workers avoid memory pressure on hosted Macs.
set -euo pipefail
result="TestResults.xcresult"
if xcodebuild test -project app/Kalam.xcodeproj -scheme Kalam \
    -destination 'platform=macOS' -parallel-testing-enabled NO \
    -resultBundlePath "$result" CODE_SIGNING_ALLOWED=NO 2>&1 | xcbeautify; then
    exit 0
else
    statuses=("${PIPESTATUS[@]}")
fi
echo "::error::Xcode test pipeline failed (xcodebuild=${statuses[0]}, xcbeautify=${statuses[1]})"
# A failed build, lost worker, or formatter failure may have no failed cases.
# Emit counts and identifiers only. Do not upload raw logs or result bundles.
if [[ -d "$result" ]]; then
    xcrun xcresulttool get test-results summary --path "$result" | python3 -c '
import json, sys
result = json.load(sys.stdin)
print("Completed tests:", result.get("totalTestCount"), "Failed:", result.get("failedTests"))
for test in result.get("testFailures", []):
    print("Failed case:", test.get("testIdentifierString", test.get("testName")))
if not result.get("failedTests"):
    print("No failed cases recorded. Check compilation, test host, runner and formatter logs.")
' || echo "Test summary unavailable. Inspect the build log."
else
    echo "No result bundle produced. Inspect the build and runner logs."
fi
exit 1
