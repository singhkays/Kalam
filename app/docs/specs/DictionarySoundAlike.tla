----------------------- MODULE DictionarySoundAlike -----------------------
(***************************************************************************
 * Formal model of Kalam's two-phase dictionary replacement engine (§2.2):
 *   Phase 1: Exact longest-first regex rules (locks rewritten UTF-16 spans)
 *   Protect: Union of locked exact spans and protected input tokens
 *            (URLs, emails, paths, handles, identifiers, ALL-CAPS, digits)
 *   Phase 2: Single-pass left-to-right non-overlapping scan resolving
 *            4-word exact split compounds -> 3-word split compounds ->
 *            2-word split compounds -> Tier 1 exact diacritic single word
 *            (allowed at sentence start for proper-noun-shaped tokens) ->
 *            Tier 2 fuzzy phonetic single word (mid-sentence, non-known
 *            entity only), with fail-closed ambiguity rejection.
 *
 * Constants:
 *   MaxTokens  Maximum token sequence length explored (e.g. 3)
 *
 * Zero-JDK note: Kalam mirrors this exact spec in Swift Testing
 * (DictionarySoundAlikeModelTests.swift) for exhaustive BFS verification
 * on CI. Optional local TLC invocation is documented in README.md.
 ***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANT MaxTokens

ASSUME MaxTokens \in Nat /\ MaxTokens >= 1

Phases == {"init", "exactPass", "protectScan", "fuzzyPass", "done"}
TokenKinds == {"lowerProse", "midCapName", "protected"}
SepKinds == {"space", "break"}
MatchStatuses == {"none", "unique", "ambiguous"}
EmitSources == {"verbatim", "exact", "split4", "split3", "split2", "singleTier1", "singleTier2"}

VARIABLES
    phase,          \* Current state-machine phase
    tokens,         \* Sequence of token records (length 1..MaxTokens)
    locked,         \* Subset of 1..Len(tokens) rewritten in Phase 1 exactPass
    protectedMask,  \* Subset of 1..Len(tokens) immune to Phase 2 rewrites
    cursor,         \* 1-based next token index in fuzzyPass
    emitted,        \* Sequence of [start, end, source] records
    rewrittenCount  \* Sequence mapping 1..Len(tokens) -> count of rewrites (0..2)

vars == <<phase, tokens, locked, protectedMask, cursor, emitted, rewrittenCount>>

(* Eligibility predicates evaluated against protectedMask and separators *)
EligibleSplit4(i) ==
    /\ i + 3 <= Len(tokens)
    /\ i \notin protectedMask
    /\ (i + 1) \notin protectedMask
    /\ (i + 2) \notin protectedMask
    /\ (i + 3) \notin protectedMask
    /\ tokens[i + 1].sepBefore = "space"
    /\ tokens[i + 2].sepBefore = "space"
    /\ tokens[i + 3].sepBefore = "space"

EligibleSplit3(i) ==
    /\ i + 2 <= Len(tokens)
    /\ i \notin protectedMask
    /\ (i + 1) \notin protectedMask
    /\ (i + 2) \notin protectedMask
    /\ tokens[i + 1].sepBefore = "space"
    /\ tokens[i + 2].sepBefore = "space"

EligibleSplit2(i) ==
    /\ i + 1 <= Len(tokens)
    /\ i \notin protectedMask
    /\ (i + 1) \notin protectedMask
    /\ tokens[i + 1].sepBefore = "space"

(* Tier 1 exact diacritic match is allowed at sentence start for capitalized proper-noun shape *)
EligibleSingleTier1(i) ==
    /\ i <= Len(tokens)
    /\ i \notin protectedMask
    /\ tokens[i].kind = "midCapName"

(* Tier 2 fuzzy phonetic match requires mid-sentence position AND non-known entity *)
EligibleSingleTier2(i) ==
    /\ i <= Len(tokens)
    /\ i \notin protectedMask
    /\ tokens[i].kind = "midCapName"
    /\ ~tokens[i].sentenceStart
    /\ ~tokens[i].knownEntity

(* Helper: increment rewrittenCount for every index in lo..hi *)
IncrementRange(counts, lo, hi) ==
    [ k \in 1..Len(counts) |-> IF k >= lo /\ k <= hi THEN counts[k] + 1 ELSE counts[k] ]

TypeOK ==
    /\ phase \in Phases
    /\ Len(tokens) <= MaxTokens
    /\ \A i \in 1..Len(tokens) :
           /\ tokens[i].kind \in TokenKinds
           /\ tokens[i].sepBefore \in SepKinds
           /\ tokens[i].sentenceStart \in BOOLEAN
           /\ tokens[i].knownEntity \in BOOLEAN
           /\ tokens[i].exactMatch \in BOOLEAN
           /\ tokens[i].split4Match \in MatchStatuses
           /\ tokens[i].split3Match \in MatchStatuses
           /\ tokens[i].split2Match \in MatchStatuses
           /\ tokens[i].singleTier1Match \in MatchStatuses
           /\ tokens[i].singleTier2Match \in MatchStatuses
    /\ locked \subseteq (1..Len(tokens))
    /\ protectedMask \subseteq (1..Len(tokens))
    /\ cursor \in 1..(MaxTokens + 1)
    /\ Len(rewrittenCount) = Len(tokens)
    /\ \A i \in 1..Len(tokens) : rewrittenCount[i] \in 0..2
    /\ \A k \in 1..Len(emitted) :
           /\ emitted[k].start \in 1..MaxTokens
           /\ emitted[k].end \in 1..MaxTokens
           /\ emitted[k].start <= emitted[k].end
           /\ emitted[k].source \in EmitSources

Init ==
    /\ phase = "init"
    /\ tokens = <<>>
    /\ locked = {}
    /\ protectedMask = {}
    /\ cursor = 1
    /\ emitted = <<>>
    /\ rewrittenCount = <<>>

(* Build input token sequence of length 1..MaxTokens *)
AppendToken ==
    /\ phase = "init"
    /\ Len(tokens) < MaxTokens
    /\ \E kind \in TokenKinds,
          sep \in (IF Len(tokens) = 0 THEN {"break"} ELSE SepKinds),
          sentStart \in (IF Len(tokens) = 0 THEN {TRUE} ELSE BOOLEAN) :
       \E knownEnt \in (IF kind = "midCapName" THEN BOOLEAN ELSE {FALSE}) :
       \E exactM \in BOOLEAN,
          s4 \in MatchStatuses,
          s3 \in MatchStatuses,
          s2 \in MatchStatuses,
          s1t1 \in (IF kind = "midCapName" THEN MatchStatuses ELSE {"none"}),
          s1t2 \in (IF kind = "midCapName" /\ ~sentStart /\ ~knownEnt THEN MatchStatuses ELSE {"none"}) :
           /\ tokens' = Append(tokens, [
                  kind |-> kind,
                  sepBefore |-> sep,
                  sentenceStart |-> sentStart,
                  knownEntity |-> knownEnt,
                  exactMatch |-> exactM,
                  split4Match |-> s4,
                  split3Match |-> s3,
                  split2Match |-> s2,
                  singleTier1Match |-> s1t1,
                  singleTier2Match |-> s1t2
              ])
           /\ rewrittenCount' = Append(rewrittenCount, 0)
    /\ UNCHANGED <<phase, locked, protectedMask, cursor, emitted>>

