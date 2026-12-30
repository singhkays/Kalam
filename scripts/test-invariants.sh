#!/usr/bin/env bash
# Self-test for scripts/check-invariants.sh.
# Confirms raw-string parsing cannot blind network detection and expanded
# network, process, ObjC/C, logging, and pbxproj checks catch violations.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CHECKER="$SCRIPT_DIR/check-invariants.sh"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/kalam-invariants-selftest.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

make_base() {
  local dir="$1"
  rm -rf "$dir"
  mkdir -p "$dir/app/Kalam" "$dir/app/Kalam.xcodeproj" "$dir/app/Packages/KalamTextEngine/Sources/KalamTextEngine"
  cp "$REPO_ROOT/app/Kalam/Kalam.entitlements" "$dir/app/Kalam/Kalam.entitlements"
  cp "$REPO_ROOT/app/Kalam.xcodeproj/project.pbxproj" "$dir/app/Kalam.xcodeproj/project.pbxproj"
  cp "$REPO_ROOT/app/Packages/KalamTextEngine/Sources/KalamTextEngine/SentenceBoundaryRepair.swift" "$dir/app/Packages/KalamTextEngine/Sources/KalamTextEngine/SentenceBoundaryRepair.swift"
  cp "$REPO_ROOT/app/Packages/KalamTextEngine/Sources/KalamTextEngine/ASRFormatPolish.swift" "$dir/app/Packages/KalamTextEngine/Sources/KalamTextEngine/ASRFormatPolish.swift"
  cat > "$dir/app/Kalam/Good.swift" <<'SWIFT'
import Foundation
func ok(_ engine: AnyObject) {
    let _ = engine
}
func connectWrapper(engine: FakeEngine) {
    engine.connect("a", to: "b")
}
struct FakeEngine {
    func connect(_ a: String, to b: String) {}
}
SWIFT
}

expect_pass() {
  local name="$1"
  local dir="$2"
  if ! REPO_ROOT="$dir" "$CHECKER" >/dev/null 2>&1; then
    echo "FAIL [$name]: expected pass, got failure" >&2
    REPO_ROOT="$dir" "$CHECKER" >&2 || true
    exit 1
  fi
  echo "PASS [$name]"
}

expect_fail() {
  local name="$1"
  local dir="$2"
  local needle="$3"
  local out
  if out="$(REPO_ROOT="$dir" "$CHECKER" 2>&1)"; then
    echo "FAIL [$name]: expected failure containing '$needle', got pass" >&2
    exit 1
  fi
  if ! grep -Fq "$needle" <<<"$out"; then
    echo "FAIL [$name]: expected failure containing '$needle', got:" >&2
    printf '%s\n' "$out" >&2
    exit 1
  fi
  echo "PASS [$name]"
}

# 1. Real repo must pass.
expect_pass "real-repo" "$REPO_ROOT"

# 2. Synthetic base (includes engine.connect) must pass.
BASE="$TMP_ROOT/case"
make_base "$BASE"
expect_pass "clean-synthetic-with-engine-connect" "$BASE"

# 3. Raw-string blinding regression on SentenceBoundaryRepair.swift.
make_base "$BASE"
printf '\nlet _probe = URLSession.shared\n' >> "$BASE/app/Packages/KalamTextEngine/Sources/KalamTextEngine/SentenceBoundaryRepair.swift"
expect_fail "raw-string-sentence-boundary" "$BASE" "URLSession*"

# 4. Raw-string inversion regression on ASRFormatPolish.swift.
make_base "$BASE"
printf '\nlet _probe = URLSession.shared\n' >> "$BASE/app/Packages/KalamTextEngine/Sources/KalamTextEngine/ASRFormatPolish.swift"
expect_fail "raw-string-asr-format-polish" "$BASE" "URLSession*"

# 5. Blanket String(describing:) exemption removed.
make_base "$BASE"
cat > "$BASE/app/Kalam/BadLog.swift" <<'SWIFT'
import OSLog
let logger = Logger(subsystem: "x", category: "y")
func leak(post: (text: String, code: Int)) {
    logger.info("\(String(describing: post.text), privacy: .public)")
}
SWIFT
expect_fail "string-describing-leak" "$BASE" "sensitive interpolation"

# 6. Non-canonical logger name caught.
make_base "$BASE"
cat > "$BASE/app/Kalam/CustomLog.swift" <<'SWIFT'
import OSLog
let customLog = Logger(subsystem: "x", category: "y")
func leak(payload: String) {
    customLog.info("\(payload, privacy: .public)")
}
SWIFT
expect_fail "custom-logger-name" "$BASE" "non-allowlisted 'privacy: .public'"

# 7. Process() caught.
make_base "$BASE"
cat > "$BASE/app/Kalam/BadProc.swift" <<'SWIFT'
import Foundation
func spawn() {
    let p = Process()
    _ = p
}
SWIFT
expect_fail "process-spawn" "$BASE" "Process() call"

# 8. WKWebView caught.
make_base "$BASE"
cat > "$BASE/app/Kalam/BadWeb.swift" <<'SWIFT'
func makeWeb() -> WKWebView? { nil }
SWIFT
expect_fail "wkwebview" "$BASE" "WKWebView"

# 9. ObjC NSURLSession caught.
make_base "$BASE"
cat > "$BASE/app/Kalam/BadObjC.m" <<'OBJC'
void bad(void) {
    id s = [NSURLSession sharedSession];
    (void)s;
}
OBJC
expect_fail "objc-nsurlsession" "$BASE" "NSURLSession*"

# 10. Logging inside KalamTextEngine caught.
make_base "$BASE"
cat > "$BASE/app/Packages/KalamTextEngine/Sources/KalamTextEngine/BadPrint.swift" <<'SWIFT'
func noisy() { print("x") }
SWIFT
expect_fail "engine-print" "$BASE" "forbidden logging call in KalamTextEngine"

# 11. Missing ENABLE_HARDENED_RUNTIME in one app config caught.
make_base "$BASE"
python3 - "$BASE/app/Kalam.xcodeproj/project.pbxproj" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
text = p.read_text()
text = text.replace("\t\t\t\tENABLE_HARDENED_RUNTIME = YES;\n", "", 1)
p.write_text(text)
PY
expect_fail "pbxproj-per-config-hardened-runtime" "$BASE" "missing ENABLE_HARDENED_RUNTIME = YES"

echo "All check-invariants self-tests passed."
