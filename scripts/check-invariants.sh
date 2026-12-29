#!/usr/bin/env bash
# Verify Kalam's hard security & privacy invariants:
#   1. No network or process-spawning APIs in app/Kalam/ (Swift & ObjC/C) or KalamTextEngine
#   2. Sandbox + library validation + hardened runtime enabled per app build config; no network entitlements
#   3. No print/NSLog/Logger in KalamTextEngine; no unredacted/sensitive logging in app/Kalam/
#
# Usage:
#   ./scripts/check-invariants.sh
#   REPO_ROOT=/path/to/repo ./scripts/check-invariants.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${REPO_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"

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


def _count_hashes(text: str, pos: int) -> int:
    end = pos
    n = len(text)
    while end < n and text[end] == "#":
        end += 1
    return end - pos


def _scan_swift(source: str, keep_strings: bool) -> str:
    """Strip Swift comments (and optionally string literal bodies), honoring raw delimiters and interpolations."""
    out: list[str] = []
    i = 0
    n = len(source)
    # Stack entries: ("code", paren_depth) | ("block_comment", depth) | ("string", multiline, hashes)
    # We always start in ("code", 0) and track nested interpolations inside strings.
    stack: list[tuple] = [("code", 0)]

    def emit(s: str) -> None:
        out.append(s)

    def emit_blank(s: str) -> None:
        for c in s:
            out.append("\n" if c == "\n" else " ")

    while i < n:
        mode = stack[-1]
        kind = mode[0]
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""

        if kind == "line_comment":
            if ch == "\n":
                stack.pop()
                emit("\n")
            else:
                emit(" ")
            i += 1
            continue

        if kind == "block_comment":
            depth = mode[1]
            if ch == "/" and nxt == "*":
                stack[-1] = ("block_comment", depth + 1)
                emit("  ")
                i += 2
                continue
            if ch == "*" and nxt == "/":
                if depth == 1:
                    stack.pop()
                else:
                    stack[-1] = ("block_comment", depth - 1)
                emit("  ")
                i += 2
                continue
            emit("\n" if ch == "\n" else " ")
            i += 1
            continue

        if kind == "string":
            _, multiline, hashes = mode
            # Escape sequence only when backslash is followed by exact raw delimiter hash count
            if ch == "\\" and i + 1 + hashes < n and source[i + 1 : i + 1 + hashes] == "#" * hashes:
                after = source[i + 1 + hashes]
                if after == "(":
                    seq = source[i : i + 2 + hashes]
                    emit(seq if keep_strings else " " * len(seq))
                    stack.append(("interp", 1))
                    i += 2 + hashes
                    continue
                seq = source[i : i + 2 + hashes]
                if keep_strings:
                    emit(seq)
                else:
                    emit_blank(seq)
                i += 2 + hashes
                continue

            if multiline:
                if source[i : i + 3] == '"""' and source[i + 3 : i + 3 + hashes] == "#" * hashes:
                    seq = source[i : i + 3 + hashes]
                    emit(seq if keep_strings else " " * len(seq))
                    stack.pop()
                    i += 3 + hashes
                    continue
            else:
                if ch == '"' and source[i + 1 : i + 1 + hashes] == "#" * hashes:
                    seq = source[i : i + 1 + hashes]
                    emit(seq if keep_strings else " " * len(seq))
                    stack.pop()
                    i += 1 + hashes
                    continue

            if keep_strings:
                emit(ch)
            else:
                emit("\n" if ch == "\n" else " ")
            i += 1
            continue

        # Code or string-interpolation mode
        if ch == "/" and nxt == "/":
            stack.append(("line_comment",))
            emit("  ")
            i += 2
            continue

        if ch == "/" and nxt == "*":
            stack.append(("block_comment", 1))
            emit("  ")
            i += 2
            continue

        if ch == "#":
            h = _count_hashes(source, i)
            if source[i + h : i + h + 3] == '"""':
                seq = source[i : i + h + 3]
                emit(seq if keep_strings else " " * len(seq))
                stack.append(("string", True, h))
                i += h + 3
                continue
            if i + h < n and source[i + h] == '"':
                seq = source[i : i + h + 1]
                emit(seq if keep_strings else " " * len(seq))
                stack.append(("string", False, h))
                i += h + 1
                continue

        if source[i : i + 3] == '"""':
            emit('"""' if keep_strings else "   ")
            stack.append(("string", True, 0))
            i += 3
            continue

        if ch == '"':
            emit('"' if keep_strings else " ")
            stack.append(("string", False, 0))
            i += 1
            continue

        if kind == "interp":
            paren_depth = mode[1]
            if ch == "(":
                stack[-1] = ("interp", paren_depth + 1)
                emit(ch)
                i += 1
                continue
            if ch == ")":
                if paren_depth == 1:
                    stack.pop()
                    emit(ch if keep_strings else " ")
                else:
                    stack[-1] = ("interp", paren_depth - 1)
                    emit(ch)
                i += 1
                continue

        emit(ch)
        i += 1

    return "".join(out)


