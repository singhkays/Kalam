# Kalam Codebase Map

Agent-facing map of what lives where and why. `DEVELOPER_GUIDE.md` is the
runtime/architecture source of truth; this file is the navigation layer over it.

Line counts are approximate as of 2026-10-11. Re-grep before trusting any line
number; symbols are verified against the working tree.

## The one-sentence version

Global hotkey → record 16 kHz mono audio → on-device Parakeet ASR (FluidAudio)
→ deterministic cleanup → optional ITN → custom dictionary → paste into the
frontmost app. Everything local; the sandbox has no network-client entitlement.

## Repo top level

| Path | What it is |
|---|---|
| `app/` | Xcode project + app source + tests |
| `app/Kalam/` | App target source (see file map below) |
| `app/Kalam/Services/` | Long-lived components extracted from the old god-file (god-file extraction onward) |
| `app/Kalam/Settings/` | The entire settings UI |
| `app/Packages/KalamTextEngine/` | SwiftPM package: deterministic text logic + headless tests |
| `app/KalamTests/` | Xcode test target (folder-synced; needs Xcode) |
| `app/docs/` | `DEVELOPER_GUIDE.md` (architecture/runtime source of truth), `SECURITY.md`, this map |
| `landing-page/` | Vite/MUI React marketing site (deploys to singhkays.github.io/kalam) |
| `scripts/` | `test-engine.sh` (headless engine tests), `parakeet-smoke.sh` (real-model ASR), `weight-probe-v131.swift` (font probe) |
| `build.sh` | DMG packaging (used by CI release.yml) |
| `.github/workflows/` | `release.yml` (tag → build/test/DMG/release), `deploy-kalam-landing.yml` |

## Request lifecycle (dictation)

```
HotkeyListener ──► AppDelegate ──► DictationRuntime (PTTStateMachine)
                                            │
                              bounded start / independent capture drain
                                            │
        AudioRecorder (AVAudioEngine tap)   │
          └► AudioCaptureExchange  ◄────────┘   render thread never blocks (render-thread audio lock fix)
            publish() try-lock, drop+count on contention
                                            │
                     stop: SilenceTrimmer → SpeechQualityGuard (reject noise)
                                            │
                     ASRService.transcribe(samples)      [actor, includes Ultra recovery]
                                            │
                     Filter Ultra text before holding it for session recovery
                                            │
                     TranscriptPostProcessor.process     [Sendable, off-main] (off-main post-processing)
                       ├─ LanguageAllowlist.filter       [Ultra, before either cleanup path]
                       ├─ TextCleanupEngine.clean        [KalamTextEngine]
                       ├─ ITN via NemoTextProcessing + ITNSpanProtector (ITN span protection)
                       │    ITN answers to cleanup master switch (cleanup master toggle gating ITN);
                       │    dictionary stays independent of it
                       └─ ReplacementCompiler.compile(entries).apply
                                            │
                     PasteService.paste / paste(into:)   [@MainActor]
                       CGEvent unicode → Cmd+V (guarded clipboard restore) → AX insert
                       PasteRouting.target decides frontmost vs captured element (record-time paste target capture)
                                            │
                     DictationOverlayController (status, held-transcript actions)
```

Supporting cast:

- `AudioDeviceMonitor` — CoreAudio topology + wake listeners; re-prepares the
  engine graph after sleep/dock events (microphone recovery after sleep or device change).
- `SystemAudioDucker` — manual CoreAudio volume ducking while recording,
  runtime-verified under sandbox.
- `DictationRuntime` — keeps start, capture, recognition, and delivery bound to
  the same session even when an older drain or recognizer is still finishing.

## app/Kalam — file-by-file

### Orchestration core

