# Kalam

> Navigation aid: `app/docs/CODEBASE_MAP.md` is a file-by-file map of this
> codebase for agents (lifecycle diagram, per-file responsibility tables,
> test/doc layout). This guide remains the architecture/runtime source of truth.

Kalam is a macOS menu bar dictation app that records audio with push-to-talk, runs on-device ASR via `FluidAudio`, post-processes transcript text for dictation quality, applies custom dictionary replacements, and pastes text into the active app.

## Highlights

- On-device transcription (no cloud speech service required)
- Menu bar UX with global hotkey activation
- Premium 4-step guided onboarding (Microphone, Accessibility, Model, Hotkey)
- Activation modes:
  - Hold
  - Toggle
  - Double Tap
  - Hold or Toggle (short press toggles, long press holds)
- Microphone Priority System: Automatically selects preferred available microphones
- Custom dictionary with phrase-first then word replacement
- Deterministic text cleanup stage before dictionary replacement:
  - Filler word removal (`um`, `uh`, `you know`, `i mean`, etc.)
  - Backtrack cues (`scratch that`, `ignore that`, `delete that`)
  - Spoken numbered list formatting (`one ... two ... three ...` -> numbered lines)
  - Punctuation/spacing cleanup
- Cleanup configuration persisted in UserDefaults
- System audio ducking while recording (optional; runtime-verified because sandboxed/CoreAudio behavior can vary)
- Destination-checked AX and keyboard insertion with guarded clipboard snapshot and restore
- Recording indicator with flat obsidian styling (Top center or Bottom center placement)

## Usage Benefits

- On-device ASR (`FluidAudio`)
  - Keeps dictation private and available even with unstable network conditions.
- Flexible hotkey activation (Hold, Toggle, Double Tap, Hold-or-Toggle)
  - Supports both quick burst dictation and longer continuous speaking without mode switching.
- Text cleanup pipeline (Cleanup dive)
  - Reduces common ASR noise (fillers, spoken corrections, punctuation drift) before text reaches your app.
- Optional smart cleanup (`Hex CleanupTaggerV3`)
  - Opt-in English neural tagger verified against an upstream-pinned SHA-256 manifest in Settings → The Engine.
- Custom dictionary (phrase-first, then word rules)
  - Corrects recurring domain terms, names, and product language consistently.
- ITN normalization (`NemoTextProcessing`)
  - Converts spoken forms into written forms (numbers, currency, emails), reducing manual edits.
- Eligible native AX insertion → CGEvent Unicode → Cmd+V with guarded clipboard restoration.
  A final AX attempt can serve a newly resolved field or an app that prefers key events.
- System audio ducking while recording
  - The ready cue plays only at the start of non-Bluetooth capture. Release, interruption and Escape are silent.

## Architecture

Core files:

- `KalamApp.swift`
  - App entry point, system event registration, Settings and onboarding windows
  - Forwards shortcut, Escape, model change, audio topology, and wake events to the dictation runtime
- `Services/DictationRuntime.swift`
  - Applies the PTT and dictation state machines on the main actor
  - Coordinates capture, finalization, destination-bound delivery and recovery.
  - `AudioCaptureCoordinator` tracks start and drain ownership. `DictationHandoffs` carries immutable snapshots. `HeldTranscriptVault` pauses expiry during a retry and accepts completion only from that attempt.
- `Services/ASRService.swift`
  - `ASRModelRegistry` tracks the current and loading models. A caller can cancel its wait while other callers and recordings keep the shared load. `ASRInferenceGate` serializes inference. Each warm-up has its own cancellation handle.
- `Services/PasteService.swift`
  - `AXBoundary` applies timeouts and verifies edits. `ClipboardTransaction` checks both the change count and content before restoring clipboard data.
- `DictationOverlayController.swift`
  - Prewarm positions the hidden window on a fallback display. Starting and recording share a focus lookup. Hiding or superseding the overlay invalidates the lookup.
  - Overlay **orchestration** (AppKit window ownership, placement, fades, auto-hide, AX focus hints, telemetry, and style-gated 30 Hz waveform/glyph ingestion). Content is SwiftUI — see the `Indicator*` files below.
- `IndicatorSurfaces.swift` / `IndicatorTokens.swift` / `IndicatorWaveformView.swift`
  - SwiftUI indicator surfaces (`IndicatorDeckSurface` / `IndicatorPillSurface`), leaf-scoped waveform/glyph observers (`IndicatorWaveformView` single batched path / `IndicatorLiveLevelGlyph`), GPU-composited `IndicatorRing` over cached conic/glow textures (`IndicatorRingTextureCache`), design tokens (the AppKit content layer was deleted at the SwiftUI cutover `556d70a`)
- `IndicatorStateModel.swift` / `IndicatorStyle.swift`
  - Pure 5-state model + fallback law; persisted style enum (`machined`/`whisper`; the at-the-caret chip was rejected and removed 2026-09-12)
- `IndicatorWaveformMath.swift`
  - Framework-free metering math (dBFS window, absolute floor + slow-adaptive ceiling, 3-bar glyph levels) — headless-testable
- `IndicatorPresentationState.swift`
  - The single state published once per transition; the indicator's only state source
- `Services/AudioRecorder.swift`
  - `CaptureBackend` represents the active capture path. `AudioCapturePolicy` checks startup and format compatibility. `CapturedPCM` transfers sample ownership for wiping after use.
  - Coordinates the recording engine and input-only capture, 16 kHz mono resampling, buffer wiping, and bounded start and stop.
- `Services/MicrophoneRoute.swift` and `Services/DeviceInput.swift`
  - Keep a selected raw USB or built-in microphone bound across output changes. Processed capture stays on Apple Voice Processing.
- `Services/VoiceIsolationPolicy.swift`
  - Pure state machine + `VoiceIsolationConfiguration` (`internal.audio.voiceIsolationEnabled`, off by default) mirroring `app/docs/specs/VoiceIsolation.tla`; skips Bluetooth transport, latches per-device raw fallback on failure or `>3` config changes in `30 s`
- `Services/ObjCExceptionBridge.swift` / `Services/ObjCExceptionCatcher.{h,m}`
  - Minimal Obj-C `@try/@catch` shim converting `AVAudioEngine` / `AUVoiceIO` `NSException`s into recoverable Swift errors (never logs `NSException.reason`)
- `Services/SilenceTrimmer.swift`
  - Energy-based endpointer (hysteresis, hangover, duration-aware fallback) + `normalizePeak`
- `Services/AudioCaptureExchange.swift`
  - render-thread audio lock fix render-thread/consumer exchange: `publish()` try-locks, drops + counts on contention so the render thread never blocks; session-generation guards against stale teardown
- `Services/SpeechQualityGuard.swift`
  - Rejects noise/near-silence clips before ASR (Parakeet hallucinates fillers on boosted room tone)
- `Services/RecordingProcessingConfiguration.swift`
  - Captures one frozen `RecordingModel`, `ASRTranscriptionOptions` (such as Cohere `.clean`/`.verbatim` mode derived from filler removal), and `TranscriptPostProcessor` (cleanup configuration, ITN span limit, and compiled dictionary) when a recording commits so mid-recording edits apply on the next recording
- `Services/TranscriptPostProcessor.swift`
  - off-main post-processing: pure post-ASR stages (cleanup → ITN → dictionary), Sendable snapshots (with frozen ITN span limit), off-main; ITN answers to the cleanup master switch (cleanup master toggle gating ITN)
- `Services/ScreenVocabularyWorker.swift`
  - Disabled by default in 1.6. Only tests inject an enabled worker. Targeting, cursor formatting and verification remain independent.
  - Dedicated `.utility` serial-queue actor performing bounded (`400 ms` wall-clock, `0.25 s` per-message timeout, max depth `6`, max `48` nodes, max `12,000` chars), fail-closed Accessibility reads for per-dictation focused-window screen vocabulary (§2.1); never persists or logs extracted text
- `Services/AudioDeviceMonitor.swift`
  - CoreAudio input listeners defer graph rebuilds during recording and finish captured audio if the active input stops
- `Services/SystemAudioDucker.swift`
  - Follows the default output and its selected source during dictation. Mutes only confirmed speakers and respects manual volume changes.
- `Services/HotkeyListener.swift` / `Services/CarbonHotkeyRegistrar.swift`
  - Exclusive Carbon registration for key chords, AppKit monitoring for modifier-only shortcuts, and balanced PTT press and release callbacks
- `Services/HotkeyRegistrationController.swift`
  - Registers the saved shortcut at launch and commits Settings or onboarding changes only after registration succeeds
  - Keeps the previous shortcut active if macOS rejects a replacement and reports the failure in the shortcut picker
  - Releases the exclusive chord for a requested relaunch and restores it if launching the replacement fails
- `OnboardingFlow.swift` / `OnboardingActionStyles.swift`
  - Live onboarding state source: `OnboardingConfiguration`, `OnboardingStatusSnapshot`, and `OnboardingFlowController`
  - Permission handling (Microphone, Accessibility), hotkey progress, microphone selection, and model setup actions
  - Completion remains gated by live runtime readiness and is persisted by `KalamApp.AppDelegate`
- `OnboardingDeckModel.swift`, `OnboardingDeckView.swift`, `OnboardingDeckCards.swift`, and `OnboardingDeckComponents.swift`
  - Presentation-only card deck over the live onboarding controller
  - Conditional first-run/resume/repair routing for the four requirements
  - Paper-card visual language, textual progress rail, keyboard/Escape close, VoiceOver labels, and reduced-motion handling
  - No duplicate `UserDefaults` schema, service singleton, coordinator, or completion notification
- `PTTHotkeyConfiguration.swift`
  - Activation mode and key-combination modeling (incl. settings redesign custom captured chords under `pttHotkey.custom*`)
  - UserDefaults load/save and normalization
- `Settings/` (settings redesign, 2026-08-13 — replaces the old tabbed settings UI)
  - `SettingsWindow.swift` — `SettingsRoot` (map/dive `NavigationStack`, path 0 or 1) + `SettingsWindow` (borderless 980×660 NSWindow subclass, injected `onClose`). The key window handles Cmd+W in `performKeyEquivalent` using the current layout. Caps Lock is ignored.
  - `LiveSettingsBacking.swift` — the ONLY live-store access: settings store protocol over `GeneralSettingsConfiguration` / `MicrophonePriorityConfiguration` / `PTTHotkeyConfiguration` / `ModelsConfiguration.textCleanup` / `CustomDictionaryManager`; `onChange` stream drives `SettingsModel`'s revision counter
  - `SettingsModel.swift` — `@Observable` façade; attention priority (engine > mic > key > empty dictionary), spanning, hero, map strings
  - `MapView` / `DiveView` / `ContentsNav` + `Controls/` + `Panes/` — settings UI views (typography and visual spec: Instrument Serif display-only, dark shell chrome; see `SettingsTokens.swift` for the authoritative values)
  - Typography (settings v1.2 visual alignment, 2026-08-13; supersedes the earlier web-font stack): the v1.2 locked design — **Instrument Serif display-only** (map hero 36 / dive display 34 / updates figure 48, bundled under `Resources/Fonts/`, lazy-registered once per process by `SettingsFont.ensureBrandFontRegistered()`), **New York** (`SettingsFont.book`) for small serif roles (map card titles, map foot, model name), body = SF Pro, kickers/states = SF Mono. CSS→AppKit weight mapping is anchor-piecewise (`nsWeight` in `SettingsTokens.swift`; probe-verified — the linear formula renders 500→476, 640→682). SF Symbols stay on the system font (icons are not typography)
  - Window presentation: AppDelegate `openSettingsWindow` hosts `SettingsRoot` (menu-bar "Settings…")
