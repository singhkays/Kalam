#!/usr/bin/env bash
# Verify Kalam's hard security & privacy invariants:
#   1. No network APIs or Network framework imports in app/Kalam/ or KalamTextEngine
#   2. Sandbox + library validation + hardened runtime enabled; no network client entitlement
#   3. No print/NSLog or unredacted/sensitive logging in app/Kalam/
#
# Usage:
#   ./scripts/check-invariants.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

if ! command -v python3 &>/dev/null; then
  echo "error: python3 is required to run invariant checks" >&2
  exit 1
fi

REPO_ROOT="$REPO_ROOT" python3 - <<'PYEOF'
import os
import plistlib
import re
import sys
from pathlib import Path

repo_root = Path(os.environ["REPO_ROOT"])
errors: list[str] = []


def strip_swift_comments(source: str) -> str:
    """Replace Swift // and /* ... */ comments with spaces, preserving line numbers and strings."""
    out: list[str] = []
    i = 0
    n = len(source)
    block_depth = 0
    in_line_comment = False
    in_string = False
    multiline_string = False

    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""

        if in_line_comment:
            if ch == "\n":
                in_line_comment = False
                out.append("\n")
            else:
                out.append(" ")
            i += 1
            continue

        if block_depth > 0:
            if ch == "/" and nxt == "*":
                block_depth += 1
                out.append("  ")
                i += 2
                continue
            if ch == "*" and nxt == "/":
                block_depth -= 1
                out.append("  ")
                i += 2
                continue
            out.append("\n" if ch == "\n" else " ")
            i += 1
            continue

        if in_string:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(source[i + 1])
                i += 2
                continue
            if multiline_string:
                if source[i : i + 3] == '"""':
                    out.append('""')
                    i += 3
                    in_string = False
                    multiline_string = False
                    continue
            else:
                if ch == '"':
                    in_string = False
            i += 1
            continue

        if ch == "/" and nxt == "/":
            in_line_comment = True
            out.append("  ")
            i += 2
            continue

        if ch == "/" and nxt == "*":
            block_depth = 1
            out.append("  ")
            i += 2
            continue

        if source[i : i + 3] == '"""':
            in_string = True
            multiline_string = True
            out.append('"""')
            i += 3
            continue

        if ch == '"':
            in_string = True
            multiline_string = False
            out.append(ch)
            i += 1
            continue

        out.append(ch)
        i += 1

    return "".join(out)


def strip_swift_comments_and_strings(source: str) -> str:
    """Replace Swift comments and string literal bodies with spaces, preserving line numbers."""
    no_comments = strip_swift_comments(source)
    out: list[str] = []
    i = 0
    n = len(no_comments)
    in_string = False
    multiline_string = False
    interp_depth = 0

    while i < n:
        ch = no_comments[i]
        if in_string and interp_depth == 0:
            if ch == "\\" and i + 1 < n:
                if no_comments[i + 1] == "(":
                    out.append("  ")
                    interp_depth = 1
                    i += 2
                    continue
                out.append("\n" if no_comments[i + 1] == "\n" else "  ")
                i += 2
                continue
            if multiline_string and no_comments[i : i + 3] == '"""':
                out.append('""')
                i += 3
                in_string = False
                multiline_string = False
                continue
            if not multiline_string and ch == '"':
                out.append('"')
                in_string = False
                i += 1
                continue
            out.append("\n" if ch == "\n" else " ")
            i += 1
            continue

        if in_string and interp_depth > 0:
            if ch == "(":
                interp_depth += 1
            elif ch == ")":
                interp_depth -= 1
                if interp_depth == 0:
                    out.append(" ")
                    i += 1
                    continue
            out.append(ch)
            i += 1
            continue

        if no_comments[i : i + 3] == '"""':
            in_string = True
            multiline_string = True
            out.append('"""')
            i += 3
            continue
        if ch == '"':
            in_string = True
            multiline_string = False
            out.append('"')
            i += 1
            continue

        out.append(ch)
        i += 1

    return "".join(out)


