--------------------------- MODULE KalamLifecycle ---------------------------
EXTENDS Naturals

CONSTANT MaxGen

VARIABLES
    lifecycle,               \* DictationStateMachine phase
    pttState,                \* PTTStateMachine coarse state: idle | pending | recording
    overlayVis,              \* DictationOverlayController window visibility: hidden | visible | fadingOut
    overlayGen,              \* Monotonic visibility generation (mod MaxGen + 1)
    hideGen,                 \* Generation captured by the active hide() fade
    staleFadePending,        \* TRUE when an older fade-out completion callback is still in flight
    presentedState,          \* IndicatorPresentationState payload: idle | recording | transcribing | held | infoError
    animationsActive,        \* IndicatorPresentationState.isAnimating (TimelineView / repeatForever)
    engineRunning,           \* AudioRecorder AVAudioEngine.isRunning
    startInFlight,           \* AudioRecorder bounded off-main start in flight
    stopInFlight,            \* AppDelegate.recordingStopTask in flight (post-roll + finishStop)
    warmPoolRecordingActive, \* WarmEnginePool._isRecordingActive gate
    escapeMonitorInstalled   \* AppDelegate local/global Escape monitors installed

vars == <<
    lifecycle, pttState, overlayVis, overlayGen, hideGen, staleFadePending,
    presentedState, animationsActive, engineRunning, startInFlight,
    stopInFlight, warmPoolRecordingActive, escapeMonitorInstalled
>>

RestingLifecycles == {"idle", "done", "cancelled", "failed"}
NextGen(g) == (g + 1) % (MaxGen + 1)

TypeOK ==
    /\ lifecycle \in {"idle", "warming", "recording", "finalizing", "transcribing", "inserting", "done", "cancelled", "failed"}
    /\ pttState \in {"idle", "pending", "recording"}
    /\ overlayVis \in {"hidden", "visible", "fadingOut"}
    /\ overlayGen \in 0..MaxGen
    /\ hideGen \in 0..MaxGen
    /\ staleFadePending \in BOOLEAN
    /\ presentedState \in {"idle", "recording", "transcribing", "held", "infoError"}
    /\ animationsActive \in BOOLEAN
    /\ engineRunning \in BOOLEAN
    /\ startInFlight \in BOOLEAN
    /\ stopInFlight \in BOOLEAN
    /\ warmPoolRecordingActive \in BOOLEAN
    /\ escapeMonitorInstalled \in BOOLEAN

Init ==
    /\ lifecycle = "idle"
    /\ pttState = "idle"
    /\ overlayVis = "hidden"
    /\ overlayGen = 0
    /\ hideGen = 0
    /\ staleFadePending = FALSE
    /\ presentedState = "idle"
    /\ animationsActive = FALSE
    /\ engineRunning = FALSE
    /\ startInFlight = FALSE
    /\ stopInFlight = FALSE
    /\ warmPoolRecordingActive = FALSE
    /\ escapeMonitorInstalled = FALSE

(* Helper expressions for overlay transitions *)
ShowOverlay(nextPresented) ==
    /\ overlayGen' = NextGen(overlayGen)
    /\ staleFadePending' = (staleFadePending \/ (overlayVis = "fadingOut"))
    /\ overlayVis' = "visible"
    /\ presentedState' = nextPresented
    /\ animationsActive' = TRUE
    /\ UNCHANGED hideGen

BeginHideOverlay ==
    /\ IF overlayVis = "visible" THEN
           /\ overlayGen' = NextGen(overlayGen)
           /\ hideGen' = NextGen(overlayGen)
           /\ staleFadePending' = staleFadePending
           /\ overlayVis' = "fadingOut"
           /\ animationsActive' = FALSE
           /\ UNCHANGED presentedState
       ELSE
           \* Already hidden or fadingOut: keep paused and reset if hidden
           /\ overlayGen' = NextGen(overlayGen)
           /\ hideGen' = NextGen(overlayGen)
           /\ staleFadePending' = (staleFadePending \/ (overlayVis = "fadingOut"))
           /\ overlayVis' = "hidden"
           /\ presentedState' = "idle"
           /\ animationsActive' = FALSE