def strip_swift_comments(source: str) -> str:
    """Replace Swift // and /* ... */ comments with spaces, preserving line numbers and strings."""
    return _scan_swift(source, keep_strings=True)


def strip_swift_comments_and_strings(source: str) -> str:
    """Replace Swift comments and string literal bodies with spaces, preserving line numbers."""
    return _scan_swift(source, keep_strings=False)


def strip_c_comments_and_strings(source: str) -> str:
    """Replace C/ObjC comments and string literals with spaces, preserving line numbers."""
    out: list[str] = []
    i = 0
    n = len(source)
    state = "code"
    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""
        if state == "line_comment":
            if ch == "\n":
                state = "code"
                out.append("\n")
            else:
                out.append(" ")
            i += 1
            continue
        if state == "block_comment":
            if ch == "*" and nxt == "/":
                state = "code"
                out.append("  ")
                i += 2
            else:
                out.append("\n" if ch == "\n" else " ")
                i += 1
            continue
        if state in ("dquote", "squote"):
            quote = '"' if state == "dquote" else "'"
            if ch == "\\" and i + 1 < n:
                out.append(" ")
                out.append("\n" if nxt == "\n" else " ")
                i += 2
                continue
            if ch == quote:
                state = "code"
                out.append(" ")
                i += 1
                continue
            out.append("\n" if ch == "\n" else " ")
            i += 1
            continue
        if ch == "/" and nxt == "/":
            state = "line_comment"
            out.append("  ")
            i += 2
            continue
        if ch == "/" and nxt == "*":
            state = "block_comment"
            out.append("  ")
            i += 2
            continue
        if ch == '"':
            state = "dquote"
            out.append(" ")
            i += 1
            continue
        if ch == "'":
            state = "squote"
            out.append(" ")
            i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def files_under(rel_dir: str, suffixes: tuple[str, ...]) -> list[Path]:
    base = repo_root / rel_dir
    if not base.exists():
        errors.append(f"Expected directory missing: {rel_dir}")
        return []
    return sorted(p for p in base.rglob("*") if p.is_file() and p.suffix in suffixes)


def swift_files_under(rel_dir: str) -> list[Path]:
    return files_under(rel_dir, (".swift",))


# ---------------------------------------------------------------------------
# 1. No network or process-spawning APIs in app/Kalam/ or KalamTextEngine
# ---------------------------------------------------------------------------
swift_network_patterns = [
    ("URLSession*", re.compile(r"\bURLSession\w*\b")),
    ("URLConnection*", re.compile(r"\bURLConnection\w*\b")),
    ("NSURLSession*", re.compile(r"\bNSURLSession\w*\b")),
    ("NSURLConnection*", re.compile(r"\bNSURLConnection\w*\b")),
    ("URLRequest", re.compile(r"\bURLRequest\b")),
    ("CFNetwork", re.compile(r"\bCFNetwork\b")),
    ("Network framework import", re.compile(r"(?m)^[ \t]*import[ \t]+Network\b")),
    ("WebKit framework import", re.compile(r"(?m)^[ \t]*import[ \t]+WebKit\b")),
    ("WKWebView", re.compile(r"\bWKWebView\b")),
    ("NWConnection/NWListener/NWBrowser/NWPathMonitor", re.compile(r"\bNW(?:Connection|Listener|Browser|PathMonitor)\b")),
    ("SCNetwork*", re.compile(r"\bSCNetwork\w*\b")),
    ("CFSocket", re.compile(r"\bCFSocket\b")),
    ("CFStream*", re.compile(r"\bCFStream\w*\b")),
    ("CFHost*", re.compile(r"\bCFHost\w*\b")),
    ("CFHTTP*", re.compile(r"\bCFHTTP\w*\b")),
    ("BSD socket() call", re.compile(r"(?<![.\w])(?:Darwin\.)?socket\s*\(")),
    ("BSD connect() call", re.compile(r"(?<!func )(?<![.\w])(?:Darwin\.)?connect\s*\(")),
    ("getaddrinfo() call", re.compile(r"(?<![.\w])(?:Darwin\.)?getaddrinfo\s*\(")),
    ("Process() call", re.compile(r"(?<![.\w])(?:Foundation\.)?Process\s*\(")),
    ("NSTask", re.compile(r"\bNSTask\b")),
    ("posix_spawn() call", re.compile(r"(?<![.\w])(?:Darwin\.)?posix_spawn\s*\(")),
]

