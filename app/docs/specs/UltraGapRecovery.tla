-------------------- MODULE UltraGapRecovery --------------------
EXTENDS Sequences, Naturals
VARIABLES ultra, valid, gap, acoustic, outcomes, phase, output, retries
input == <<ultra, valid, gap, acoustic, outcomes>>
vars == <<input, phase, output, retries>>
Base == <<"left","right">>
Eligible == ultra /\ valid /\ gap # "none" /\ acoustic # "reject"
Budget == IF gap = "both" THEN 2 ELSE 1
Ordered == CASE gap = "prefix" -> <<"first">> \o Base
             [] gap = "suffix" -> Base \o <<"first">>
             [] gap = "both" -> <<"second">> \o Base \o <<"first">>
             [] OTHER -> <<"left","first","right">>
Init == /\ ultra \in BOOLEAN /\ valid \in BOOLEAN
        /\ acoustic \in {"reject", "pause", "continuous"}
        /\ gap \in {"none", "both", "prefix", "suffix", "interior"}
        /\ outcomes \in [1..Budget -> {"latin","nonLatin","empty","error","cancel"}]
        /\ phase = "base" /\ output = Base /\ retries = 0
Plan == /\ phase = "base" /\ UNCHANGED <<input, output, retries>>
        /\ phase' = IF Eligible THEN "retry" ELSE "done"
Resolve == LET n == retries+1
               result == outcomes[n]
           IN /\ phase = "retry" /\ UNCHANGED input /\ retries' = n
              /\ phase' = CASE result = "cancel" -> "cancelled"
                            [] result = "latin" /\ n < Budget -> "retry"
                            [] OTHER -> "done"
              /\ output' = CASE result = "cancel" -> <<>>
                             [] result = "latin" /\ n = Budget -> Ordered
                             [] OTHER -> Base
Next == Plan \/ Resolve \/ (phase \in {"done","cancelled"} /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars
Success == Eligible /\ \A i \in DOMAIN outcomes : outcomes[i] = "latin"
Bounded == retries \in 0..Budget /\ (retries > 0 => Eligible)
NoLoss == phase = "done" => SelectSeq(output, LAMBDA x: x \in {"left","right"}) = Base
NoSpurious == phase = "done" /\ ~Success => output = Base
NoCommit == phase = "cancelled" => output = <<>>
Recover == phase = "done" /\ Success => output = Ordered
==================================================================
