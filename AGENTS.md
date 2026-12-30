# AGENTS.md

## Project Overview

Kalam is a privacy-first macOS menu bar dictation app (Swift 6, deployment target macOS 14.6, AppKit + SwiftUI). Global hotkeys start capture. The app recognizes speech locally with Parakeet or Cohere Nano, processes text on device, and delivers it through eligible AX insertion, Unicode events or a guarded clipboard transaction. **All processing is on-device; the app has NO network entitlement by design.** The repo also contains a Vite/React landing page (`landing-page/`, deployed to singhkays.github.io/kalam) and project docs in `app/docs/`.

## Before repeating a recognition, latency or cleanup experiment

Read the [dictation experiment decisions](app/docs/experiments/dictation-decisions.md). For a rejected or parked approach, identify new evidence, a different mechanism or a missed assumption and explain which result could change the decision before rerunning it. If nothing material has changed, cite the existing result. Challenge conclusions when warranted and append the outcome, including negative results.

## Hard invariants — do not regress

- **No network code.** The sandbox deliberately omits `com.apple.security.network.client`. Any `URLSession`, socket, or network call in the app is a regression — flag it in review.
- **Never log transcript or audio content.** Logs may contain only counts/timings with `privacy: .public`. Policy: `app/docs/SECURITY.md`.
- **Sandbox + hardened runtime + library validation stay enabled** (`app/Kalam/Kalam.entitlements`).
- **Deterministic cleanup/dictionary logic lives in `app/Packages/KalamTextEngine/`** (SwiftPM package, headless-testable via Swift Testing). Keep new pure-text logic there with tests.
- **Audio buffers are `secureZero()`'d after use** (`app/Kalam/Services/AudioRecorder.swift`).
- **Clipboard-restore guard semantics stay intact**: restore the user's clipboard only if pasteboard changeCount is unchanged AND content equals what Kalam wrote.

## Repo layout