| File | ~LOC | Responsibility |
|---|---|---|
| `KalamApp.swift` | 695 | App entry point and AppDelegate. Registers system events and hosts the menu bar, Settings, and onboarding. |
| `Services/DictationRuntime.swift` | 2150 | Main-actor dictation orchestration. Owns session payloads, start and release, finalization, held-transcript recovery, and held-text lifetime/disposal observers. |
| `Services/HeldTranscriptMenuSection.swift` | 58 | `@MainActor`. Status-bar menu items (`Paste Held Transcript` / `Discard Held Transcript`) shown only while a held transcript is active. |
| `Services/SessionRecoveryPolicy.swift` | 64 | Pure recovery rules (`OverlayWatchdog`, `HeldTranscriptLifetime` constants and clear reasons). |
| `DictationOverlayController.swift` | 620 | Overlay **orchestration** (AppKit window ownership, placement, fades, auto-hide, AX focus hints, telemetry) + `OverlayAction` (incl. `pasteHeldTranscript` support for record-time paste target capture). Rendering lives in the `Indicator*` files below — the AppKit content layer was deleted at the SwiftUI cutover (`556d70a`). |
| `IndicatorSurfaces.swift` | 353 | SwiftUI indicator surfaces: `IndicatorStadium` chrome, `IndicatorRing` (green conic ring + glow), `ShimmerDots`/`BreathingDot`, `IndicatorLevelGlyph`, `IndicatorAppIcon`, `IndicatorDeckSurface`/`IndicatorPillSurface`, and the `IndicatorCapsuleRootView` window root. |
| `IndicatorTokens.swift` | 82 | Every indicator dimension/alpha/font constant. Single source for surfaces so the deck and pill cannot drift. |
| `IndicatorWaveformView.swift` | 36 | SwiftUI view wrapping the published waveform history into deck bars. |
| `IndicatorStateModel.swift` | 101 | Pure model: the 5 canonical states (listening/pausing/transcribing/held/blocked) + the fallback law (held/blocked always render machined) + the compact-surface rule. |
| `IndicatorStyle.swift` | 34 | Persisted style enum (`machined`/`whisper`) + `migrating(fromStored:)` (unknown/absent → machined). The at-the-caret chip was rejected and removed 2026-09-12. |
| `IndicatorWaveformMath.swift` | 200 | Framework-free metering: window RMS → dBFS, absolute floor + slow-adaptive ceiling (`adaptedCeiling`), deck envelope, 3-bar glyph levels. Headless-testable; do not retune constants without updating `IndicatorWaveformMathTests`. |
| `IndicatorPresentationState.swift` | 73 | The single published state pushed once per transition (revision-bumped, timer ticks excluded) — the indicator's only state source. |

### Services (`app/Kalam/Services/`)

