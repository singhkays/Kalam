# Kalam Formal Specifications (TLA+)

This directory holds formal TLA+ models for Kalam's cross-component state machines. Swift model tests cover selected transitions and invariants. They complement TLC and do not establish hardware behavior.

## 1. Dictation Lifecycle (`KalamLifecycle.tla`)

Bridges four Swift components whose individual unit tests did not previously cover their concurrent interleavings:

| TLA+ Variable / Action | Swift Source |
|---|---|
| `pttState` (`idle` / `pending` / `recording`) | [`PTTStateMachine.swift`](../../Kalam/Services/PTTStateMachine.swift) |
| `lifecycle` (`idle` → `warming` → `recording` → `finalizing` → `transcribing` → `inserting` → terminal) | [`DictationStateMachine.swift`](../../Kalam/Services/DictationStateMachine.swift) |
| `overlayVis`, `overlayGen`, `hideGen`, `staleFadePending`, `presentedState`, `animationsActive` | [`DictationOverlayController.swift`](../../Kalam/DictationOverlayController.swift), [`IndicatorPresentationState.swift`](../../Kalam/IndicatorPresentationState.swift), [`IndicatorSurfaces.swift`](../../Kalam/IndicatorSurfaces.swift) |
| `engineRunning`, `startInFlight`, `stopInFlight`, `escapeMonitorInstalled` | [`AudioRecorder.swift`](../../Kalam/Services/AudioRecorder.swift), [`KalamApp.swift`](../../Kalam/KalamApp.swift) |

### Invariants

1. **`IdleQuietInvariant`** — When `overlayVis = "hidden"`, `presentedState = "idle"` and `animationsActive = FALSE`. When `overlayVis = "fadingOut"`, `animationsActive = FALSE`. Prevents the ~10% idle CPU leak from retained `TimelineView(.animation)` / `.repeatForever` SwiftUI surfaces inside an ordered-out `NSWindow`.
2. **`RecordingVisibleInvariant`** — While `lifecycle = "recording"`, `overlayVis = "visible"` and `presentedState = "recording"`. Prevents a stale 0.18 s fade-out completion callback (`StaleHideFadeCompleted`) from calling `orderOut(nil)` on a newly started recording capsule.
3. **`NoAudioOverlapInvariant`** — `~(startInFlight /\ stopInFlight)`. Guarantees `performStartRecording` drains `recordingStopTask` before starting a new engine capture.
4. **`IdleResourcesReleasedInvariant`** — At rest (`RestingLifecycles`, `pttState = "idle"`, no audio start/stop in flight), the engine is stopped and Escape has no eligible work.
5. **`EscapeMonitorsPersist`** — The local and global monitors remain installed throughout the modeled app lifetime. Pending starts can always be abandoned. With cancellation enabled, Escape discards unfinished dictation or holds text already committed for insertion.

`IdleQuietAndLifecycleInvariantTests.testBFSProductStateMachineInvariants` checks the lifecycle model and exercises indicator publication. `AudioStartPolicyTests.testPrimaryReadinessReachability` explores 186 states from `PrimaryReadiness.tla`, including the production device and callback eligibility decisions.

## 2. Pause-Chunk `?` Seam Re-Decoding (`PauseChunkSeamRedecode.tla`)

Models long-form chunk sealing, background speculative interior `?` seam pre-decoding, `?`-extended `pendingTail` speculation, seam window planning/merging, tail speech probing, stale `pendingTail` discard vs reuse, whole-clip fallback, cancellation, and temporary PCM buffer wiping across:

| TLA+ Component | Swift Source |
|---|---|
| `chunks`, `committedEnd`, `pendingTail` (`extendedQ`), `predecodedInterior` | [`SpeculativeASR.swift`](../../Kalam/Services/SpeculativeASR.swift) |
| `CandidateWindows`, `MergeCandidates`, `LastSpokenTouchesCommittedEnd` | [`PauseSeamPlanner.swift`](../../Packages/KalamTextEngine/Sources/KalamTextEngine/PauseSeamPlanner.swift) |
| `ResolveTailStatus`, `RedecodeNextInteriorSeam`, `DecodeTailOrMergedTail`, `RunFullClipFallback` | [`ChunkedSeamReDecoder.swift`](../../Kalam/Services/ChunkedSeamReDecoder.swift), [`DictationRuntime.swift`](../../Kalam/Services/DictationRuntime.swift) |