objc_network_patterns = [
    ("NSURLSession*", re.compile(r"\bNSURLSession\w*\b")),
    ("NSURLConnection*", re.compile(r"\bNSURLConnection\w*\b")),
    ("CFNetwork", re.compile(r"\bCFNetwork\b")),
    ("WKWebView", re.compile(r"\bWKWebView\b")),
    ("SCNetwork*", re.compile(r"\bSCNetwork\w*\b")),
    ("CFSocket", re.compile(r"\bCFSocket\b")),
    ("CFStream*", re.compile(r"\bCFStream\w*\b")),
    ("CFHost*", re.compile(r"\bCFHost\w*\b")),
    ("CFHTTP*", re.compile(r"\bCFHTTP\w*\b")),
    ("NSTask", re.compile(r"\bNSTask\b")),
    ("posix_spawn() call", re.compile(r"(?<![.\w])posix_spawn\s*\(")),
    ("BSD socket() call", re.compile(r"(?<![.\w])socket\s*\(")),
    ("BSD connect() call", re.compile(r"(?<![.\w])connect\s*\(")),
    ("getaddrinfo() call", re.compile(r"(?<![.\w])getaddrinfo\s*\(")),
]

swift_targets = swift_files_under("app/Kalam") + swift_files_under("app/Packages/KalamTextEngine/Sources")
for path in swift_targets:
    raw = path.read_text(encoding="utf-8")
    code_only = strip_swift_comments_and_strings(raw)
    rel = path.relative_to(repo_root)
    for label, pattern in swift_network_patterns:
        for match in pattern.finditer(code_only):
            line_no = code_only.count("\n", 0, match.start()) + 1
            errors.append(f"[network] {rel}:{line_no}: forbidden {label} reference")

objc_targets = files_under("app/Kalam", (".m", ".mm", ".h", ".c"))
for path in objc_targets:
    raw = path.read_text(encoding="utf-8")
    code_only = strip_c_comments_and_strings(raw)
    rel = path.relative_to(repo_root)
    for label, pattern in objc_network_patterns:
        for match in pattern.finditer(code_only):
            line_no = code_only.count("\n", 0, match.start()) + 1
            errors.append(f"[network] {rel}:{line_no}: forbidden {label} reference")

# ---------------------------------------------------------------------------
# 2. Entitlements & Hardened Runtime invariants (per app build configuration)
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
    if re.search(r"\bENABLE_HARDENED_RUNTIME\s*=\s*NO\s*;", pbx):
        errors.append("[pbxproj] ENABLE_HARDENED_RUNTIME = NO is forbidden")
    if re.search(r"\bENABLE_APP_SANDBOX\s*=\s*NO\s*;", pbx):
        errors.append("[pbxproj] ENABLE_APP_SANDBOX = NO is forbidden")

    config_block_re = re.compile(
        r"^\t\t([0-9A-F]{24})(?:\s*/\*\s*([^*]+?)\s*\*/)?\s*=\s*\{\n(.*?)^\t\t\};",
        re.MULTILINE | re.DOTALL,
    )
    app_configs = []
    for match in config_block_re.finditer(pbx):
        config_id, config_label, body = match.group(1), match.group(2) or "", match.group(3)
        if not re.search(r"\bisa\s*=\s*XCBuildConfiguration\s*;", body):
            continue
        if re.search(r"\bCODE_SIGN_ENTITLEMENTS\s*=\s*Kalam/Kalam\.entitlements\s*;", body):
            app_configs.append((config_id, config_label, body))
            if not re.search(r"\bENABLE_HARDENED_RUNTIME\s*=\s*YES\s*;", body):
                errors.append(
                    f"[pbxproj] configuration {config_id} ({config_label}) missing ENABLE_HARDENED_RUNTIME = YES"
                )
            if not re.search(r"\bENABLE_APP_SANDBOX\s*=\s*YES\s*;", body):
                errors.append(
                    f"[pbxproj] configuration {config_id} ({config_label}) missing ENABLE_APP_SANDBOX = YES"
                )

    if len(app_configs) < 2:
        errors.append(
            f"[pbxproj] expected at least 2 app XCBuildConfiguration blocks with CODE_SIGN_ENTITLEMENTS = Kalam/Kalam.entitlements, found {len(app_configs)}"
        )

