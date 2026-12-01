# Kalam Formal Lifecycle Specification (TLA+)

This directory holds the formal TLA+ model for Kalam's cross-component dictation lifecycle, bridging four Swift components whose individual unit tests did not previously cover their concurrent interleavings:

| TLA+ Variable / Action | Swift Source |
|---|---|
| `pttState` (`idle` / `pending` / `recording`) | [`PTTStateMachine.swift`](../../Kalam/Services/PTTStateMachine.swift) |
| `lifecycle` (`idle` → `warming` → `recording` → `finalizing` → `transcribing` → `inserting` → terminal) | [`DictationStateMachine.swift`](../../Kalam/Services/DictationStateMachine.swift) |
| `overlayVis`, `overlayGen`, `hideGen`, `staleFadePending`, `presentedState`, `animationsActive` | [`DictationOverlayController.swift`](../../Kalam/DictationOverlayController.swift), [`IndicatorPresentationState.swift`](../../Kalam/IndicatorPresentationState.swift), [`IndicatorSurfaces.swift`](../../Kalam/IndicatorSurfaces.swift) |
| `engineRunning`, `startInFlight`, `stopInFlight`, `warmPoolRecordingActive`, `escapeMonitorInstalled` | [`AudioRecorder.swift`](../../Kalam/Services/AudioRecorder.swift), [`WarmEnginePool.swift`](../../Kalam/Services/WarmEnginePool.swift), [`KalamApp.swift`](../../Kalam/KalamApp.swift) |

## What Invariants It Enforces

1. **`IdleQuietInvariant`** — When `overlayVis = "hidden"`, `presentedState = "idle"` and `animationsActive = FALSE`. When `overlayVis = "fadingOut"`, `animationsActive = FALSE`. Prevents the ~10% idle CPU leak from retained `TimelineView(.animation)` / `.repeatForever` SwiftUI surfaces inside an ordered-out `NSWindow`.
2. **`RecordingVisibleInvariant`** — While `lifecycle = "recording"`, `overlayVis = "visible"` and `presentedState = "recording"`. Prevents a stale 0.18 s fade-out completion callback (`StaleHideFadeCompleted`) from calling `orderOut(nil)` on a newly started recording capsule.
3. **`NoAudioOverlapInvariant`** — `~(startInFlight /\ stopInFlight)`. Guarantees `performStartRecording` drains `recordingStopTask` before starting a new engine capture.
4. **`WarmPoolGateInvariant`** — `warmPoolRecordingActive` stays `TRUE` throughout `startInFlight`, `recording`, and `stopInFlight`, preventing a finishing teardown from releasing the pool while a rapid re-record is pending.
5. **`IdleResourcesReleasedInvariant`** — At rest (`RestingLifecycles`, `pttState = "idle"`, no audio start/stop in flight), `engineRunning`, `warmPoolRecordingActive`, and `escapeMonitorInstalled` are all `FALSE`.

## Running TLC

If you have the TLA+ Toolbox / `tla2tools.jar` installed locally:

```bash
java -XX:+UseParallelGC -cp /path/to/tla2tools.jar tlc2.TLC -config KalamLifecycle.cfg KalamLifecycle.tla
```

`MaxGen = 3` keeps the generation counter finite so TLC exhaustively checks all reachable states in seconds. An equivalent exhaustive BFS state-space check is also compiled into the Xcode test suite (`IdleQuietAndLifecycleInvariantTests.testBFSProductStateMachineInvariants`) so CI runs it automatically without requiring Java/TLC.
