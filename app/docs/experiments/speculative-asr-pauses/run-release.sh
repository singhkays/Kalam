#!/bin/bash
set -euo pipefail

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    echo "Usage: bash $0 /path/to/Xcode/SourcePackages /path/to/Models [repeats]" >&2
    exit 2
fi

here=$(cd "$(dirname "$0")" && pwd -P)
app=$(cd "$here/../../.." && pwd -P)
packages=$(cd "$1" && pwd -P)
library=$(cd "$2" && pwd -P)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/kalam-speculation-pauses.XXXXXXXX")
echo "Replay output: $scratch"

mkdir -p "$scratch/app/KalamTests"
for entry in Kalam Kalam.xcodeproj Packages; do
    rsync -a --exclude xcuserdata --exclude .build "$app/$entry" "$scratch/app/"
done
cp "$here/SpeculativePauseReplayTests.swift" "$scratch/app/KalamTests/"
ditto "$packages" "$scratch/SourcePackages"
fluid="$scratch/SourcePackages/checkouts/FluidAudio/Sources/FluidAudio"
chmod u+w "$fluid/Shared/MLModel+Prediction.swift" \
    "$fluid/ASR/Parakeet/SlidingWindow/TDT/Decoder/TdtModelInference.swift"
python3 "$here/instrument.py" "$scratch/app" "$fluid"

# Enable testability and use the existing scheme's test-host name in the copy.
python3 - "$scratch/app/Kalam.xcodeproj/project.pbxproj" <<'PY'
from pathlib import Path
import re
import sys

project = Path(sys.argv[1])
source = project.read_text()
pattern = r'(/\* Release \*/ = \{[^}]+?PRODUCT_BUNDLE_IDENTIFIER = singhkays\.Kalam;\s*)PRODUCT_NAME = "\$\(TARGET_NAME\)";'
source, count = re.subn(pattern, r'\1PRODUCT_NAME = "$(TARGET_NAME)-test"; ENABLE_TESTABILITY = YES;', source)
if count != 1:
    raise SystemExit("Could not find Release test-host settings")
project.write_text(source)
PY

export TEST_RUNNER_KALAM_MODEL_LIBRARY="$library"
export TEST_RUNNER_KALAM_PCM_FIXTURE="$app/../fixtures/dictation_fixture.wav"
export TEST_RUNNER_KALAM_PAUSE_REPEATS="${3:-6}"
if ! xcodebuild test -configuration Release -enableCodeCoverage NO \
    -project "$scratch/app/Kalam.xcodeproj" -scheme Kalam -destination 'platform=macOS,arch=arm64' \
    -clonedSourcePackagesDirPath "$scratch/SourcePackages" -disableAutomaticPackageResolution \
    -derivedDataPath "$scratch/Build" CODE_SIGNING_ALLOWED=NO -parallel-testing-enabled NO \
    -resultBundlePath "$scratch/replay.xcresult" \
    -only-testing:KalamTests/SpeculativePauseReplayTests/testReplay > "$scratch/xcodebuild.log" 2>&1; then
    echo "Replay failed. See $scratch/xcodebuild.log" >&2
    exit 1
fi
xcrun xcresulttool export attachments --path "$scratch/replay.xcresult" --output-path "$scratch/attachments"
python3 - "$scratch" <<'PY'
import json
from pathlib import Path
import shutil
import sys

scratch = Path(sys.argv[1])
attachments = scratch / "attachments"
suites = json.loads((attachments / "manifest.json").read_text())
reports = [item for suite in suites for item in suite["attachments"]
           if item["suggestedHumanReadableName"].endswith(".csv")]
if len(reports) != 1:
    raise SystemExit("Expected one replay CSV attachment")
shutil.copyfile(attachments / reports[0]["exportedFileName"], scratch / "replay.csv")
PY