### Invariants

1. **`TypeOK`** — All variables remain within declared domains.
2. **`NoDoubleCoverage`** — No spoken chunk or tail unit is emitted more than once (and `?`-extended tails are never reused as plain tails).
3. **`NoSilentSpeechLoss`** — Any `.committed` outcome covers every spoken chunk and spoken tail unit (empty/failing seam re-decodes fall back to full-clip ASR).
4. **`OrderedContiguousSpans`** — Sealed chunks are contiguous, planned windows are disjoint/bounded by `MaxSeamUnits`, and emitted unit IDs are strictly increasing.
5. **`NoUnresolvedQuestionSeam`** — No contiguous `?` seam remains unmerged on the chunked commit path unless merging would exceed `MaxSeamUnits`.
6. **`NoCommitAfterCancel`** — Once cancelled, the session never commits output.
7. **`NoUnwipedBuffersAtTerminal`** — All temporary PCM buffers are `secureZero()`'d before reaching any terminal state.
8. **`NoStaleTailReuseAcrossSeam`** — A plain pre-decoded `pendingTail` is never reused when a merged tail seam window absorbs the tail.

TLC models a chunked recording that eventually seals a first chunk or is cancelled. Terminal states can stutter. This assumption excludes an indefinitely open, empty recording. The model checks span bookkeeping. `SpeculativeASRSessionTests` separately checks the PCM used when promoting a pending tail.

The Swift mirror runs in `PauseChunkSeamModelTests` (via `./scripts/test-engine.sh`), including 3 fault-injection pins (`NoSilentSpeechLoss`, `NoStaleTailReuseAcrossSeam`, and `NoDoubleCoverage`).

## 3. Text Cleanup & Linguistic Polish (`TextCleanupPolish.tla`)

Models the multi-pass deterministic cleanup + §2.4 polish pipeline over a bounded token stream with typed protected spans (`link`, `date`, `phone`, `dict`), timing/chunk guards, span offset shifting, pending boundary-repair invalidation, and fixpoint idempotence:

| TLA+ Component | Swift Source |
|---|---|
| `trackedSpans`, `HardProtectedKinds`, `ProperNounBlockedKinds` | [`ProtectedSpanDetector.swift`](../../Packages/KalamTextEngine/Sources/KalamTextEngine/ProtectedSpanDetector.swift) |
| `RunASRFormat` | [`ASRFormatPolish.swift`](../../Packages/KalamTextEngine/Sources/KalamTextEngine/ASRFormatPolish.swift) |
| `RunProperNoun` | [`ProperNounRestorer.swift`](../../Packages/KalamTextEngine/Sources/KalamTextEngine/ProperNounRestorer.swift) |
| `pendingRepairs`, `UpdateRepairsOnDelete`, `RunBoundaryRepair` | [`SentenceBoundaryRepair.swift`](../../Packages/KalamTextEngine/Sources/KalamTextEngine/SentenceBoundaryRepair.swift), [`TranscriptTiming.swift`](../../Packages/KalamTextEngine/Sources/KalamTextEngine/TranscriptTiming.swift) |
| `RunFillers`, `RunBacktrack`, `RunPunctuation` | [`TextCleanupEngine.swift`](../../Packages/KalamTextEngine/Sources/KalamTextEngine/TextCleanupEngine.swift) |

### Invariants

1. **`TypeOK`** — All variables remain within declared domains.
2. **`ProtectedSpanImmutability`** — `.link`, `.date`, and `.phoneNumber` spans are untouched by punctuation and boundary repair; `.link`, `.phoneNumber`, and case-sensitive dictionary spans are untouched by ASR format polish and proper-noun restoration.
3. **`DateSpanSelectiveExclusion`** — A `.date` span does not block proper-noun restoration of unambiguous weekdays/months (`"monday"`, `"january"`) or clock-time normalization (`"10.30 a.m."` → `"10:30 a.m."`).
4. **`SpanOffsetAlignment`** — Every tracked protected span points to an in-bounds token with matching kind across deletions.
5. **`NoCrossBoundaryOrLongPauseRepair`** — No applied boundary repair crosses a chunk boundary, long pause (`>= 0.35 s`), protected span, or edit-invalidated context.
6. **`NonOverlappingDisjointEdits`** — Applied boundary repairs never share or overlap token indices.
7. **`IdempotenceAtFixpoint`** — Re-running the pipeline at fixpoint performs 0 edits and leaves the token sequence unchanged.
8. **`ConfigGateIsolation`** — Disabled cleanup performs 0 edits; disabled punctuation skips boundary repair, punctuation normalization, and ASR format polish.