(* 1. User presses hotkey while idle -> enters pending bounded start, installs Esc monitor *)
KeyDown ==
    /\ pttState = "idle"
    /\ pttState' = "pending"
    /\ escapeMonitorInstalled' = TRUE
    /\ UNCHANGED <<
        lifecycle, overlayVis, overlayGen, hideGen, staleFadePending,
        presentedState, animationsActive, engineRunning, startInFlight,
        stopInFlight, warmPoolRecordingActive
    >>

(* 2. Pending start claims warmPool gate & begins off-main engine start once prior stop finishes *)
BeginBoundedStart ==
    /\ pttState = "pending"
    /\ ~startInFlight
    /\ ~stopInFlight
    /\ startInFlight' = TRUE
    /\ warmPoolRecordingActive' = TRUE
    /\ UNCHANGED <<
        lifecycle, pttState, overlayVis, overlayGen, hideGen, staleFadePending,
        presentedState, animationsActive, engineRunning, stopInFlight,
        escapeMonitorInstalled
    >>

(* 3. Off-main engine start succeeds while pending was not rolled back *)
StartSucceeded ==
    /\ pttState = "pending"
    /\ startInFlight
    /\ startInFlight' = FALSE
    /\ engineRunning' = TRUE
    /\ pttState' = "recording"
    /\ lifecycle' = "recording"
    /\ ShowOverlay("recording")
    /\ UNCHANGED <<stopInFlight, warmPoolRecordingActive, escapeMonitorInstalled>>

(* 4. Bounded start fails, times out, or is abandoned/rolled back before commit *)
StartFailedOrAbandoned ==
    /\ startInFlight
    /\ startInFlight' = FALSE
    /\ engineRunning' = FALSE
    /\ pttState' = "idle"
    /\ escapeMonitorInstalled' = FALSE
    /\ warmPoolRecordingActive' = stopInFlight
    /\ \/ ShowOverlay("infoError")
       \/ UNCHANGED <<overlayVis, overlayGen, hideGen, staleFadePending, presentedState, animationsActive>>
    /\ UNCHANGED <<lifecycle, stopInFlight>>

(* 5a. KeyUp / second toggle press during pending start aborts the pending start *)
KeyUpDuringPending ==
    /\ pttState = "pending"
    /\ pttState' = "idle"
    /\ escapeMonitorInstalled' = FALSE
    /\ warmPoolRecordingActive' = (startInFlight \/ stopInFlight)
    /\ UNCHANGED <<
        lifecycle, overlayVis, overlayGen, hideGen, staleFadePending,
        presentedState, animationsActive, engineRunning, startInFlight,
        stopInFlight
    >>

(* 5b. KeyUp / second toggle press during recording begins post-roll stop & transcribing overlay *)
KeyUpRecording ==
    /\ pttState = "recording"
    /\ lifecycle = "recording"
    /\ pttState' = "idle"
    /\ escapeMonitorInstalled' = FALSE
    /\ lifecycle' = "finalizing"
    /\ stopInFlight' = TRUE
    /\ ShowOverlay("transcribing")
    /\ UNCHANGED <<engineRunning, startInFlight, warmPoolRecordingActive>>

(* 6. Post-roll + finishStop completes: stops engine, releases warmPool only if no pending/active start *)
StopCompletedDelivered ==
    /\ stopInFlight
    /\ lifecycle = "finalizing"
    /\ stopInFlight' = FALSE
    /\ engineRunning' = FALSE
    /\ warmPoolRecordingActive' = (pttState # "idle")
    /\ lifecycle' = "transcribing"
    /\ UNCHANGED <<
        pttState, overlayVis, overlayGen, hideGen, staleFadePending,
        presentedState, animationsActive, startInFlight, escapeMonitorInstalled
    >>

StopCompletedEmpty ==
    /\ stopInFlight
    /\ lifecycle = "finalizing"
    /\ stopInFlight' = FALSE
    /\ engineRunning' = FALSE
    /\ warmPoolRecordingActive' = (pttState # "idle")
    /\ lifecycle' = "done"
    /\ ShowOverlay("infoError")
    /\ UNCHANGED <<pttState, startInFlight, escapeMonitorInstalled>>