def swift_files_under(rel_dir: str) -> list[Path]:
    base = repo_root / rel_dir
    if not base.exists():
        errors.append(f"Expected directory missing: {rel_dir}")
        return []
    return sorted(base.rglob("*.swift"))


# ---------------------------------------------------------------------------
# 1. No network code in app/Kalam/ or app/Packages/KalamTextEngine/Sources/
# ---------------------------------------------------------------------------
network_patterns = [
    ("URLSession", re.compile(r"\bURLSession\b")),
    ("URLConnection", re.compile(r"\bURLConnection\b")),
    ("NSURLSession", re.compile(r"\bNSURLSession\b")),
    ("NSURLConnection", re.compile(r"\bNSURLConnection\b")),
    ("CFNetwork", re.compile(r"\bCFNetwork\b")),
    ("Network framework import", re.compile(r"(?m)^[ \t]*import[ \t]+Network\b")),
    ("NWConnection/NWListener/NWBrowser", re.compile(r"\bNW(?:Connection|Listener|Browser|PathMonitor)\b")),
    ("CFSocket", re.compile(r"\bCFSocket\b")),
    ("BSD socket() call", re.compile(r"(?<![.\w])(?:Darwin\.)?socket\s*\(")),
]

swift_targets = swift_files_under("app/Kalam") + swift_files_under("app/Packages/KalamTextEngine/Sources")
for path in swift_targets:
    raw = path.read_text(encoding="utf-8")
    code_only = strip_swift_comments_and_strings(raw)
    rel = path.relative_to(repo_root)
    for label, pattern in network_patterns:
        for match in pattern.finditer(code_only):
            line_no = code_only.count("\n", 0, match.start()) + 1
            errors.append(f"[network] {rel}:{line_no}: forbidden {label} reference")

# ---------------------------------------------------------------------------
# 2. Entitlements & Hardened Runtime invariants
# ---------------------------------------------------------------------------
entitlements_path = repo_root / "app/Kalam/Kalam.entitlements"
if not entitlements_path.exists():
    errors.append("Missing entitlements file: app/Kalam/Kalam.entitlements")
else:
    with entitlements_path.open("rb") as f:
        ent = plistlib.load(f)

    if ent.get("com.apple.security.app-sandbox") is not True:
        errors.append("[entitlements] com.apple.security.app-sandbox must be true")

    if ent.get("com.apple.security.files.bookmarks.app-scope") is not True:
        errors.append("[entitlements] com.apple.security.files.bookmarks.app-scope must be true")

    if ent.get("com.apple.security.files.user-selected.read-only") is not True:
        errors.append("[entitlements] com.apple.security.files.user-selected.read-only must be true")

    if "com.apple.security.network.client" in ent:
        errors.append("[entitlements] com.apple.security.network.client must not be present")

    if "com.apple.security.network.server" in ent:
        errors.append("[entitlements] com.apple.security.network.server must not be present")

    if ent.get("com.apple.security.cs.disable-library-validation", False) is not False:
        errors.append("[entitlements] com.apple.security.cs.disable-library-validation must be false or absent")

    if ent.get("com.apple.security.cs.allow-unsigned-executable-memory", False) is not False:
        errors.append("[entitlements] com.apple.security.cs.allow-unsigned-executable-memory must be false or absent")

    if ent.get("com.apple.security.cs.allow-dyld-environment-variables", False) is not False:
        errors.append("[entitlements] com.apple.security.cs.allow-dyld-environment-variables must be false or absent")

pbxproj_path = repo_root / "app/Kalam.xcodeproj/project.pbxproj"
if not pbxproj_path.exists():
    errors.append("Missing Xcode project file: app/Kalam.xcodeproj/project.pbxproj")