| Path | What it is |
|---|---|
| `app/` | Xcode project (`Kalam.xcodeproj`) + app source (`Kalam/`) + Xcode tests (`KalamTests/`) |
| `app/Packages/KalamTextEngine/` | SwiftPM package: deterministic cleanup engine + dictionary compiler (`Sources/`) + Swift Testing suite (`Tests/`) |
| `app/docs/` | `DEVELOPER_GUIDE.md` (architecture/runtime flow — source of truth), `SECURITY.md`, `CODEBASE_MAP.md` (agent-facing file map + offline HTML mock-up index) |
| `app/docs/plans/` | Local gitignored offline HTML design mock-ups (`kalam-compass-1.7/kalam-compass-v1.7.html`, `spec/kalam-compass-engine-installed-ux.html`, `kalam-onboarding-v3.2/`) — synced to **Kalam 1.2 (build 1) · `cc53300` (PR #74)** |
| `landing-page/` | Vite/React marketing site |
| `scripts/` | `test-engine.sh` — headless engine tests (single entry point since stale duplicate test script removal). |
| `.github/workflows/` | `release.yml` (tag → build, test, DMG, GitHub release), `deploy-kalam-landing.yml` |
| `build.sh` | DMG packaging script (used by CI) |

## App architecture map (`app/Kalam/`)

| File | Responsibility |
|---|---|
| `KalamApp.swift` | App entry point, windows, system notifications and shortcut forwarding. Installs Escape monitors at launch. `DictationRuntime` decides which sessions can be cancelled. |
| `DictationOverlayController.swift` | Dictation overlay orchestration (AppKit window ownership, placement, fades, auto-hide, AX focus hints, telemetry) + `OverlayAction`. Content is SwiftUI, not AppKit (see the `Indicator*` files). |
| `IndicatorSurfaces.swift`, `IndicatorTokens.swift`, `IndicatorWaveformView.swift` | Indicator presentation: SwiftUI surfaces (`IndicatorDeckSurface`/`IndicatorPillSurface`/`IndicatorCapsuleRootView`, ring/shimmer/glyph), design tokens, waveform view. The AppKit content layer was deleted at the SwiftUI cutover (`556d70a`). |
| `IndicatorStateModel.swift`, `IndicatorStyle.swift` | Pure indicator model: the 5 canonical states + fallback law, and the persisted style enum (`machined`/`whisper`). The at-the-caret chip was rejected and removed 2026-09-12. |
| `IndicatorWaveformMath.swift` | Framework-free waveform/level math (envelope, adaptive dB ceiling, 3-bar glyph levels) so the meter stays headless-testable. Do not retune constants here without updating the tests. |
| `IndicatorPresentationState.swift` | The single published state the controller pushes once per transition; the indicator's only state source. |
| `Services/AudioCaptureCoordinator.swift` | Tracks which session owns microphone start and drain, plus pending device refreshes. |
| `Services/DictationHandoffs.swift` | Carries immutable snapshots across capture, transcription and delivery. |
| `Services/HeldTranscriptVault.swift` | Owns held text, retry identity, inactivity expiry and revocation on lock or sleep. |
| `Services/CaptureBackend.swift` | Represents the active recorder backend. |
| `Services/AudioCapturePolicy.swift` | Checks format compatibility and capture startup decisions. |
| `Services/CapturedPCM.swift` | Transfers samples out of the completed stop task so the consumer can wipe them. |
| `Services/ASRModelRegistry.swift` | Tracks the selected backend, load generation and pending recording handle. |
| `Services/ASRInferenceGate.swift` | Serializes inference on an ASR service, including warm-up. |
| `Services/ClipboardTransaction.swift` | Restores the clipboard only while the change count and content still match. |
| `Services/AXBoundary.swift` | Applies Accessibility timeouts and compares edits against the original selection. |
| `Services/AudioRecorder.swift` | `AudioRecorder` (AVAudioEngine + 16 kHz mono resample, tap callback, secureZero'd buffers) + `AudioRecorderError` + `Array<Float>.secureZero()`. |
| `Services/SilenceTrimmer.swift` | `SilenceTrimmer` — energy-based endpointer with hysteresis + `normalizePeak`. |
| `Services/SystemAudioDucker.swift` | `SystemAudioDucker` — Mute confirmed speakers and restore only an unchanged output. |
| `Services/HotkeyListener.swift` | `HotkeyListener` — HotKey package + modifier-only (side-key) monitoring, PTT callbacks. |
| `Services/PTTStateMachine.swift` | `PTTStateMachine` — pure hold/toggle/doubleTap/holdOrToggle decision logic emitting events (PTT state machine test coverage); `AppDelegate` applies them. |
| `AccessibilityHelper.swift` | `AccessibilityHelper` — AX trust check/prompt + explainer. |
| `AppRelauncher.swift` | `AppRelauncher` — relaunch via `NSWorkspace.openApplication` + orderly `NSApp.terminate` gated on launch success (relaunch lifecycle rework). |
| `AppMetadata.swift` | `KalamExternalLinks` (used by Settings UI and AppDelegate). |
| `Settings/SettingsWindow.swift` | Settings window hosting: `SettingsRoot` (map/dive `NavigationStack`) in a borderless window owned by AppDelegate. The key window handles layout-aware Cmd+W in `performKeyEquivalent`. Per-dive panes live in `Kalam/Settings/Panes/`. |
| `OnboardingFlow.swift` | 4-step setup (Microphone, Accessibility, Model, Hotkey) + `OnboardingFlowController`. |
| `ModelsConfiguration.swift` | Model version metadata, security-scoped bookmark (UserDefaults `models.modelLibraryBookmark`), availability checks. |
| `ModelSetupSupport.swift`, `ModelAcquisitionPanel.swift` | Model folder picker + **copy-paste-only** `hf download` command (the app never executes shell commands). |
| `CustomDictionaryManager.swift` | `@MainActor`; `~/Library/Application Support/Kalam/user_dictionary.json`; debounced save; compiles rules via `ReplacementCompiler`. |
| `PTTHotkeyConfiguration.swift` | Activation modes + key combinations + persistence. |
| `SettingsConfiguration.swift` | General + microphone config; UserDefaults keys. |
| `Packages/KalamTextEngine` | Deterministic cleanup engine, Hex `CleanupTaggerV3` decoder/hybrid pipeline, dictionary compiler, ITN span protector, validation gate; headless-testable. |
| `NemoTextProcessing.swift` | ITN bridge to `NemoTextProcessing.xcframework` (optional at runtime). |
| `Services/ASRService.swift` | **Actor** — FluidAudio integration, model warmup. |
| `Services/PasteService.swift` | `@MainActor` — Eligible native AX insertion → CGEvent Unicode → Cmd+V with guarded clipboard restoration. |
| `AccessibilityFocusResolver.swift` | AX focused-element resolution for paste targeting and overlay placement. |
| `RuntimeCapabilities.swift` | Sandbox/entitlement introspection. |
| `Settings/SettingsTokens.swift`, `Settings/Controls/` | Shared presentation tokens and controls. |
| `Services/DictationRuntime.swift` | Session ownership, capture, transcription and delivery orchestration. |
| `CarbonHotkeyRegistrar.swift`, `HotkeyRegistrationController.swift` | Global shortcut registration, rollback and persistence. |
| `ModelIntegrityVerifier.swift`, `HexCleanupService.swift` | Local ASR trust, verified Hex assets and on-device cleanup. |
| `LanguageAllowlist`, `ScreenVocabularyMatcher`, `ValidationGate` | Ultra language constraints, screen term matching and cleanup validation. |

## Pipeline order — do not reorder without updating `app/docs/DEVELOPER_GUIDE.md`

```
ASR → optional deterministic or verified Hex cleanup → optional ITN → screen vocabulary with explicit dictionary triggers protected → dictionary replacements → caret formatting and delivery
```

## Concurrency posture (Swift 6 language mode)

- `ASRService` = actor (all mutable ASR state actor-isolated).
- `PasteService` = `@MainActor`.
- `AppDelegate` = `@MainActor`; transcription runs as an actor-inherited `Task` (no `Task.detached`).
- New background work: go behind an actor boundary, or capture only immutable `Sendable` values.

## Build & test (verified)

| Command | When | Notes |
|---|---|---|
| `./scripts/test-engine.sh` | Engine package tests (headless, no Xcode) | From repo root; needs brew Swift (`/opt/homebrew/opt/swift/bin/swift`); Swift Testing |
| `cd app && xcodebuild test -project Kalam.xcodeproj -scheme Kalam -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO` | Full suite (Xcode) | Covers ITN/onboarding/integration; requires Xcode |
| `./build.sh` (or CI) | DMG build | arm64, ad-hoc signing when `SIGNING_IDENTITY` unset |
| `cd landing-page && npm ci && npm run build` | Landing page | |

## Common tasks

- **Add a cleanup rule** → engine package: `app/Packages/KalamTextEngine/Sources/KalamTextEngine/TextCleanupEngine.swift` + an `@Test` in `Tests/KalamTextEngineTests/` + run `./scripts/test-engine.sh`.
- **Add a dictionary feature** → `DictionaryEntry.swift` / `ReplacementCompiler.swift` + tests.
- **Change paste behavior** → `Services/PasteService.swift`; respect the clipboard guard; test the failure path (clipboard restore on failed paste).
- **Add Settings UI** → one dive pane per destination in `Kalam/Settings/Panes/` (shared controls in `Kalam/Settings/Controls/`); state flows through `SettingsModel` over the `SettingsBacking` protocol, never direct store access. Use `SettingsTokens.swift` and shared controls; label icon-only buttons (accessibility labels for icon-only buttons). Offline HTML mock-ups live in `app/docs/plans/kalam-compass-1.7/` (indexed with build/commit correspondence in `app/docs/CODEBASE_MAP.md`; Engine post-install Option A is synced to **Kalam 1.2 build 1 · `cc53300` / PR #74**).
- **Fix a concurrency / timing bug, or write a regression test for one** → read `app/docs/dev-design/2026-10-03-investigation-discipline.md` FIRST. Non-negotiable core rule: **a test that passes on the broken code is worthless — revert the fix and watch it fail before you trust it.** Also covers: force the condition deterministically instead of by thread timing; know which lock each call takes or your test deadlocks (`sample` the hung pid); and when a "fix" would contradict an adjacent code comment, the comment is evidence about intent — simulate both variants before editing.

## Shared-mount git workflow (IMPORTANT)

This repo lives on a shared VirtIOFS mount; **other agent sessions may commit/edit concurrently**. Follow `concurrent-session-git-workflow`:

- Before `git add`/`commit`: run `git status` + `git diff --stat`; **re-read files you're about to overwrite** (a sibling may have changed them since your last read).
- `error: fsmonitor_ipc__send_query: unspecified error on '.git/fsmonitor--daemon.ipc'` is **cosmetic** on this mount (exit code stays 0; commits land normally). Do not abort or report git broken because of it.
- `.git/index.lock` present? `rm -f .git/index.lock`, then re-check `git status` before retrying.
- Never run two subagents against the same file simultaneously.
- Prefer `git worktree add -b feat/<name> <dir>` for isolated small changes.
- Prove a commit landed with `git show <hash> -- <file>`, not an echoed hash.
- Never use `patch` to edit shell scripts (backslash corruption) — rewrite the whole file and `bash -n` it.
- Don't trust subagent self-reports: verify with `git status`/`git diff`.

## Gotchas

- `app/.grok/` and `app/.hermes/` are local session artifacts — never commit them (gitignore gap tracked as session-artifact gitignore gap).
- `.build/`, `xcuserdata/`, `DerivedData/` are gitignored.
- The `hf download` command shown in the Models UI is **copy-paste only** — the app never executes it.
- Models are user-provisioned; Parakeet and Cohere Nano use local trust on first import with metadata checks and on-demand hashing. Hex uses pinned hashes (documented in `SECURITY.md`).
- `app/docs/DEVELOPER_GUIDE.md` is the architecture source of truth — keep it in sync when the pipeline or configuration changes.
- When manually signing or re-signing any sandboxed local test `.app` (`codesign --entitlements` or `signing-check/sign.sh`), always ensure the entitlements plist includes `com.apple.security.files.user-selected.read-only = true` alongside `com.apple.security.files.bookmarks.app-scope = true`, and verify both in `codesign -d --entitlements -` before launching (missing `user-selected.read-only` silently breaks `NSOpenPanel` / "Choose Folder…" in onboarding and Settings).
