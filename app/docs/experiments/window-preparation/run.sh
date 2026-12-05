#!/bin/bash
set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "Usage: $0 /absolute/path/to/Xcode/SourcePackages [legacy-revision]" >&2
    exit 2
fi

packages=$(cd "$1" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/kalam-window-replay.XXXXXXXX")
mkdir -p "$work/app/KalamTests"
if [ "$#" -eq 2 ]; then
    git -C "$repo" archive "$2" app/Kalam app/Kalam.xcodeproj app/Packages | tar -xf - -C "$work"
    legacy=true
else
    for entry in Kalam Kalam.xcodeproj Packages; do
        rsync -a --exclude xcuserdata --exclude .build "$repo/app/$entry" "$work/app/"
    done
    legacy=false
fi
sed "s/LEGACY_WINDOW_PREPARATION/$legacy/g" "$here/Replay.swift" > "$work/app/KalamTests/WindowPreparationReplayTests.swift"
ln -s "$repo/fixtures" "$work/fixtures"
ln -s "$(cd "${KALAM_MODEL_LIBRARY:-$repo/Models}" && pwd -P)" "$work/Models"

# Enable Release testability and the test host name only in this scratch project.
python3 - "$work/app/Kalam.xcodeproj/project.pbxproj" <<'PY'
from pathlib import Path
import re
import sys

project = Path(sys.argv[1])
pattern = r'(/\* Release \*/ = \{[^}]+?PRODUCT_BUNDLE_IDENTIFIER = singhkays\.Kalam;\s*)PRODUCT_NAME = "\$\(TARGET_NAME\)";'
text, count = re.subn(pattern, r'\1PRODUCT_NAME = "$(TARGET_NAME)-test"; ENABLE_TESTABILITY = YES;', project.read_text())
if count != 1:
    raise SystemExit("Could not find Release app test-host settings")
project.write_text(text)
PY

echo "Release replay results: $work"
if ! xcodebuild test -project "$work/app/Kalam.xcodeproj" -scheme Kalam -configuration Release \
    -destination 'platform=macOS,arch=arm64' -enableCodeCoverage NO -parallel-testing-enabled NO \
    -derivedDataPath "${KALAM_WINDOW_REPLAY_DERIVED_DATA:-$work/DerivedData}" \
    -clonedSourcePackagesDirPath "$packages" -disableAutomaticPackageResolution \
    CODE_SIGNING_ALLOWED=NO \
    -resultBundlePath "$work/replay.xcresult" -only-testing:KalamTests/WindowPreparationReplayTests \
    > "$work/xcodebuild.log" 2>&1; then
    echo "Replay failed. See $work/xcodebuild.log" >&2
    exit 1
fi
xcrun xcresulttool export attachments --path "$work/replay.xcresult" --output-path "$work/attachments"
python3 - "$work" <<'PY'
import json
from pathlib import Path
import shutil
import sys

work = Path(sys.argv[1])
export = work / "attachments"
manifest = json.loads((export / "manifest.json").read_text())
attachments = [item for suite in manifest for item in suite["attachments"]
               if item["suggestedHumanReadableName"].endswith(".csv")]
if len(attachments) != 1:
    raise SystemExit("Expected one replay CSV")
shutil.copyfile(export / attachments[0]["exportedFileName"], work / "window-preparation-replay.csv")
PY