| File | ~LOC | Responsibility |
|---|---|---|
| `PTTStateMachine.swift` | 246 | Pure hold/toggle/doubleTap/holdOrToggle decision logic. Emits `.start(TriggerMode)` / `.stop` / `.suppressNextKeyUp`; `State` mutators are compile-checked outcome syncs. A start is latched **pending** at the `.start` event (`beginPending`/`commitPending`/`rollbackPending`) so the bounded ~170-450 ms engine start can't be mistaken for an idle machine (`f97e025`). 23 unit pins in KalamTests. |
| `DictationStateMachine.swift` | 438 | Pure dictation-lifecycle decision layer (`idle → warming → recording → finalizing → transcribing → inserting` + terminal rests). Owns decision state only, emits effects `DictationRuntime` applies; stale/superseded sessions drop by policy, Esc legal in every active state. Headless-testable. |
| `HotkeyListener.swift` | 286 | HotKey package global hotkey + modifier-only side-key monitoring → PTT callbacks. |
| `AudioRecorder.swift` | 2130 | AVAudioEngine capture (Apple Voice Processing / `AUVoiceIO` default ON for non-Bluetooth, mono sink attached before `prepare()`, Element `1` input binding), tap/sink callback, 16 kHz mono resample, `secureZero()` buffers, `AudioRecorderError`. Houses `MicStallMonitor` (mid-hold stall watchdog), `AudioVoiceProcessingStartRunner`, and `AudioPrepareDecision` (launch-prepared graph early-return). |
| `VoiceIsolationPolicy.swift` | 175 | Pure VP state machine mirroring `app/docs/specs/VoiceIsolation.tla`, `VoiceIsolationConfiguration` (`internal.audio.voiceIsolationEnabled`, default ON kill-switch), and Bluetooth exclusion rule (`supportsVoiceProcessing(transportTag:)`). |
| `ObjCExceptionBridge.swift`, `ObjCExceptionCatcher.{h,m}` | 45 | Minimal Obj-C `@try/@catch` bridge turning `AVAudioEngine` / `AUVoiceIO` `NSException`s into recoverable Swift errors (never logs `NSException.reason`). |
| `AudioCaptureExchange.swift` | 340 | render-thread audio lock fix seam between render thread and consumers. `publish()` uses a try-lock; contention drops counted (`dropped=`), render thread never blocks. Session-generation guards stop stale teardown. |
| `SilenceTrimmer.swift` | 309 | Energy-based endpointer (hysteresis, hangover, duration fallback) + peak normalization. Also exports `windowedEnergiesDb` / `percentile` used by SpeechQualityGuard. |
| `PostRollDecision.swift` | 202 | Pure stop-timing policy: energy-polled early exit over a post-roll floor (+150 ms ceiling), SNR-aware extension (K-54). Headless-testable. |
| `SpeechQualityGuard.swift` | 156 | Rejects noise/near-silence clips pre-ASR (Parakeet hallucinates "yeah" on boosted room tone). Requires sustained windows ≥ noise floor + 6 dB. Houses `CaptureHealthGuard` (capture-health paste gate). |
| `ChunkedSeamReDecoder.swift` | 390 | `@MainActor`. Coordinates pause-chunk finalization, `?` seam planning (`PauseSeamPlanner`), background pre-decoded interior/`extendedPendingTail` seam reuse, and fail-closed whole-clip fallback matching `app/docs/specs/PauseChunkSeamRedecode.tla`. |
| `UltraGapRecovery.swift` | 97 | Checks uncovered audio and retries up to two slices with fresh decoder state. |
| `UltraGreekReview.swift` | 68 | Rechecks low-confidence Greek spans when no gap retry is planned. |
| `GreekSibilant.swift` | 30 | Detects acoustic evidence for a missing final sigma. |
| `ASRService.swift` | 1030 | **Actor** wrapping FluidAudio via `ASRBackend` (`ParakeetASRBackend` / `CohereASRBackend`). `initialize(using:)`, warmup, `transcribe(samples:)`. `enforceOfflineMode()` pins `ModelHub.offlineMode` (no-network invariant). Runs `ModelIntegrityVerifier.verifyForLaunch` before CoreML load. |
| `ModelIntegrityVerifier.swift` | 410 | Offline `CryptoKit` SHA-256 manifest verifier + `UserDefaults` trust store (`ModelIntegrityStore`), `kalam-manifest.json` sidecar support, symlink rejection, fast metadata launch check (0 ms hashing on unchanged files), and upstream-pin vs custom-local provenance distinction. |
| `WarmEnginePool.swift` | 381 | Idle-prepared spare AVAudioEngine graph keyed by input-device UID; consumed by `prepare()`, rebuilt on device/wake events. Never `start()`s while idle (mic-indicator invariant). |
| `RecordingProcessingConfiguration.swift` | 28 | Captures one frozen `ASRService.RecordingModel`, `ASRTranscriptionOptions`, and `TranscriptPostProcessor` (Ultra language selection, cleanup config, ITN span limit, compiled dictionary) per committed recording so mid-recording edits apply on the next recording. |
| `TranscriptPostProcessor.swift` | 226 | off-main post-processing: pure post-ASR stages (script filtering → cleanup → ITN → dictionary) off-main. Holds only Sendable snapshots (including frozen ITN span limit). Never logs transcript text. cleanup master toggle gating ITN: ITN keyed to cleanup master switch. |
| `PasteService.swift` | 990 | `@MainActor`. Three strategies: CGEvent unicode → Cmd+V clipboard → AX insert (AX IPC offloaded to `AccessibilityWorker`, serialized in FIFO paste turn order). `PasteboardSnapshot`/restore guarded by changeCount + content equality. `PasteRouting.target` picks frontmost vs captured-element paste (record-time paste target capture). Tier-1 verified AX SET + read-back; `AppQuirks.forcePaste` bundle-ID table; secure-field hold via `SecureInput`. |
| `AppActivationWaiter.swift` | 310 | `@MainActor`. Event-driven destination app activator awaiting `NSWorkspace.didActivateApplicationNotification` (immediate frontmost check, bounded timeout, structured cancellation cleanup, final PID validation). |
| `AudioDeviceMonitor.swift` | 177 | `@MainActor`. Debounced CoreAudio device-change + NSWorkspace wake notifications (microphone recovery after sleep or device change). |
| `SystemAudioDucker.swift` | 142 | CoreAudio virtual-main ducking with fade; `Float.clamped(to:)`. Runtime-verified because sandboxed CoreAudio varies. |
| `DiagnosticsSnapshot.swift` | 69 | Collects and formats the structured versions, counts, and flags for the Updates pane’s Copy diagnostics action. |
| `AccessibilityWaker.swift` | 42 | Prefetches AX access for the dictation target PID while the user is still speaking (executed off-main via `AccessibilityWorker`). |
| `AccessibilityWorker.swift` | 185 | Dedicated off-main `actor` backed by a `DispatchSerialQueue` executor owning all cross-process AX IPC calls (focus resolution, wake prefetch, frame queries, element metadata, Tier-1 read/set/verify) in FIFO order. |
| `AppQuirks.swift` | 34 | Bundle-ID table forcing Cmd+V fallback where Tier-1 AX misbehaves. |
| `SecureInput.swift` | 98 | Secure-input probe (CGEvent flag + IORegistry owner PID) gating paste into password fields. |
| `InteractionStageMetrics.swift` | 226 | Privacy-safe end-to-end stop-to-delivery stage summary + `MainThreadStallTracker` (`CFRunLoopObserver`). |