else:
    pbx = pbxproj_path.read_text(encoding="utf-8")
    if not re.search(r"\bENABLE_HARDENED_RUNTIME\s*=\s*YES\s*;", pbx):
        errors.append("[pbxproj] ENABLE_HARDENED_RUNTIME = YES must be enabled")
    if re.search(r"\bENABLE_HARDENED_RUNTIME\s*=\s*NO\s*;", pbx):
        errors.append("[pbxproj] ENABLE_HARDENED_RUNTIME = NO is forbidden")
    if not re.search(r"\bENABLE_APP_SANDBOX\s*=\s*YES\s*;", pbx):
        errors.append("[pbxproj] ENABLE_APP_SANDBOX = YES must be enabled")
    if re.search(r"\bENABLE_APP_SANDBOX\s*=\s*NO\s*;", pbx):
        errors.append("[pbxproj] ENABLE_APP_SANDBOX = NO is forbidden")
    if not re.search(r"\bCODE_SIGN_ENTITLEMENTS\s*=\s*Kalam/Kalam\.entitlements\s*;", pbx):
        errors.append("[pbxproj] CODE_SIGN_ENTITLEMENTS must reference Kalam/Kalam.entitlements")

# ---------------------------------------------------------------------------
# 3. Logging privacy invariants in app/Kalam/
# ---------------------------------------------------------------------------
forbidden_print_re = re.compile(r"(?<![.\w])(print|debugPrint|NSLog)\s*\(")
os_log_public_re = re.compile(r"\bos_log\s*\([^)]*%\{public\}[@s]")

logger_call_re = re.compile(
    r"\b(?:(?:self|Self)\.)?(?:logger|indicatorDiag)\.(?:debug|info|notice|warning|error|critical|fault|log)\s*\("
)

sensitive_ident_re = re.compile(
    r"\b(?:transcript\w*|rawText|cleanedText|trimmedText|dictationText|spokenText|utterance|"
    r"clipboard\w*|pasteboard\w*|audioBuffer|pcm\w*|samples|audioData|deviceName|deviceUID|"
    r"micName|userInput|entry\.(?:trigger|replacement)|password|secret|token)\b"
)

safe_suffix_re = re.compile(
    r"(?:\.count|\.isEmpty|\.isVisible|\.alphaValue|\.rawValue|\.code|\.status|\.osStatus|"
    r"\.sampleRate|\.channelCount|\.tapBufferSizeFrames|\.snrDb|\.isCancelled|\.length|"
    r"\.displayName|\.logName|\.transportTag|\.nonZeroRatio|\.lengthRatio|"
    r"\.tokenContainment|\.trigramOverlap|\.showInDock|\.origin\.[xy]|"
    r"\.size\.(?:width|height)|\.itnEnabled|\.itnAvailable|\.itnChanged|\.itnSpansMasked|"
    r"\.replacements|\.gateRawFallback|\.grammarAttempted|\.grammarTimedOut|"
    r"\.grammarSkippedForLength)$",
    re.DOTALL,
)

# Metric/numeric identifier suffixes (e.g. totalMs, requiredSilentPolls, noiseFloorDb, totalEdits)
safe_metric_name_re = re.compile(
    r"^(?:[A-Za-z_][A-Za-z0-9_]*\.)*[a-z][A-Za-z0-9_]*"
    r"(?:Ms|Polls|Count|Pct|Db|Ratio|Seconds|Frames|Rate|Samples|Windows|Bytes|Length|Len|Status|Edits)$"
)

safe_var_name_re = re.compile(
    r"^(?:status|qStatus|bindStatus|applied|prebuilt|stopElapsed|callbacks|dropped|"
    r"consecutiveSilent|padWins|ringOn|glowOn|buckets|channels|sampleRate|hadSpare|"
    r"maxAmplitude|trimmedDur|originalDur|usedSpeculative|count)$"
)

safe_call_re = re.compile(
    r"^(?:Int|UInt|Int32|Int64|Double|Float|Bool)\s*\(|"
    r"^String\s*\(\s*format:|"
    r"^privacySafeErrorSummary\s*\(|"
    r"^PostRollDecision\.effectiveMaxMs\s*\("
)