CancelStopCompleted ==
    /\ stopInFlight
    /\ lifecycle \in {"cancelled", "idle"}
    /\ stopInFlight' = FALSE
    /\ engineRunning' = FALSE
    /\ warmPoolRecordingActive' = (pttState # "idle")
    /\ IF lifecycle = "cancelled" THEN
           ShowOverlay("infoError")
       ELSE
           UNCHANGED <<overlayVis, overlayGen, hideGen, staleFadePending, presentedState, animationsActive>>
    /\ UNCHANGED <<lifecycle, pttState, startInFlight, escapeMonitorInstalled>>

(* 7. ASR finishes *)
ASRDelivered ==
    /\ lifecycle = "transcribing"
    /\ lifecycle' = "inserting"
    /\ UNCHANGED <<
        pttState, overlayVis, overlayGen, hideGen, staleFadePending,
        presentedState, animationsActive, engineRunning, startInFlight,
        stopInFlight, warmPoolRecordingActive, escapeMonitorInstalled
    >>

ASREmptyOrFailed ==
    /\ lifecycle = "transcribing"
    /\ lifecycle' \in {"done", "failed"}
    /\ ShowOverlay("infoError")
    /\ UNCHANGED <<
        pttState, engineRunning, startInFlight, stopInFlight,
        warmPoolRecordingActive, escapeMonitorInstalled
    >>

(* 8. Paste outcome *)
PasteSucceeded ==
    /\ lifecycle = "inserting"
    /\ lifecycle' = "done"
    /\ BeginHideOverlay
    /\ UNCHANGED <<
        pttState, engineRunning, startInFlight, stopInFlight,
        warmPoolRecordingActive, escapeMonitorInstalled
    >>

PasteHeldOrError ==
    /\ lifecycle = "inserting"
    /\ lifecycle' = "done"
    /\ ShowOverlay("held")
    /\ UNCHANGED <<
        pttState, engineRunning, startInFlight, stopInFlight,
        warmPoolRecordingActive, escapeMonitorInstalled
    >>

(* 9. Escape pressed while Esc monitor is active (pending or recording) *)
EscPressed ==
    /\ escapeMonitorInstalled
    /\ \/ (pttState = "pending" /\ KeyUpDuringPending)
       \/ ( /\ pttState = "recording"
            /\ lifecycle = "recording"
            /\ pttState' = "idle"
            /\ escapeMonitorInstalled' = FALSE
            /\ lifecycle' = "cancelled"
            /\ stopInFlight' = TRUE
            /\ UNCHANGED <<
                 overlayVis, overlayGen, hideGen, staleFadePending,
                 presentedState, animationsActive, engineRunning,
                 startInFlight, warmPoolRecordingActive
               >> )

(* 10. System wake clears active/pending session and hides active overlay *)
SystemWake ==
    /\ \/ pttState # "idle"
       \/ lifecycle \notin RestingLifecycles
    /\ pttState' = "idle"
    /\ escapeMonitorInstalled' = FALSE
    /\ lifecycle' = "idle"
    /\ IF lifecycle = "recording" THEN
           /\ stopInFlight' = TRUE
           /\ warmPoolRecordingActive' = TRUE
           /\ BeginHideOverlay
       ELSE IF lifecycle \notin RestingLifecycles THEN
           /\ stopInFlight' = stopInFlight
           /\ warmPoolRecordingActive' = (startInFlight \/ stopInFlight)
           /\ BeginHideOverlay
       ELSE
           /\ stopInFlight' = stopInFlight
           /\ warmPoolRecordingActive' = (startInFlight \/ stopInFlight)
           /\ UNCHANGED <<overlayVis, overlayGen, hideGen, staleFadePending, presentedState, animationsActive>>
    /\ UNCHANGED <<engineRunning, startInFlight>>

