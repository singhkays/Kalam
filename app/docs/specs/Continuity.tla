--------------------- MODULE Continuity ---------------------
EXTENDS Naturals
CONSTANT Pinned
VARIABLES phase, sys, unit, generation, owner, progress, available
vars == <<phase,sys,unit,generation,owner,progress,available>>
Init == /\ phase = "idle" /\ sys = "USB" /\ unit = "none"
        /\ generation = 0 /\ owner = 0 /\ progress = FALSE /\ available = TRUE
Start == /\ phase = "idle" /\ available /\ generation < 2
         /\ phase' = "starting" /\ unit' = "USB"
         /\ generation' = generation+1 /\ owner' = generation+1
         /\ progress' = FALSE /\ UNCHANGED <<sys,available>>
Ready == /\ phase = "starting" /\ available /\ unit = "USB"
         /\ phase' = "live"
         /\ UNCHANGED <<sys,unit,generation,owner,progress,available>>
Route == /\ sys' \in {"USB","AirPods"}
         /\ unit' = IF phase = "live" /\ ~Pinned THEN sys' ELSE unit
         /\ UNCHANGED <<phase,generation,owner,progress,available>>
Render == /\ phase = "live" /\ unit = "USB" /\ available
          /\ progress' = ~progress
          /\ UNCHANGED <<phase,sys,unit,generation,owner,available>>
Stop(g) == /\ phase \in {"starting","live"} /\ g = owner
           /\ phase' = "closing"
           /\ UNCHANGED <<sys,unit,generation,owner,progress,available>>
WrongDevice == /\ phase \in {"starting","live"}
               /\ unit' = "AirPods" /\ phase' = "closing"
               /\ UNCHANGED <<sys,generation,owner,progress,available>>
Disconnect == /\ available /\ available' = FALSE
              /\ phase' = IF phase = "idle" THEN phase ELSE "closing"
              /\ UNCHANGED <<unit,sys,generation,owner,progress>>
Close == /\ phase = "closing" /\ phase' = "idle" /\ unit' = "none" /\ owner' = 0
         /\ UNCHANGED <<sys,generation,progress,available>>
Next == Start \/ Ready \/ Route \/ Render \/ WrongDevice \/ Disconnect \/ Close \/ (\E g \in 1..2: Stop(g))
Spec == Init /\ [][Next]_vars /\ WF_vars(Close) /\ WF_vars(Render)
Bound == phase = "live" => (unit = "USB" /\ available /\ generation = owner)
Released == (phase = "idle") <=> (unit = "none" /\ owner = 0)
NoOverlap == phase # "idle" => owner = generation
Cleanup == (phase = "closing") ~> (phase = "idle")
Capture == /\ (phase = "live" /\ ~progress) ~> (progress \/ phase # "live")
           /\ (phase = "live" /\ progress) ~> (~progress \/ phase # "live")
=============================================================
