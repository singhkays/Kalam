-------------------- MODULE UltraGreekReview --------------------
EXTENDS Naturals, Sequences
\* Two possible Greek spans flanking Latin words. Only the spelling field
\* of each Greek span may change. Outcomes abstract per-span checks.
VARIABLES eligible, outcome, next, edits, attempts, cancelled
vars == <<eligible, outcome, next, edits, attempts, cancelled>>
Sides == 1..2
Outcomes == {"strong", "weak", "different", "invalid", "error", "cancel", "skip"}
Init == /\ eligible \in BOOLEAN /\ outcome \in [Sides -> Outcomes]
        /\ next = 1 /\ edits = {} /\ attempts = 0 /\ cancelled = FALSE
Step == /\ next \in Sides /\ ~cancelled
        /\ next' = next+1 /\ UNCHANGED <<eligible,outcome>>
        /\ attempts' = IF eligible /\ outcome[next] # "skip" THEN attempts+1 ELSE attempts
        /\ cancelled' = (eligible /\ outcome[next] = "cancel")
        /\ edits' = IF cancelled' THEN {} ELSE
                    IF eligible /\ outcome[next] = "strong" THEN edits \cup {next} ELSE edits
Next == Step \/ ((cancelled \/ next = 3) /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars
Bounded == attempts <= 2 /\ (~eligible => attempts = 0)
NoCommit == cancelled => edits = {}
Safe == \A i \in edits : eligible /\ outcome[i] = "strong" /\ i < next
Complete == next = 3 /\ ~cancelled => edits = {i \in Sides : eligible /\ outcome[i] = "strong"}
==================================================================