# ---------------------------------------------------------------------------
# 3. Logging privacy invariants in app/Kalam/ and KalamTextEngine
# ---------------------------------------------------------------------------
forbidden_print_re = re.compile(r"(?<![.\w])(print|debugPrint|NSLog)\s*\(")
stderr_write_re = re.compile(r"\bFileHandle\.standardError\.write\s*\(")
os_log_public_re = re.compile(r"\bos_log\s*\([^)]*%\{public\}[@s]")
engine_logger_re = re.compile(r"(?<![.\w])(?:print|debugPrint|NSLog|os_log|Logger)\s*\(")

logger_call_re = re.compile(
    r"(?:\b(?:(?:self|Self)\.)?(?:[A-Za-z0-9_]*[Ll]og(?:ger)?|[A-Za-z0-9_]*Diag)|\bLogger\s*\([^)]*\))"
    r"\.(?:debug|info|notice|warning|error|critical|fault|log)\s*\("
)

sensitive_ident_re = re.compile(
    r"\b(?:transcript\w*|rawText|cleanedText|trimmedText|dictationText|spokenText|utterance|"
    r"clipboard\w*|pasteboard\w*|audioBuffer|pcm\w*|samples|audioData|deviceName|deviceUID|"
    r"micName|userInput|entry\.(?:trigger|replacement)|password|secret|token|"
    r"text|finalText|windowTitle)\b"
)