### Settings UI — `app/Kalam/Settings/`

Map/dive information architecture in a borderless 980×660 `NSWindow`. There is
no tabbed settings UI anymore; `SettingsUI.swift` was deleted in the settings redesign.

| File | ~LOC | Role |
|---|---|---|
| `SettingsWindow.swift` | 112 | `SettingsRoot` (NavigationStack, path depth 0=map / 1=dive) + borderless window hosting from AppDelegate. |
| `LiveSettingsBacking.swift` | 610 | **The only live-store access.** Adapts `GeneralSettingsConfiguration` / `MicrophonePriorityConfiguration` / `PTTHotkeyConfiguration` / textCleanup / dictionary manager behind `SettingsBacking`; `onChange` stream drives revision counting. |
| `InMemorySettingsStore.swift` | 327 | Test/fake store implementing the same protocol. |
| `SettingsBacking.swift` | 369 | Protocol + `IndicatorPlacement` (:59). the settings UI owns no UserDefaults keys — rule stated at top of file. |
| `SettingsModel.swift` | 553 | `@Observable` façade: attention priority (engine > mic > key > empty dictionary), hero strings, status tones. |
| `Destination.swift` | 103 | Six destinations (beingHeard/trigger/cleanup/dictionary/engine/updates); journey vs maintenance split. |
| `MapView.swift` 172 / `DiveView.swift` 86 / `ContentsNav.swift` 94 / `SettingsScrollView.swift` 91 | | Navigation chrome. |
| `Panes/` | | One dive pane per destination: `TriggerPane` 148, `BeingHeardPane` 477 (behavior + indicator rows + mic priority), `CleanupPane` 208, `DictionaryPane` 495 (editor phase machine + Covers preview), `EnginePane` + `EngineLanguagesDisclosure` + `EngineModelFolderCard` (verified steady-state layout switch + shared helpers) + `EngineGetTheModelCard` (first-run Setup wizard) + `EngineActiveCard` (unified `Models` peer card with in-place install drawer when verified, or empty/incomplete status during setup), `UpdatesPane` 231 (release + diagnostics export). |
| `Controls/` (`HotkeyControl`, `KeyChordFormatter`, `MapCard` 118, `PaperSegment` 70, `PaperToggle` 38, `PrivacyPill` 20, `SettingsChrome`) | | Shared controls, chord capture, and Settings chrome/model display helpers. |
| `SettingsTokens.swift` | 545 | Typography (`SettingsFont`: Instrument Serif display-only, New York book with opsz pinned to point size, SF Pro/SF Mono body) + color/radius tokens + `nsWeight` anchor-piecewise CSS→AppKit mapping. Fonts lazy-registered once per process. |