BeginExactPass ==
    /\ phase = "init"
    /\ Len(tokens) >= 1
    /\ phase' = "exactPass"
    /\ UNCHANGED <<tokens, locked, protectedMask, cursor, emitted, rewrittenCount>>

(* Phase 1: Exact rules run first and lock every rewritten position *)
RunExactPass ==
    /\ phase = "exactPass"
    /\ LET exactPositions == { i \in 1..Len(tokens) : tokens[i].exactMatch }
       IN /\ locked' = exactPositions
          /\ rewrittenCount' = [ i \in 1..Len(tokens) |-> IF i \in exactPositions THEN 1 ELSE 0 ]
    /\ phase' = "protectScan"
    /\ UNCHANGED <<tokens, protectedMask, cursor, emitted>>

(* Build Phase 2 immunity mask = locked exact spans U protected input tokens *)
RunProtectScan ==
    /\ phase = "protectScan"
    /\ protectedMask' = locked \union { i \in 1..Len(tokens) : tokens[i].kind = "protected" }
    /\ cursor' = 1
    /\ phase' = "fuzzyPass"
    /\ UNCHANGED <<tokens, locked, emitted, rewrittenCount>>

(* Phase 2: Single-pass left-to-right non-overlapping fuzzy scan *)
FuzzyStep ==
    /\ phase = "fuzzyPass"
    /\ cursor <= Len(tokens)
    /\ LET i == cursor
       IN IF i \in protectedMask THEN
              /\ emitted' = Append(emitted, [
                     start |-> i,
                     end |-> i,
                     source |-> IF i \in locked THEN "exact" ELSE "verbatim"
                 ])
              /\ cursor' = i + 1
              /\ rewrittenCount' = rewrittenCount
          ELSE IF EligibleSplit4(i) /\ tokens[i].split4Match = "unique" THEN
              /\ emitted' = Append(emitted, [start |-> i, end |-> i + 3, source |-> "split4"])
              /\ cursor' = i + 4
              /\ rewrittenCount' = IncrementRange(rewrittenCount, i, i + 3)
          ELSE IF EligibleSplit4(i) /\ tokens[i].split4Match = "ambiguous" THEN
              /\ emitted' = Append(emitted, [start |-> i, end |-> i, source |-> "verbatim"])
              /\ cursor' = i + 1
              /\ rewrittenCount' = rewrittenCount
          ELSE IF EligibleSplit3(i) /\ tokens[i].split3Match = "unique" THEN
              /\ emitted' = Append(emitted, [start |-> i, end |-> i + 2, source |-> "split3"])
              /\ cursor' = i + 3
              /\ rewrittenCount' = IncrementRange(rewrittenCount, i, i + 2)
          ELSE IF EligibleSplit3(i) /\ tokens[i].split3Match = "ambiguous" THEN
              \* Ambiguous 3-word candidate fails closed without falling through to split2/single
              /\ emitted' = Append(emitted, [start |-> i, end |-> i, source |-> "verbatim"])
              /\ cursor' = i + 1
              /\ rewrittenCount' = rewrittenCount
          ELSE IF EligibleSplit2(i) /\ tokens[i].split2Match = "unique" THEN
              /\ emitted' = Append(emitted, [start |-> i, end |-> i + 1, source |-> "split2"])
              /\ cursor' = i + 2
              /\ rewrittenCount' = IncrementRange(rewrittenCount, i, i + 1)
          ELSE IF EligibleSplit2(i) /\ tokens[i].split2Match = "ambiguous" THEN
              \* Ambiguous 2-word candidate fails closed without falling through to single
              /\ emitted' = Append(emitted, [start |-> i, end |-> i, source |-> "verbatim"])
              /\ cursor' = i + 1
              /\ rewrittenCount' = rewrittenCount
          ELSE IF EligibleSingleTier1(i) /\ tokens[i].singleTier1Match = "unique" THEN
              /\ emitted' = Append(emitted, [start |-> i, end |-> i, source |-> "singleTier1"])
              /\ cursor' = i + 1
              /\ rewrittenCount' = IncrementRange(rewrittenCount, i, i)
          ELSE IF EligibleSingleTier1(i) /\ tokens[i].singleTier1Match = "ambiguous" THEN
              /\ emitted' = Append(emitted, [start |-> i, end |-> i, source |-> "verbatim"])
              /\ cursor' = i + 1
              /\ rewrittenCount' = rewrittenCount
          ELSE IF EligibleSingleTier2(i) /\ tokens[i].singleTier2Match = "unique" THEN
              /\ emitted' = Append(emitted, [start |-> i, end |-> i, source |-> "singleTier2"])
              /\ cursor' = i + 1
              /\ rewrittenCount' = IncrementRange(rewrittenCount, i, i)
          ELSE
              /\ emitted' = Append(emitted, [start |-> i, end |-> i, source |-> "verbatim"])
              /\ cursor' = i + 1
              /\ rewrittenCount' = rewrittenCount
    /\ UNCHANGED <<phase, tokens, locked, protectedMask>>

