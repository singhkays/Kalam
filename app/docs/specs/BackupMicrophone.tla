---------------- MODULE BackupMicrophone ----------------
VARIABLES phase, primary, backup, output, preview
vars == <<phase, primary, backup, output, preview>>
Init == /\ phase = "idle" /\ primary = "off"
        /\ backup = "off" /\ output = "none" /\ preview = FALSE
Press == /\ phase = "idle" /\ phase' = "recording"
         /\ primary' = "empty" /\ backup' \in {"starting", "off"}
         /\ output' = "none" /\ preview' = FALSE
Signal == /\ phase = "recording" /\ primary' \in {"empty", "silent", "nearSilent", "live", "noisy", "stalled"}
          /\ UNCHANGED <<phase, backup, output, preview>>
Start == /\ phase = "recording" /\ backup = "starting"
         /\ backup' \in {"off", "silent", "room", "partial", "dropped", "late", "complete"}
         /\ UNCHANGED <<phase, primary, output, preview>>
\* An in-flight primary decode can finish before or after the drain.
Complete == /\ phase \in {"recording", "draining"} /\ output # "backup"
            /\ preview' = TRUE
            /\ UNCHANGED <<phase, primary, backup, output>>
Failover == primary \in {"empty", "silent", "nearSilent", "stalled"} /\ backup = "complete"
Release == /\ phase = "recording" /\ phase' = "draining"
           /\ output' = IF Failover THEN "backup" ELSE "primary"
           /\ preview' = (preview /\ ~Failover)
           /\ UNCHANGED <<primary, backup>>
Deliver == /\ phase = "draining" /\ phase' = "delivered"
           /\ (output = "backup" \/ primary \in {"live", "stalled", "noisy"})
           /\ UNCHANGED <<primary, backup, output, preview>>
Clear == /\ phase # "idle" /\ phase' = "idle" /\ primary' = "off"
         /\ backup' = "off" /\ output' = "none" /\ preview' = FALSE
Next == Press \/ Signal \/ Start \/ Complete \/ Release \/ Deliver \/ Clear
Retry == phase = "recording" => primary # "off" /\ output = "none"
Quiet == phase = "idle" => primary = "off" /\ backup = "off" /\ ~preview
Priority == phase \in {"draining", "delivered"} /\ (primary \in {"live", "noisy"} \/ backup # "complete") => output = "primary"
NoWait == phase = "recording" => ENABLED Release
Recovery == phase = "draining" /\ primary \notin {"live", "noisy"} /\ backup = "complete" => output = "backup"
Once == phase = "delivered" => ~ENABLED Deliver
RejectRoom == backup = "room" => output # "backup"
NoEmptyDelivery == phase = "delivered" /\ primary \in {"empty", "silent", "nearSilent"} => output = "backup"
SourceIsolation == output = "backup" => ~preview
=========================================================
