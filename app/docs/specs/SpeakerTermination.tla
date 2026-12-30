------------------------ MODULE SpeakerTermination ------------------------
EXTENDS Naturals
\* Companion to SpeakerDucking. A worker can finish before, during or after
\* the AppKit quit decision, or stall indefinitely. Time is abstracted to
\* deadline delivery. No fairness assumption is made about the HAL worker.
VARIABLES phase, worker, replies, expired
vars == <<phase, worker, replies, expired>>

Init == /\ phase = "running"
        /\ worker \in {"idle", "muted"}
        /\ replies = 0 /\ expired = FALSE

Stop == /\ phase = "running" /\ worker = "muted"
        /\ worker' = "pending"
        /\ UNCHANGED <<phase, replies, expired>>

Quit == /\ phase = "running"
        /\ worker' = IF worker = "muted" THEN "pending" ELSE worker
        /\ phase' = IF worker' = "pending" THEN "waiting" ELSE "exit"
        /\ UNCHANGED <<replies, expired>>

Reply == /\ phase' = "exit" /\ replies' = replies + 1

Complete == /\ worker = "pending" /\ worker' = "idle"
            /\ IF phase = "waiting" THEN Reply ELSE UNCHANGED <<phase, replies>>
            /\ UNCHANGED expired

Deadline == /\ phase = "waiting" /\ expired' = TRUE /\ Reply /\ UNCHANGED worker
Next == Stop \/ Quit \/ Complete \/ Deadline \/ (phase = "exit" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Deadline)

NoEarlyExit == (phase = "exit" /\ worker = "pending") => expired
SingleReply == replies <= 1
NoRemute == phase # "running" => worker # "muted"
QuitProgress == (phase = "waiting") ~> (phase = "exit" /\ replies = 1)
===========================================================================