The authoritative visual values live in `SettingsTokens.swift` (typography,
weights, chrome colors); treat it, not any external mockup, as the source of
truth for settings styling.

### Onboarding

| File | ~LOC | Role |
|---|---|---|
| `OnboardingFlow.swift` | 713 | Live state: `OnboardingFlowController`, `OnboardingStatusSnapshot.evaluate(...)` (the status seam), `OnboardingMode` (:105). Cards never mark requirements complete themselves; refresh → prepareRuntimeIfPossible → refresh. `RecordingStartLatency.swift` 171 (`SessionTimingMarks`, `AudioTransportTag`, start-stage timing) supports the keydown-to-indicator path. |
| `OnboardingDeckView/Cards/Components/Model/Tokens.swift` | ~2100 | Presentation-only card deck (paper-card visual language, progress rail, Escape close, reduced motion). No second persistence schema. Tokens resolve light/dark; light values follow the landing-page language, dark from the v3.2 Tokens table. |
| `ModelSetupSupport.swift` `ModelAcquisitionPanel.swift` `ModelSetupPresentationState.swift` | ~650 | Model folder picker + copy-paste-only `hf download` command (POSIX shell-quoted, subfolder-aware for Cohere `q8/`; the app never executes shell commands). `ModelSetupPresentationState` models partial-download recovery. |
| `OnboardingActionStyles.swift` | 76 | Deck action-button styles. |

### Config, persistence, misc

| File | ~LOC | Role |
|---|---|---|
| `SettingsConfiguration.swift` | 661 | `GeneralSettingsConfiguration`, `MicrophonePriorityConfiguration` (+ change notification), `MicrophoneDeviceDescriptor`, `MicrophoneDeviceService` (:98), AudioDeviceDebug. Note: mic config/service live HERE, not in separate files (older docs point elsewhere). |
| `PTTHotkeyConfiguration.swift` | 567 | Activation modes, key combinations, settings redesign custom captured chords (`pttHotkey.custom*`), persistence/normalization. |
| `ModelsConfiguration.swift` | 323 | `ASREngineFamily`, `ASRModelVersion` (v2/ultra/tdtCtc110m/cohere2Nano), security-scoped bookmark (`models.modelLibraryBookmark`), availability checks over required `.mlmodelc` dirs and Cohere files. |
| `CustomDictionaryManager.swift` | 186 | `@MainActor` singleton. `~/Library/Application Support/Kalam/user_dictionary.json`, debounced save, corrupt-file `.bak` preservation, compiles via ReplacementCompiler. |
| `AccessibilityFocusResolver.swift` | 248 | AX focused-element resolution for paste targeting + overlay placement (descendant search depth 12, 0.75 s messaging timeout). |
| `AccessibilityHelper.swift` | 29 | AX trust check/prompt + explainer. |
| `AppRelauncher.swift` | 63 | Relaunch via `NSWorkspace.openApplication` + orderly terminate gated on launch success (relaunch lifecycle rework). |
| `AppMetadata.swift` | 48 | Release URL + version display. |
| `RuntimeCapabilities.swift` | 42 | Entitlement introspection (`isNetworkConstrained`). |
| `NemoTextProcessing.swift` | 182 | Swift wrapper over `CNemoTextProcessing` (xcframework). Compile-time gated; unavailable ⇒ ITN skipped. |
| `CommandCopyRow.swift` `SetupDropdownField.swift` `OnboardingActionStyles.swift` | | Shared UI components/styles. |
| `PrivacyInfo.xcprivacy`, `Assets.xcassets`, `Resources/Fonts/` | | Bundle resources. Only Instrument Serif ships (the settings v1.2 visual alignment trimmed the Plex/Jakarta families). |