- `Packages/KalamTextEngine/Sources/KalamTextEngine/TextCleanupEngine.swift` / `TextCleanupConfiguration.swift`
  - Deterministic low-latency transcript cleanup pipeline (`TextCleanupEngine.production(...)` enables §2.4 polish in `TranscriptPostProcessor`; default `init()` keeps opt-in flags `false`)
  - `ProtectedSpanDetector.swift` — typed `NSDataDetector` spans (`.link`, `.date`, `.phoneNumber`) behind a fast UTF-8 trigger pre-filter
  - `ASRFormatPolish.swift` — removes dangling pause commas after unambiguous conjunctions (protecting parenthetical asides), normalizes dot/space 12-hour clock times with explicit meridiem (`10.30 a.m.`/`9.15am`/`10 30 a.m.`), and normalizes spelled-out honorifics (`mister`/`missus` before capitalized surnames)
  - `ProperNounRestorer.swift` — O(1) allowlist (days, 9 unambiguous months, unambiguous languages) + bounded `NLTagger` `.placeName` verifier (skips `.link`/`.phoneNumber`/code/case-sensitive dictionary triggers; deliberately excludes `.date`)
  - `SentenceBoundaryRepair.swift` — clause patterns, infinitive `to.`, and `NLTagger`-guarded dangling-word pause-period repair with `SmartSpacing` mid-sentence casing reuse

- `app/Kalam/SettingsConfiguration.swift` — `GeneralSettingsConfiguration`, `MicrophonePriorityConfiguration`, and `MicrophoneDeviceService` all live here (no separate mic files; the old `SettingsUI.swift` tabbed shell was deleted in the settings redesign)

## Runtime Flow

1. User activates hotkey.
2. App resolves mode behavior (hold/toggle/doubleTap/holdOrToggle).
3. Recording starts:
   - Optional beep
   - Optional system ducking
   - Audio engine capture + conversion to 16 kHz mono Float32
   - Settings → Being Heard → Backup microphone (`general.backupMicrophone`, off by default) preserves the primary’s Voice Processing policy, graph reuse and raw fallback. A built-in array reporting one channel uses raw HAL because VoiceIO can stop after binding. A primary missing at least 250 ms of capture retries on raw HAL. A healthy paired capture clears the retry flag. A disconnect does not set it, and an unavailable backup leaves it untouched. Digital silence alone does not set this latch. The backup uses an independent input-only HAL unit. The unit requests noninterleaved Float32 at the hardware rate. For arrays with more than two input channels, it uses a discrete layout and explicitly maps channel zero to mono. The recorder submits the primary first, then schedules the next distinct available input on its own worker while the primary opens. The primary first buffer presents the ready cue immediately. If it never arrives, the backup can present the cue after a 250 ms grace period. The cue, stall watchdog and disconnect handling only credit a backup with samples in the current generation, no reported drops and an opening lag of at most 220 ms. The lag uses the same primary onset as delivery. Speech quality and final tail coverage are assessed at release. If the primary start reaches its two-second deadline, the runtime can commit a bound backup that already published samples before the deadline and has less than 250 ms of missing audio since its first buffer. The abandoned primary worker cleans its own graph. The session records the alternate UID and backup path, and retains the primary’s retry flag. The next press resolves the original priority list. A superseded press or a failed start without an eligible alternate discards the backup without waiting for hardware teardown. A pending backup is cancelled on release and a healthy primary discards backup audio off the main actor. A backup that opens more than 220 ms after the primary or ends more than 100 ms early is ineligible. Even an eligible backup may miss speech immediately after the cue. Speculative ASR runs on the primary under its usual eligibility rules. When the drain selects the backup, it cancels the primary session and clears its previews, sealed chunks and pending tail. Finalization reads the surviving session after the drain and decodes the backup from scratch.
   - Mid-hold stall watchdog (`MicStallMonitor`, 2.5 s grace + warn after 2 s with no tap callbacks): replaces the pill with a mic error live so a dead Bluetooth stream wastes seconds, not the whole hold; warn-only, capture/paste unchanged
4. Recording stops:
   - Adaptive post-roll starts on a worker before the UI finishes the key-up handler. If the primary has stalled or is digitally silent and an eligible backup is streaming, the primary closes immediately and the backup gets the post-roll window. Only a source polled during this attempt supplies drain diagnostics. A quiet stop requires an unchanged callback count, an empty deferred queue and no in-flight publisher. New audio retries within the original time cap. The main actor still owns teardown.
   - After post-roll, `BackupMicrophone.selectForDelivery` substitutes a whole backup for an empty primary, zero samples above the recorder’s 0.0001 magnitude threshold, near-silence rejected by the existing capture-health gate (at least 4 s held, at least 2 s captured and less than 2% above threshold), or a shortfall of at least 250 ms from the primary first callback to release. With no primary callback the engine start anchors coverage. Preparation time does not count against either mic. The unboosted backup must pass the speech-quality guard before the primary is discarded. This protects a stalled but usable prefix from steady noise. The guard cannot identify a speaker. The backup must have signal, report no drops, pass capture health and cover the later of primary audio end and release within 100 ms, accounting for the measured first-buffer offset. Selection preserves the chosen source’s timing and statistics. Normal health and speech checks still run. A stopped primary with a running backup keeps recording until release. The next press resolves the unchanged priority list.
   - Capture-health gate (`CaptureHealthGuard`: refuses to paste when the mic delivered far less audio than the hold implies, or near-total digital silence — Bluetooth-dropout hardening; mic-settings error instead of a wrong transcript)
   - If capture started during model initialization, wait for the same load and show “Preparing model…” until it is ready
   - Silence trimming + peak normalization
   - ASR transcription
   - Text cleanup, validation, ITN and optional screen vocabulary restoration (disabled in 1.6)
   - Dictionary replacements before committing the text, including when a new press causes the previous transcript to be held
   - Deliver to the recording’s destination or hold the transcript for explicit retry
   - Clipboard restore (if unchanged externally)

Ultra sometimes omits English phrases during a language switch. Before filtering,
`UltraGapRecovery` scans the union of timed tokens for a single uncovered interval
or two uncovered outer edges. Each gap must be at least 1.5 seconds, with at
most 12 seconds total. This budget bounds the extra decode work. Speech must
pass the speech-quality guard and exceed −38 dB for 500 ms in aggregate.
A 160 ms quiet run below −48 dB near the join or four energy peaks crossing
−22 dB and resetting below −32 dB distinguish separated and continuous speech
from steady sound. These cutoffs are heuristics tested on synthetic fixtures.

The service decodes eligible intervals right to left with fresh state and no
window reuse. `UltraGapInsertion` inserts only timed Latin phrases with at
least two letter runs, verifies the original word boundary against token pieces
and shifts timestamps into the recording timeline. A failed or inconclusive
retry leaves the entire first pass intact. Cancellation propagates, temporary
PCM is wiped, and cache priming and other models skip recovery.

If Ultra has no planned gap retry, `UltraGreekReview` can check Greek speech
before or after Latin words using the same two-slice, 12-second budget. It
requires at least three words, one second of audio and mean token confidence
below 0.96. The isolated decode must score at least 0.97 and improve by at
least 0.03. These are heuristic thresholds from a synthetic replay.
`GreekSpelling` allows only one unstressed η/υ or αι/ε interchange per changed
word of at least four letters. The whole Greek span must align. It leaves
punctuation, other scripts, token boundaries in time and the word count intact.
Each slice is wiped independently.

After Ultra recovery and before cleanup, `GreekFinalSigma` checks Greek vowel
endings against aligned token pieces. `GreekSibilant` examines the original
16 kHz audio in 10 ms frames at a 5 ms stride. A fourth difference emphasizes
high frequencies. Four consecutive frames must meet both absolute and relative
energy thresholds. The search extends from 40 ms before the token end to at
most 240 ms after it. Adjacent candidates cannot reuse an accepted interval.
Existing ς, a competing nearby sibilant onset, or missing alignment prevents
insertion. The text and timing pieces change together, without another decode.
These thresholds are heuristic and were tested with one synthetic Greek voice.