(* 11. Overlay fade-out completion & auto-hide timer *)
HideFadeCompleted ==
    /\ overlayVis = "fadingOut"
    /\ overlayVis' = "hidden"
    /\ presentedState' = "idle"
    /\ animationsActive' = FALSE
    /\ UNCHANGED <<
        lifecycle, pttState, overlayGen, hideGen, staleFadePending,
        engineRunning, startInFlight, stopInFlight,
        warmPoolRecordingActive, escapeMonitorInstalled
    >>

StaleHideFadeCompleted ==
    /\ staleFadePending
    /\ staleFadePending' = FALSE
    /\ UNCHANGED <<
        lifecycle, pttState, overlayVis, overlayGen, hideGen,
        presentedState, animationsActive, engineRunning, startInFlight,
        stopInFlight, warmPoolRecordingActive, escapeMonitorInstalled
    >>

AutoHideFired ==
    /\ overlayVis = "visible"
    /\ presentedState \in {"held", "infoError"}
    /\ BeginHideOverlay
    /\ UNCHANGED <<
        lifecycle, pttState, engineRunning, startInFlight, stopInFlight,
        warmPoolRecordingActive, escapeMonitorInstalled
    >>

Next ==
    \/ KeyDown
    \/ BeginBoundedStart
    \/ StartSucceeded
    \/ StartFailedOrAbandoned
    \/ KeyUpDuringPending
    \/ KeyUpRecording
    \/ StopCompletedDelivered
    \/ StopCompletedEmpty
    \/ CancelStopCompleted
    \/ ASRDelivered
    \/ ASREmptyOrFailed
    \/ PasteSucceeded
    \/ PasteHeldOrError
    \/ EscPressed
    \/ SystemWake
    \/ HideFadeCompleted
    \/ StaleHideFadeCompleted
    \/ AutoHideFired

Spec ==
    Init /\ [][Next]_vars
    /\ WF_vars(BeginBoundedStart)
    /\ WF_vars(StartSucceeded)
    /\ WF_vars(StartFailedOrAbandoned)
    /\ WF_vars(StopCompletedDelivered)
    /\ WF_vars(CancelStopCompleted)
    /\ WF_vars(HideFadeCompleted)
    /\ WF_vars(StaleHideFadeCompleted)
    /\ WF_vars(AutoHideFired)

(* === Safety Invariants === *)

\* 1. Hidden overlay never retains animated SwiftUI surfaces (10% idle CPU bug guard)
IdleQuietInvariant ==
    /\ (overlayVis = "hidden") => (presentedState = "idle" /\ ~animationsActive)
    /\ (overlayVis = "fadingOut") => ~animationsActive

\* 2. Live recording must always have a visible recording capsule (stale hide race guard)
RecordingVisibleInvariant ==
    (lifecycle = "recording") => (overlayVis = "visible" /\ presentedState = "recording")

\* 3. Audio stop teardown and bounded start never overlap on the HAL
NoAudioOverlapInvariant ==
    ~(startInFlight /\ stopInFlight)

\* 4. WarmEnginePool recording gate stays active across start, recording, and stop
WarmPoolGateInvariant ==
    (startInFlight \/ lifecycle = "recording" \/ stopInFlight) => warmPoolRecordingActive

\* 5. Resting idle system holds no running engine, pool gate, or global Esc monitor
IdleResourcesReleasedInvariant ==
    (lifecycle \in RestingLifecycles /\ ~startInFlight /\ ~stopInFlight /\ pttState = "idle")
        => (~engineRunning /\ ~warmPoolRecordingActive /\ ~escapeMonitorInstalled)

(* === Liveness Property === *)
\* Once the system reaches a resting lifecycle with no active audio work, it eventually settles quietly
\* unless the user starts a new dictation session.
EventuallyQuiet ==
    (lifecycle \in RestingLifecycles /\ pttState = "idle" /\ ~startInFlight /\ ~stopInFlight /\ overlayVis # "hidden")
        ~> ( (overlayVis = "hidden" /\ presentedState = "idle" /\ ~animationsActive)
          \/ pttState # "idle"
          \/ lifecycle \notin RestingLifecycles )

=============================================================================