## KalamTextEngine package (`app/Packages/KalamTextEngine/`)

All deterministic pure-text logic; headless-testable (Swift Testing, no Xcode):

| Source | Public surface |
|---|---|
| `LanguageAllowlist.swift` | Filters ASR letters by script and suppresses punctuation left after removing all letters. |
| `UltraGapInsertion.swift`, `UltraScriptEvidence.swift` | Validate and insert timed Latin phrases into a first pass. |
| `GreekSpelling.swift`, `GreekFinalSigma.swift` | Align Greek spelling changes and final sigma with token timings. |
| `TextCleanupEngine.swift` | `TextCleanupEngine.clean(_:configuration:) -> TextCleanupResult` (+stats). Fillers, backtrack cues, spoken list formatting, punctuation, and hybrid Hex pre/post stages. |
| `TextCleanupConfiguration.swift` | Cleanup flag struct (`enabled`, `removeFillers`, `backtrack`, `listFormatting`, `punctuation`, `hexCleanupEnabled`); UserDefaults save/load. |
| `DictionaryEntry.swift` | Codable entry model (whole-word + suffix matching enforced; legacy flags deleted in dead dictionary flags removal). |
| `ReplacementCompiler.swift` | `ReplacementCompiler.compile(entries:)` → `CompiledReplacementEngine.apply(to:) -> (String, Int)`. Phrase rules first (longest first), then word rules. |
| `ITNSpanProtector.swift` | `protect(_:)` / `restore(_:spans:)` around Nemo ITN so ranges, idioms, digit sequences survive (ITN span protection). |
| `PauseSeamPlanner.swift` | Pure `?` seam planner (`plan`, `needsTailSpeechProbe`, `endsInQuestion`) enforcing disjoint, bounded (≤30 s) seam windows matching `app/docs/specs/PauseChunkSeamRedecode.tla`. |
| `ChunkTranscriptJoiner.swift` | Joins chunk transcripts and lowercases bogus mid-sentence chunk-start capitals (`allowNLTaggerFallback: false`, `guardTitleCaseFollower: true`, preserving acronyms, `I`, proper-noun initials, and `protectedLeadingWords`). |
| `CaseHelper.swift` | Case mimicry helpers (Title Case vs Mixed Case brands like iPad). |

Tests mirror these files under `Tests/KalamTextEngineTests/` (4 suites, run by
`./scripts/test-engine.sh`).

## Tests

| Suite | Runner | Notes |
|---|---|---|
| Engine package | `./scripts/test-engine.sh` | Headless; brew Swift toolchain required (`/opt/homebrew/opt/swift/bin/swift`). |
| `app/KalamTests/` | `xcodebuild test -project Kalam.xcodeproj -scheme Kalam -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO` | Folder-synced membership — adding a file to `KalamTests/` just works; no pbxproj edit needed for new app-source files either. |
| Real-model smoke | `./scripts/parakeet-smoke.sh` | Needs `<repo>/Models/parakeet-*` folders or `KALAM_MODEL_LIBRARY`; exit 2 = nothing ran (skip, not fail). |

