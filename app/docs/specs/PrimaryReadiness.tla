---------------- MODULE PrimaryReadiness ----------------
VARIABLES phase, backup, ready, stale, requested, device, latched, path
vars == <<phase, backup, ready, stale, requested, device, latched, path>>
Init == /\ requested = FALSE /\ device = "none" /\ latched = "none" /\ path = "none"
        /\ phase = "idle" /\ backup = "off" /\ ready = FALSE /\ stale = FALSE
Press == /\ phase = "idle" /\ phase' = "starting"
         /\ requested' \in BOOLEAN
         /\ device' \in {"A","B"} /\ UNCHANGED latched
         /\ path' = IF requested' /\ latched = device' THEN "hal" ELSE "standard"
         /\ backup' = IF requested' THEN "starting" ELSE "off"
         /\ UNCHANGED <<ready, stale>>
First == /\ phase = "starting" /\ phase' = "recording"
         /\ ready' = TRUE /\ UNCHANGED <<backup, stale, requested, device, latched, path>>
Resolve == /\ backup = "starting" /\ backup' \in {"running", "late", "dropped", "failed"}
           /\ UNCHANGED <<phase, ready, stale, requested, device, latched, path>>
\* Stop abstracts drain with or without a capture shortfall.
Stop == /\ phase # "idle" /\ phase' = "idle" /\ ready' = FALSE
        /\ device' = "none" /\ path' = "none"
        /\ latched' \in IF requested THEN {device, IF latched = device THEN device ELSE "none"} ELSE {"none"}
        /\ requested' = FALSE /\ backup' = "off" /\ stale' = (stale \/ backup \in {"starting", "running", "stalled", "late", "dropped"})
Cleanup == /\ stale /\ stale' = FALSE /\ UNCHANGED <<phase, ready, backup, requested, device, latched, path>>
\* After the grace interval, a backup callback can rescue a missing first buffer.
CanCover == backup = "running"
WatchdogCountsBackup == CanCover
RejectIneligible == backup \in {"late", "dropped"} => ~WatchdogCountsBackup /\ phase # "rescued"
Rescue == /\ phase = "starting" /\ CanCover /\ phase' = "rescued"
          /\ ready' = TRUE /\ UNCHANGED <<backup, stale, requested, device, latched, path>>
\* A worker missing the start deadline still owns only its own graph.
Deadline == /\ phase = "starting" /\ CanCover
            /\ phase' = "rescued" /\ ready' = TRUE /\ stale' = TRUE
            /\ UNCHANGED <<backup, requested, device, latched, path>>
KeepLive == (phase = "starting" /\ backup = "running") =>
    ENABLED (Deadline /\ ready' /\ phase' = "rescued" /\ stale')
Stall == /\ phase = "starting" /\ backup = "running" /\ backup' = "stalled"
         /\ UNCHANGED <<phase, ready, stale, requested, device, latched, path>>
RejectStall == backup = "stalled" => ~ENABLED Deadline
Next == Stall \/ Deadline \/ Press \/ Rescue \/ First \/ Resolve \/ Stop \/ Cleanup
CanOverlap == /\ phase = "idle" => ENABLED (Press /\ backup' = "starting")
              /\ requested = (backup # "off")
              /\ (requested /\ phase = "starting" /\ backup = "starting") => ENABLED Resolve
ReadyOnFirst == /\ ready = (phase \in {"recording", "rescued"})
                /\ phase = "rescued" => backup = "running"
Independent == /\ phase = "starting" => ENABLED First
               /\ phase # "idle" => ENABLED Stop
               /\ phase = "idle" => ENABLED Press
DeviceScoped == phase # "idle" => ((path = "hal") = (requested /\ device = latched))
NoOrphan == phase = "idle" => backup = "off"
=========================================================