safe_suffix_re = re.compile(
    r"(?:\.count|\.isEmpty|\.isVisible|\.alphaValue|\.rawValue|\.code|\.status|\.osStatus|"
    r"\.sampleRate|\.channelCount|\.tapBufferSizeFrames|\.snrDb|\.isCancelled|\.length|"
    r"\.logName|\.transportTag|\.nonZeroRatio|\.lengthRatio|"
    r"\.tokenContainment|\.trigramOverlap|\.showInDock|\.origin\.[xy]|"
    r"\.size\.(?:width|height)|\.itnEnabled|\.itnAvailable|\.itnChanged|\.itnSpansMasked|"
    r"\.replacements|\.gateRawFallback)$",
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

safe_numeric_format_re = re.compile(
    r'^String\s*\(\s*format:\s*"(?:[^"%]*%(?:\d+\$)?[+\-#0 ]*\d*(?:\.\d+)?[hlqLzjt]*[diuoxXfFeEgGaA])+[^"]*"\s*,'
)

safe_call_re = re.compile(
    r"^(?:Int|UInt|Int32|Int64|Double|Float|Bool)\s*\(|"
    r"^privacySafeErrorSummary\s*\(|"
    r"^PostRollDecision\.effectiveMaxMs\s*\("
)

# Existing structured non-sensitive diagnostic identifiers audited on main.
# Scoped by (relative_path, expression) so new arbitrary public interpolations fail.
audited_public_diagnostics = {
    ("app/Kalam/OnboardingFlow.swift", "bundleID"),
    ("app/Kalam/KalamApp.swift", "version"),
    ("app/Kalam/DictationOverlayController.swift", "String(describing: canonical)"),
    ("app/Kalam/Services/ASRService.swift", "version.displayName"),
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
    ("app/Kalam/Services/DictationRuntime.swift", 'post.gateMetrics.trigramOverlap.map { String(format: "%.2f", $0) } ?? "nil"'),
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
    """Return raw Swift interpolation bodies found inside string literals of a call (handles raw strings)."""
    interps: list[str] = []
    i = 0
    n = len(call_text)
    stack: list[tuple] = []

    while i < n:
        ch = call_text[i]
        if not stack:
            if ch == "#":
                h = _count_hashes(call_text, i)
                if call_text[i + h : i + h + 3] == '"""':
                    stack.append(("string", True, h))
                    i += h + 3
                    continue
                if i + h < n and call_text[i + h] == '"':
                    stack.append(("string", False, h))
                    i += h + 1
                    continue
            if call_text[i : i + 3] == '"""':
                stack.append(("string", True, 0))
                i += 3
                continue
            if ch == '"':
                stack.append(("string", False, 0))
                i += 1
                continue
            i += 1
            continue

        top = stack[-1]
        if top[0] == "string":
            _, multiline, hashes = top
            if ch == "\\" and i + 1 + hashes < n and call_text[i + 1 : i + 1 + hashes] == "#" * hashes:
                if call_text[i + 1 + hashes] == "(":
                    start = i + 2 + hashes
                    stack.append(("interp", 1, start))
                    i = start
                    continue
                i += 2 + hashes
                continue
            if multiline and call_text[i : i + 3] == '"""' and call_text[i + 3 : i + 3 + hashes] == "#" * hashes:
                stack.pop()
                i += 3 + hashes
                continue
            if not multiline and ch == '"' and call_text[i + 1 : i + 1 + hashes] == "#" * hashes:
                stack.pop()
                i += 1 + hashes
                continue
            i += 1
            continue

        # Inside interpolation body
        _, depth, start = top
        if ch == "#":
            h = _count_hashes(call_text, i)
            if call_text[i + h : i + h + 3] == '"""':
                stack.append(("string", True, h))
                i += h + 3
                continue
            if i + h < n and call_text[i + h] == '"':
                stack.append(("string", False, h))
                i += h + 1
                continue
        if call_text[i : i + 3] == '"""':
            stack.append(("string", True, 0))
            i += 3
            continue
        if ch == '"':
            stack.append(("string", False, 0))
            i += 1
            continue
        if ch == "(":
            stack[-1] = ("interp", depth + 1, start)
        elif ch == ")":
            if depth == 1:
                stack.pop()
                if len(stack) == 1:
                    interps.append(call_text[start:i])
            else:
                stack[-1] = ("interp", depth - 1, start)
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
    if safe_numeric_format_re.match(expr) and not sensitive_ident_re.search(expr):
        return True
    if re.match(r"^(?:Int|Double|Float)\s*\(", expr) and not sensitive_ident_re.search(expr):
        return True
    return False


for path in swift_files_under("app/Packages/KalamTextEngine/Sources"):
    raw = path.read_text(encoding="utf-8")
    code_only = strip_swift_comments_and_strings(raw)
    rel = str(path.relative_to(repo_root))
    for match in engine_logger_re.finditer(code_only):
        line_no = code_only.count("\n", 0, match.start()) + 1
        errors.append(f"[logging] {rel}:{line_no}: forbidden logging call in KalamTextEngine")
    for match in stderr_write_re.finditer(code_only):
        line_no = code_only.count("\n", 0, match.start()) + 1
        errors.append(f"[logging] {rel}:{line_no}: forbidden stderr write in KalamTextEngine")

for path in swift_files_under("app/Kalam"):
    raw = path.read_text(encoding="utf-8")
    no_comments = strip_swift_comments(raw)
    code_only = strip_swift_comments_and_strings(raw)
    rel = str(path.relative_to(repo_root))

    for match in forbidden_print_re.finditer(code_only):
        line_no = code_only.count("\n", 0, match.start()) + 1
        errors.append(f"[logging] {rel}:{line_no}: forbidden {match.group(1)}() call in app/Kalam/")

    for match in stderr_write_re.finditer(code_only):
        line_no = code_only.count("\n", 0, match.start()) + 1
        errors.append(f"[logging] {rel}:{line_no}: forbidden FileHandle.standardError.write() in app/Kalam/")

    for match in os_log_public_re.finditer(no_comments):
        line_no = no_comments.count("\n", 0, match.start()) + 1
        errors.append(f"[logging] {rel}:{line_no}: unredacted %{{public}} string interpolation in os_log")

    for match in logger_call_re.finditer(code_only):
        open_idx = match.end() - 1
        depth = 1
        j = open_idx + 1
        while j < len(code_only) and depth > 0:
            c = code_only[j]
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
print(f"  - Network/process API scan: {len(swift_targets)} Swift + {len(objc_targets)} ObjC/C files clean")
print(f"  - Entitlements & hardened runtime: sandbox=YES, hardened_runtime=YES ({len(app_configs)} app configs), library_validation=YES, network_client=absent")
print("  - Logging privacy scan: app/Kalam/ and KalamTextEngine clean")
PYEOF