Test-file highlights: `PasteServiceTests` (clipboard guard), `PTTStateMachineTests`,
`AudioCaptureExchangeTests` (render-thread stall regression), `SpeechQualityGuardTests`,
`TranscriptPostProcessorTests`, `ITNShapeProbeTests` (Nemo shape canaries),
`LiveSettingsBackingTests`/`SettingsModelTests`/`SettingsFontTests` (settings),
`RealModelSmokeTests` (offline-mode invariant end-to-end),
`engine_golden_tests.json` (golden pipeline cases consumed by integration tests).

## Docs layout

| Path | Content |
|---|---|
| `app/docs/DEVELOPER_GUIDE.md` | Architecture/runtime source of truth. Keep in sync when the pipeline or configuration changes. |
| `app/docs/SECURITY.md` | Threat posture: sandbox, no network entitlement, logging policy (counts/timings only, never transcript/audio). |
| `app/docs/specs/PauseChunkSeamRedecode.tla` | TLA+ spec (with Swift BFS checker in `PauseChunkSeamModelTests.swift`) modeling pause-chunk `?` seam re-decoding, background interior seam pre-decode, and `?`-extended `pendingTail`. |

### Offline HTML design mock-ups (local, gitignored in `app/docs/plans/`)

| File | Role / Active Status | Synced Build / Commit |
|---|---|---|
| `app/docs/plans/kalam-compass-1.7/kalam-compass-v1.7.html` | Settings window master mock-up (Light + Dark, Map + 6 dives + Engine states; **Option A** post-install `Models` + `Model folder` active) | **Kalam 1.2 (build 1)** · `cc53300` (PR #74, 2026-12-07) |
| `app/docs/plans/kalam-compass-1.7/spec/kalam-compass-engine-installed-ux.html` | Interactive Engine post-install UX study (**Option A shipped**; Options B & C archived for reference) | **Kalam 1.2 (build 1)** · `cc53300` (PR #74, 2026-12-07) |
| `app/docs/plans/kalam-compass-1.7/spec/kalam-compass-engine-options.html` | First-run Engine parity study (Option D 3-step wizard active for 0-model / setup states) | Frozen 2026-09-03 (setup states still active) |
| `app/docs/plans/kalam-compass-1.7/spec/kalam-compass-engine-picker-directions.html` | Step-3 picker study (C4 selection cards active; C6 browse sheet deferred) | Frozen 2026-09-03 |
| `app/docs/plans/kalam-onboarding-v3.2/kalam-onboarding-v3.2.html` | Onboarding deck v3.2 visual spec (Light + Dark) | Onboarding v3.2 |

## Landing page

Vite + MUI/React in `landing-page/src` (entry `main.tsx`, SSR via
`entry-server.tsx`, prerender step in `npm run build`). Deploys to
`singhkays.github.io/kalam` via `deploy-kalam-landing.yml`. Its font trio and
panel styling are the reference for the app's light-mode design language
(onboarding deck tokens cite it directly).

## Hard invariants (quick list — full text in AGENTS.md / SECURITY.md)

1. No network code; no `com.apple.security.network.client`.
2. Never log transcript or audio content.
3. Sandbox + hardened runtime + library validation stay on.
4. Deterministic text logic goes in KalamTextEngine with tests.
5. Audio buffers `memset_s`-backed `secureZero()`'d after use (with `consuming` ownership in fallback paths; framework boundaries documented in `SECURITY.md`).
6. Clipboard-restore guard semantics intact (changeCount + content equality).
7. Pipeline order ASR → clean → ITN → dictionary → paste; update DEVELOPER_GUIDE if it ever changes.