Verified automatically by `TextCleanupPolishModelTests` (via `./scripts/test-engine.sh`), including 5 fault-injection pins.

## 4. Apple Voice Processing / Voice Isolation (`VoiceIsolation.tla`)

Models `VoiceIsolationPolicy`, the historical spare-engine constraint, post-`engine.start()` `kAudioOutputUnitProperty_CurrentDevice` verification, single inline VP → raw fallback inside `AudioRecorder`'s bounded start, and the sliding-window `AVAudioEngineConfigurationChange` storm latch (`>3` events in `30 s`).

| TLA+ Variable / Action | Swift Source |
|---|---|
| `flag`, `vpPolicy`, `policyDevice`, `reconfigCount`, `ToggleFlag`, `SwitchDevice`, `ExternalConfigChangeVP`, `WindowExpire` | [`VoiceIsolationPolicy.swift`](../../Kalam/Services/VoiceIsolationPolicy.swift) |
| `preparedGraph`, `preparedDevice`, `engineState`, `boundDevice`, `attemptOutcome`, `fallbackUsedInAttempt`, `VPStart*`, `RawStart*`, `FinishSelfClean` | [`AudioRecorder.swift`](../../Kalam/Services/AudioRecorder.swift) |
| `warmPoolSpare` (`none` / `raw`) | Historical model only. The production spare has been removed. |

### Invariants

1. **`TypeOK`** — All variables remain within declared domains.
2. **`NoIdleVPIOSpare`** — `WarmEnginePool` never caches a VP-enabled engine while idle (`warmPoolSpare /= "vp"`).
3. **`NoWrongDeviceRunning`** — Any running engine is bound to the expected `targetDevice`.
4. **`FallbackHonored`** — While latched in `fallback` for `targetDevice`, VP is never started or run until device change or flag toggle.
5. **`FlagOffMeansNoVP`** — When `flag = FALSE`, VP is never started or run.
6. **`GraphModeMatchesPolicy`** — `running_vp` implies `flag`, `vpPolicy = "active"`, `policyDevice = targetDevice`, and `preparedGraph = "vp"`.
7. **`NoUnattendedRunningEngine`** — Timed-out, failed, or superseded attempts never leave the engine running.
8. **`ConfigStormBoundsRetries`** — Exceeding `MaxReconfigures` (`3`) in the 30 s sliding window latches `vpPolicy = "fallback"`.
9. **`BoundedSingleFallbackRetry`** — At most one inline VP → raw fallback retry occurs per bounded start attempt.
10. **`BluetoothNeverUsesVP`** — Bluetooth inputs (`"bt"`) always stay on raw capture to avoid idle A2DP→SCO degradation, SCO stream timeouts, and redundant software DSP on ECNR-equipped headsets.

Verified automatically by `VoiceIsolationTLAInvariantTests` (exhaustive BFS + Swift `VoiceIsolationPolicy` refinement + fault-injection checks) with zero external dependencies.

## 5. Sound-Alike & Split-Compound Dictionary Matching (`DictionarySoundAlike.tla`)

Models Kalam's two-phase dictionary replacement pipeline (`exactPass` → `protectScan` → single-pass `fuzzyPass` → `done`) across:

| TLA+ Component | Swift Source |
|---|---|
| `RunExactPass`, `locked`, `rewrittenCount` | [`ReplacementCompiler.swift`](../../Packages/KalamTextEngine/Sources/KalamTextEngine/ReplacementCompiler.swift) |
| `RunProtectScan`, `FuzzyStep`, `EligibleSplit4`, `EligibleSplit3`, `EligibleSplit2`, `EligibleSingleTier1`, `EligibleSingleTier2` | [`SoundAlikeMatcher.swift`](../../Packages/KalamTextEngine/Sources/KalamTextEngine/SoundAlikeMatcher.swift), [`PhoneticEncoder.swift`](../../Packages/KalamTextEngine/Sources/KalamTextEngine/PhoneticEncoder.swift) |