FinishFuzzy ==
    /\ phase = "fuzzyPass"
    /\ cursor > Len(tokens)
    /\ phase' = "done"
    /\ UNCHANGED <<tokens, locked, protectedMask, cursor, emitted, rewrittenCount>>

Next ==
    \/ AppendToken
    \/ BeginExactPass
    \/ RunExactPass
    \/ RunProtectScan
    \/ FuzzyStep
    \/ FinishFuzzy
    \/ (phase = "done" /\ UNCHANGED vars)

Spec ==
    Init /\ [][Next]_vars
    \* Empty input has no pass to begin. Require progress to the first token.
    /\ WF_vars(AppendToken)
    /\ WF_vars(BeginExactPass)
    /\ WF_vars(RunExactPass)
    /\ WF_vars(RunProtectScan)
    /\ WF_vars(FuzzyStep)
    /\ WF_vars(FinishFuzzy)

(* === Safety Invariants === *)

FuzzySources == {"split4", "split3", "split2", "singleTier1", "singleTier2"}
SingleSources == {"singleTier1", "singleTier2"}

ProtectedImmunity ==
    \A k \in 1..Len(emitted) :
        emitted[k].source \in FuzzySources =>
            \A i \in emitted[k].start..emitted[k].end :
                tokens[i].kind # "protected" /\ i \notin locked

