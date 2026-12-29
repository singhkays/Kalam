#!/bin/bash
set -euo pipefail
# Only synthetic callbacks and file reads. Never use the regular host launch path.
app=$(cd "$(dirname "$0")/../../.." && pwd)
fixtures=$(cd "${1:?Pass the prepared five-clip fixture directory}" && pwd)
cache=$(cd "${2:?Pass a populated Xcode SourcePackages directory}" && pwd)
for item in 1.wav 2.wav 3.wav 4.wav 5.wav refs.tsv parakeet-ultra; do
    test -e "$fixtures/$item"
done
test -d "$cache/checkouts/FluidAudio"
work=$(mktemp -d /private/tmp/kalam-offline.XXXXXX)
echo "Temporary test copy and metrics in $work"
cd "$work"
cp -R "$app/Kalam" "$app/KalamTests" "$app/Kalam.xcodeproj" "$app/Packages" .
# Keep dependency checkouts separate from Packages on case-insensitive volumes.
cp -R "$cache" SourcePackages
python3 - <<'PY'
from pathlib import Path
p = Path("Kalam/KalamApp.swift")
s = p.read_text()
marker = "        ASRService.enforceOfflineMode()\n"
if s.count(marker) != 1 or s.index(marker) > s.index("dictation.prepareForLaunch()"):
    raise SystemExit("Review host startup before running")
p.write_text(s.replace(marker, marker + "        return\n"))
PY
export TEST_RUNNER_KALAM_OFFLINE_READ="$fixtures"
tests=(
    -only-testing:KalamTests/ReleaseReplayRegressionTests/testOfflineFailoverEdges
    -only-testing:KalamTests/BackupMicrophoneTests
    -only-testing:KalamTests/AudioStartPolicyTests
    -only-testing:KalamTests/MicrophoneRouteTests
    -only-testing:KalamTests/CaptureDrainTests
    -only-testing:KalamTests/ReleaseReplayRegressionTests/testBackupKeepsPrimarySpeculationAndRejectsEqualLengthStaleDecode
    -only-testing:KalamTests/ReleaseReplayRegressionTests/testReplay_SilentPrimaryDeliversBackupThroughHealthGate
    -only-testing:KalamTests/ReleaseReplayRegressionTests/testReplay_EscapeCancellationDuringASRDiscardsResultAndAllowsNextSession
    -only-testing:KalamTests/ReleaseReplayRegressionTests/testReplay_RapidSessionsPreserveOlderASRForItsDestinationWhileNewerPastes
    -only-testing:KalamTests/ReleaseReplayRegressionTests/testReplay_NoisyRoomLowSnrExtendsAndPureNoiseNeverCallsASR
    -only-testing:KalamTests/AudioCaptureExchangeTests
    -only-testing:KalamTests/OfflineFailoverTests/testFaultsSelectCompleteBackup
    -only-testing:KalamTests/OfflineFailoverTests/testNoisePowerAndNoClipping
    -only-testing:KalamTests/AudioDeviceMonitorTests/testAliveListenerStaysOnTheRecordingDeviceAcrossDefaultSwitch
    -only-testing:KalamTests/AudioDeviceMonitorTests/testTopologyChangesDoNotRebuildAnOwnedGraph
    -only-testing:KalamTests/EscapeCancellationTests
    -only-testing:KalamTests/LiveSettingsBackingTests/testBehaviorTogglesRoundTrip
    -only-testing:KalamTests/OfflineFailoverTests/testSpeechGateWithCompetingVoices
    -only-testing:KalamTests/OfflineFailoverTests/testDelayedBackupSpeech
    -only-testing:KalamTests/AudioPrepareDecisionTests/testReusedGraphMustStillBeBoundToTheChosenInput
    -only-testing:KalamTests/AudioPrepareDecisionTests/testRebindingFromBluetoothToStereoUSBUsesHardwareRateAndChannels
    -only-testing:KalamTests/AudioPrepareDecisionTests/testReconfiguresWhenBoundDeviceOrFormatDriftsWithUnchangedPreferredID
)
xcodebuild test -project Kalam.xcodeproj -scheme Kalam -derivedDataPath "$work/dd" \
    -clonedSourcePackagesDirPath "$work/SourcePackages" -destination 'platform=macOS,arch=arm64' \
    -disableAutomaticPackageResolution -skipPackageUpdates -parallel-testing-enabled NO \
    CODE_SIGNING_ALLOWED=NO "${tests[@]}" >test.log 2>&1
grep -E 'Executed .*tests|TEST SUCCEEDED' test.log | tail -3
python3 - <<'PY'
from pathlib import Path
import csv
rows = [line.split(",")[1:] for line in Path("test.log").read_text().splitlines() if line.startswith("ONSET,")]
keys = {("silence", i, lag) for i in range(1, 6) for lag in (0, 160, 184, 220, 221)}
keys.update(("stall", i, 221) for i in range(1, 6))
if len(rows) != len(keys) or {(r[0], int(r[1]), int(r[2])) for r in rows} != keys:
    raise SystemExit("Incomplete onset run")
with open("onset.csv", "x") as f:
    writer = csv.writer(f, lineterminator="\n")
    writer.writerow("fault clip lagMs backup frames words edits first last selectionUs".split())
    writer.writerows(rows)
PY