### Invariants

1. **`TypeOK`** — All variables remain within declared domains.
2. **`ProtectedImmunity`** — No fuzzy rewrite (`split4`, `split3`, `split2`, `singleTier1`, `singleTier2`) ever touches a protected input token (URL, email, path, handle, identifier, digits) or a Phase 1 `locked` exact-replacement span.
3. **`NoDoubleRewrite`** — Every input position is rewritten at most once across Phase 1 and Phase 2 combined.
4. **`LowercaseProseImmunity`** — Single-word sound-alike rewrites (`singleTier1`, `singleTier2`) never modify ordinary lowercase prose tokens.
5. **`SentenceStartGuard`** — Fuzzy phonetic (`singleTier2`) rewrites never modify sentence-initial tokens (0-edit Tier 1 exact diacritic matches remain allowed for capitalized proper-noun shape).
6. **`KnownEntityImmunity`** — Fuzzy phonetic (`singleTier2`) rewrites never modify known calendar days/months, major cities/countries/languages, or well-known tech brands.
7. **`AmbiguityFailClosed`** — Ambiguous 4-word, 3-word, 2-word, or 1-word candidates emit verbatim without falling through to shorter/lower-tier rewrites.
8. **`DisjointOrderedCoverage`** — Emitted spans are strictly contiguous, non-overlapping, ordered, and cover `1..Len(tokens)` at termination.
9. **`LongestSplitPriority`** — Eligible unique 4-word exact split compounds beat 3-word splits, which beat 2-word splits, which beat single-word rewrites (unless blocked by a higher-length ambiguity).

The Swift mirror runs automatically in `DictionarySoundAlikeModelTests` (via `./scripts/test-engine.sh`), including 6 fault-injection tests and a parity test pinning `SoundAlikeMatcher` to the model transition relation.

## 6. Focused-Window Screen Vocabulary (`ScreenVocabulary.tla`)

Models generation-tagged off-main AX screen vocabulary capture, fail-closed `SecureInput` / `AXSecureTextField` exclusion, non-blocking key-up cancellation, stale worker unwinding across superseded generations, speculative `precomputedPostProcess` invalidation, and zero post-session retention across:

| TLA+ Component | Swift Source |
|---|---|
| `PressStart`, `WorkerComplete`, `WorkerTimeout`, `LateStaleWorkerComplete` | [`ScreenVocabularyWorker.swift`](../../Kalam/Services/ScreenVocabularyWorker.swift) |
| `KeyUpBeginFinalize`, `CommitFinalization`, `AbortSession`, `SpeculativePreprocess` | [`DictationRuntime.swift`](../../Kalam/Services/DictationRuntime.swift), [`TranscriptPostProcessor.swift`](../../Kalam/Services/TranscriptPostProcessor.swift) |

### Invariants

1. **`TypeOK`** — All variables remain within declared domains.
2. **`NoCrossSessionLeakage`** — A stored or committed snapshot always matches `activeGen` and is never carried across generations or after a session ends.
3. **`NoSecureFieldRead`** — Any press observing global `SecureInput` or a focused `AXSecureTextField` performs zero window reads, extracts zero terms, and never influences a commit.
4. **`NoPostSessionRetention`** — Resting phases (`idle`, `committed`, `aborted`) retain zero stored screen vocabulary (including after Escape, screen lock/sleep, session resign, or terminate).
5. **`NoStaleSpeculativeCommit`** — Whenever valid screen vocabulary arrived for `activeGen`, a speculative `precomputedPostProcess` produced without vocabulary is discarded and never committed as final output.

Verified automatically by `ScreenVocabularyModelTests` (via `./scripts/test-engine.sh`), including 4 fault-injection tests confirming each safety invariant catches a broken transition.

## Optional Local TLC Invocation

If you happen to have `tla2tools.jar` installed locally:

