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
    presentedState,          \* IndicatorPresentationState payload: idle | starting | recording | transcribing | held | infoError
    animationsActive,        \* IndicatorPresentationState.isAnimating (TimelineView / repeatForever)
    engineRunning,           \* AudioRecorder AVAudioEngine.isRunning
    startInFlight,           \* AudioRecorder bounded off-main start in flight
    stopInFlight,            \* DictationRuntime drain task in flight (post-roll + finishStop)
    escapeMonitorInstalled   \* AppDelegate local/global Escape monitors installed

vars == <<
    lifecycle, pttState, overlayVis, overlayGen, hideGen, staleFadePending,
    presentedState, animationsActive, engineRunning, startInFlight,
    stopInFlight, escapeMonitorInstalled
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
    /\ presentedState \in {"idle", "starting", "recording", "transcribing", "held", "infoError"}
    /\ animationsActive \in BOOLEAN
    /\ engineRunning \in BOOLEAN
    /\ startInFlight \in BOOLEAN
    /\ stopInFlight \in BOOLEAN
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
    /\ escapeMonitorInstalled = TRUE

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

KeepOverlay ==
    UNCHANGED <<overlayVis, overlayGen, hideGen, staleFadePending, presentedState, animationsActive>>

HideIfStarting == IF presentedState = "starting" THEN BeginHideOverlay ELSE KeepOverlay

(* 1. The press shows a starting pill unless delivery or held text owns the overlay. *)
KeyDown ==
    /\ pttState = "idle"
    /\ pttState' = "pending"
    /\ UNCHANGED escapeMonitorInstalled
    /\ IF lifecycle \in RestingLifecycles /\ presentedState # "held"
       THEN ShowOverlay("starting")
       ELSE KeepOverlay
    /\ UNCHANGED <<lifecycle, engineRunning, startInFlight, stopInFlight>>

(* 2. Pending start begins off-main engine start once prior stop finishes *)
BeginBoundedStart ==
    /\ pttState = "pending"
    /\ ~startInFlight
    /\ ~stopInFlight
    /\ startInFlight' = TRUE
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
    /\ UNCHANGED <<stopInFlight, escapeMonitorInstalled>>

(* 4. Bounded start fails, times out, or is abandoned/rolled back before commit *)
StartFailedOrAbandoned ==
    /\ startInFlight
    /\ startInFlight' = FALSE
    /\ engineRunning' = FALSE
    /\ pttState' = "idle"
    /\ UNCHANGED escapeMonitorInstalled
    /\ \/ ShowOverlay("infoError")
       \/ HideIfStarting
    /\ UNCHANGED <<lifecycle, stopInFlight>>

(* 5a. KeyUp / second toggle press during pending start aborts the pending start *)
KeyUpDuringPending ==
    /\ pttState = "pending"
    /\ pttState' = "idle"
    /\ UNCHANGED escapeMonitorInstalled
    /\ HideIfStarting
    /\ UNCHANGED <<lifecycle, engineRunning, startInFlight, stopInFlight>>

(* 5b. KeyUp / second toggle press during recording begins post-roll stop & transcribing overlay *)
KeyUpRecording ==
    /\ pttState = "recording"
    /\ lifecycle = "recording"
    /\ pttState' = "idle"
    /\ UNCHANGED escapeMonitorInstalled
    /\ lifecycle' = "finalizing"
    /\ stopInFlight' = TRUE
    /\ ShowOverlay("transcribing")
    /\ UNCHANGED <<engineRunning, startInFlight>>

(* 6. Post-roll + finishStop completes: stops engine *)
StopCompletedDelivered ==
    /\ stopInFlight
    /\ lifecycle = "finalizing"
    /\ stopInFlight' = FALSE
    /\ engineRunning' = FALSE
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
    /\ lifecycle' = "done"
    /\ ShowOverlay("infoError")
    /\ UNCHANGED <<pttState, startInFlight, escapeMonitorInstalled>>

CancelStopCompleted ==
    /\ stopInFlight
    /\ lifecycle \in {"cancelled", "idle"}
    /\ stopInFlight' = FALSE
    /\ engineRunning' = FALSE
    /\ KeepOverlay
    /\ UNCHANGED <<lifecycle, pttState, startInFlight, escapeMonitorInstalled>>

(* 7. ASR finishes *)
ASRDelivered ==
    /\ lifecycle = "transcribing"
    /\ lifecycle' = "inserting"
    /\ UNCHANGED <<
        pttState, overlayVis, overlayGen, hideGen, staleFadePending,
        presentedState, animationsActive, engineRunning, startInFlight,
        stopInFlight, escapeMonitorInstalled
       >>

