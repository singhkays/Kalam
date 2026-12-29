--------------------------- MODULE VoiceIsolation ---------------------------
EXTENDS Naturals

CONSTANTS Devices, MaxReconfigures

VARIABLES
    flag,                  \* internal.audio.voiceIsolationEnabled (BOOLEAN)
    targetDevice,          \* Selected input device ("builtin" | "usb" | "bt")
    vpPolicy,              \* VoiceIsolationPolicy state: off | active | fallback
    policyDevice,          \* Device key the policy tracks (or "none")
    reconfigCount,         \* External config changes in sliding 30s window (0..MaxReconfigures+1)
    preparedGraph,         \* Prepared AudioRecorder graph: none | raw | vp
    preparedDevice,        \* Device bound to preparedGraph (or "none")
    engineState,           \* idle | starting_vp | starting_raw | running_vp | running_raw | self_cleaning
    boundDevice,           \* Live device verified on running engine (or "none")
    attemptOutcome,        \* none | started | failed | timedOut | superseded
    warmPoolSpare,         \* WarmEnginePool spare: none | raw (NEVER vp)
    fallbackUsedInAttempt  \* TRUE after inline VP -> raw fallback in current start attempt

vars == <<
    flag, targetDevice, vpPolicy, policyDevice, reconfigCount,
    preparedGraph, preparedDevice, engineState, boundDevice,
    attemptOutcome, warmPoolSpare, fallbackUsedInAttempt
>>

DevicesOrNone == Devices \cup {"none"}

TypeOK ==
    /\ flag \in BOOLEAN
    /\ targetDevice \in Devices
    /\ vpPolicy \in {"off", "active", "fallback"}
    /\ policyDevice \in DevicesOrNone
    /\ reconfigCount \in 0..(MaxReconfigures + 1)
    /\ preparedGraph \in {"none", "raw", "vp"}
    /\ preparedDevice \in DevicesOrNone
    /\ engineState \in {"idle", "starting_vp", "starting_raw", "running_vp", "running_raw", "self_cleaning"}
    /\ boundDevice \in DevicesOrNone
    /\ attemptOutcome \in {"none", "started", "failed", "timedOut", "superseded"}
    /\ warmPoolSpare \in {"none", "raw"}
    /\ fallbackUsedInAttempt \in BOOLEAN

Init ==
    /\ flag = FALSE
    /\ targetDevice \in Devices
    /\ vpPolicy = "off"
    /\ policyDevice = "none"
    /\ reconfigCount = 0
    /\ preparedGraph = "none"
    /\ preparedDevice = "none"
    /\ engineState = "idle"
    /\ boundDevice = "none"
    /\ attemptOutcome = "none"
    /\ warmPoolSpare = "none"
    /\ fallbackUsedInAttempt = FALSE

(* 1. User or defaults toggles internal.audio.voiceIsolationEnabled while idle *)
ToggleFlag ==
    /\ engineState = "idle"
    /\ flag' = ~flag
    /\ vpPolicy' = IF ~flag THEN "active" ELSE "off"
    /\ policyDevice' = "none"
    /\ reconfigCount' = 0
    /\ UNCHANGED <<
        targetDevice, preparedGraph, preparedDevice, engineState,
        boundDevice, attemptOutcome, warmPoolSpare, fallbackUsedInAttempt
        >>

(* 2. Target input microphone switches while idle; clears prior device latch *)
SwitchDevice(d) ==
    /\ engineState = "idle"
    /\ d \in Devices
    /\ d /= targetDevice
    /\ targetDevice' = d
    /\ IF vpPolicy /= "off" /\ d /= policyDevice THEN
           /\ vpPolicy' = "active"
           /\ policyDevice' = d
           /\ reconfigCount' = 0
       ELSE
           UNCHANGED <<vpPolicy, policyDevice, reconfigCount>>
    /\ UNCHANGED <<
        flag, preparedGraph, preparedDevice, engineState,
        boundDevice, attemptOutcome, warmPoolSpare, fallbackUsedInAttempt
        >>

(* 3. WarmEnginePool stays strictly raw-only *)
WarmPoolRefill ==
    /\ warmPoolSpare = "none"
    /\ warmPoolSpare' = "raw"
    /\ UNCHANGED <<
        flag, targetDevice, vpPolicy, policyDevice, reconfigCount,
        preparedGraph, preparedDevice, engineState, boundDevice,
        attemptOutcome, fallbackUsedInAttempt
        >>

WarmPoolInvalidate ==
    /\ warmPoolSpare = "raw"
    /\ warmPoolSpare' = "none"
    /\ UNCHANGED <<
        flag, targetDevice, vpPolicy, policyDevice, reconfigCount,
        preparedGraph, preparedDevice, engineState, boundDevice,
        attemptOutcome, fallbackUsedInAttempt
        >>

