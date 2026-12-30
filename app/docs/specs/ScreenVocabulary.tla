-------------------------- MODULE ScreenVocabulary --------------------------
(***************************************************************************
 * Formal model of Kalam's generation-tagged focused-window screen
 * vocabulary lifecycle (§2.1, Approach 1).
 *
 * Bridges:
 *   - ScreenVocabularyWorker (off-main bounded AX capture, fail-closed
 *     SecureInput / AXSecureTextField guard, cooperative cancellation)
 *   - DictationRuntime (generation-tagged press capture, non-blocking
 *     key-up cancel & take-and-clear, abort/lock/sleep/terminate cleanup,
 *     stale speculative precomputedPostProcess invalidation)
 *   - TranscriptPostProcessor (ephemeral per-dictation application only;
 *     never retained across sessions or on HeldTranscript)
 *
 * Constants:
 *   MaxGen  Maximum number of dictation generations (e.g. 3)
 *
 * Zero-JDK note: Kalam mirrors this exact spec in Swift Testing
 * (ScreenVocabularyModelTests.swift) for exhaustive BFS verification on CI.
 * Optional local TLC invocation is documented in README.md.
 ***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANT MaxGen

ASSUME MaxGen \in Nat /\ MaxGen >= 2

SessionPhases == {"idle", "recording", "finalizing", "committed", "aborted"}
ActivePhases == {"recording", "finalizing"}
RestingPhases == {"idle", "committed", "aborted"}
SecureKinds == {"none", "globalSecureInput", "secureFocusedField"}
WorkerStates == {"idle", "reading", "done", "timedOut", "cancelled"}
SpecStates == {"none", "withoutVocab", "withVocab"}

VARIABLES
    activeGen,              \* Current session generation (0..MaxGen)
    sessionPhase,           \* Current dictation phase
    secureAtPress,          \* Secure input state observed at active press
    workerState,            \* Active generation worker state
    workerGen,              \* Generation owned by active worker slot
    workerPressWasSecure,   \* TRUE iff active worker's press saw secure input
    workerReadWindow,       \* TRUE iff active worker read AX window content
    workerTermsPresent,     \* TRUE iff active worker extracted non-empty terms
    staleWorkerGen,         \* Delayed prior-gen worker still unwinding on OS thread (0 = none)
    staleWorkerWasSecure,   \* TRUE iff stale worker's press saw secure input
    storedVocabGen,         \* Generation tag of in-memory snapshot stored on Session (0 = none)
    storedTermsPresent,     \* TRUE iff non-empty snapshot is retained on Session
    specPreprocessed,       \* SpeculativeASRSession pre-processing state for active session
    usedSpecPreprocess,     \* TRUE iff final commit reused precomputedPostProcess
    committedVocabGen,      \* Generation tag of vocab applied to last committed output (0 = none)
    committedAppliedVocab,  \* TRUE iff ScreenVocabularyMatcher ran on last committed output
    committedFromSecure     \* TRUE iff last committed output used terms from a secure press

vars == <<
    activeGen, sessionPhase, secureAtPress,
    workerState, workerGen, workerPressWasSecure, workerReadWindow, workerTermsPresent,
    staleWorkerGen, staleWorkerWasSecure,
    storedVocabGen, storedTermsPresent,
    specPreprocessed, usedSpecPreprocess,
    committedVocabGen, committedAppliedVocab, committedFromSecure
>>

TypeOK ==
    /\ activeGen \in 0..MaxGen
    /\ sessionPhase \in SessionPhases
    /\ secureAtPress \in SecureKinds
    /\ workerState \in WorkerStates
    /\ workerGen \in 0..MaxGen
    /\ workerPressWasSecure \in BOOLEAN
    /\ workerReadWindow \in BOOLEAN
    /\ workerTermsPresent \in BOOLEAN
    /\ staleWorkerGen \in 0..MaxGen
    /\ staleWorkerWasSecure \in BOOLEAN
    /\ storedVocabGen \in 0..MaxGen
    /\ storedTermsPresent \in BOOLEAN
    /\ specPreprocessed \in SpecStates
    /\ usedSpecPreprocess \in BOOLEAN
    /\ committedVocabGen \in 0..MaxGen
    /\ committedAppliedVocab \in BOOLEAN
    /\ committedFromSecure \in BOOLEAN

Init ==
    /\ activeGen = 0
    /\ sessionPhase = "idle"
    /\ secureAtPress = "none"
    /\ workerState = "idle"
    /\ workerGen = 0
    /\ workerPressWasSecure = FALSE
    /\ workerReadWindow = FALSE
    /\ workerTermsPresent = FALSE
    /\ staleWorkerGen = 0
    /\ staleWorkerWasSecure = FALSE
    /\ storedVocabGen = 0
    /\ storedTermsPresent = FALSE
    /\ specPreprocessed = "none"
    /\ usedSpecPreprocess = FALSE
    /\ committedVocabGen = 0
    /\ committedAppliedVocab = FALSE
    /\ committedFromSecure = FALSE

(* 1. Hotkey press starts next generation (from rest or superseding active session).
 *    Clears prior stored snapshot immediately. If prior worker was still reading,
 *    it may remain in flight as staleWorkerGen to model delayed OS thread unwinding. *)
PressStart ==
    /\ activeGen < MaxGen
    /\ LET nextGen == activeGen + 1
           keepStale == (workerState = "reading")
       IN \E sec \in SecureKinds :
              /\ activeGen' = nextGen
              /\ sessionPhase' = "recording"
              /\ secureAtPress' = sec
              /\ workerGen' = nextGen
              /\ workerPressWasSecure' = (sec # "none")
              /\ workerReadWindow' = FALSE
              /\ workerTermsPresent' = FALSE
              /\ workerState' = IF sec = "none" THEN "reading" ELSE "cancelled"
              /\ staleWorkerGen' = IF keepStale THEN workerGen ELSE staleWorkerGen
              /\ staleWorkerWasSecure' = IF keepStale THEN workerPressWasSecure ELSE staleWorkerWasSecure
              /\ storedVocabGen' = 0
              /\ storedTermsPresent' = FALSE
              /\ specPreprocessed' = "none"
              /\ usedSpecPreprocess' = FALSE
              /\ committedVocabGen' = 0
              /\ committedAppliedVocab' = FALSE
              /\ committedFromSecure' = FALSE

(* 2. Active worker finishes reading within the 150 ms budget (terms or empty).
 *    Only attaches if generation matches activeGen, session is recording, and non-secure. *)
WorkerComplete ==
    /\ workerState = "reading"
    /\ ~workerPressWasSecure
    /\ \E hasTerms \in BOOLEAN :
           /\ workerState' = "done"
           /\ workerReadWindow' = TRUE
           /\ workerTermsPresent' = hasTerms
           /\ IF workerGen = activeGen /\ sessionPhase = "recording" /\ hasTerms THEN
                  /\ storedVocabGen' = workerGen
                  /\ storedTermsPresent' = TRUE
              ELSE
                  /\ storedVocabGen' = storedVocabGen
                  /\ storedTermsPresent' = storedTermsPresent
    /\ UNCHANGED <<
           activeGen, sessionPhase, secureAtPress, workerGen, workerPressWasSecure,
           staleWorkerGen, staleWorkerWasSecure,
           specPreprocessed, usedSpecPreprocess,
           committedVocabGen, committedAppliedVocab, committedFromSecure
       >>

(* 3. Active worker hits 150 ms budget timeout without attaching terms. *)
WorkerTimeout ==
    /\ workerState = "reading"
    /\ workerState' = "timedOut"
    /\ workerReadWindow' = FALSE
    /\ workerTermsPresent' = FALSE
    /\ UNCHANGED <<
           activeGen, sessionPhase, secureAtPress, workerGen, workerPressWasSecure,
           staleWorkerGen, staleWorkerWasSecure,
           storedVocabGen, storedTermsPresent,
           specPreprocessed, usedSpecPreprocess,
           committedVocabGen, committedAppliedVocab, committedFromSecure
       >>

(* 4. Delayed stale worker from an earlier superseded/cancelled generation finishes.
 *    Generation/phase check strictly drops its result. *)
LateStaleWorkerComplete ==
    /\ staleWorkerGen # 0
    /\ staleWorkerGen' = 0
    /\ staleWorkerWasSecure' = FALSE
    /\ UNCHANGED <<
           activeGen, sessionPhase, secureAtPress,
           workerState, workerGen, workerPressWasSecure, workerReadWindow, workerTermsPresent,
           storedVocabGen, storedTermsPresent,
           specPreprocessed, usedSpecPreprocess,
           committedVocabGen, committedAppliedVocab, committedFromSecure
       >>

(* 5. SpeculativeASRSession pre-processes transcript before screen vocab arrives. *)
SpeculativePreprocess ==
    /\ sessionPhase = "recording"
    /\ specPreprocessed = "none"
    /\ specPreprocessed' = "withoutVocab"
    /\ UNCHANGED <<
           activeGen, sessionPhase, secureAtPress,
           workerState, workerGen, workerPressWasSecure, workerReadWindow, workerTermsPresent,
           staleWorkerGen, staleWorkerWasSecure,
           storedVocabGen, storedTermsPresent,
           usedSpecPreprocess,
           committedVocabGen, committedAppliedVocab, committedFromSecure
       >>

(* 6. Key-up begins finalization immediately without waiting for in-flight AX read.
 *    Overdue active worker is cancelled non-blockingly (optionally still unwinding as stale). *)
KeyUpBeginFinalize ==
    /\ sessionPhase = "recording"
    /\ sessionPhase' = "finalizing"
    /\ IF workerState = "reading" THEN
           /\ workerState' = "cancelled"
           /\ workerReadWindow' = FALSE
           /\ workerTermsPresent' = FALSE
           /\ \/ /\ staleWorkerGen' = workerGen
                 /\ staleWorkerWasSecure' = workerPressWasSecure
              \/ /\ staleWorkerGen' = staleWorkerGen
                 /\ staleWorkerWasSecure' = staleWorkerWasSecure
       ELSE
           /\ UNCHANGED <<workerState, workerReadWindow, workerTermsPresent, staleWorkerGen, staleWorkerWasSecure>>
    /\ UNCHANGED <<
           activeGen, secureAtPress, workerGen, workerPressWasSecure,
           storedVocabGen, storedTermsPresent,
           specPreprocessed, usedSpecPreprocess,
           committedVocabGen, committedAppliedVocab, committedFromSecure
       >>

(* 7. Commit finalization takes-and-clears session snapshot.
 *    When valid screen vocab arrived for activeGen, any speculative output computed
 *    without vocab MUST be discarded and re-run with screen vocab. *)
CommitFinalization ==
    /\ sessionPhase = "finalizing"
    /\ LET hasValidVocab == (storedTermsPresent /\ storedVocabGen = activeGen)
       IN /\ storedVocabGen' = 0
          /\ storedTermsPresent' = FALSE
          /\ sessionPhase' = "committed"
          /\ IF hasValidVocab THEN
                 /\ usedSpecPreprocess' = FALSE
                 /\ committedVocabGen' = activeGen
                 /\ committedAppliedVocab' = TRUE
                 /\ committedFromSecure' = (secureAtPress # "none")
             ELSE
                 /\ usedSpecPreprocess' = (specPreprocessed = "withoutVocab")
                 /\ committedVocabGen' = 0
                 /\ committedAppliedVocab' = FALSE
                 /\ committedFromSecure' = FALSE
    /\ UNCHANGED <<
           activeGen, secureAtPress,
           workerState, workerGen, workerPressWasSecure, workerReadWindow, workerTermsPresent,
           staleWorkerGen, staleWorkerWasSecure,
           specPreprocessed
       >>

(* 8. Escape, screen lock, screens sleep, session resign, or terminate aborts active session
 *    and clears stored snapshot immediately. *)
AbortSession ==
    /\ sessionPhase \in ActivePhases
    /\ sessionPhase' = "aborted"
    /\ storedVocabGen' = 0
    /\ storedTermsPresent' = FALSE
    /\ IF workerState = "reading" THEN
           /\ workerState' = "cancelled"
           /\ workerReadWindow' = FALSE
           /\ workerTermsPresent' = FALSE
           /\ \/ /\ staleWorkerGen' = workerGen
                 /\ staleWorkerWasSecure' = workerPressWasSecure
              \/ /\ staleWorkerGen' = staleWorkerGen
                 /\ staleWorkerWasSecure' = staleWorkerWasSecure
       ELSE
           /\ UNCHANGED <<workerState, workerReadWindow, workerTermsPresent, staleWorkerGen, staleWorkerWasSecure>>
    /\ UNCHANGED <<
           activeGen, secureAtPress, workerGen, workerPressWasSecure,
           specPreprocessed, usedSpecPreprocess,
           committedVocabGen, committedAppliedVocab, committedFromSecure
       >>

(* 9. Transition from committed/aborted back to idle. *)
ReturnToIdle ==
    /\ sessionPhase \in {"committed", "aborted"}
    /\ sessionPhase' = "idle"
    /\ UNCHANGED <<
           activeGen, secureAtPress,
           workerState, workerGen, workerPressWasSecure, workerReadWindow, workerTermsPresent,
           staleWorkerGen, staleWorkerWasSecure,
           storedVocabGen, storedTermsPresent,
           specPreprocessed, usedSpecPreprocess,
           committedVocabGen, committedAppliedVocab, committedFromSecure
       >>

Next ==
    \/ PressStart
    \/ WorkerComplete
    \/ WorkerTimeout
    \/ LateStaleWorkerComplete
    \/ SpeculativePreprocess
    \/ KeyUpBeginFinalize
    \/ CommitFinalization
    \/ AbortSession
    \/ ReturnToIdle
    \/ /\ activeGen = MaxGen
       /\ sessionPhase = "idle"
       /\ staleWorkerGen = 0
       /\ UNCHANGED vars

Spec ==
    Init /\ [][Next]_vars
    /\ WF_vars(WorkerComplete)
    /\ WF_vars(LateStaleWorkerComplete)
    /\ WF_vars(KeyUpBeginFinalize)
    /\ WF_vars(CommitFinalization)
    /\ WF_vars(ReturnToIdle)

(* === Safety Invariants === *)

NoCrossSessionLeakage ==
    /\ (storedVocabGen # 0 => storedVocabGen = activeGen /\ sessionPhase \in ActivePhases)
    /\ (sessionPhase = "committed" /\ committedVocabGen # 0 => committedVocabGen = activeGen)

NoSecureFieldRead ==
    /\ (workerPressWasSecure => ~workerReadWindow /\ ~workerTermsPresent)
    /\ ~committedFromSecure

NoPostSessionRetention ==
    (sessionPhase \in RestingPhases) => (storedVocabGen = 0 /\ ~storedTermsPresent)

NoStaleSpeculativeCommit ==
    (sessionPhase = "committed" /\ committedVocabGen = activeGen) =>
        (~usedSpecPreprocess /\ committedAppliedVocab)

(* === Liveness === *)

EventualSessionResolution ==
    (sessionPhase \in ActivePhases) ~> (sessionPhase \in RestingPhases)

=============================================================================
