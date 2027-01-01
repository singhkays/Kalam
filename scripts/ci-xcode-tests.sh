#!/bin/bash
# Preserve the first failure. Serial workers avoid memory pressure on hosted Macs.
set -euo pipefail

# Never reuse or remove a prior run's bundles. Keep diagnostics private to
# this invocation, including when a selector check or the formatter fails.
results=$(mktemp -d "${TMPDIR:-/tmp}/kalam-tests.XXXXXXXX")
readonly results
trap 'rm -rf -- "$results"' EXIT
timing_result="$results/AudioTiming.xcresult"

run_tests() {
    local result="$1"
    shift
    if xcodebuild test -project app/Kalam.xcodeproj -scheme Kalam \
        -destination 'platform=macOS' -parallel-testing-enabled NO \
        -resultBundlePath "$result" CODE_SIGNING_ALLOWED=NO "$@" 2>&1 | xcbeautify; then
        return 0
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
    return 1
}

# Xcode can exit successfully when a selector is stale or a case skips.
require_exact_passes() {
    local result="$1"
    shift
    xcrun xcresulttool get test-results tests --path "$result" | python3 -c '
import json, sys

def cases(nodes):
    for node in nodes:
        if node.get("nodeType") == "Test Case":
            yield node["nodeIdentifier"], node["result"]
        yield from cases(node.get("children", []))

observed = sorted(cases(json.load(sys.stdin)["testNodes"]))
expected = sorted((name + "()", "Passed") for name in sys.argv[1:])
if observed != expected:
    sys.exit(f"Expected one pass per selected case. Observed {observed}")
' "$@"
}

# Give the wall-clock tests a clean host before any UI, model or audio fixtures.
# Derive both selections from one list so each case runs exactly once.
timing_cases=(
    PostRollEarlyExitIntegrationTests/testStalledBackupStopsAtRelativeCapAndKeepsOriginalWorkerEntry
    ResumedSpeechEarlyStopTests/testInsertedPauseWithLateTimerWakes
    ResumedSpeechEarlyStopTests/testPostKeyUpInsertedPauseExceedingHighSnrGateStopsEarlyWithinEffectiveMax
)
for name in "${timing_cases[@]}"; do
    timing+=("-only-testing:KalamTests/$name")
    remaining+=("-skip-testing:KalamTests/$name")
done

launch_case="LiveAppLaunchTests/testLaunchInstallsSettingsAction"
remaining+=("-skip-testing:KalamTests/$launch_case")

unset TEST_RUNNER_KALAM_AUDIO_TIMING TEST_RUNNER_KALAM_LIVE_APP
TEST_RUNNER_KALAM_AUDIO_TIMING=1 run_tests "$timing_result" "${timing[@]}"
require_exact_passes "$timing_result" "${timing_cases[@]}"

run_tests "$results/TestResults.xcresult" "${remaining[@]}"

# Start the actual menu and monitors only in the final, dedicated host.
launch_result="$results/LiveApp.xcresult"
TEST_RUNNER_KALAM_LIVE_APP=1 run_tests "$launch_result" "-only-testing:KalamTests/$launch_case"
require_exact_passes "$launch_result" "$launch_case"
