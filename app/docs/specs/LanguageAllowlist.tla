-------------------- MODULE LanguageAllowlist --------------------
EXTENDS Sequences, Naturals
VARIABLES ultra, chosen, raw, kept, phase
vars == <<ultra, chosen, raw, kept, phase>>
Languages == {"English", "Greek", "Russian", "Ukrainian", "Bulgarian"}
Classes == {"latin", "neutral", "punctuation", "greek", "cyrillic", "other"}
Enabled == ultra /\ chosen # {}
Allow(c) == ~Enabled \/ c \in {"latin", "neutral", "punctuation"}
            \/ (c = "greek" /\ "Greek" \in chosen)
            \/ (c = "cyrillic" /\ chosen \cap {"Russian","Ukrainian","Bulgarian"} # {})
Init == /\ ultra \in BOOLEAN /\ chosen \in SUBSET Languages
        /\ raw \in [1..2 -> Classes] /\ kept = <<>> /\ phase = "raw"
Pieces == [i \in 1..2 |-> IF Allow(raw[i]) THEN <<raw[i]>> ELSE <<>>]
Candidate == Pieces[1] \o Pieces[2]
OnlyPunctuation(seq) == \A i \in DOMAIN seq : seq[i] = "punctuation"
Next == \/ /\ phase = "raw" /\ kept' = IF Len(Candidate) < Len(raw) /\ OnlyPunctuation(Candidate)
                                     THEN <<>> ELSE Candidate
           /\ phase' = "filtered" /\ UNCHANGED <<ultra, chosen, raw>>
        \/ /\ phase = "filtered"
           /\ phase' \in {"cleanup", "fallback", "held"}
           /\ UNCHANGED <<ultra, chosen, raw, kept>>
        \/ /\ phase \in {"cleanup", "fallback", "held"} /\ UNCHANGED vars
Spec == Init /\ [][Next]_vars
Safe == phase # "raw" => \A i \in DOMAIN kept : Allow(kept[i])
Orphan == ~OnlyPunctuation(raw) /\ OnlyPunctuation(SelectSeq(raw, Allow))
NoOrphan == phase # "raw" /\ Orphan => kept = <<>>
Preserve == phase # "raw" /\ ~Orphan => kept = SelectSeq(raw, Allow)
Bypass == phase # "raw" /\ ~Enabled => kept = raw
==================================================================