See the [Ultra replay results](experiments/language-allowlist/README.md) and [TLA+ models](specs/README.md#ultra-language-allowlist-languageallowlisttla).

Current ordering in code:

1. ASR returns text and optional batch token timings. For Ultra, Settings → Engine → Dictation languages saves a selection in `models.ultraLanguages` (empty or absent means unrestricted Auto). Each recording freezes the selection. `LanguageAllowlist` removes ASR letters outside Latin and the selected scripts before holding a transcript for later paste or starting either cleanup path. Greek adds Greek, and Bulgarian, Russian or Ukrainian add Cyrillic. The filter preserves numbers and cannot distinguish languages sharing an alphabet. If removing letters leaves only whitespace and punctuation, the result is empty and Kalam skips recovery and paste. Input that already contains only punctuation passes through the filter unchanged. Edited input drops invalidated token timings. Unchanged input retains chunk boundaries and timings.
2. With Text Cleanup enabled, Kalam uses **Smart cleanup (Hex)** by default for eligible English input. If the user turns Hex off, the language is ineligible, verification fails, or the model is missing or fails to run, `TextCleanupEngine.production(...)` runs deterministic cleanup (fillers → pause-aware backtracks → lists → punctuation).
   The deterministic filler pass skips matches inside detected links and email addresses or joined to paths and identifiers, so `um` stays in `src/um/main.swift`. Punctuation cleanup preserves the dots in `./` and `../` and in multi-part filenames with recognized extensions such as `config.local.yaml`.

   Before using Hex, Kalam checks the user-installed `cleanup-v3/` model against the pinned SHA-256 manifest. For eligible input, the following stages run.
   - Deterministic pause-aware explicit backtracks (`scratch that`, `ignore that`, `delete that`) run first.
   - Deterministic backtracking leaves quantity and rate revisions such as “sorry, no” and “make that” intact. A recipient or repeated unit cannot establish which parts of the original phrase still apply. Hex can make its own corrections when enabled.
   - With punctuation enabled, a single comma-bearing statement ending in a period goes to Hex intact unless it contains numbers, a hesitation, another sentence boundary or a possible question lead. Removing just the final period can make Hex drop a valid opening phrase.
   - During pause repair, the preparer keeps a question mark before a restarted answer and preserves internal commas after words, standalone numbers and in lists such as “QA, API, and README”. It keeps a short status statement separate from a new sentence such as “We can ship it.” Hex still reconsiders hesitations, unstructured acronym runs, sentence fragments and short answers to questions. The decoder protects a single opening word before a comma-delimited name, as in “Listen, Dr. Patel, we can help.” It also keeps an opening subject followed by the adverb “rather” when Hex mistakes the phrase for a correction, as in “Once, I rather enjoyed painting”. Exact repeats, fillers and genuine corrections such as “or rather” remain eligible for removal.
   - `HexCleanupService` (Swift 6 `actor`, `.cpuOnly` correctness lock, `.parakeet` mode for re-punctuation or unpunctuated ASR and `.qwen3` to preserve existing ASR punctuation, dictionary `protectedTerms`, cached `.mlmodelc` under `Caches/Kalam/HexCleanup/<digest>/`) runs Hex's schema-3 `CleanupTaggerV3` tagger with deadline-bounded fail-open fallback.
   - Deterministic numbered-list formatting, punctuation/spacing normalization, `EnglishSentencePolish.afterHex` question, fragment and pause-comma repair (run **before** capitalization so Hex's lowercase continuation cues are preserved), and leading sentence capitalization (preserving list items, ALL CAPS, URLs/emails, and mixed-case brands) run on the tagger output.
   - After Hex renders an English statement, punctuation cleanup can repair “at, the station” while preserving the introductory comma in “So, I sent it”. This leaves the tagger input untouched.
   - Decoder masks honor filler, correction and punctuation settings. Multilingual non-English input retains fillers even when Hex is off. Post-Hex formatting applies the production spelling and casing protections.
   - Hex's own ITN (`CleanupV3ITN`, clock, developer-filename, and email regexes) is deliberately omitted so Kalam enforces a single ITN pass.
3. `ValidationGate` compares filtered ASR input with cleanup output (with the `backtrackEdits > 0` exemption). Compound joins happen only after acceptance. A rejected result returns the filtered input and skips ITN, screen vocabulary and dictionary processing.
4. `NemoTextProcessing.normalizeSentence(...)` (if ITN enabled + available), wrapped by `ITNSpanProtector` so ranges ("two to three"), idioms ("one of us"), digit-by-digit sequences, and literal uses of “period” survive normalization (ITN span protection).
5. With explicit test enablement only, `ScreenVocabularyMatcher.apply(...)` (when a generation-matched `ScreenVocabularySnapshot` arrived before key-up) restores exact casing and rejoins split identifiers and `<stem> dot <ext>` / `<stem>.<ext>` / `<stem>. <ext>` filenames, excluding any term conflicting with a `CustomDictionary` trigger or replacement. Screen terms are also appended after dictionary `protectedTerms` for `HexCleanupService` (keeping Custom Dictionary first-write-wins precedence) and merged into `protectedLeadingWords` for `TextCleanupEngine.production`, `SmartSpacing`, and `ChunkTranscriptJoiner`.
6. Explicit dictionary triggers reserve their full ranges before screen matching, including spoken and attached filename extensions. The compiled dictionary applies literal replacements last, then sound-alike matching skips ranges already edited by screen vocabulary or literal rules.
7. Deliver to the original destination. `AccessibilityWorker.classify` distinguishes native, web and uncertain targets. Web targets and explicit retries of unconfirmed writes skip initial AX insertion. Uncertain targets skip all AX writes and formatting reads. Held retries exclude screen vocabulary.

## Recording Start Latency

The keydown-to-indicator path is latency-sensitive; keep it ordered mic-first:

1. A start press immediately displays the listening surface (target app icon/name
   and resting waveform/glyph bars, with zero fade-in and no “Starting…” text flash)
   in the prewarmed recording window. Pending delivery and held-transcript actions
   retain their existing UI. Cancellation dismisses only the pending indicator.
   Readiness uses a **cached onboarding snapshot** (`OnboardingSnapshotCache.fastReadyCheck`):
   when already verified ready and live TCC checks on mic + AX trust pass, key-down
   returns immediately with no disk/bookmark/CoreAudio rebuild, scheduling a background
   refresh once past the **30 s TTL** (`2 s TTL` when incomplete). Anything that can
   change readiness MUST call
   `invalidateOnboardingSnapshot()` — the wired paths are the models/general/hotkey/
   mic-priority config notifications, app activation, wake, device change,
   ASR readiness updates, and `refreshOnboardingState`. New readiness inputs need a new hook.
   At launch, `prepareRuntimeIfPossible()` starts `asr.initialize(using:)` concurrently
   (`async let`) so CoreML/ANE model loading overlaps audio graph prewarm; split-frontend
   Parakeet models (`0.6b-v2` / `Ultra`) load their four CoreML submodels and vocabulary
   in parallel (`ASRService.loadSplitModelsInParallel`, falling back to `AsrModels.load`
   when a multifunction encoder ladder or fused model is present). When `Encoder.mlmodelc`
   exposes multifunction `encoderLadder` functions (`ASRService.detectEncoderLadderSeconds`),
   `warmUpCurrentManager` warms each ladder bucket (`3 s / 7 s / 15 s`) sequentially and
   checks cancellation between buckets. `ASRWarmUpPolicy` gates speculative warmup cleanly
   (skipping when capture is active during load, under `.serious`/`.critical` thermal
   pressure, or in Low Power Mode), and key-down (`recordingAvailability`) plus any
   immediate `ASRService.transcribe` cancel an in-flight `warmupTask` so it cannot
   contend with the user's real utterance. Each ASR service grants one inference slot. On handoff, the current final decode goes first, followed by chunks and seams, speculative work (including window preparation), superseded dictation being preserved, and warm-up. Equal priorities run in arrival order. The gate checks queued requests again when a tail becomes a sealed chunk or a newer dictation supersedes one. A cancelled owner keeps the slot until its backend returns, including when a preview and a final decode share a window cache.
2. `prepareAudioForRecording()` reads priority-ordered microphones from a topology-cached
   `MicrophoneCandidatesCache` (invalidated on `AudioDeviceMonitor` topology changes,
   system wake, `.microphonePriorityDidChange`, and bind fallback) with zero press-time
   CoreAudio sweeps, then checks `AudioPrepareDecision.shouldReconfigure(...)`
   to determine whether the selected graph can be reused. The build 19 policy
   keeps primary graph and stopped input-only HAL reuse. DictationRuntime never
   creates a spare engine pool, including when backup capture is disabled.
3. After engine start, Kalam commits the session immediately and checks whether the
   first input buffer has already arrived; if so, it activates listening synchronously,
   otherwise it arms a user-initiated wakeup before CoreAudio device-tracking,
   speculative ASR setup, and off-main paste-target capture. The same window switches
   to active listening with zero fade-in. The 500 ms wait timeout only rechecks session
   ownership; the stall watchdog handles missing input. Start timing still measures listening.
4. On non-Bluetooth inputs, the first buffer also triggers the preloaded macOS
   `/System/Library/Sounds/Pop.aiff` cue. Stop and Escape are silent. When enabled,
   muting waits at least 120 ms, then checks actual playback progress (`isPlaying` and
   `currentTime < 0.16 s`) every 20 ms up to a total of 600 ms so `Pop.aiff`'s silent
   tail does not stall speaker ducking. Stopping cancels the wait. Bluetooth starts
   leave audio output untouched.
   After the cue, Kalam checks the default output and watches for device and
   source changes, including a headphone jack changing on the same device.
   It mutes only built-in or USB outputs that CoreAudio identifies as speakers.
   Headphones and ambiguous routes keep their volume. When leaving a speaker
   or ending dictation, Kalam restores its saved level only if the device UID
   and speaker source still match and the volume is still zero.
   On quit, AppKit defers termination for a pending restore, including one
   started at key-up. The main actor remains free. After 500 ms, quit proceeds
   even if the audio driver has stalled. A late worker cannot reply twice.

When recording starts with a selected USB or built-in microphone in raw mode,
Kalam uses an input-only Core Audio unit. A change to the default output can
also change the default input. The unit keeps recording from the selected mic.
The engine queue prepares the unit stopped, checks its device and format before
reuse, and verifies the binding again at startup. Stopping closes the capture
generation before suspending the unit. A late stop cannot close a newer session.
A cancelled or failed start disposes of its unit. Voice processing, Bluetooth,
unspecified inputs and unknown transports keep the existing engine path.

While recording, Kalam watches the input device bound to the capture session. A
topology change leaves a live capture running. If the input stops, Kalam
ends the capture, processes any usable audio, and refreshes the graph after
the buffer has drained.

Stage timing logs one line per successful start (`Recording start latency …`, info level,
timings only), gated by `LatencyTuningOptions.startStageTimingKey` and now appends a
`transport=` classification (see `AudioTransportTag`) plus cross-leg
`pttDownToFirstBufferMs` / `engineStartToFirstBufferMs` fields on the paired
`Recording timing` line (`SessionTimingMarks`). The engine stops after each session so the macOS mic indicator turns off (`kAudioDevicePropertyDeviceIsRunningSomewhere == 0`).
Non-Bluetooth inputs use a rate-aware HAL buffer target (`AudioRecorder.targetRingBufferFrames`): `128` frames for ≤24 kHz inputs (e.g. C920 at 16 kHz, 8 ms slices) and `256` frames for >24 kHz inputs (e.g. built-in at 48 kHz, 5.3 ms slices); Bluetooth leaves the device default untouched.
Apple Voice Processing (`AUVoiceIO`) is opt-in for eligible non-Bluetooth primary inputs. An explicit preference wins (`defaults write singhkays.Kalam internal.audio.voiceIsolationEnabled -bool YES`). This activates Apple's AEC, beamformer, dereverb, and keystroke suppressor and unlocks macOS Control Center's per-app Voice Isolation mode (the user selects Voice Isolation once in Control Center while recording; macOS does not allow apps to flip it programmatically). Bluetooth transports stay on raw capture (`VoiceIsolationPolicy.supportsVoiceProcessing(transportTag:)`) because `AUVoiceIO` forces idle AirPods into mono HFP/SCO, triggers stream-wait timeouts/`configChangeLoop` storms, and duplicates hardware ECNR (`HwHasVP = 1`). Key `AUVoiceIO` hardenings: input device binding/read-back uses Element `1` (`AUHAL` uses Element `0`), the mono `AVAudioSinkNode` attaches before `engine.prepare()` so bus 0 does not lock to 9ch/4ch discrete layouts, `AudioDeviceMonitor` ignores virtual/aggregate-only `kAudioHardwarePropertyDevices` churn (`VPAUAggregateAudioDevice-*`), and any failure/Obj-C exception/device hijack/`configChangeLoop` latches per-device fallback to raw capture with `vp=` / `vpFallback=` telemetry.
After a successful paste, including a successful retry of the latest held transcript,
the runtime checks for pending or active capture on the main actor. The recorder
reserves the stopped graph for its capture generation (skipping Bluetooth transports).
On the serial engine queue it checks device liveness, binding and microphone
authorization, then calls `AVAudioEngine.prepare()` without starting input. A new
press cancels queued work. Once preparation begins it cannot be interrupted. A press
then waits asynchronously for exclusive access within the existing start deadline.
Completion wakes waiters immediately. Device changes cancel pending work and defer
rebuilding until the graph is free. The next press still performs its normal readiness
and permission checks.

Each preparation records the invalidation generation it started with. A
successful rebuild acknowledges only that generation. New invalidations
during preparation require another rebuild on both capture paths. A failed
engine rebuild leaves the recorder unprepared even for the same device ID.

## Model selection

The manifest checks the selected model directory inside the bookmarked library.
A partial install lists the files missing from that directory. Before CoreML
loads an installed model, `ModelIntegrityVerifier` performs offline `CryptoKit`
SHA-256 verification on import, first load, and on-demand verification in
Settings. Normal launches compare paths, sizes, modification and change times
and inode numbers to the last verified local record before reusing hashes.
Kalam rejects symlinks from the selected root through the model bundle,
including intermediate folders during import. Settings labels incomplete
legacy fingerprints as needing verification. Launch or an explicit Verify
action hashes the files off the main actor before refreshing their metadata.
Existing trust and applicable pins must still match.

If macOS cannot resolve the model folder, the current selection has no
usable URL. Kalam keeps the bookmark for a later retry unless macOS reports
corrupt data or the user clears it. Version and chunking edits write their
own keys. A scan or folder picker may update the selection only while the
original bookmark and version still match.

Before renewing a stale bookmark that contains a volume UUID, Kalam checks
that the resolved folder is still on that volume. If the volume differs or
cannot be identified, Kalam keeps the original bookmark and withholds the
URL until the drive returns. This protects against an empty folder recreated
at the old mount point after an eject.

ASR uses local trust on first import, optionally checked against a sidecar.
Hex uses an embedded source manifest, verifies the JSON bytes it decodes
and checks the compiled cache against a local digest before reuse. A missing
or changed cache requires verified source for recompilation. See [model trust
limits](SECURITY.md) for the remaining verification-to-open gap.
Identical load requests share an in-flight load. A newer selection owns
readiness and errors for Settings and the next recording. If a recording
captured the previous selection, its pending load can still finish for that
recording. A loaded manager stays available to the recordings that captured it.

Once microphone, accessibility, shortcut, and model setup are ready, the hotkey
can start capture while the selected model initializes. The recording indicator
and paste-destination capture follow the regular path. An early recording is
limited to 60 seconds of 16 kHz mono PCM. Release can wait up to 30 seconds for Parakeet or 60 seconds for Cohere
for the shared load. A recording that reaches the limit is discarded instead
of producing a partial transcript. Escape (when enabled), an interrupted
capture, system wake, and a new dictation discard untranscribed early
audio. Load failure and timeout also wipe the buffered audio. The shared model
load continues when a dictation is canceled or times out. Each recording has
its own monotonic deadline. The load checks that deadline on completion so a
late timer cannot let an expired recording proceed or cancel a newer wait.

## Dictation session ownership

Overlay auto-hide and the idle watchdog use the monotonic time of the presentation
or lifecycle event. A delay before their tasks start counts toward the deadline.
Replacing a presentation invalidates its pending hide. The watchdog still skips
live recording and transcription work.

A hotkey press creates a session and latches the PTT machine into pending start.
The start task can promote that session once bounded microphone start succeeds.
A failed or abandoned start leaves the preceding dictation's lifecycle and
destination intact. The session carries the captured app and AX element, start
timing, frozen processing configuration (`RecordingProcessingConfiguration`),
early-load flag when needed, and its work handles. Cleanup, ITN span limit, and
dictionary snapshots are frozen when the recording commits, and edits take effect
on the next recording.

The capture coordinator tracks a pending start separately from an earlier
drain. Only the owner of a slot can release it. The recorder's serial engine
queue owns transitions between idle, prepared, active and stopping states.
It can hold either a raw input or an audio engine. The graph owns its sink,
tap and format bindings. While the worker stops a device, a new press waits
for the start slot without blocking the main thread.

The state machine is the authority for automatic delivery. Its effects can
cancel old work, discard audio, or let an older recognizer finish for explicit
held delivery. The older work retains its own destination. A stopped session
relinquishes the microphone only after its generation-pinned drain finishes.
A rapid start shortens that drain's wait and awaits teardown before acquiring
the microphone. The drain captures timing and audio-health metadata before the
recorder can be reused. Finalization consumes the PCM once and wipes it on exit.
Cancellation during model preparation also wipes any buffered PCM immediately.

A held transcript can outlive the recording that produced it. The runtime
shows its action when the current dictation settles (both on the overlay capsule
and in the status bar menu). Retry uses the original app identity and keeps the
held text if that app is unavailable or delivery fails. An unconfirmed write
requires the user to check the editor before retrying. Held transcripts are
strictly memory-resident and obey an explicit disposal policy
(`SessionRecoveryPolicy.HeldTranscriptLifetime`): they expire automatically after
5 minutes (`300 s`) of inactivity. Parking or retry failure sets a monotonic
deadline. Retry checks that same deadline before starting delivery, even when
the expiry task has yet to run. A generation guard keeps an old timer from
clearing a replacement. Held transcripts are also cleared immediately on
screen lock (`com.apple.screenIsLocked`), system sleep, screen sleep
(`NSWorkspace.screensDidSleepNotification`), user switching / session resignation
(`NSWorkspace.sessionDidResignActiveNotification`), app termination, or manual
discard (**Discard** on the overlay or **Discard Held Transcript** in the menu
bar). Clearing held text cancels any in-flight retry or pending preservation,
dismisses the held banner, and hides the menu bar recovery items while logging
only the fixed clear reason.

## Stop-to-Paste Latency

Three levers cut the time from key-up to paste.

**Energy-polled stop.** After key-up, `PostRollDecision` can end post-roll
after three consecutive silent polls. The fixed path has a 60 ms minimum and
a ceiling clamped to the configured segment bounds. The stop task pins the
capture generation before suspension and drains via
`finishStop(expectedGeneration:)`. Escape during active recording tears down
capture immediately. During post-roll it interrupts the wait and leaves the
existing stop task responsible for draining and stopping the engine.

Each wait uses the earlier of the next poll and the original stop deadline.
The deadline is shared across quiet retries. A scheduled timer can still resume
late under load. The drain trace measures queue time up to the worker's first
entry. If a backup takes over, the primary coverage check and handoff are part
of setup, and the backup's first poll starts the measured polling interval.

**SNR-aware carry-over (K-54 / Track 1E).** When `internal.latency.snrAwareEnabled` (default ON)
the ceiling and quiet gate extend per estimated room SNR and segment duration
(`PostRollDecision.ExtensionPolicy.snrAware`): room SNR from the recent waveform ring's
p95–p05 windowed energies (with `PostRollDecision.analyzeRingAtKeyUp` aligning windows to
the trailing edge of the ring so partial slices never misreport a full 20 ms quiet
window); SNR < `trustSnrDb` (12 dB default) extends toward the 1.5 s absolute backstop and
never clips; trusted rooms (≥12 dB) extend while the tail is speech-like (`floor+3 dB`
sensitive threshold) and stop after `effectiveQuietToStopMs` — 100 ms in moderate rooms, or
**65 ms** (`highSnrQuietToStopMs`) in high-SNR non-Bluetooth rooms (`snrDb ≥ 18` via
`highSnrDb`) whose tail windows sit at room floor (`≤ -45 dBFS` via
`highSnrTailPeakCapDb`), capped at 0.30× segment estimate. When the 60 ms tail window
clears after key-up, `PostRollDecision.quietStartAfterTailClear` back-dates `quietSince`
across that window so flushing the tail never double-counts against `quietToStopMs`. The
60 ms floor + 3-poll rule stay in ALL modes, except on trusted non-Bluetooth rooms where
verified pre-key-up ring silence credits down to a 15 ms hardware-flush floor (≥2
post-key-up buffer checks) and late speech resets the credit; post-roll wakes on audio
buffer arrivals (`DispatchSourceUserDataAdd`) rather than fixed sleep polling. The active
mode, room SNR, and configured `postRollMs` are appended to the `Recording timing` info
log (`postRollMode=`, `roomSNR=`) together with `PostRoll SNR-aware start/done` lines;
kill-switch OFF sets `postRollMode=fixed` + `roomSNR=0.0`. Per-key retune via
`internal.latency.snrTrustDb` / `snrAbsoluteCapMs` / `snrQuietToStopMs` / `snrHighDb` /
`snrHighQuietToStopMs` / `snrRelativeCap` / `snrFloorMarginDb` (restart required).

**Zero-alloc HAL sink capture, speculative & chunk-pipelined ASR, and single-pass DSP (Track 1C/1D/1E/1F).** `AudioRecorder`
requests a best-effort `256`-frame non-Bluetooth HAL ring buffer and attaches an `AVAudioSinkNode` to `engine.inputNode` (with `installTap` fallback) so
audio callbacks arrive at the hardware HAL slice cadence rather than coalesced ~90 ms tap
bursts, writing via reusable zeroed scratch buffers in `AudioCaptureExchange`.
The engine worker also prepares 24 deferred slots. Unexpected formats or oversized slices may still allocate. A stop or format reset invalidates copies still in flight. The hard time cap closes admission and drains already queued PCM once. The next interval starts with a fresh drop count.
The whole-buffer snapshot copies into independent storage while holding the exchange
lock. The caller can retain and wipe its copy while the render callback appends.
With `internal.latency.speculativeAsrEnabled` (default `true`) enabled,
`SpeculativeASRSession` owns the recording and post-roll watchers, pending decode,
and sealed chunks for one capture generation. The dictation runtime hands
speculation to the same session’s finalization at key-up. At capture start,
the recording captures one model, cleanup configuration, ITN span limit, and
compiled dictionary. Speculative previews, sealed chunks, the remaining tail,
and whole-recording fallback use those settings. Changes take effect on the
next recording.

1. During trusted non-Bluetooth recording, the watcher snapshots the buffer after
   ≥80 ms of quiet (`triggerTrailingQuietMs`, with 0.5–15 s of uncommitted audio)
   and starts preparation and ASR. A candidate that covers the recording from
   sample zero also runs text processing once screen vocabulary has settled.
   Finalization reuses that output only for the same vocabulary generation and a quiet tail. The reuse check estimates
   the room floor using 4,096 samples of context before the snapshot boundary.
   During recording, a peak above the reuse ceiling in the post-snapshot ring
   invalidates the pending tail even when the callback ends quietly. A later
   tail can start as soon as it meets the usual trigger criteria.
2. `ChunkedASRPolicy` seals chunks on wired and built-in mics after ≥4 s of
   uncommitted audio and a ≥320 ms pause, tightening to ≥160 ms at ≥12 s. On
   Bluetooth/HFP it requires ≥6 s of uncommitted audio, a ≥600 ms pause, and
   ≥160 ms of trailing quiet. At ≥12 s the Bluetooth pause threshold drops to
   ≥320 ms. A pending decode can become a sealed chunk only if it ends at or
   before the split, the ring covers the intervening audio and a separate
   sample snapshot confirms that the gap is quiet against both its own noise
   floor and the original snapshot's quiet threshold. A delayed poll can miss
   the earlier quiet background, making a soft ending look like room noise.
   If either check fails, Kalam decodes the complete chunk through the split.
   Finalization uses `ChunkedSeamReDecoder` and `PauseSeamPlanner`
   (modeled in `app/docs/specs/PauseChunkSeamRedecode.tla`) to keep contiguous
   `SealedChunkResult` sample spans, repair `?` boundaries across adjacent chunks
   (and across a trailing `?` chunk plus spoken tail), and fail closed to
   whole-clip ASR on any failed chunk, empty/no-speech seam, or error. To keep
   seam repair off the key-up critical path:
   - When an interior sealed chunk finishes with `?` and its adjacent successor
     is already sealed, `SpeculativeASRSession` schedules a bounded `.utility`
     background pre-decode (`predecodedSeams`, up to 6 entries, ≤30 s each)
     which `ChunkedSeamReDecoder` reuses on exact `Range<Int>` match with zero
     key-up ASR.
   - When the last sealed chunk ends in `?`, `SpeculativeASRSession` extends
     speculative tail decoding from that chunk's `lowerBound` in a dedicated
     `extendedPendingTail` slot (separate from plain `pendingTail`/`parkedTails`,
     bounded by `PauseSeamPlanner.defaultMaxSeamSamples` = 30 s) so a clean
     key-up skips both the tail probe and merged seam ASR.
   `ChunkTranscriptJoiner` lowercases bogus mid-sentence chunk-start capitals
   when joining chunks (`allowNLTaggerFallback: false`,
   `guardTitleCaseFollower: true`, preserving acronyms, `I`, proper-noun
   initials, and Custom Dictionary `protectedLeadingWords`). `KalamTextEngine`
   preserves aligned token pauses within each decode and uses each decode's own
   clock; a chunk boundary alone supplies no pause evidence. See the
   [chunked text timing experiment](experiments/chunked-transcript/README.md).
3. `BatchWindowReusePolicy` schedules previews at 16 seconds of uncommitted
   audio and then after each additional 13 seconds. The preview actor
   snapshots new PCM plus any incomplete 20 ms analysis window and retains RMS,
   peak and prepared PCM from earlier previews. It recomputes the adaptive
   trim and gain from the combined statistics, retaining the byte-identical
   prepared prefix and reading older raw samples only when the new plan needs
   them. The speech gate uses the same energies as full preparation.
   FluidAudio receives contiguous prepared PCM and caches only exact decoded
   windows through `BatchWindowReuseContext`. Key-up cancels the preview without
   waiting for it and prepares final PCM adaptively. The context is eligible
   only for the matching uncommitted segment and padding. Sealing a chunk
   discards its preview state. Kalam wipes its preview PCM on replacement or
   cancellation, after any in-flight decode releases it.
4. If key-up has no pending decode, the post-roll watcher analyzes the first
   available snapshot and retries on fresh audio callbacks. On wired and built-in
   mics it can start immediately with ≥40 ms of quiet, after ≥5 ms if energy
   falls ≥12 dB from the prior peak to ≤−40 dBFS, or after ≥15 ms with ≥20 ms of
   quiet. Bluetooth/HFP requires ≥90 ms and ≥40 ms of quiet to allow the codec
   to drain. All paths require sufficient SNR and uncommitted audio.

`SilenceTrimmer.trimAndNormalizeWithEnergies` computes per-window
RMS energy once via `vDSP_svesq` and passes the normalized energy array directly to
`SpeechQualityGuard.diagnose(energiesDb:)` inside `AudioPreparation`.

**Multifunction `encoderLadder` packaging (`1F-2`).** `ASRService` detects multifunction
`encoderLadder` functions (`encoderLadderBucketSeconds`) at model load and warms all present
buckets (`warmUpSampleCounts(forLadderSeconds:)`). Offline model packaging to assemble a
multifunction `0.6b-v2` `Encoder.mlmodelc` from per-bucket `3 s / 7 s / 15 s` `.mlpackage`
exports lives in `scripts/export-parakeet-v2-encoder-ladder.py` (`coremltools >= 8.0` required).

**Escape cancellation.** AppDelegate installs the local and global monitors once at launch. They remain installed while idle. With the Escape preference enabled, either keyboard monitor
can cancel a recording, finalization, or transcription. A late result from a canceled
recognizer cannot reach automatic paste or become a held transcript. If text was already
committed, Escape stops automatic delivery and presents the held transcript for the
recorded destination. Escape always abandons a pending microphone start.

**Session privacy.** Screen lock, system sleep, screen sleep and session resignation discard active and pending text, clear screen vocabulary and cancel retries. The security transition never preserves an insertion for later. The activation deadline includes the application activation request. When relaunching, a failed dictionary flush aborts launch and returns ownership of the shortcut to the current process.

**Destination-safe delivery.** Recording start pins the destination PID and resolves
the focused AX element. Successful resolution skips the separate AX wake read.
If resolution fails, the best-effort wake uses the pinned PID and leaves the element
unset. At key-up, the session retains the recorded app and element. Once recognition finishes,
Kalam checks Secure Input before prefetching a clipboard snapshot for non-AX
or force-paste targets with more than 200 UTF-16 units. Cmd+V snapshots on
demand if prefetch was skipped or the clipboard changed. Successful short
Unicode insertion needs no snapshot.

Native AX insertion has no modifier delay. Before key events, including after
reactivation and on retry, Kalam checks live HID modifier flags. The clean
frontmost path credits elapsed work toward a floor capped at 12 ms. Held
modifiers get up to the greater of the configured delay and a provisional
250 ms, polled every 10 ms. Kalam rechecks focus, destination, Secure Input
and modifiers before each Unicode burst and Cmd+V post. Persistent modifiers
hold the transcript for retry. An interrupted partial write is unconfirmed.

A single 750 ms deadline covers AX attribute names, roles and parent traversal.
Classification resets the target timeout before returning. The baseline,
caret prefix, insertion and verification each set an independent timeout
of 750 ms by default. If the worker cannot set the timeout before a write,
it stops before dispatch. A successful write without a readable initial
value remains unconfirmed and cannot trigger an automatic second paste.
Web content skips AX writes. If classification is incomplete, Kalam skips
formatting and AX writes for the attempt, even after reactivation. Key events
then require a known focused field that passes destination and security checks.
The optional PID-posted Cmd+V path can fall back to a global post after a refusal.
Unicode event chunking uses cooperative async 4 ms pacing between ≤64-unit bursts.

**Smart spacing and mid-sentence continuation casing.** Readable values require no extra AX calls.
`PasteService.insertAndVerify` reuses the `(value, selection)` baseline already fetched by
`AccessibilityWorker.prepareInsert` and calls `SmartSpacing.adjust` (in `KalamTextEngine`).
Web, forced and unconfirmed retry routes request only the selection and a bounded
prefix for formatting. On those routes and when the native value is unavailable,
the worker requests up to 80 UTF-16 units before a collapsed caret via
`AXStringForRange`. Unsupported or wrong-length replies skip spacing. A prefix
cannot verify a write. The validated search subrole triggers removal of a single
final period, preserving ellipses and a standalone period.

At a collapsed caret (`selection.length == 0`, `location > 0`), it inserts one leading space
when the preceding character is a letter, digit, emoji, sentence/closing punctuation, or
closing quote (with CJK-aware boundary rules) and the dictated text does not begin with
whitespace or closing punctuation. It never double-spaces, never alters non-empty selections,
and never reads secure or password fields (rejected before `prepareInsert`). When the text
before the caret ends mid-sentence (skipping horizontal spaces only, never crossing newlines,
sentence terminators, bullets, or opening quotes), plain title-case leading words are
lowercased via a closed glue-word fast path plus an in-process bounded `NLTagger([.nameType, .lemma])`
context check, while protecting `I`/`I'…`, acronyms, camelCase, a built-in everyday-word
brand list, and capitalized Custom Dictionary replacement words (precomputed in
`TranscriptPostProcessor.protectedLeadingWords`). On definitive AX refusal, the adjusted text
carries into Unicode/Cmd+V fallbacks without re-reading AX; late `axFallback` and
`HeldTranscript.deliver` retries always start from raw `text` so spacing is never double-applied.

**VS Code editor limitation.** In VS Code 1.151.1 on macOS 27.3, the default
editor exposed an empty `AXValue` and a collapsed selection at offset zero at
columns 1, 7 and 20. This is indistinguishable from an empty editor. Preserve
the transcription without adding a space or changing its first word. Never
infer a prefix from earlier dictations or change the user's editor settings.
The Find field and a separate editor profile with `editor.accessibilitySupport`
set to `on` exposed usable context. Apply the same per-field checks there.
`testWebEditorWithEmptyValueAndZeroOffsetPreservesTranscription` covers the
default editor response.

**AX verification and recovery.** Kalam sets `kAXSelectedTextAttribute` and compares the
full document readback to the expected edit when the UTF-16 selection range is
available. It compares the original prefix, inserted text, and original suffix
directly when their UTF-8 bytes match and uses Swift's canonical string comparison
otherwise. NSString-backed values use bulk UTF-8 conversion before verification.
Counts, selection, and a local range cannot detect an edit elsewhere in
the document. With no usable selection, confirmation requires the whole value to
have changed to the transcript. Readback starts immediately and uses escalating
backoff up to a 120 ms total sleep budget. If the original value is unreadable,
a successful write is immediately unconfirmed.

A definitive refusal can fall through to the next insertion method. An ambiguous AX
write or uncertain readback, including cancellation during verification, stops automatic
delivery. The held transcript prompts the user to check the original editor before
retrying. An explicit retry stays bound to the recorded app and retains the transcript
if the app has quit or delivery fails. A secure text-field subrole or either global
secure-input check blocks insertion. The per-element AX timeout can be set through
`internal.paste.setVerifyTimeoutOverrideMs`.

**Crash recovery (K-57) — REMOVED 2026-10-02 (owner: no audio persistence, even
across crashes).** Audio lives in memory only: capture buffers are `secureZero()`'d
after use and nothing is ever written to disk. The former opt-in retention stack
(`Support/FileLayout`, `Support/CAFStreamWriter`, `Support/RetentionPolicy`,
`Services/RecoveryScanner`, `AudioRecorder` begin/endRetention,
`AudioCaptureExchange` retention sink, `Settings` toggle, `RetentionTests`) is
deleted; restore via git history if ever reconsidered. If a `recordings/`
directory predates the removal, it is orphaned data — safe to delete manually.

**Fn hotkey option + Fn-key advisor (K-58) — REMOVED 2026-10-02 (owner: Fn is an
unreliable trigger).** The `fn` preset is gone from `KeyCombination` and
`HotkeyPreset` (menu, capture already excluded keyCode 63, listener Fn paths
removed); stored Fn residue (preset raw value or legacy F12-no-mod alias)
migrates to the app default (Right Option) at load. `Services/FnUsageAdvisor` +
tests + launch/active/Karabiner observers + `OverlayAction.openKeyboardSettings`
+ `SystemSettingsDestination.keyboard` removed with it (the advisor only
protected Fn users). Stale `fnAdvisor.*` defaults keys are inert. Restore via
git history if ever reconsidered.

**Fused trim stage.** `AudioPreparation` takes ownership of the captured PCM and runs
trimming, normalization, and the speech-quality check off the main actor. On the early-exit
stop path, `AudioRecorder.finishStop` drains samples and decouples `AVAudioEngine.stop()`
to the next main-actor turn so preparation and ASR start immediately.
`SilenceTrimmer.trimAndNormalize` performs endpointing (`vDSP_maxmgv` peak scan,
`vDSP_svesq` window RMS energy) + peak normalization in one output pass via vDSP,
semantically identical to the legacy two-pass `normalizePeak(trim(...))` and parity-pinned.
`SpeechQualityGuard` runs on the normalized clip; its window-vs-percentile comparisons are
offset-invariant, so normalization cannot change its verdict.

## Dictionary Behavior

- **Storage**: `~/Library/Application Support/Kalam/user_dictionary.json`
- Settings edits one entry by ID. Each edit compiles one replacement snapshot and
  schedules a save. Pending edits flush during orderly termination and before
  the replacement process starts on relaunch.
- Opening Settings leaves a valid empty dictionary on disk. The one-time
  migration still enables legacy disabled rules.
- Recovery creates a timestamped, unique sibling `.bak` without overwriting
  older backups. Failed recovery protects the original and keeps edits in
  memory. Import reports a failed save and can retry unchanged entries.
  Pending edits that cannot be saved prevent relaunch and restore the shortcut.
- **Smart Match (Default)**: Automatically handles capitalization mimicry, plurals, and possessives.
- **Rules Pipeline**:
  - Phrase rules first (longest trigger first)
  - Word rules second (longest trigger first)
- **Features**:
  - **Live Examples**: Real-time "Covers:" preview showing full mappings (e.g. `apple → orange`).
  - **Intelligent Mimicry**: Distinguishes between generic Title Case (auto-lowercased when source is lowercase) and Mixed Case brands (e.g. `iPad`, `Main St`) which are always preserved.
  - **Literal Matching**: Optional mode for exact text and casing requirements.
  - **Enforced Defaults**: Whole Word and Suffix Matching are active by default for standard word rules.

## Text Cleanup Behavior

`TextCleanupEngine` runs deterministic, local-only text transforms with feature flags;
`ValidationGate` validates raw-vs-cleaned divergence inside `KalamTextEngine` (length
0.18…1.65, containment ≥0.30, trigram ≥0.05; all 13 goldens accept). Hex protects dictionary terms during decoding and leaves compound joining to the stages after validation.
A final rejection silently returns the filtered ASR text and skips ITN and dictionary processing. Rewrites driven
by a fired backtrack cue bypass the gate: a self-correction cue is explicit user
intent to discard, so heavy deletion there is the requested outcome, not divergence.
`TranscriptPostProcessor` exposes `gateVerdict`/`gateMetrics`/`gateRawFallback`
and logs `ValidationGate verdict=` with the transcription summary.

`TextCleanupEngine` flags:

- `removeFillers`
  - Removes common fillers and elongated variants (`ummm`, `uhhh`)
- `backtrack`
  - Removes prior clause when a correction cue appears (`scratch that`)
- `listFormatting`
  - Detects short spoken sequences with numeric markers and rewrites to numbered lines
- `punctuation`
  - Fixes spacing around punctuation and collapses repeated punctuation
- `hexCleanupEnabled`
  - Defaults to on for eligible English text with a verified `cleanup-v3/` model. An existing saved value takes precedence, including `false` written by older versions during unrelated settings saves. Installing, verifying or replacing a model never resets this preference. When `punctuation` (default ON) is also enabled, Kalam runs `HexRepunctuationPreparer` and routes Hex in `.parakeet` mode so Hex punctuates full sentences cleanly (preserving proper nouns, URLs, currency, abbreviations, exclamations, and question/answer boundaries); turning `punctuation` off preserves ASR punctuation in `.qwen3` mode.
- Always-on production polish (`TextCleanupEngine.production(...)`, §2.4)
  - `ProtectedSpanDetector` preserves `.link`, `.date`, and `.phoneNumber` spans across punctuation normalization, leading sentence capitalization, and boundary repair; `.date` is deliberately excluded from `ASRFormatPolish` clock-time normalization and `ProperNounRestorer`'s block list so `"10.30 a.m."` and `"monday"` / `"january"` still normalize cleanly.
  - `ASRFormatPolish` removes dangling pause commas after unambiguous conjunctions (guarding parenthetical asides and discourse starters), normalizes dot/space 12-hour clock times with explicit meridiem (`10.30 a.m.` → `10:30 a.m.`, `9.15am` → `9:15 am`, `10 30 a.m.` → `10:30 a.m.`), and normalizes spelled-out honorifics (`mister`/`missus` before capitalized surnames → `Mr.`/`Mrs.`). The clock rule skips currency amounts even with a space after the symbol, signed values and timestamp suffixes. Gated on `configuration.punctuation && linguisticPolish`; skips `.link`/`.phoneNumber`/case-sensitive custom dictionary triggers.
  - `ProperNounRestorer` restores unambiguous lowercase days, 9 unambiguous months, unambiguous languages, and `NLTagger`-verified places (`properNounEdits`, included in `totalEdits`), skipping `.link`, `.phoneNumber`, code/paths, personal names, ambiguous words (`march`, `may`, `august`, `turkey`, `china`, `polish`), and case-sensitive custom dictionary triggers.
  - Expanded `SentenceBoundaryRepair` merges false mid-sentence pause periods after unambiguous prepositions, determiners/possessives, and conjunctions while blocking phrasal-verb particles, wh-question stranding, auxiliary ellipsis, protected spans, chunk boundaries, and acoustic pauses `>= 0.35 s`.
  - `ValidationGate` allows short (`<= 5` raw tokens) order-preserving single-token edits with high containment (`>= 0.65`) and tight length ratio (`0.65...1.35`) so honorific/time fixes in 3–5 word utterances are not falsely vetoed on trigrams.
  - Shares a single lazy local `NLTagger` per `clean(...)` call and reuses shifted `ProtectedSpan`s across passes (`~0.57 ms` Release / `~0.60 ms` Debug p50).
  - Formal model: `docs/specs/TextCleanupPolish.tla` / `.cfg`, exhaustively verified by `TextCleanupPolishModelTests` (64 terminal states, 5 fault-injection pins).

### Cleanup examples

`removeFillers`

Input:

```text
um I think we should ship on friday you know
```

Output:

```text
I think we should ship on friday
```

`backtrack` (`scratch that`)

Input:

```text
send this now scratch that send it tomorrow
```

Output:

```text
send it tomorrow
```

`backtrack` (`no`)

Input:

```text
book me tomorrow no book me Friday
```

Output:

```text
book me Friday
```

`backtrack` (`scratch that`)

Input:

```text
I want to leave at five scratch that make it six
```

Output:

```text
make it six
```

`listFormatting`

Input:

```text
plan is one gather logs two isolate bug three ship fix
```

Output:

```text
plan is
1. gather logs
2. isolate bug
3. ship fix
```

`punctuation`

Input:

```text
hello ,world!!this is fine
```

Output:

```text
hello, world! this is fine
```

## Configuration

UserDefaults keys include:

- `general.muteWhileRecording` controls muting for supported speakers. Playback continues.
- `pttHotkey.activationMode`
- `pttHotkey.keyCombination`
- `pttHotkey.key`
- `pttHotkey.modifiers`
- `models.asrVersion`
- `models.ultraLanguages` stores selected Ultra languages. Empty means Auto. Changes take effect on the next recording without reloading the model.
- `models.ultraAlternateChunking` defaults to off. It reloads the active Ultra manager with FluidAudio's alternate chunking probes for long no-mel batch decodes. The probes can add processing time.
- `models.modelLibraryBookmark` (security-scoped bookmark for local model library folder)
- `internal.latency.enableStageTiming` (`Bool`, default `true`)
- `internal.latency.startStageTiming` (`Bool`, default `true`)
- `internal.latency.postRollMinMs` (`Int`, default `100`)
- `internal.latency.postRollMaxMs` (`Int`, default `150`)
- `internal.latency.pasteDelayShortMs` (`Int`, default `50`)
- `internal.latency.pasteDelayLongMs` (`Int`, default `80`)
- `internal.latency.snrAwareEnabled` (`Bool`, default `true`) — kill-switch for K-54
- `internal.latency.snrTrustDb` (`Float`, default `12`)
- `internal.latency.snrAbsoluteCapMs` (`Int`, default `1500`)
- `internal.latency.snrQuietToStopMs` (`Int`, default `100`)
- `internal.latency.snrRelativeCap` (`Float`, default `0.30`)
- `internal.latency.snrFloorMarginDb` (`Float`, default `5`)
- `internal.latency.speculativeAsrEnabled` (`Bool`, default `true`) — speculative pre-key-up ASR on trailing pause
- `internal.paste.setVerifyTimeoutOverrideMs` (`Int`, default `0` unset) — K-56 per-reference SET+verify override (1.2–1.5 s when set)
- `retention.enabled` — REMOVED with K-57 (2026-10-02); no writer remains, a stale key is inert
- `validationGate.isDegraded` / `validationGate.trips` / `validationGate.successStreak` — REMOVED with the K-55 auto-degrade cut (2026-10-02); the silent reject→raw fallback keeps no persisted state
- `textCleanup.enabled`
- `textCleanup.removeFillers`
- `textCleanup.backtrack`
- `textCleanup.listFormatting`
- `textCleanup.punctuation`
- `textCleanup.hexCleanupEnabled`
- `textCleanup.grammarMode` / `textCleanup.grammarTimeoutMs` — REMOVED (legacy stored keys are ignored harmlessly)

## Model Setup

Kalam supports Parakeet TDT models and Cohere Transcribe 2.0 Nano for on-device transcription. Models are loaded from a local folder you choose.

### Quick Setup

1. **Open Onboarding or Settings**
   
   Launch the app (or select "Complete Setup" from the menu bar).
   The **guided onboarding** will walk you through folder selection and model downloading.

2. **Choose a model folder**

   Select or create a folder to store your models, e.g., `~/Models/FluidAudio`.
   This folder will store all your downloaded models.

3. **Download a model**
   
   Install the Hugging Face CLI (one-time):
   ```bash
   brew install hf
   ```
   
   Then download a model:
   ```bash
   # Parakeet TDT v2 - English default
   hf download FluidInference/parakeet-tdt-0.6b-v2-coreml \
     --include "Preprocessor.mlmodelc/*" "Encoder.mlmodelc/*" \
     "Decoder.mlmodelc/*" "JointDecision.mlmodelc/*" "parakeet_vocab.json" \
     --local-dir ~/Models/FluidAudio/parakeet-tdt-0.6b-v2
   
   # Parakeet Ultra - 25 European languages
   hf download FluidInference/parakeet-ultra-coreml \
     --include "Preprocessor.mlmodelc/*" "Encoder.mlmodelc/*" \
     "Decoder.mlmodelc/*" "JointDecisionv3.mlmodelc/*" "parakeet_vocab.json" \
     --local-dir ~/Models/FluidAudio/parakeet-ultra

   # Cohere Transcribe 2.0 Nano - 14 global languages (auto-detect)
   hf download FluidInference/cohere-transcribe-2.0-nano-coreml \
     --include "q8/cohere_encoder_v3.mlmodelc/*" "q8/cohere_decoder_cache_external_v4.mlmodelc/*" \
     "q8/cohere_alignment_head.mlmodelc/*" "q8/vocab.json" "q8/alignment_tokenizer.json" \
     --local-dir ~/Models/FluidAudio/cohere-transcribe-2.0-nano
   ```
   
   The `--local-dir` path must name the model’s root folder inside the library you chose in Step 1 (Cohere Transcribe 2.0 Nano places its files under `cohere-transcribe-2.0-nano/q8/`).

4. **Select the model** (Settings → The engine → Step 3)

Onboarding copies the command for the user to run in Terminal; Kalam does not execute shell commands or download model files itself. The generated `--local-dir` destination is POSIX shell-quoted, so spaces, apostrophes, Unicode, and shell metacharacters in a selected folder remain data rather than command syntax.

Kalam itself has no outgoing-network entitlement and processes dictation locally. That does not make a user-run `hf` or Homebrew command offline: those commands may contact their external services.

Saved Parakeet TDT v3 selections migrate to Parakeet Ultra. Kalam keeps the selected library and any v3 files in it. If Ultra is missing, use the setup command in **Settings → The engine** to add the `parakeet-ultra` folder to that library.

### Engine Backends & Cohere Behavior

`Services/ASRService.swift` abstracts engine inference behind `ASRBackend` (`ParakeetASRBackend` via `AsrManager`, and `CohereASRBackend` via `CoherePipeline`).

- **Parakeet (v2, Ultra, 110M):** Uses `AsrManager`, optional `BatchWindowReuseContext` mid-hold preview reuse, and multifunction encoder ladder warmup when present.
- **Cohere Transcribe 2.0 Nano (`cohere-2.0-nano`):** Uses `CoherePipeline.loadModels(model: .transcribe2Nano, wordTimestamps: true)` and `transcribeLong` with `language: nil` (automatic language detection across 14 languages), `.pauseAligned(maxSeconds: 20)` chunking on >35 s audio, and `transcriptMode: .clean` when Kalam's filler removal is active (`textCleanup.enabled && textCleanup.removeFillers`), or `.verbatim` otherwise. Window-reuse preview priming is skipped because `CoherePipeline` pads to a fixed 35 s encoder window.

### Required Files

Each Parakeet model folder must contain:
- `Preprocessor.mlmodelc/`
- `Encoder.mlmodelc/` (the 110M model has a fused encoder)
- `Decoder.mlmodelc/`
- `JointDecision.mlmodelc/` for v2 and 110M, or `JointDecisionv3.mlmodelc/` for Ultra
- `parakeet_vocab.json`

The Cohere Transcribe 2.0 Nano folder (`cohere-transcribe-2.0-nano/q8/`) must contain:
- `cohere_encoder_v3.mlmodelc/`
- `cohere_decoder_cache_external_v4.mlmodelc/`
- `cohere_alignment_head.mlmodelc/`
- `vocab.json`
- `alignment_tokenizer.json`

### Why Not the Full Repo?

The `--include` flag downloads the required files. Plan on about 450 MB for v2, 630 MB for Ultra, 220 MB for 110M, or 560 MB for Cohere Transcribe 2.0 Nano.

## Dependencies

SwiftPM packages:

- `FluidAudio` (ASR integration), pinned to `0.18.7` in `Kalam.xcodeproj/project.pbxproj`. It supplies the NeMo Text Processing 0.3.4 binary used for ITN.
- `HotKey` (global hotkeys), pinned to `0.2.1` in `Kalam.xcodeproj/project.pbxproj`
- transitive packages pinned in `Kalam.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`

Dependency updates should be deliberate: update the exact version in the Xcode project, resolve packages in Xcode, commit the regenerated `Package.resolved`, and require a full documented test pass before merging.

System frameworks:

- `SwiftUI`, `AppKit`
- `AVFoundation`
- `ApplicationServices`
- `CoreAudio`, `AudioToolbox`
- `NaturalLanguage` (used for word tokenization in cleanup and `HexLanguageGate`)

## Inverse Text Normalization (ITN)

ITN is enabled by default and converts spoken forms to written forms.

- `two hundred` -> `200`
- `five dollars and fifty cents` -> `$5.50`
- `test at gmail dot com` -> `test@gmail.com`

Kalam's `NemoTextProcessing.swift` wrapper calls the C API from FluidAudio's bundled XCFramework.
If the module is unavailable, the app skips ITN and continues with cleanup and dictionary processing.

ASR → optional deterministic or verified Hex cleanup → optional ITN → optional screen vocabulary (disabled in 1.6) → dictionary replacements → caret formatting and delivery. Cleanup controls ITN. A saved Hex opt-out wins even with verified assets.

## Onboarding State And Reset

The onboarding deck is a presentation layer over `OnboardingFlowController`; it does not own a second workflow or persistence schema. The four live requirements are Microphone, Accessibility, AI model, and Hotkey. Informational and model-acquisition cards are skipped when the current snapshot is already ready, while repair mode opens at the first broken requirement.

`OnboardingStatusSnapshot.evaluate(...)` is the status seam. A card action never marks a requirement complete by itself; the controller invokes the real permission/configuration action and the app refreshes the snapshot through `refresh → prepareRuntimeIfPossible → refresh`. The final card shows the setup summary immediately. After 300 ms of waiting it shows progress beside the pending microphone or model, with additional guidance at 5 and 15 seconds. Only a runtime failure offers retry and input or model selection. Once all four requirements, audio and ASR are ready, the card shows the configured shortcut instructions and **Done**. Done closes onboarding without starting a recording.

An empty priority list follows the current Mac input. An explicit list selects the first available device in priority order. Backup takeover leaves priorities intact. Rows with the same name show transport and channel count when available. The optional input check opens a separate AVFoundation session for up to ten seconds and reads only channel power. It stops on selection or device changes, when the card or window loses focus through navigation, when dictation takes over, and when permission or capture fails.

The DEBUG reset clears onboarding progress and the model-library bookmark. It leaves model files on disk. Confirming a shortcut persists the registered configuration. Settings and onboarding share `internal.hasConfirmedHFCLIInstall` and migrate an earlier positive `engine.hfCLIConfirmed` once.

## Sandbox, Network, And Permissions

The app target is sandboxed. It has audio-input and accessibility entitlements and no outgoing-network entitlement, so models must be acquired outside the app and selected from local disk. Paste, AX, and manual CoreAudio ducking are still runtime-verified because target applications, permissions, and output devices differ.

Required:

1. Microphone (audio capture)
2. Accessibility (caret positioning and synthesized paste events)

## Headless testing (no Xcode)

Deterministic cleanup and dictionary logic is extracted into a local SwiftPM package at `Packages/KalamTextEngine/`. These tests use **Swift Testing** (`@Test` / `#expect`) and can run on a VM without Xcode.

### Prerequisites

```bash
brew install swift
```

Use the brew Swift toolchain (`/opt/homebrew/opt/swift/bin/swift`), not Apple CLT (`/usr/bin/swift`) which lacks XCTest.

### Run

```bash
./scripts/test-engine.sh
```

Override the toolchain:

```bash
SWIFT_TOOLCHAIN=/path/to/swift ./scripts/test-engine.sh
```

### What runs locally vs Xcode-only

| Scope | Runner | Location |
|---|---|---|
| Filler removal, backtrack, lists, punctuation | `./scripts/test-engine.sh` | `Packages/KalamTextEngine/Tests/` |
| Dictionary compilation and case mimicry | `./scripts/test-engine.sh` | `Packages/KalamTextEngine/Tests/` |
| Hex decoder, language gate, hybrid pipeline | `./scripts/test-engine.sh` | `Packages/KalamTextEngine/Tests/` |
| ITN, ASR, onboarding, full integration | `xcodebuild test` (Xcode only) | `KalamTests/` |

## Build / Run (Xcode)

Requirements (project settings):

- macOS deployment target: `14.6`
- Swift language version: `6.0`
- Xcode 16.0 or newer (CI runs Xcode 26.6)

Swift 6 concurrency posture: ASR mutable state is actor-isolated in `Kalam/Services/ASRService.swift`, paste execution is main-actor isolated in `Kalam/Services/PasteService.swift`, and the dictation flow no longer uses `Task.detached` to capture app/runtime objects. New background work should either live behind an actor boundary or capture only immutable `Sendable` values.

Open `Kalam.xcodeproj`, run the `Kalam` target.

Local CI/test command (does not require a personal signing identity):

```bash
xcodebuild test -project Kalam.xcodeproj -scheme Kalam -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO
```

The debug XCTest host registers runtime defaults and enforces offline mode
without starting onboarding, app activation or device monitoring. For a
separate smoke test with normal app startup, run this from `app/` on a Mac
with a graphical session.

```bash
TEST_RUNNER_KALAM_LIVE_APP=1 xcodebuild test -project Kalam.xcodeproj -scheme Kalam \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO \
  -only-testing:KalamTests/LiveAppLaunchTests/testLaunchInstallsSettingsAction
```

For the CI run, use `./scripts/ci-xcode-tests.sh` from the repository root
with xcbeautify installed. Each invocation creates its own temporary result
directory and removes it after validation and failure reporting. CI still runs
three recorder deadline tests first in a fresh host
(`TEST_RUNNER_KALAM_AUDIO_TIMING=1`). Each test holds the same activity as
active dictation. The script checks for exactly one pass per case before
running the remaining isolated tests in a second host. A third host opts into
normal startup and must report exactly one passing launch test. It checks
offline mode, activation and the Settings action on the installed status menu
at the end of synchronous launch. It does not require microphone access or a
working global shortcut. A missing flag, skip or stale selector fails CI.
None of these runs retries failures.

On a signed developer machine, repeat without `CODE_SIGNING_ALLOWED=NO` before release signing.

The engine suite exercises 128 repeatable Unicode cases, including the sequence
that previously crashed the language tagger. Run the longer set locally with
`KALAM_EXTENDED_TEXT_TESTS=1 ./scripts/test-engine.sh --filter MixedInputTests`.
It covers 4,096 inputs using the same seed.

## Real-model ASR smoke tests

For the end-to-end fixture check, pass both `TEST_RUNNER_KALAM_AUDIO_SMOKE_FIXTURE`
and `TEST_RUNNER_KALAM_MODEL_LIBRARY` to xcodebuild. This runs the supplied
audio through V2 with an isolated integrity store and empty dictionary.
An explicit fixture that cannot load its model fails the test.

With local V2 or Ultra models, the dictionary replay renders 18 synthetic
prompts using the installed Samantha voice into a private temporary folder.
It compares exact and Smart rules on identical recognition output, reports
counts and removes the files. For the optional language polish comparison,
set `TEST_RUNNER_KALAM_NL_POLISH_BENCH=1` and point
`TEST_RUNNER_KALAM_FLUIDAUDIO_FIXTURES` at FluidAudio's
`Tests/FluidAudioTests/ASR/Parakeet/SlidingWindow/Fixtures`. An optional
`TEST_RUNNER_KALAM_NL_POLISH_REPORT` file records metrics without transcripts.


`RealModelSmokeTests` loads the actual Parakeet CoreML model folders and transcribes a fixed TTS-generated fixture through the same `AsrModels`/`AsrManager` path `ASRService` uses — verifying the FluidAudio load path, transcription output, and the `ModelHub.offlineMode` invariant (no network entitlement) end-to-end.

Requirements:

- Model folders in `<repo>/Models/` (`parakeet-tdt-0.6b-v2`, `parakeet-ultra`, `parakeet-tdt-ctc-110m`), or any directory via the `KALAM_MODEL_LIBRARY` env var. The default run skips missing versions.
- The Ultra smoke test uses `ASRService` to verify offline initialization, speech after silence, and a longer clip with pauses.
- `fixtures/dictation_fixture.wav` (committed; regenerate with `say -v Albert "…" && afconvert … -f WAVE -d LEI16@16000 -c 1`).
- A Mac capable of running CoreML (load times vary; VMs run on CPU).

Run:

```bash
./scripts/parakeet-smoke.sh
```

To check repeated model changes, run
`TEST_RUNNER_KALAM_SWITCH_REPLAY=1 ./scripts/parakeet-smoke.sh`.
This requires V2, Ultra and the fixture. The same runtime switches from V2 to
Ultra twice, comparing complete primary and backup results after every load.
It checks that no inference is queued and that the previous recording's audio
and watchdog have been released. Text stays in memory. Offline backup and
switch replays supply an empty display list. They check the held message
state without creating an AppKit window. Even a hidden window can accumulate
events during a long XCTest run and distort memory measurements. The overlay
tests cover rendering when a display is available or returns.

The switch flag also keeps the Debug XCTest host from launching setup, the
menu bar and global shortcuts. It still enforces offline mode, suppresses
speech library debug logs and registers the same timing defaults. Run the
ordinary test suite without the switch flag to exercise normal app startup.

Exit 0 requires a successful build and at least one passing smoke case with no failed cases. Exit 1 covers build, host and test failures, including failures after a pass. Exit 2 means the build succeeded but no smoke case ran. Check the skip count for missing versions. The runner reports case outcomes without printing transcripts. Run `python3 -B scripts/test-parakeet-smoke.py` to check reporting without loading models.

## Local dictation quality comparison

Run the same local corpus on both builds from the repository root. The corpus
directory contains numeric filenames such as `001.wav` (mono 16 kHz) and a
`manifest.jsonl` with one object per recording. Use `wav` for the filename,
`ref` for the spoken reference and `intended_text` for the written target.
Keep recordings and references outside Git. Use a local Hex library containing
the verified `cleanup-v3` directory and a local ASR library with both V2 and Ultra.

```bash
TEST_RUNNER_KALAM_QUALITY_CORPUS=/path/to/corpus \
TEST_RUNNER_KALAM_MODEL_LIBRARY=/path/to/Models \
TEST_RUNNER_KALAM_HEX_LIBRARY=/path/to/hex-library \
xcodebuild test -project app/Kalam.xcodeproj -scheme Kalam \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO \
  -parallel-testing-enabled NO -only-testing:KalamTests/OfflineQualityReplayTests
```

Check for two model summaries and the expected clip count. A skipped test gives
no quality result. The test reports counts only and fails if Hex never runs.
Stage 0 compares recognition with the spoken reference. Stages 1 and 2 compare
deterministic cleanup and Hex respectively with the written target. Both use
an empty dictionary. Compare like stages using total edits divided by total
reference words. A rejected clip counts as a deletion of every reference word.

Each `Quality` row gives the model, zero-based manifest index, stage, word count,
edit count and match flags for the first word, last word, punctuation sequence,
numeric sequences, English month and day, and clock times. Format flags are
−1 for absent targets, 0 for a mismatch and 1 for a match. Punctuation
comparison ignores positions relative to words. The separate summary field
`commas=matched/produced/reference` counts a match only after the same word
in the minimum-edit alignment. A comma immediately after closing quotes or
brackets belongs to the preceding word. Whitespace ends that search.
Case is ignored. Commas between digits are
excluded on both sides. Divide matches by produced commas for precision and
by reference commas for recall. A zero denominator gives no estimate.

Each `Formatting` row compares the output against the **written** target at
every stage, including raw recognition. It gives the manifest index, stage
and three flags for numeric sequences, dates and clock times. These use the
same flag values and allow thousands separators, month case, day suffixes
and a leading zero on the clock hour or calendar day to differ. They compare
explicit years, AM/PM, attached signs, currency symbols and percentages.
They do not infer a time or convert words to numbers. Treat these as diagnostics.
The strict scores above remain the comparison baseline.

This test excludes capture, speculation and delivery to other apps.

## Release verification

Use the [offline dictation benchmark](experiments/ending-replay/BENCHMARK.md) to compare the same clips and model on two revisions. Keep measured microphone and insertion timings separate from offline decoding. PR and release CI check the scorer and shared Swift sources. The actual model replay runs locally with user-provided weights.

1. Match the production marketing version to the intended tag and add reviewed notes under `app/docs/releases/<tag>.md`. Run `python3 -B scripts/test-release.py` and the offline smoke suite. `ReleaseUpgradeTests` exercises a synthetic v1.5 profile with a new read-only bookmark and an isolated dictionary.
2. Build on an Apple Silicon Mac with `CI=true ./build.sh`. The optional `KALAM_PACKAGE_CACHE` points at a populated Xcode SourcePackages directory. The default build is ad-hoc signed. Use a separate Apple Development identity for hands-on test variants and never transfer TCC permissions or model bookmarks.
3. Run `python3 scripts/verify_release.py build/Kalam.dmg --tag v1.6` with the intended tag. The verifier mounts the final image read-only and checks the Applications link, architecture, signed identity, version, runtime, microphone, file permissions, sandbox and network restrictions. A tag mismatch or missing notes stops publication. A branch dispatch checks the packaged version without publishing.
4. In a disposable test account, check an in-place upgrade from the previous release. Confirm the shortcut, dictionary, model folder and preferences after relaunch. Check a complete single insertion into a blank native editor and a browser field. With backup enabled, disconnect only the primary USB microphone during a phrase, finish speaking, reconnect, then repeat. Lock and unlock between attempts, sleep and wake, and verify the next recording. Record counts, timing and outcomes only.
5. On a CI failure, inspect the serial Xcode step for the build and formatter statuses and failed case identifiers. A run with no assigned runner never exercised the code. Investigate failing assertions before rerunning. Keep raw result bundles local.

## Golden corpus and pipeline harness

Two mechanisms sit above the unit tests, for cases where a pass/fail assertion per rule is not enough.

### `app/KalamTests/engine_golden_tests.json`

The shared golden corpus: named input/expected pairs covering nested backtracks, false-positive list markers, mixed ITN, and aggressive punctuation. One JSON file, read by both runners:

- `KalamEngineIntegrationTests` loads it from the test bundle and asserts every case end to end through the full pipeline.
- `ValidationGateTests` loads it from disk and asserts every case **accepts** — the corpus doubles as the invariant that the gate never vetoes legitimate cleanup.

Because the corpus is shared, a cleanup change that improves one rule and regresses another shows up as a single named failure rather than a pile of individual assertions. Each entry carries a `description` explaining what it pins down; keep those accurate when adding cases.

Use `TranscriptPostProcessorTests` for pipeline fixtures and `scripts/test-engine.sh` for headless text tests.

## Repository layout

```
app/                              macOS app (Swift 6, AppKit + SwiftUI)
app/Kalam/                        app source
app/Kalam/Services/               ASR, audio, hotkey, paste services
app/Kalam/Settings/               settings window map/dive panes
app/Packages/KalamTextEngine/     cleanup engine + dictionary compiler (SwiftPM)
app/KalamTests/                   XCTest target, includes the golden corpus
app/docs/                         this guide, SECURITY.md, CODEBASE_MAP.md
app/docs/plans/                   HTML design studies, local-only (gitignored)
scripts/test-engine.sh            headless engine tests, no Xcode required
scripts/capture-readme-visuals.sh regenerates the README images
scripts/parakeet-smoke.sh         real-model ASR smoke tests
landing-page/                     Vite/React marketing site
assets/readme/                    generated README images (see below)
```

## README visuals

`README.md` uses images generated from the HTML design studies rather than hand-maintained screenshots, so the marketing images cannot silently drift from the approved designs.

```bash
./scripts/capture-readme-visuals.sh            # capture everything
./scripts/capture-readme-visuals.sh --measure  # print target sizes only
KEEP_WORK=1 ./scripts/capture-readme-visuals.sh  # keep the generated HTML variants
```

The script finds a Chrome binary (`CHROME_BIN`, then the local Playwright cache, then a system install), isolates one element per study, screenshots it at 2x, and writes to `assets/readme/`. `ffmpeg` assembles the hero animation; without it the stills are still produced and only the animation is skipped.

### The hero is an APNG, not a GIF

GitHub will not autoplay video and strips `<video>` from markdown, so an
animated image is the only option. APNG animates inside an `<img>` exactly like
a GIF, but keeps 24-bit colour and alpha and compresses far better, which is
what makes 20 fps affordable at the same file size as an 8 fps GIF. It is
encoded with `-f apng -plays 0` (`-f` is required; a `.png` target otherwise
goes to the `image2` muxer, which refuses more than one file). `num_plays=0` is
the infinite loop.

### The README logo is not the brand logo

`assets/quill-logo.png` is a black silhouette, so it disappears against a dark
background. A `<picture>` with `prefers-color-scheme` looks like the fix but is
not: **GitHub drives its theme from `data-color-mode`, not the OS media
query.** Someone with GitHub set to Dark on a light-mode OS renders the light
variant on a dark page, which is exactly what happened.

So the README uses `assets/quill-logo-mark.png`, a single mark in `#2A9D5C`
(the landing page's accent green) that reads on both. It clears the 3:1
graphical contrast threshold against GitHub's light (`#ffffff`, 3.46:1) and
dark (`#0d1117`, 5.48:1) backgrounds. The black original stays as a brand asset;
`build_logo_mark` reuses its alpha and only changes the colour, so the two
cannot drift apart in shape.

If you change the brand accent, re-check both ratios before shipping rather
than trusting the dark twin to cover it.

Five things worth knowing before editing the capture script:

- **Probe scripts are injected at the end of the body, not in the head.** The studies link Google Fonts, and with no network the window `load` event never fires, so a load listener would never run.
- **Target sizes are constants, not measured.** Chrome intermittently dumps the DOM before the probe script runs, so the capture path never measures; every target's size is fixed in CSS instead. `--measure` is a diagnostic only.
- **Chrome failures are logged, not fatal.** `run_chrome` captures stderr and reports it rather than letting `set -e` abort silently.
- **The animated hero is built from clones.** The studies drive waveform bars from a `requestAnimationFrame` loop, which overwrites any inline value before paint. Clones made after that loop has registered its bars are never touched by it, so a clone keeps whatever `--h` it is given. CSS animations (the shimmer) are frozen instead with a negative `animation-delay` plus `animation-play-state:paused`. One browser launch produces every frame as a tall strip, which ffmpeg slices.
- **The waveform has to travel, not oscillate.** The app's meter is a scrolling history buffer: newest sample at the right edge, whole trace drifting left. Per-bar oscillation looks like a shimmer but not a scroll, because a symmetric envelope keeps the total energy centred no matter the phase. The generator places two travelling bumps that move from the right edge to the left, with distance measured on a circle so each bump wraps off the left and re-enters at the right; the bump goes to zero at the wrap point, so the loop seam is invisible.
- **The page background is transparent.** Captured surfaces are rounded panels; without `--default-background-color=00000000` the page background shows through as square corners that read as a stray box once the image sits on a different background in the README. The frame capture hides `body`'s existing children rather than `body` itself — `visibility:hidden` on `body` does not paint reliably headless.

After changing an indicator surface, update `app/docs/plans/kalam-indicator-v1/index.html`, then re-run the script. Three guards are deliberate: string copy must match `IndicatorStateModel.presentation(state:targetApp:)`; the rejected "H caret chip" variant is never captured; and the `held` and `blocked` states are excluded from the hero, because they are a confirmation and a permission warning and should not be a reader's first impression.

## Current Notes

- Accessibility support and synthesized event handling vary by target app.
- Clipboard restore is guarded by pasteboard text and change count so user or target-app clipboard changes are left untouched.
- Audio ducking requires output devices with settable scalar volume and is runtime-verified under sandbox.
- Cleanup, dictionary, and Hex hybrid unit tests run headlessly via `./scripts/test-engine.sh` (`Packages/KalamTextEngine/Tests/`); the remaining app integration tests run via the `KalamTests` target.
- Startup checks ITN and discards the normalized smoke output.
- End-to-end stop-to-delivery telemetry logs one privacy-safe `Interaction stages` summary per session (`captureDrainedMs`, `modelWaitMs`, `audioPrepMs`, `asrMs`, `asrQueueMs`, `asrInferenceMs`, `postProcessMs`, `axResolveMs`, `pasteSettleMs`, `dispatchMs`, `verifiedInsertMs`, `longestMainThreadStallMs`, `totalMs`, `outcome`, `recovery`, `pasteLeg`, `speculative`, `transport` via `InteractionStageMetrics` + `MainThreadStallTracker`, counts/timings/statuses only).
- `asrMs` tracks elapsed time on the release path. `asrQueueMs` and `asrInferenceMs` sum wait time and backend occupancy for completed turns attributed to this session when the summary is taken. They include speculative work before release and may overlap other stages. Do not add them to `asrMs` or total delivery time. An abandoned waiter that never got a turn contributes neither.
- **Resumed speech after pause (post-key-up causal tradeoff):** `PostRollDecision` uses `preKeyUpCredit` (down to a 15 ms hardware-flush floor when key-up occurs mid-pause) and `effectiveQuietToStopMs` (65 ms high-SNR / 100 ms moderate-SNR, back-dated across the cleared 60 ms tail window via `quietStartAfterTailClear`). Inserted pauses spanning or exceeding those quiet gates stop capture early before late resumed speech arrives; extending the gates past 100–300 ms pauses recovers capture completeness and `SpeculativeASR`/`AudioPreparation` parity at the cost of breaking the `< 65 ms` quiet-room exit contract (`ResumedSpeechEarlyStopTests` pins both behaviors).
- Zero-accuracy-loss performance roadmap beyond Track 1E + Track 1F (`1F-1` + `1F-3`) + Track 2 (2A–2D) + Mic Cache + Track 3A + 3B (parallel warm load + warmup preemption) + Track 4 (4A–4C) + Indexed Custom Dictionary + `BatchWindowReuseContext` (`> 15 s` holds): offline assembly of a multifunction `1F-2` `encoderLadder` (`3s/7s/15s`) `0.6b-v2` `Encoder.mlmodelc` using `scripts/export-parakeet-v2-encoder-ladder.py` (runtime detection & multi-bucket warmup are already wired in `ASRService`, awaiting `.mlpackage` bucket inputs + `coremltools >= 8.0`). `ShimmerDots` uses a composited layer. (`1E-5` / `parakeet-tdt-ctc-110m` stays intentionally deferred to preserve full `0.6b` accuracy.)