# Existing structured non-sensitive diagnostic identifiers audited in origin/main.
# Scoped by (relative_path, expression) so new arbitrary public interpolations fail.
audited_public_diagnostics = {
    ("app/Kalam/OnboardingFlow.swift", "bundleID"),
    ("app/Kalam/KalamApp.swift", "version"),
    ("app/Kalam/DictationOverlayController.swift", "String(describing: canonical)"),
    ("app/Kalam/Services/DictationRuntime.swift", "line"),
    ("app/Kalam/Services/DictationRuntime.swift", "reason"),
    ("app/Kalam/Services/DictationRuntime.swift", "stalledTransport"),
    ("app/Kalam/Services/DictationRuntime.swift", "label"),
    ("app/Kalam/Services/DictationRuntime.swift", "sessionTimingExtras"),
    ("app/Kalam/Services/DictationRuntime.swift", 'captureAssessment.reason?.logName ?? "unknown"'),
    ("app/Kalam/Services/DictationRuntime.swift", "gateReason"),
    ("app/Kalam/Services/DictationRuntime.swift", "context"),
    ("app/Kalam/Services/DictationRuntime.swift", "before"),
    ("app/Kalam/Services/DictationRuntime.swift", "event"),
    ("app/Kalam/Services/DictationRuntime.swift", "self.lifecycle"),
    ("app/Kalam/Services/DictationRuntime.swift", "mode"),
    ("app/Kalam/Services/AudioRecorder.swift", "mode"),
    ("app/Kalam/Services/SystemAudioDucker.swift", "caveat"),
    ("app/Kalam/Services/PasteService.swift", "leg"),
    ("app/Kalam/Services/PasteService.swift", 'pid == nil ? "Cmd+V" : "PID-posted Cmd+V"'),
    ("app/Kalam/SettingsConfiguration.swift", "transportTag"),
    ("app/Kalam/SettingsConfiguration.swift", "summary"),
    ("app/Kalam/Services/WarmEnginePool.swift", "successVerb"),
    ("app/Kalam/Services/WarmEnginePool.swift", "context"),
    ("app/Kalam/Services/WarmEnginePool.swift", "reason"),
}


def extract_interpolations(call_text: str) -> list[str]:
    """Return raw Swift \\(...) interpolation bodies found inside string literals of a call."""
    interps: list[str] = []
    i = 0
    n = len(call_text)
    in_string = False
    multiline = False

    while i < n:
        ch = call_text[i]
        if not in_string:
            if call_text[i : i + 3] == '"""':
                in_string = True
                multiline = True
                i += 3
                continue
            if ch == '"':
                in_string = True
                multiline = False
                i += 1
                continue
            i += 1
            continue

        if ch == "\\" and i + 1 < n:
            if call_text[i + 1] == "(":
                start = i + 2
                depth = 1
                j = start
                nested_str = False
                while j < n and depth > 0:
                    c = call_text[j]
                    if c == "\\" and nested_str and j + 1 < n:
                        j += 2
                        continue
                    if c == '"':
                        nested_str = not nested_str
                    elif not nested_str:
                        if c == "(":
                            depth += 1
                        elif c == ")":
                            depth -= 1
                    j += 1
                interps.append(call_text[start : j - 1])
                i = j
                continue
            i += 2
            continue

        if multiline and call_text[i : i + 3] == '"""':
            in_string = False
            multiline = False
            i += 3
            continue
        if not multiline and ch == '"':
            in_string = False
            i += 1
            continue
        i += 1

    return interps


def split_top_level_comma(expr: str) -> tuple[str, str]:
    """Split 'value, privacy: .public' at top-level comma."""
    depth = 0
    in_str = False
    i = 0
    while i < len(expr):
        c = expr[i]
        if c == "\\" and in_str:
            i += 2
            continue
        if c == '"':
            in_str = not in_str
        elif not in_str:
            if c in "([{":
                depth += 1
            elif c in ")]}":
                depth -= 1
            elif c == "," and depth == 0:
                return expr[:i].strip(), expr[i + 1 :].strip()
        i += 1
    return expr.strip(), ""


