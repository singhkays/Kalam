-------------------- MODULE GreekFinalSigma --------------------
EXTENDS Naturals
\* Two successive aligned word boundaries, evaluated twice. Nonzero IDs
\* represent sibilant bursts. Equal IDs model overlapping search windows.
VARIABLES ultra, aligned, form, burst, suffix, step
input == <<ultra, aligned, form, burst>>
vars == <<input, suffix, step>>
Words == 1..2
Original(i) == IF form[i] = "existing" THEN 1 ELSE 0
Init == /\ ultra \in BOOLEAN /\ aligned \in BOOLEAN
        /\ form \in [Words -> {"eligible","other","existing","competing"}]
        /\ burst \in [Words -> 0..2]
        /\ suffix = [i \in Words |-> Original(i)] /\ step = 0
Evidence(i) == ultra /\ aligned /\ form[i] = "eligible" /\ burst[i] # 0
Next == \/ /\ step < 4 /\ step' = step+1 /\ UNCHANGED input
           /\ LET i == 1+(step % 2)
                  used == i = 2 /\ suffix[1] > 0 /\ burst[1] = burst[2]
              IN suffix' = IF Evidence(i) /\ suffix[i] = 0 /\ ~used
                           THEN [suffix EXCEPT ![i] = @ + 1] ELSE suffix
        \/ /\ step = 4 /\ UNCHANGED vars
Spec == Init /\ [][Next]_vars
NoDuplicate == suffix \in [Words -> 0..1]
Preserved == \A i \in Words : Original(i) = 1 => suffix[i] = 1
NoFalseAddition == \A i \in Words : ~Evidence(i) => suffix[i] = Original(i)
NoReuse == burst[1] = burst[2] /\ suffix[1] = 1 => suffix[2] = Original(2)
Restored == step >= 2 =>
            /\ (Evidence(1) => suffix[1] = 1)
            /\ (Evidence(2) /\ (burst[1] # burst[2] \/ suffix[1] = 0) => suffix[2] = 1)
==================================================================
