#!/bin/bash
set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "Usage: bash $0 /path/to/Xcode/SourcePackages [/path/to/Models]" >&2
    exit 2
fi

here=$(cd "$(dirname "$0")" && pwd -P)
app=$(cd "$here/../../.." && pwd -P)
packages=$(cd "$1" && pwd -P)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/kalam-long-form.XXXXXXXX")
echo "Replay output: $scratch"

mkdir -p "$scratch/app/KalamTests"
for entry in Kalam Kalam.xcodeproj Packages; do
    rsync -a --exclude xcuserdata --exclude .build "$app/$entry" "$scratch/app/"
done
cp "$here/LongFormReplayTests.swift" "$scratch/app/KalamTests/"
ditto "$packages" "$scratch/SourcePackages"

python3 - "$scratch/app" <<'PY'
from pathlib import Path
import re
import sys

app = Path(sys.argv[1])
project = app / "Kalam.xcodeproj/project.pbxproj"
source = project.read_text()
pattern = r'(/\* Release \*/ = \{[^}]+?PRODUCT_BUNDLE_IDENTIFIER = singhkays\.Kalam;\s*)PRODUCT_NAME = "\$\(TARGET_NAME\)";'
source, count = re.subn(pattern, r'\1PRODUCT_NAME = "$(TARGET_NAME)-test"; ENABLE_TESTABILITY = YES;', source)
if count != 1:
    raise SystemExit("Could not find Release test-host settings")
project.write_text(source.replace(
    "PRODUCT_BUNDLE_IDENTIFIER = singhkays.Kalam;",
    "PRODUCT_BUNDLE_IDENTIFIER = singhkays.Kalam-long-form-replay;",
))

# Keep the real app module while excluding AppDelegate startup and hotkeys.
main = app / "Kalam/KalamApp.swift"
source = main.read_text()
marker = "@main\nstruct KalamApp: App"
if source.count(marker) != 1:
    raise SystemExit("Could not find the Kalam app entry point")
main.write_text(source.replace(marker, "struct KalamApp: App") + """

@main
struct LongFormReplayHost: App {
    var body: some Scene {
        Settings { EmptyView() }
    }
}
""")
PY

export TEST_RUNNER_KALAM_LONG_FORM_FIXTURE="$app/../fixtures/dictation_fixture.wav"
export TEST_RUNNER_KALAM_LONG_FORM_FORCE_BASELINE="${KALAM_LONG_FORM_FORCE_BASELINE:-0}"
unset TEST_RUNNER_KALAM_LONG_FORM_MODELS
if [ "$#" -eq 2 ]; then
    TEST_RUNNER_KALAM_LONG_FORM_MODELS=$(cd "$2" && pwd -P)
    export TEST_RUNNER_KALAM_LONG_FORM_MODELS
fi
if ! xcodebuild test -configuration Release -enableCodeCoverage NO -jobs 2 \
    -project "$scratch/app/Kalam.xcodeproj" -scheme Kalam -destination 'platform=macOS,arch=arm64' \
    -clonedSourcePackagesDirPath "$scratch/SourcePackages" -disableAutomaticPackageResolution -skipPackageUpdates \
    -derivedDataPath "$scratch/Build" CODE_SIGNING_ALLOWED=NO -parallel-testing-enabled NO \
    -resultBundlePath "$scratch/replay.xcresult" \
    -only-testing:KalamTests/LongFormReplayTests > "$scratch/xcodebuild.log" 2>&1; then
    echo "Replay failed. See $scratch/xcodebuild.log" >&2
    exit 1
fi
xcrun xcresulttool export attachments --path "$scratch/replay.xcresult" --output-path "$scratch/attachments"
python3 - "$scratch" "$#" <<'PY'
import json
from pathlib import Path
import shutil
import sys

scratch = Path(sys.argv[1])
attachments = scratch / "attachments"
expected = {"schedule"}
if sys.argv[2] == "2":
    expected.add("recognition")
exported = set()
for suite in json.loads((attachments / "manifest.json").read_text()):
    for item in suite["attachments"]:
        name = item["suggestedHumanReadableName"]
        stem = name.removesuffix(".csv").split("_", 1)[0]
        if name.endswith(".csv") and stem in expected:
            if stem in exported:
                raise SystemExit(f"Duplicate {stem} report")
            shutil.copyfile(attachments / item["exportedFileName"], scratch / f"{stem}.csv")
            exported.add(stem)
if exported != expected:
    raise SystemExit(f"Missing replay reports: {', '.join(sorted(expected - exported))}")
PY
