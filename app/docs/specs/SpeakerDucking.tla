--------------------------- MODULE SpeakerDucking ---------------------------
EXTENDS Naturals

\* Each route represents a distinct, stable device. The two positive volume
\* levels distinguish a user adjustment from the level saved before muting.
\* Model successful synchronous IO. Swift tests also inject HAL failures,
\* device ID reuse and source changes behind a single device ID.
Routes == {"speaker", "wired", "airpods", "unknown"}
Levels == 0..2
VARIABLES active, route, volume, saved, writes
vars == <<active, route, volume, saved, writes>>

Init == /\ active = FALSE
        /\ route = "speaker"
        /\ volume = [r \in Routes |-> 2]
        /\ saved = 0
        /\ writes = {}

Eligible(r) == r = "speaker"

\* Start runs after the cue. Notifications re-read the current route.
\* A duplicate notification must not re-mute a user-adjusted speaker.
Reconcile(on, r) ==
    LET release == saved # 0 /\ (~on \/ r # route)
        restore == release /\ volume[route] = 0
        mute == on /\ Eligible(r) /\ (saved = 0 \/ release) /\ volume[r] > 0
        after == IF restore THEN [volume EXCEPT ![route] = saved] ELSE volume
    IN /\ active' = on
       /\ route' = r
       /\ saved' = IF mute THEN volume[r] ELSE IF release THEN 0 ELSE saved
       /\ volume' = IF mute THEN [after EXCEPT ![r] = 0] ELSE after
       /\ writes' = (IF restore THEN {route} ELSE {}) \cup (IF mute THEN {r} ELSE {})

Start == ~active /\ Reconcile(TRUE, route)
Stop == active /\ Reconcile(FALSE, route)
Notify == \E r \in Routes : Reconcile(active, r)
Adjust == /\ volume' = [volume EXCEPT !["speaker"] = 1]
          /\ writes' = {}
          /\ UNCHANGED <<active, route, saved>>
Next == Start \/ Stop \/ Notify \/ Adjust
Spec == Init /\ [][Next]_vars

TypeOK == /\ active \in BOOLEAN /\ route \in Routes
          /\ volume \in [Routes -> Levels] /\ saved \in Levels /\ writes \subseteq Routes
SpeakerWritesOnly == writes \subseteq {"speaker"}
NoStaleRestore == saved # 0 => (active /\ route = "speaker")
SpeakerCovered == (active /\ route = "speaker") => saved # 0
RestoredOnExit == saved = 0 => volume["speaker"] # 0
RestoreExactLevel == [][(saved # 0 /\ saved' = 0 /\ volume["speaker"] = 0) =>
                          volume'["speaker"] = saved]_vars
PreserveAdjustment == [][(saved # 0 /\ volume["speaker"] = 1) =>
                         (volume'["speaker"] = 1 /\ writes' = {})]_vars
=============================================================================