```bash
java -XX:+UseParallelGC -cp /path/to/tla2tools.jar tlc2.TLC -config KalamLifecycle.cfg KalamLifecycle.tla
java -XX:+UseParallelGC -cp /path/to/tla2tools.jar tlc2.TLC -config PauseChunkSeamRedecode.cfg PauseChunkSeamRedecode.tla
java -XX:+UseParallelGC -cp /path/to/tla2tools.jar tlc2.TLC -config TextCleanupPolish.cfg TextCleanupPolish.tla
java -XX:+UseParallelGC -cp /path/to/tla2tools.jar tlc2.TLC -config VoiceIsolation.cfg VoiceIsolation.tla
java -XX:+UseParallelGC -cp /path/to/tla2tools.jar tlc2.TLC -config DictionarySoundAlike.cfg DictionarySoundAlike.tla
java -XX:+UseParallelGC -cp /path/to/tla2tools.jar tlc2.TLC -config ScreenVocabulary.cfg ScreenVocabulary.tla
```

## Ultra language allowlist (`LanguageAllowlist.tla`)

Run `java -cp /path/to/tla2tools.jar tlc2.TLC LanguageAllowlist.tla` in this directory.
The model explores both model modes, all subsets of five representative languages
(English represents Latin-only selections), and ordered pairs of six character
classes. It checks that cleanup, fallback and held recovery receive the same
ordered subsequence of permitted input, with exact passthrough when disabled.
The model separates punctuation from numbers and symbols. If removing letters
leaves only punctuation, `NoOrphan` requires empty output. Original punctuation-only
input passes through. Whitespace is implicit between classes.
The scope ends at the input to cleanup. Curated dictionary output is unrestricted.

TLC checked 11,520 distinct states. The old rule violated `NoOrphan` on a punctuation/Greek pair. Substituting raw input on fallback violates
`Safe` for a Latin/Greek pair. The Swift `languageAllowlistModel` test checks
the engine against all 2,304 input combinations. Xcode tests cover persistence,
recording snapshots and forced validation rejection.

## Ultra bilingual gap recovery (`UltraGapRecovery.tla`)

Run `java -cp /path/to/tla2tools.jar tlc2.TLC UltraGapRecovery.tla` here.
The model covers prefix, suffix, interior and paired outer gaps, with paused,
continuous or rejected audio. It checks retry bounds, retention and order of
the original segments, all-or-nothing fallback, and cancellation. Paired retries
run right to left so insertion indices remain valid. Disabling interior or paired
recovery violates `Recover`. TLC visited 1,170 states. `UltraGapRecoveryTests`
exercises all 540 input combinations against Swift. Acoustic classification
and word accuracy are outside the model. See the [Ultra replay](../experiments/language-allowlist/README.md).

## Ultra Greek spelling review (`UltraGreekReview.tla`)

Run `java -cp /path/to/tla2tools.jar tlc2.TLC UltraGreekReview.tla` here.
The model checks eligibility, a two-attempt bound, independent acceptance
of strong aligned candidates, and no committed edits on cancellation.
Candidate quality and vowel alignment are abstract inputs. TLC visited 287
states. Suppressing all changes violates `Complete`. The Swift test
`UltraGreekReviewTests.testGreekReviewModel` covers all 98 input combinations.

## Greek final sigma (`GreekFinalSigma.tla`)

Run `java -cp /path/to/tla2tools.jar tlc2.TLC GreekFinalSigma.tla` here.
The model checks two adjacent boundaries over two passes. It treats burst
detection and word eligibility as inputs. TLC visited 2,880 states from 576
initial cases. Disabling restoration violated `Restored` in the single-boundary
model. Allowing shared evidence violated `NoReuse` in the two-boundary model.
`GreekFinalSigmaTests` covers text alignment, competing onsets, punctuation,
timing preservation and idempotence. The [replay](../experiments/language-allowlist/sigma.csv)
checks the acoustic detector separately.


## Caret context and search formatting (`CaretContext.tla`)

Run `java -jar /path/to/tla2tools.jar CaretContext` from this directory.
The model counts value, selection and range reads after metadata validation.
It checks secure refusal, the 80 UTF-16 unit cap, reuse of readable values,
search formatting and the requirement for a full baseline before verification.
`PasteServiceTier1Tests.testCaretContextModel` exercises the input combinations
against the worker and definitive refusal path. The unreadable-value success
test checks that a usable slice still leaves delivery unconfirmed.


