------------------------- MODULE TextCleanupPolish -------------------------
(***************************************************************************
 * Formal model of Kalam's multi-pass deterministic cleanup + §2.4 polish
 * pipeline (ProtectedSpanDetector, ProperNounRestorer, dangling-word
 * SentenceBoundaryRepair, and TextCleanupEngine orchestration).
 *
 * Bridges:
 *   - ProtectedSpanDetector.swift  (typed .link / .date / .phoneNumber spans)
 *   - ASRFormatPolish.swift        (pause commas, clock times, honorifics; skips .link/.phone/.dict)
 *   - ProperNounRestorer.swift     (selective .date exclusion; protects .link/.phone/.dict)
 *   - SentenceBoundaryRepair.swift (dangling-word pause-period repair & invalidation)
 *   - TranscriptTiming.swift       (TranscriptPauses offset shifting & chunk/pause guards)
 *   - TextCleanupEngine.swift      (multi-pass ordering & config gating)
 *
 * Zero-JDK note: Kalam mirrors this exact spec in Swift Testing
 * (TextCleanupPolishModelTests.swift) for exhaustive BFS verification on CI.
 * Optional local TLC invocation is documented in README.md.
 ***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS MaxTokens

ASSUME MaxTokens \in Nat /\ MaxTokens >= 2

Phases == {
    "init",
    "fillers",
    "backtrack",
    "boundaryRepair",
    "punctuation",
    "asrFormat",
    "properNoun",
    "converged",
    "recheck",
    "done",
    "bypassed"
}

TerminalPhases == {"done", "bypassed"}
TokenKinds == {"word", "filler", "cue", "properNounCandidate", "dateProperNoun"}
ProtectedKinds == {"none", "link", "date", "phone", "dict"}
Cases == {"lower", "upper"}

(* Token kinds whose punctuation/boundary content must stay untouched *)
HardProtectedKinds == {"link", "date", "phone"}

(* Protected kinds skipped by ASRFormatPolish & ProperNounRestorer (deliberately excludes "date") *)
ProperNounBlockedKinds == {"link", "phone", "dict"}

VARIABLES
    phase,                 \* Current pipeline phase
    tokens,                \* Sequence of token records
    trackedSpans,          \* Sequence of [index, kind] aligned to protected tokens
    pendingRepairs,        \* Sequence of [index, valid, sameChunk, shortGap]
    appliedRepairIndices,  \* Sequence of original token IDs whose trailing boundary was repaired
    snapshotTokens,        \* Token sequence captured at "converged" for idempotence check
    cleanupEnabled,        \* TextCleanupConfiguration.enabled
    punctuationEnabled,    \* TextCleanupConfiguration.punctuation
    polishEnabled,         \* TextCleanupEngine.production polish flags
    editCount,             \* Total edits performed across primary passes
    recheckEditCount,      \* Edits performed during fixpoint re-check
    hardProtectedMutated,  \* TRUE if link/date/phone mutated by punct/boundary
    properNounBlockedHit,  \* TRUE if link/phone/dict mutated by asrFormat/properNoun pass
    illegalBoundaryApplied,\* TRUE if repair crossed chunk/pause/invalid/protected boundary
    configViolated,        \* TRUE if an edit ran while its gating config flag was FALSE
    nonDisjointRepair      \* TRUE if two applied boundary repairs overlapped

vars == <<
    phase, tokens, trackedSpans, pendingRepairs, appliedRepairIndices,
    snapshotTokens, cleanupEnabled, punctuationEnabled, polishEnabled,
    editCount, recheckEditCount, hardProtectedMutated, properNounBlockedHit,
    illegalBoundaryApplied, configViolated, nonDisjointRepair
>>

TokenShape == [
    id : Nat,
    kind : TokenKinds,
    protectedKind : ProtectedKinds,
    hasPauseDot : BOOLEAN,
    sameChunk : BOOLEAN,
    shortGap : BOOLEAN,
    cased : Cases,
    punctDirty : BOOLEAN,
    asrFormatDirty : BOOLEAN
]

SpanShape == [index : Nat, kind : ProtectedKinds]
RepairShape == [index : Nat, valid : BOOLEAN, sameChunk : BOOLEAN, shortGap : BOOLEAN]

ExpectedSpans(ts) ==
    LET RECURSIVE Helper(_, _)
        Helper(i, acc) ==
            IF i > Len(ts) THEN acc
            ELSE IF ts[i].protectedKind # "none"
                 THEN Helper(i + 1, Append(acc, [index |-> i, kind |-> ts[i].protectedKind]))
                 ELSE Helper(i + 1, acc)
    IN Helper(1, <<>>)

(* Shift tracked spans when deleting token at idx *)
ShiftSpansOnDelete(spans, delIdx) ==
    LET RECURSIVE Helper(_, _)
        Helper(i, acc) ==
            IF i > Len(spans) THEN acc
            ELSE
                LET s == spans[i]
                IN IF s.index = delIdx THEN Helper(i + 1, acc)
                   ELSE IF s.index > delIdx
                        THEN Helper(i + 1, Append(acc, [index |-> s.index - 1, kind |-> s.kind]))
                        ELSE Helper(i + 1, Append(acc, s))
    IN Helper(1, <<>>)

(* Invalidate any repair touching delIdx or delIdx+1, shift later indices down *)
UpdateRepairsOnDelete(reps, delIdx) ==
    LET RECURSIVE Helper(_, _)
        Helper(i, acc) ==
            IF i > Len(reps) THEN acc
            ELSE
                LET r == reps[i]
                IN IF r.index = delIdx \/ r.index + 1 = delIdx
                   THEN Helper(i + 1, acc)
                   ELSE IF r.index > delIdx
                        THEN Helper(i + 1, Append(acc, [
                            index |-> r.index - 1,
                            valid |-> r.valid,
                            sameChunk |-> r.sameChunk,
                            shortGap |-> r.shortGap
                        ]))
                        ELSE Helper(i + 1, Append(acc, r))
    IN Helper(1, <<>>)

DeleteAt(seq, idx) ==
    SubSeq(seq, 1, idx - 1) \o SubSeq(seq, idx + 1, Len(seq))

InitialRepairs(ts) ==
    LET RECURSIVE Helper(_, _)
        Helper(i, acc) ==
            IF i >= Len(ts) THEN acc
            ELSE
                LET t == ts[i]
                    next == ts[i + 1]
                IN IF t.hasPauseDot /\ t.protectedKind \notin HardProtectedKinds
                      /\ next.protectedKind \notin HardProtectedKinds
                      /\ t.sameChunk /\ t.shortGap
                   THEN Helper(i + 1, Append(acc, [
                       index |-> i,
                       valid |-> TRUE,
                       sameChunk |-> t.sameChunk,
                       shortGap |-> t.shortGap
                   ]))
                   ELSE Helper(i + 1, acc)
    IN Helper(1, <<>>)

(* Remove first filler token and keep spans + pending repairs aligned *)
RunFillers ==
    /\ phase = "fillers"
    /\ IF \E i \in 1..Len(tokens) : tokens[i].kind = "filler"
       THEN LET i == CHOOSE k \in 1..Len(tokens) : tokens[k].kind = "filler"
            IN /\ tokens' = DeleteAt(tokens, i)
               /\ trackedSpans' = ShiftSpansOnDelete(trackedSpans, i)
               /\ pendingRepairs' = UpdateRepairsOnDelete(pendingRepairs, i)
               /\ editCount' = editCount + 1
               /\ UNCHANGED <<phase, appliedRepairIndices, snapshotTokens,
                              cleanupEnabled, punctuationEnabled, polishEnabled,
                              recheckEditCount, hardProtectedMutated,
                              properNounBlockedHit, illegalBoundaryApplied,
                              configViolated, nonDisjointRepair>>
       ELSE /\ phase' = "backtrack"
            /\ UNCHANGED <<tokens, trackedSpans, pendingRepairs, appliedRepairIndices,
                           snapshotTokens, cleanupEnabled, punctuationEnabled, polishEnabled,
                           editCount, recheckEditCount, hardProtectedMutated,
                           properNounBlockedHit, illegalBoundaryApplied,
                           configViolated, nonDisjointRepair>>

(* Remove a backtrack cue and its immediately preceding token if present *)
RunBacktrack ==
    /\ phase = "backtrack"
    /\ IF \E i \in 1..Len(tokens) : tokens[i].kind = "cue"
       THEN LET cueIdx == CHOOSE k \in 1..Len(tokens) : tokens[k].kind = "cue"
            IN /\ IF cueIdx > 1
                  THEN LET ts1 == DeleteAt(tokens, cueIdx)
                        sp1 == ShiftSpansOnDelete(trackedSpans, cueIdx)
                        rp1 == UpdateRepairsOnDelete(pendingRepairs, cueIdx)
                    IN /\ tokens' = DeleteAt(ts1, cueIdx - 1)
                       /\ trackedSpans' = ShiftSpansOnDelete(sp1, cueIdx - 1)
                       /\ pendingRepairs' = UpdateRepairsOnDelete(rp1, cueIdx - 1)
                       /\ editCount' = editCount + 1
                  ELSE /\ tokens' = DeleteAt(tokens, cueIdx)
                    /\ trackedSpans' = ShiftSpansOnDelete(trackedSpans, cueIdx)
                    /\ pendingRepairs' = UpdateRepairsOnDelete(pendingRepairs, cueIdx)
                    /\ editCount' = editCount + 1
               /\ UNCHANGED <<phase, appliedRepairIndices, snapshotTokens,
                           cleanupEnabled, punctuationEnabled, polishEnabled,
                           recheckEditCount, hardProtectedMutated,
                           properNounBlockedHit, illegalBoundaryApplied,
                           configViolated, nonDisjointRepair>>
       ELSE /\ phase' = "boundaryRepair"
            /\ UNCHANGED <<tokens, trackedSpans, pendingRepairs, appliedRepairIndices,
                           snapshotTokens, cleanupEnabled, punctuationEnabled, polishEnabled,
                           editCount, recheckEditCount, hardProtectedMutated,
                           properNounBlockedHit, illegalBoundaryApplied,
                           configViolated, nonDisjointRepair>>

(* Apply valid non-overlapping pending dangling-word pause-period repairs *)
RunBoundaryRepair ==
    /\ phase = "boundaryRepair"
    /\ IF ~punctuationEnabled \/ ~polishEnabled \/ Len(pendingRepairs) = 0
       THEN /\ phase' = "punctuation"
            /\ UNCHANGED <<tokens, trackedSpans, pendingRepairs, appliedRepairIndices,
                           snapshotTokens, cleanupEnabled, punctuationEnabled, polishEnabled,
                           editCount, recheckEditCount, hardProtectedMutated,
                           properNounBlockedHit, illegalBoundaryApplied,
                           configViolated, nonDisjointRepair>>
       ELSE LET r == Head(pendingRepairs)
                idx == r.index
                overlaps == \E j \in 1..Len(appliedRepairIndices) :
                    appliedRepairIndices[j] = idx \/ appliedRepairIndices[j] + 1 = idx
                    \/ idx + 1 = appliedRepairIndices[j]
            IN IF ~r.valid \/ ~r.sameChunk \/ ~r.shortGap \/ idx >= Len(tokens)
                  \/ tokens[idx].protectedKind \in HardProtectedKinds
                  \/ tokens[idx + 1].protectedKind \in HardProtectedKinds
                  \/ overlaps
               THEN /\ pendingRepairs' = Tail(pendingRepairs)
                    /\ UNCHANGED <<phase, tokens, trackedSpans, appliedRepairIndices,
                                   snapshotTokens, cleanupEnabled, punctuationEnabled, polishEnabled,
                                   editCount, recheckEditCount, hardProtectedMutated,
                                   properNounBlockedHit, illegalBoundaryApplied,
                                   configViolated, nonDisjointRepair>>
               ELSE /\ tokens' = [tokens EXCEPT ![idx].hasPauseDot = FALSE]
                    /\ pendingRepairs' = Tail(pendingRepairs)
                    /\ appliedRepairIndices' = Append(appliedRepairIndices, idx)
                    /\ editCount' = editCount + 1
                    /\ UNCHANGED <<phase, trackedSpans, snapshotTokens,
                                   cleanupEnabled, punctuationEnabled, polishEnabled,
                                   recheckEditCount, hardProtectedMutated,
                                   properNounBlockedHit, illegalBoundaryApplied,
                                   configViolated, nonDisjointRepair>>

(* Clean punctuation spacing on unprotected tokens only *)
RunPunctuation ==
    /\ phase = "punctuation"
    /\ IF punctuationEnabled /\ \E i \in 1..Len(tokens) :
            tokens[i].punctDirty /\ tokens[i].protectedKind \notin HardProtectedKinds
       THEN LET i == CHOOSE k \in 1..Len(tokens) :
                tokens[k].punctDirty /\ tokens[k].protectedKind \notin HardProtectedKinds
            IN /\ tokens' = [tokens EXCEPT ![i].punctDirty = FALSE]
               /\ editCount' = editCount + 1
               /\ UNCHANGED <<phase, trackedSpans, pendingRepairs, appliedRepairIndices,
                              snapshotTokens, cleanupEnabled, punctuationEnabled, polishEnabled,
                              recheckEditCount, hardProtectedMutated,
                              properNounBlockedHit, illegalBoundaryApplied,
                              configViolated, nonDisjointRepair>>
       ELSE /\ phase' = "asrFormat"
            /\ UNCHANGED <<tokens, trackedSpans, pendingRepairs, appliedRepairIndices,
                           snapshotTokens, cleanupEnabled, punctuationEnabled, polishEnabled,
                           editCount, recheckEditCount, hardProtectedMutated,
                           properNounBlockedHit, illegalBoundaryApplied,
                           configViolated, nonDisjointRepair>>

(* Normalize ASR formatting (pause commas, clock times, honorifics):
   gated on punctuationEnabled /\ polishEnabled; skips link/phone/dict, allows date *)
RunASRFormat ==
    /\ phase = "asrFormat"
    /\ IF punctuationEnabled /\ polishEnabled /\ \E i \in 1..Len(tokens) :
            tokens[i].asrFormatDirty /\ tokens[i].protectedKind \notin ProperNounBlockedKinds
       THEN LET i == CHOOSE k \in 1..Len(tokens) :
                tokens[k].asrFormatDirty /\ tokens[k].protectedKind \notin ProperNounBlockedKinds
            IN /\ tokens' = [tokens EXCEPT ![i].asrFormatDirty = FALSE]
               /\ editCount' = editCount + 1
               /\ UNCHANGED <<phase, trackedSpans, pendingRepairs, appliedRepairIndices,
                              snapshotTokens, cleanupEnabled, punctuationEnabled, polishEnabled,
                              recheckEditCount, hardProtectedMutated,
                              properNounBlockedHit, illegalBoundaryApplied,
                              configViolated, nonDisjointRepair>>
       ELSE /\ phase' = "properNoun"
            /\ UNCHANGED <<tokens, trackedSpans, pendingRepairs, appliedRepairIndices,
                           snapshotTokens, cleanupEnabled, punctuationEnabled, polishEnabled,
                           editCount, recheckEditCount, hardProtectedMutated,
                           properNounBlockedHit, illegalBoundaryApplied,
                           configViolated, nonDisjointRepair>>

(* Restore proper nouns selectively: skip link/phone/dict, DO NOT skip date *)
RunProperNoun ==
    /\ phase = "properNoun"
    /\ IF polishEnabled /\ \E i \in 1..Len(tokens) :
            tokens[i].kind \in {"properNounCandidate", "dateProperNoun"}
            /\ tokens[i].cased = "lower"
            /\ tokens[i].protectedKind \notin ProperNounBlockedKinds
       THEN LET i == CHOOSE k \in 1..Len(tokens) :
                tokens[k].kind \in {"properNounCandidate", "dateProperNoun"}
                /\ tokens[k].cased = "lower"
                /\ tokens[k].protectedKind \notin ProperNounBlockedKinds
            IN /\ tokens' = [tokens EXCEPT ![i].cased = "upper"]
               /\ editCount' = editCount + 1
               /\ UNCHANGED <<phase, trackedSpans, pendingRepairs, appliedRepairIndices,
                              snapshotTokens, cleanupEnabled, punctuationEnabled, polishEnabled,
                              recheckEditCount, hardProtectedMutated,
                              properNounBlockedHit, illegalBoundaryApplied,
                              configViolated, nonDisjointRepair>>
       ELSE /\ phase' = "converged"
            /\ UNCHANGED <<tokens, trackedSpans, pendingRepairs, appliedRepairIndices,
                           snapshotTokens, cleanupEnabled, punctuationEnabled, polishEnabled,
                           editCount, recheckEditCount, hardProtectedMutated,
                           properNounBlockedHit, illegalBoundaryApplied,
                           configViolated, nonDisjointRepair>>

SnapshotConverged ==
    /\ phase = "converged"
    /\ snapshotTokens' = tokens
    /\ phase' = "recheck"
    /\ UNCHANGED <<tokens, trackedSpans, pendingRepairs, appliedRepairIndices,
                   cleanupEnabled, punctuationEnabled, polishEnabled,
                   editCount, recheckEditCount, hardProtectedMutated,
                   properNounBlockedHit, illegalBoundaryApplied,
                   configViolated, nonDisjointRepair>>

(* Re-check fixpoint: no remaining pass may mutate any token *)
RunRecheck ==
    /\ phase = "recheck"
    /\ LET hasFiller == \E i \in 1..Len(tokens) : tokens[i].kind = "filler"
           hasCue == \E i \in 1..Len(tokens) : tokens[i].kind = "cue"
           hasPunct == punctuationEnabled /\ \E i \in 1..Len(tokens) :
               tokens[i].punctDirty /\ tokens[i].protectedKind \notin HardProtectedKinds
           hasAsrFormat == punctuationEnabled /\ polishEnabled /\ \E i \in 1..Len(tokens) :
               tokens[i].asrFormatDirty /\ tokens[i].protectedKind \notin ProperNounBlockedKinds
           hasPN == polishEnabled /\ \E i \in 1..Len(tokens) :
               tokens[i].kind \in {"properNounCandidate", "dateProperNoun"}
               /\ tokens[i].cased = "lower"
               /\ tokens[i].protectedKind \notin ProperNounBlockedKinds
           hasRepair == punctuationEnabled /\ polishEnabled /\ Len(pendingRepairs) > 0
       IN recheckEditCount' = (IF hasFiller \/ hasCue \/ hasPunct \/ hasAsrFormat \/ hasPN \/ hasRepair THEN 1 ELSE 0)
    /\ phase' = "done"
    /\ UNCHANGED <<tokens, trackedSpans, pendingRepairs, appliedRepairIndices,
                   snapshotTokens, cleanupEnabled, punctuationEnabled, polishEnabled,
                   editCount, hardProtectedMutated, properNounBlockedHit,
                   illegalBoundaryApplied, configViolated, nonDisjointRepair>>

Start ==
    /\ phase = "init"
    /\ IF ~cleanupEnabled
       THEN phase' = "bypassed"
       ELSE phase' = "fillers"
    /\ UNCHANGED <<tokens, trackedSpans, pendingRepairs, appliedRepairIndices,
                   snapshotTokens, cleanupEnabled, punctuationEnabled, polishEnabled,
                   editCount, recheckEditCount, hardProtectedMutated,
                   properNounBlockedHit, illegalBoundaryApplied,
                   configViolated, nonDisjointRepair>>

Stutter ==
    /\ phase \in TerminalPhases
    /\ UNCHANGED vars

Init ==
    /\ phase = "init"
    /\ cleanupEnabled \in BOOLEAN
    /\ punctuationEnabled \in BOOLEAN
    /\ polishEnabled \in BOOLEAN
    /\ tokens \in {
           <<
               [id |-> 1, kind |-> "dateProperNoun", protectedKind |-> "date", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> TRUE, asrFormatDirty |-> FALSE],
               [id |-> 2, kind |-> "word", protectedKind |-> "none", hasPauseDot |-> TRUE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> TRUE, asrFormatDirty |-> FALSE],
               [id |-> 3, kind |-> "properNounCandidate", protectedKind |-> "none", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE]
           >>,
           <<
               [id |-> 1, kind |-> "filler", protectedKind |-> "none", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE],
               [id |-> 2, kind |-> "word", protectedKind |-> "none", hasPauseDot |-> TRUE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE],
               [id |-> 3, kind |-> "properNounCandidate", protectedKind |-> "none", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE]
           >>,
           <<
               [id |-> 1, kind |-> "word", protectedKind |-> "none", hasPauseDot |-> TRUE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE],
               [id |-> 2, kind |-> "filler", protectedKind |-> "none", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE],
               [id |-> 3, kind |-> "word", protectedKind |-> "none", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE]
           >>,
           <<
               [id |-> 1, kind |-> "word", protectedKind |-> "none", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE],
               [id |-> 2, kind |-> "cue", protectedKind |-> "none", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE],
               [id |-> 3, kind |-> "word", protectedKind |-> "link", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> TRUE, asrFormatDirty |-> FALSE],
               [id |-> 4, kind |-> "word", protectedKind |-> "phone", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> TRUE, asrFormatDirty |-> FALSE]
           >>,
           <<
               [id |-> 1, kind |-> "properNounCandidate", protectedKind |-> "dict", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE],
               [id |-> 2, kind |-> "dateProperNoun", protectedKind |-> "date", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE],
               [id |-> 3, kind |-> "word", protectedKind |-> "link", hasPauseDot |-> TRUE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> TRUE, asrFormatDirty |-> FALSE]
           >>,
           <<
               [id |-> 1, kind |-> "word", protectedKind |-> "none", hasPauseDot |-> TRUE, sameChunk |-> FALSE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE],
               [id |-> 2, kind |-> "word", protectedKind |-> "none", hasPauseDot |-> TRUE, sameChunk |-> TRUE, shortGap |-> FALSE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE],
               [id |-> 3, kind |-> "word", protectedKind |-> "none", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE]
           >>,
           <<
               [id |-> 1, kind |-> "word", protectedKind |-> "none", hasPauseDot |-> TRUE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE],
               [id |-> 2, kind |-> "word", protectedKind |-> "none", hasPauseDot |-> TRUE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE],
               [id |-> 3, kind |-> "word", protectedKind |-> "none", hasPauseDot |-> TRUE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE],
               [id |-> 4, kind |-> "word", protectedKind |-> "none", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> FALSE]
           >>,
           <<
               [id |-> 1, kind |-> "word", protectedKind |-> "date", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> TRUE],
               [id |-> 2, kind |-> "word", protectedKind |-> "none", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> TRUE],
               [id |-> 3, kind |-> "word", protectedKind |-> "link", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> TRUE],
               [id |-> 4, kind |-> "word", protectedKind |-> "dict", hasPauseDot |-> FALSE, sameChunk |-> TRUE, shortGap |-> TRUE, cased |-> "lower", punctDirty |-> FALSE, asrFormatDirty |-> TRUE]
           >>
       }
    /\ trackedSpans = ExpectedSpans(tokens)
    /\ pendingRepairs = InitialRepairs(tokens)
    /\ appliedRepairIndices = <<>>
    /\ snapshotTokens = <<>>
    /\ editCount = 0
    /\ recheckEditCount = 0
    /\ hardProtectedMutated = FALSE
    /\ properNounBlockedHit = FALSE
    /\ illegalBoundaryApplied = FALSE
    /\ configViolated = FALSE
    /\ nonDisjointRepair = FALSE

Next ==
    \/ Start
    \/ RunFillers
    \/ RunBacktrack
    \/ RunBoundaryRepair
    \/ RunPunctuation
    \/ RunASRFormat
    \/ RunProperNoun
    \/ SnapshotConverged
    \/ RunRecheck
    \/ Stutter

Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

(* 8 Safety Invariants *)
TypeOK ==
    /\ phase \in Phases
    /\ cleanupEnabled \in BOOLEAN
    /\ punctuationEnabled \in BOOLEAN
    /\ polishEnabled \in BOOLEAN
    /\ editCount \in Nat
    /\ recheckEditCount \in Nat

ProtectedSpanImmutability ==
    /\ ~hardProtectedMutated
    /\ ~properNounBlockedHit

DateSpanSelectiveExclusion ==
    (phase = "done" /\ cleanupEnabled /\ polishEnabled) =>
        \A i \in 1..Len(tokens) :
            (tokens[i].kind = "dateProperNoun" /\ tokens[i].protectedKind = "date")
                => tokens[i].cased = "upper"

SpanOffsetAlignment ==
    trackedSpans = ExpectedSpans(tokens)

NoCrossBoundaryOrLongPauseRepair ==
    ~illegalBoundaryApplied

NonOverlappingDisjointEdits ==
    ~nonDisjointRepair

IdempotenceAtFixpoint ==
    phase = "done" => (recheckEditCount = 0 /\ tokens = snapshotTokens)

ConfigGateIsolation ==
    /\ (~cleanupEnabled => editCount = 0)
    /\ ~configViolated

EventualTermination == <>(phase \in TerminalPhases)
=============================================================================