NoDoubleRewrite ==
    \A i \in 1..Len(tokens) : rewrittenCount[i] <= 1

LowercaseProseImmunity ==
    \A k \in 1..Len(emitted) :
        emitted[k].source \in SingleSources =>
            tokens[emitted[k].start].kind # "lowerProse"

(* Tier 2 fuzzy phonetic rewrites never alter sentence-initial tokens;
   Tier 1 exact diacritic matches are permitted on capitalized proper-noun shape. *)
SentenceStartGuard ==
    \A k \in 1..Len(emitted) :
        emitted[k].source = "singleTier2" =>
            ~tokens[emitted[k].start].sentenceStart

(* Tier 2 fuzzy phonetic rewrites never alter known calendar days/months, places, or orgs. *)
KnownEntityImmunity ==
    \A k \in 1..Len(emitted) :
        emitted[k].source = "singleTier2" =>
            ~tokens[emitted[k].start].knownEntity

AmbiguityFailClosed ==
    \A k \in 1..Len(emitted) :
        LET e == emitted[k]
            i == e.start
        IN /\ (e.source = "split4" => tokens[i].split4Match # "ambiguous")
           /\ (e.source = "split3" =>
                  tokens[i].split3Match # "ambiguous"
                  /\ ~(EligibleSplit4(i) /\ tokens[i].split4Match = "ambiguous"))
           /\ (e.source = "split2" =>
                  tokens[i].split2Match # "ambiguous"
                  /\ ~(EligibleSplit4(i) /\ tokens[i].split4Match = "ambiguous")
                  /\ ~(EligibleSplit3(i) /\ tokens[i].split3Match = "ambiguous"))
           /\ (e.source = "singleTier1" =>
                  tokens[i].singleTier1Match # "ambiguous"
                  /\ ~(EligibleSplit4(i) /\ tokens[i].split4Match = "ambiguous")
                  /\ ~(EligibleSplit3(i) /\ tokens[i].split3Match = "ambiguous")
                  /\ ~(EligibleSplit2(i) /\ tokens[i].split2Match = "ambiguous"))
           /\ (e.source = "singleTier2" =>
                  tokens[i].singleTier2Match # "ambiguous"
                  /\ ~(EligibleSplit4(i) /\ tokens[i].split4Match = "ambiguous")
                  /\ ~(EligibleSplit3(i) /\ tokens[i].split3Match = "ambiguous")
                  /\ ~(EligibleSplit2(i) /\ tokens[i].split2Match = "ambiguous")
                  /\ ~(EligibleSingleTier1(i) /\ tokens[i].singleTier1Match = "ambiguous"))

DisjointOrderedCoverage ==
    /\ \A k \in 2..Len(emitted) : emitted[k - 1].end + 1 = emitted[k].start
    /\ (Len(emitted) = 0 => cursor = 1)
    /\ (Len(emitted) > 0 =>
           /\ emitted[1].start = 1
           /\ emitted[Len(emitted)].end = cursor - 1)
    /\ (phase = "done" =>
           /\ Len(emitted) >= 1
           /\ emitted[Len(emitted)].end = Len(tokens))

LongestSplitPriority ==
    \A k \in 1..Len(emitted) :
        LET e == emitted[k]
            i == e.start
        IN /\ (e.source \in {"split3", "split2", "singleTier1", "singleTier2", "verbatim"} =>
                  ~(EligibleSplit4(i) /\ tokens[i].split4Match = "unique"))
           /\ (e.source \in {"split2", "singleTier1", "singleTier2", "verbatim"} =>
                  ~(EligibleSplit3(i) /\ tokens[i].split3Match = "unique"
                    /\ ~(EligibleSplit4(i) /\ tokens[i].split4Match = "ambiguous")))
           /\ (e.source \in {"singleTier1", "singleTier2", "verbatim"} =>
                  ~(EligibleSplit2(i) /\ tokens[i].split2Match = "unique"
                    /\ ~(EligibleSplit4(i) /\ tokens[i].split4Match = "ambiguous")
                    /\ ~(EligibleSplit3(i) /\ tokens[i].split3Match = "ambiguous")))

(* === Liveness === *)
EventualTermination ==
    <>(phase = "done")

=============================================================================