(* 4. Begin a bounded start attempt using VoiceIsolationPolicy resolution.
   Bluetooth ("bt") is excluded so AUVoiceIO never hijacks idle A2DP playback
   into HFP/SCO or triggers SCO stream-wait timeouts and configChangeLoop storms. *)
BeginStart ==
    /\ engineState = "idle"
    /\ attemptOutcome' = "none"
    /\ boundDevice' = "none"
    /\ fallbackUsedInAttempt' = FALSE
    /\ IF flag /\ targetDevice /= "bt" /\ vpPolicy = "active" /\ (policyDevice = "none" \/ policyDevice = targetDevice) THEN
           /\ engineState' = "starting_vp"
           /\ preparedGraph' = "vp"
           /\ preparedDevice' = targetDevice
           /\ policyDevice' = targetDevice
           /\ UNCHANGED <<vpPolicy, reconfigCount, warmPoolSpare>>
       ELSE
           /\ engineState' = "starting_raw"
           /\ preparedGraph' = "raw"
           /\ preparedDevice' = targetDevice
           /\ UNCHANGED <<vpPolicy, policyDevice, reconfigCount, warmPoolSpare>>
    /\ UNCHANGED <<flag, targetDevice>>

(* 5. VP start succeeds on expected target device *)
VPStartSucceedsExpectedDevice ==
    /\ engineState = "starting_vp"
    /\ engineState' = "running_vp"
    /\ boundDevice' = targetDevice
    /\ attemptOutcome' = "started"
    /\ UNCHANGED <<
        flag, targetDevice, vpPolicy, policyDevice, reconfigCount,
        preparedGraph, preparedDevice, warmPoolSpare, fallbackUsedInAttempt
        >>

(* 6. VP enable/start throws or raises NSException -> latch fallback, single inline raw retry *)
VPStartFailsOrException ==
    /\ engineState = "starting_vp"
    /\ ~fallbackUsedInAttempt
    /\ vpPolicy' = "fallback"
    /\ policyDevice' = targetDevice
    /\ reconfigCount' = 0
    /\ fallbackUsedInAttempt' = TRUE
    /\ engineState' = "starting_raw"
    /\ preparedGraph' = "raw"
    /\ preparedDevice' = targetDevice
    /\ boundDevice' = "none"
    /\ UNCHANGED <<flag, targetDevice, attemptOutcome, warmPoolSpare>>

(* 7. Post-start device verification detects silent VPIO hijack -> tear down VP, single raw retry *)
VPStartDeviceHijacked(wrongDev) ==
    /\ engineState = "starting_vp"
    /\ ~fallbackUsedInAttempt
    /\ wrongDev \in Devices
    /\ wrongDev /= targetDevice
    /\ vpPolicy' = "fallback"
    /\ policyDevice' = targetDevice
    /\ reconfigCount' = 0
    /\ fallbackUsedInAttempt' = TRUE
    /\ engineState' = "starting_raw"
    /\ preparedGraph' = "raw"
    /\ preparedDevice' = targetDevice
    /\ boundDevice' = "none"
    /\ UNCHANGED <<flag, targetDevice, attemptOutcome, warmPoolSpare>>

(* 8. Raw start succeeds on target device *)
RawStartSucceeds ==
    /\ engineState = "starting_raw"
    /\ engineState' = "running_raw"
    /\ boundDevice' = targetDevice
    /\ attemptOutcome' = "started"
    /\ UNCHANGED <<
        flag, targetDevice, vpPolicy, policyDevice, reconfigCount,
        preparedGraph, preparedDevice, warmPoolSpare, fallbackUsedInAttempt
        >>

(* 9. Raw start fails -> self-clean without leaving running engine *)
RawStartFails ==
    /\ engineState = "starting_raw"
    /\ engineState' = "self_cleaning"
    /\ attemptOutcome' = "failed"
    /\ boundDevice' = "none"
    /\ UNCHANGED <<
        flag, targetDevice, vpPolicy, policyDevice, reconfigCount,
        preparedGraph, preparedDevice, warmPoolSpare, fallbackUsedInAttempt
        >>

(* 10. Bounded start deadline elapsed or abandoned while starting *)
AttemptTimedOutOrSuperseded ==
    /\ engineState \in {"starting_vp", "starting_raw"}
    /\ engineState' = "self_cleaning"
    /\ attemptOutcome' \in {"timedOut", "superseded"}
    /\ boundDevice' = "none"
    /\ UNCHANGED <<
        flag, targetDevice, vpPolicy, policyDevice, reconfigCount,
        preparedGraph, preparedDevice, warmPoolSpare, fallbackUsedInAttempt
        >>

