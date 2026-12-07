#!/bin/bash
set -euo pipefail

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    echo "Usage: $0 /path/to/local/SourcePackages /path/to/model/library [baseline-ref]" >&2
    exit 2
fi
packages=$(cd "$1" && pwd)
TEST_RUNNER_KALAM_AUDIO_MODEL_LIBRARY=$(cd "$2" && pwd -P)
export TEST_RUNNER_KALAM_AUDIO_MODEL_LIBRARY
baseline=${3:-e9d99e3}
here=$(cd "$(dirname "$0")" && pwd)
app=$(cd "$here/../../.." && pwd)
out=$(mktemp -d "${TMPDIR:-/tmp}/kalam-audio-replay.XXXXXXXX")
echo "Replay build logs and results: $out"

checkout="$out/checkout"
mkdir -p "$checkout/app/KalamTests"
git -C "$app/.." archive "$baseline" app/Kalam app/Kalam.xcodeproj app/Packages fixtures | tar -x -C "$checkout"
cp "$here/FixtureReplay.swift" "$checkout/app/KalamTests/"
python3 - "$checkout/app/Kalam.xcodeproj/project.pbxproj" <<'PY'
from pathlib import Path
import re
import sys

project = Path(sys.argv[1])
pattern = r'(/\* Release \*/ = \{[^}]+?PRODUCT_BUNDLE_IDENTIFIER = singhkays\.Kalam;\s*)PRODUCT_NAME = "\$\(TARGET_NAME\)";'
text, count = re.subn(
    pattern, r'\1PRODUCT_NAME = "$(TARGET_NAME)-test"; ENABLE_TESTABILITY = YES;', project.read_text()
)
if count != 1:
    raise SystemExit("Expected one Release app target")
project.write_text(text)
PY

for arm in before after; do
    if [ "$arm" = after ]; then
        rsync -ac --delete "$app/Kalam/" "$checkout/app/Kalam/"
        rsync -ac --delete "$app/Packages/" "$checkout/app/Packages/"
    fi
    if ! xcodebuild test -configuration Release -enableCodeCoverage NO \
        -project "$checkout/app/Kalam.xcodeproj" -scheme Kalam -destination 'platform=macOS,arch=arm64' \
        -derivedDataPath "$checkout/DerivedData" -clonedSourcePackagesDirPath "$packages" \
        -disableAutomaticPackageResolution -skipPackageUpdates -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO \
        -resultBundlePath "$out/$arm.xcresult" \
        -only-testing:KalamTests/ReleaseAudioFixtureReplay > "$out/$arm.log" 2>&1; then
        echo "Replay failed. See $out/$arm.log" >&2
        exit 1
    fi
    awk -v arm="$arm" '/^RELEASE_REPLAY / { print arm, $0; ++rows } END { if (rows != 4) exit 1 }' "$out/$arm.log"
done