def is_safe_public_expr(rel_path: str, expr: str) -> bool:
    if (rel_path, expr) in audited_public_diagnostics:
        return True
    if safe_var_name_re.match(expr):
        return True
    if safe_metric_name_re.match(expr):
        return True
    if safe_suffix_re.search(expr):
        return True
    if safe_call_re.match(expr):
        return True
    # Boolean nil checks (e.g., current != nil)
    if re.match(r"^[A-Za-z_][A-Za-z0-9_.]*\s*[!=]=\s*nil$", expr):
        return True
    # Integer conversion via optional map + integer fallback (e.g., qStatus.map { Int($0) } ?? -1)
    if re.match(r"^[A-Za-z_][A-Za-z0-9_.]*\.map\s*\{\s*Int\(\$0\)\s*\}\s*\?\?\s*-?\d+$", expr):
        return True
    # Ternary returning string literals
    if re.match(r'^[^?]+\?\s*"[^"]*"\s*:\s*"[^"]*"$', expr):
        return True
    if expr.startswith("String(describing:") and not sensitive_ident_re.search(expr):
        return True
    if "String(format:" in expr and not sensitive_ident_re.search(expr):
        return True
    if re.match(r"^(?:Int|Double|Float)\s*\(", expr) and not sensitive_ident_re.search(expr):
        return True
    return False


for path in swift_files_under("app/Kalam"):
    raw = path.read_text(encoding="utf-8")
    no_comments = strip_swift_comments(raw)
    code_only = strip_swift_comments_and_strings(raw)
    rel = str(path.relative_to(repo_root))

    for match in forbidden_print_re.finditer(code_only):
        line_no = code_only.count("\n", 0, match.start()) + 1
        errors.append(f"[logging] {rel}:{line_no}: forbidden {match.group(1)}() call in app/Kalam/")

    for match in os_log_public_re.finditer(no_comments):
        line_no = no_comments.count("\n", 0, match.start()) + 1
        errors.append(f"[logging] {rel}:{line_no}: unredacted %{{public}} string interpolation in os_log")

    for match in logger_call_re.finditer(no_comments):
        open_idx = match.end() - 1
        depth = 1
        j = open_idx + 1
        in_str = False
        while j < len(no_comments) and depth > 0:
            c = no_comments[j]
            if c == "\\" and in_str and j + 1 < len(no_comments):
                j += 2
                continue
            if c == '"':
                in_str = not in_str
            elif not in_str:
                if c == "(":
                    depth += 1
                elif c == ")":
                    depth -= 1
            j += 1
        call_text = no_comments[match.start() : j]
        line_no = no_comments.count("\n", 0, match.start()) + 1

        for raw_interp in extract_interpolations(call_text):
            val_expr, privacy_arg = split_top_level_comma(raw_interp)
            # Strip simple .count / .isEmpty / .length property chains before checking for sensitive identifiers
            stripped_count = re.sub(r"\b[A-Za-z_][A-Za-z0-9_.]*\.(?:count|isEmpty|length)\b", "", val_expr)
            if sensitive_ident_re.search(stripped_count):
                errors.append(
                    f"[logging] {rel}:{line_no}: potentially sensitive interpolation '\\({raw_interp})'"
                )
                continue

            if re.search(r"\bprivacy\s*:\s*\.public\b", privacy_arg):
                if not is_safe_public_expr(rel, val_expr):
                    errors.append(
                        f"[logging] {rel}:{line_no}: non-allowlisted 'privacy: .public' interpolation '\\({raw_interp})'"
                    )

if errors:
    print("❌ Invariant check failed:", file=sys.stderr)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    sys.exit(1)

print("✅ All security & privacy invariants passed:")
print(f"  - Network API scan: {len(swift_targets)} Swift files clean")
print("  - Entitlements & hardened runtime: sandbox=YES, hardened_runtime=YES, library_validation=YES, network_client=absent")
print("  - Logging privacy scan: app/Kalam/ clean")
PYEOF