(* 11. Self-clean completes -> returns to idle with graph invalidated *)
FinishSelfClean ==
    /\ engineState = "self_cleaning"
    /\ engineState' = "idle"
    /\ preparedGraph' = "none"
    /\ preparedDevice' = "none"
    /\ boundDevice' = "none"
    /\ attemptOutcome' = "none"
    /\ fallbackUsedInAttempt' = FALSE
    /\ UNCHANGED <<flag, targetDevice, vpPolicy, policyDevice, reconfigCount, warmPoolSpare>>

(* 12. Normal stop preserves prepared graph for steady-state same-device reuse *)
StopRecording ==
    /\ engineState \in {"running_vp", "running_raw"}
    /\ engineState' = "idle"
    /\ boundDevice' = "none"
    /\ attemptOutcome' = "none"
    /\ fallbackUsedInAttempt' = FALSE
    /\ UNCHANGED <<
        flag, targetDevice, vpPolicy, policyDevice, reconfigCount,
        preparedGraph, preparedDevice, warmPoolSpare
        >>

(* 13. External AVAudioEngineConfigurationChange while VP is active on targetDevice *)
ExternalConfigChangeVP ==
    /\ vpPolicy = "active"
    /\ policyDevice = targetDevice
    /\ engineState \in {"idle", "running_vp"}
    /\ reconfigCount <= MaxReconfigures
    /\ LET nextCount == reconfigCount + 1 IN
       /\ reconfigCount' = nextCount
       /\ vpPolicy' = IF nextCount > MaxReconfigures THEN "fallback" ELSE "active"
    /\ preparedGraph' = "none"
    /\ preparedDevice' = "none"
    /\ IF engineState = "running_vp" THEN
           /\ engineState' = "self_cleaning"
           /\ boundDevice' = "none"
           /\ attemptOutcome' = "superseded"
       ELSE
           UNCHANGED <<engineState, boundDevice, attemptOutcome>>
    /\ UNCHANGED <<flag, targetDevice, policyDevice, warmPoolSpare, fallbackUsedInAttempt>>

(* 14. Sliding 30s window expiration drops oldest reconfigure event *)
WindowExpire ==
    /\ reconfigCount > 0
    /\ vpPolicy = "active"
    /\ reconfigCount' = reconfigCount - 1
    /\ UNCHANGED <<
        flag, targetDevice, vpPolicy, policyDevice, preparedGraph,
        preparedDevice, engineState, boundDevice, attemptOutcome,
        warmPoolSpare, fallbackUsedInAttempt
        >>

Next ==
    \/ ToggleFlag
    \/ \E d \in Devices : SwitchDevice(d)
    \/ WarmPoolRefill
    \/ WarmPoolInvalidate
    \/ BeginStart
    \/ VPStartSucceedsExpectedDevice
    \/ VPStartFailsOrException
    \/ \E d \in Devices : VPStartDeviceHijacked(d)
    \/ RawStartSucceeds
    \/ RawStartFails
    \/ AttemptTimedOutOrSuperseded
    \/ FinishSelfClean
    \/ StopRecording
    \/ ExternalConfigChangeVP
    \/ WindowExpire

Spec == Init /\ [][Next]_vars

(* Safety Invariants *)
NoIdleVPIOSpare ==
    warmPoolSpare /= "vp"

NoWrongDeviceRunning ==
    (engineState \in {"running_vp", "running_raw"}) => (boundDevice = targetDevice)

FallbackHonored ==
    (vpPolicy = "fallback" /\ policyDevice = targetDevice) =>
        (engineState \notin {"starting_vp", "running_vp"})

FlagOffMeansNoVP ==
    (~flag) => (engineState \notin {"starting_vp", "running_vp"})

GraphModeMatchesPolicy ==
    (engineState = "running_vp") =>
        (flag /\ vpPolicy = "active" /\ policyDevice = targetDevice /\ preparedGraph = "vp")

NoUnattendedRunningEngine ==
    (attemptOutcome \in {"timedOut", "superseded", "failed"}) =>
        (engineState \notin {"running_vp", "running_raw"})

ConfigStormBoundsRetries ==
    (reconfigCount > MaxReconfigures) => (vpPolicy = "fallback")

BoundedSingleFallbackRetry ==
    fallbackUsedInAttempt => (engineState /= "starting_vp" /\ engineState /= "running_vp")

BluetoothNeverUsesVP ==
    (targetDevice = "bt") => (engineState \notin {"starting_vp", "running_vp"})

=============================================================================
