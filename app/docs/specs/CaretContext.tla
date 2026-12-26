--------------------------- MODULE CaretContext ---------------------------
EXTENDS Naturals
VARIABLES field, full, caret, reply, phase, reads, width, context, stripped
inputs == <<field, full, caret, reply>>
vars == <<inputs, phase, reads, width, context, stripped>>

Init == /\ field \in {"secure", "search", "ordinary"}
        /\ full \in BOOLEAN
        /\ caret \in {0, 1, 79, 80, 81, 1000}  \* 0 includes ineligible selections
        /\ reply \in {"exact", "short", "unsupported"}
        /\ phase = "validate" /\ reads = 0 /\ width = 0
        /\ context = "none" /\ stripped = FALSE

Read == /\ phase = "validate"
        /\ IF field = "secure"
           THEN /\ phase' = "blocked" /\ UNCHANGED <<reads, context>>
           ELSE /\ phase' = IF full \/ caret = 0 THEN "format" ELSE "range"
                /\ reads' = 2
                /\ context' = IF full THEN "full" ELSE "none"
        /\ UNCHANGED <<width, stripped>>

Window == /\ phase = "range" /\ phase' = "format"
          /\ width' = IF caret > 80 THEN 80 ELSE caret
          /\ reads' = reads + 1
          /\ context' = IF reply = "exact" THEN "slice" ELSE "none"
          /\ UNCHANGED stripped

\* Model a dictation ending in a removable period.
Format == /\ phase = "format" /\ phase' = "write"
          /\ stripped' = (field = "search")
          /\ UNCHANGED <<reads, width, context>>

Write == /\ phase = "write"
         /\ phase' \in {"refused", IF context = "full" THEN "verify" ELSE "unconfirmed"}
         /\ UNCHANGED <<reads, width, context, stripped>>

Next == /\ UNCHANGED inputs
        /\ (Read \/ Window \/ Format \/ Write \/
            (phase \in {"blocked","refused","verify","unconfirmed"} /\ UNCHANGED vars))

Secure == field = "secure" => (reads = 0 /\ phase \in {"validate","blocked"})
Bounded == /\ reads <= 3 /\ width <= 80 /\ width <= caret
           /\ (full => reads <= 2)
           /\ (context = "slice" => (~full /\ width > 0 /\ reply = "exact"))
Delivery == /\ (phase = "verify" => full)
            /\ (phase \in {"write","refused","verify","unconfirmed"} =>
                 /\ stripped = (field = "search")
                 /\ (context = "slice") = (~full /\ caret > 0 /\ reply = "exact"))
=============================================================================