ASREmptyOrFailed ==
    /\ lifecycle = "transcribing"
    /\ lifecycle' \in {"done", "failed"}
    /\ ShowOverlay("infoError")
    /\ UNCHANGED <<
        pttState, engineRunning, startInFlight, stopInFlight,
        escapeMonitorInstalled
       >>

(* 8. Paste outcome *)
PasteSucceeded ==
    /\ lifecycle = "inserting"
    /\ lifecycle' = "done"
    /\ BeginHideOverlay
    /\ UNCHANGED <<
        pttState, engineRunning, startInFlight, stopInFlight,
        escapeMonitorInstalled
       >>

PasteHeldOrError ==
    /\ lifecycle = "inserting"
    /\ lifecycle' = "done"
    /\ ShowOverlay("held")
    /\ UNCHANGED <<
        pttState, engineRunning, startInFlight, stopInFlight,
        escapeMonitorInstalled
       >>

(* 9. The model starts after launch and ends before termination. Both
   monitors stay installed. A pending start takes precedence. The remaining
   transitions model sessions with Escape cancellation enabled. *)
EscapeEligible == pttState = "pending" \/ lifecycle \notin RestingLifecycles

EscPressed ==
    /\ escapeMonitorInstalled
    /\ EscapeEligible
    /\ \/ (pttState = "pending" /\ KeyUpDuringPending)
       \/ ( /\ pttState = "recording"
            /\ lifecycle = "recording"
            /\ pttState' = "idle"
            /\ UNCHANGED escapeMonitorInstalled
            /\ lifecycle' = "cancelled"
            /\ stopInFlight' = TRUE
            /\ ShowOverlay("infoError")
            /\ UNCHANGED <<engineRunning, startInFlight>> )

       \/ ( /\ pttState = "idle"
            /\ lifecycle \in {"finalizing", "transcribing"}
            /\ lifecycle' = "cancelled"
            /\ ShowOverlay("infoError")
            /\ UNCHANGED <<pttState, engineRunning, startInFlight, stopInFlight, escapeMonitorInstalled>> )
       \/ ( /\ pttState = "idle"
            /\ lifecycle = "inserting"
            /\ PasteHeldOrError )

(* 10. System wake clears active/pending session and hides active overlay *)
SystemWake ==
    /\ \/ pttState # "idle"
       \/ lifecycle \notin RestingLifecycles
    /\ pttState' = "idle"
    /\ UNCHANGED escapeMonitorInstalled
    /\ lifecycle' = "idle"
    /\ IF lifecycle = "recording" THEN
           /\ stopInFlight' = TRUE
           /\ BeginHideOverlay
       ELSE IF lifecycle \notin RestingLifecycles THEN
           /\ stopInFlight' = stopInFlight
           /\ BeginHideOverlay
       ELSE
           /\ stopInFlight' = stopInFlight
           /\ HideIfStarting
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
        escapeMonitorInstalled
       >>

StaleHideFadeCompleted ==
    /\ staleFadePending
    /\ staleFadePending' = FALSE
    /\ UNCHANGED <<
        lifecycle, pttState, overlayVis, overlayGen, hideGen,
        presentedState, animationsActive, engineRunning, startInFlight,
        stopInFlight, escapeMonitorInstalled
       >>

AutoHideFired ==
    /\ overlayVis = "visible"
    /\ presentedState \in {"held", "infoError"}
    /\ BeginHideOverlay
    /\ UNCHANGED <<
        lifecycle, pttState, engineRunning, startInFlight, stopInFlight,
        escapeMonitorInstalled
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

\* 4. Resting sessions release audio and have no work eligible for Escape
IdleResourcesReleasedInvariant ==
    (lifecycle \in RestingLifecycles /\ ~startInFlight /\ ~stopInFlight /\ pttState = "idle")
        => (~engineRunning /\ ~EscapeEligible)

EscapeMonitorsPersist == escapeMonitorInstalled

(* === Liveness Property === *)
\* Once the system reaches a resting lifecycle with no active audio work, it eventually settles quietly
\* unless the user starts a new dictation session.
EventuallyQuiet ==
    (lifecycle \in RestingLifecycles /\ pttState = "idle" /\ ~startInFlight /\ ~stopInFlight /\ overlayVis # "hidden")
        ~> ( (overlayVis = "hidden" /\ presentedState = "idle" /\ ~animationsActive)
          \/ pttState # "idle"
          \/ lifecycle \notin RestingLifecycles )

=============================================================================