## Speaker-only muting ([SpeakerDucking.tla](SpeakerDucking.tla))

The model covers starting and stopping dictation, changing the output, and
adjusting speaker volume manually. Only the speaker route may receive a volume
write. Leaving it restores the saved level if the user has left it at zero.
[SystemAudioDuckerTests](../../KalamTests/SystemAudioDuckerTests.swift) replay
the model against the ducker and separately exercise jack changes, reused device
IDs, failed writes, and notifications arriving after stop.

[SpeakerTermination.tla](SpeakerTermination.tla) covers the asynchronous
quit decision separately. A pending restore can complete before Quit, during
the wait, or after the deadline. Only the deadline can release a pending
quit if the worker stalls. The model assumes the deadline event eventually
runs and checks for premature exit, duplicate replies and re-muting.
The Swift tests also exercise the deadline in AppKit's modal run loop.

Run both checks from this directory.

```sh
java -cp /path/to/tla2tools.jar tlc2.TLC SpeakerDucking
java -cp /path/to/tla2tools.jar tlc2.TLC SpeakerTermination
```

## Microphone continuity ([Continuity.tla](Continuity.tla))

Two recording sessions share a selected USB mic while the default can change to
AirPods. The model tracks capture ownership, stale stops, disconnects, and
callback progress. Progress assumes the driver eventually renders while live.
Setting `Pinned` to `FALSE` reproduces a live capture following the default.
[MicrophoneRouteTests](../../KalamTests/MicrophoneRouteTests.swift) explore the
64 states and exercise the recorder with a controllable input unit.

## Silent or stalled microphone failover (`BackupMicrophone.tla`)

`Press` starts a fresh primary and an optional backup. `Start` abstracts backup readiness and coverage. `Signal` models empty, silent, near-silent, live, noisy and stalled primary streams, including a stall after a primary preview. A live or noisy primary wins even if the backup is complete. Dropped, late, partial and steady-noise backups cannot take over. The optional delivery step checks single delivery and excludes empty, silent or health-rejected near-silent primary output. It abstracts the downstream speech guard and target insertion. `NoWait` checks that release is enabled in every recording state. `Release` selects once and `Clear` models cancellation or completed teardown. `Complete` models primary preview availability before or after selection. `SourceIsolation` requires that selecting the backup clears any preview and prevents late completion from restoring it. The other invariants check primary retry, idle state, priority and recovery. TLC and `BackupMicrophoneTests.testModel` traverse 239 states. `ReleaseReplayRegressionTests.testBackupKeepsPrimarySpeculationAndRejectsEqualLengthStaleDecode` exercises healthy reuse, stale results and in-flight cancellation through delivery. The Swift traversal calls the production selector. The model abstracts HAL timing and physical teardown.

`PrimaryReadiness.tla` refines startup. `Press` submits the primary with an optional concurrent backup. `CanOverlap` checks that parallel startup is reachable on every press and that the backup can resolve before `First`. `First` presents the cue immediately. `Rescue` abstracts grace expiry with a timely running backup and no primary callback. `RejectIneligible` prevents a late or dropped stream from rescuing readiness or masking the stall watchdog. `Resolve` has no fairness assumption, so a backup can remain stuck. `Independent` checks that the first buffer, release and next press stay enabled in their respective phases even with outstanding cleanup. The old sequential startup failed the overlap check. `DeviceScoped` checks that a stall on one device cannot force another device to use HAL. `Deadline` promotes a running backup while the late primary still owns its cleanup. `KeepLive` checks that the deadline transition remains available with this ownership transfer. `RejectStall` bars a stalled alternate from taking over. TLC exhausts 186 states. The gated Swift tests in `AudioStartPolicyTests` hold each worker independently and check both commit and failed-start cleanup. Swift regressions cover immediate presentation, topology changes during a pinned start, and a blocked secondary worker spanning release and the next press.

```bash
java -XX:+UseParallelGC -cp /path/to/tla2tools.jar tlc2.TLC -config BackupMicrophone.cfg BackupMicrophone.tla
java -cp /path/to/tla2tools.jar tlc2.TLC PrimaryReadiness.tla
```
