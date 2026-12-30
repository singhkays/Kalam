---------------------- MODULE PauseChunkSeamRedecode ----------------------
(***************************************************************************
 * Formal model of Kalam's long-form pause-chunk `?` seam re-decoding and
 * finalization state machine (§3.1), including:
 *   - Background speculative pre-decoding of interior `?` seam windows
 *   - `?`-extended pendingTail starting at the last sealed `?` chunk
 *   - Tail speech probing, fail-closed full-clip fallback, cancellation,
 *     and temporary PCM buffer wiping
 *
 * Zero-JDK note: Kalam mirrors this exact spec in Swift Testing
 * (PauseChunkSeamModelTests.swift) for exhaustive BFS verification on CI.
 ***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS MaxChunks, MaxSeamUnits

ASSUME MaxChunks \in Nat /\ MaxChunks >= 1
ASSUME MaxSeamUnits \in Nat /\ MaxSeamUnits >= 2

Phases == {
    "recording",
    "drained",
    "probingTail",
    "awaitingSealed",
    "redecodingInterior",
    "decodingTail",
    "fallbackFullClip",
    "committed",
    "noSpeech",
    "failed",
    "cancelled"
}

TerminalPhases == {"committed", "noSpeech", "failed", "cancelled"}
ChunkKinds == {"speech", "speechQ", "noSpeech", "failed"}
PendingTailKinds == {"none", "speech", "noSpeech", "rejected", "extendedQ"}
ActualTailKinds == {"empty", "silent", "speech"}
PredecodeStates == {"none", "ready", "failed"}

TailUnit == MaxChunks + 1
NoWindow == [pStart |-> 0, pEnd |-> 0, sStart |-> 0, sEnd |-> 0, absorbsTail |-> FALSE]

VARIABLES
    phase,
    chunks,
    committedEnd,
    clipLen,
    pendingTail,
    actualTail,
    tailProbed,
    hasSpokenTail,
    tailHandled,
    usedPendingTail,
    usedExtendedTailSeam,
    predecodedInterior,  \* Function mapping 1-based interior chunk start k to PredecodeStates
    interiorWindows,
    tailWindow,
    nextInteriorIdx,
    pieceCursor,
    outputUnits,
    liveTempBuffers,
    committedViaChunked,
    wasCancelled

vars == <<
    phase, chunks, committedEnd, clipLen, pendingTail, actualTail,
    tailProbed, hasSpokenTail, tailHandled, usedPendingTail, usedExtendedTailSeam,
    predecodedInterior, interiorWindows, tailWindow, nextInteriorIdx,
    pieceCursor, outputUnits, liveTempBuffers, committedViaChunked, wasCancelled
>>

SpokenIndices(cs) ==
    LET RECURSIVE Helper(_, _)
        Helper(i, acc) ==
            IF i > Len(cs) THEN acc
            ELSE IF cs[i].kind \in {"speech", "speechQ"}
                 THEN Helper(i + 1, Append(acc, i))
                 ELSE Helper(i + 1, acc)
    IN Helper(1, <<>>)

ExpectedSpokenUnits ==
    LET spokenChunkSet == { i \in 1..Len(chunks) : chunks[i].kind \in {"speech", "speechQ"} }
        tailSet == IF actualTail = "speech" THEN {TailUnit} ELSE {}
    IN spokenChunkSet \union tailSet

HasFailedChunk(cs) ==
    \E i \in 1..Len(cs) : cs[i].kind = "failed"

CandidateWindows(cs, sp, cEnd, cLen, tailSpoken) ==
    LET n == Len(sp)
        Interior ==
            LET RECURSIVE IntH(_, _)
                IntH(k, acc) ==
                    IF k >= n THEN acc
                    ELSE
                        LET a == cs[sp[k]]
                            b == cs[sp[k + 1]]
                        IN IF a.kind = "speechQ" /\ a.end = b.start /\ (b.end - a.start) <= MaxSeamUnits
                           THEN IntH(k + 1, Append(acc, [
                                    pStart |-> k,
                                    pEnd |-> k + 2,
                                    sStart |-> a.start,
                                    sEnd |-> b.end,
                                    absorbsTail |-> FALSE
                                ]))
                           ELSE IntH(k + 1, acc)
            IN IntH(1, <<>>)
        WithTail ==
            IF n >= 1 /\ tailSpoken THEN
                LET last == cs[sp[n]]
                IN IF last.kind = "speechQ" /\ last.end = cEnd /\ (cLen - last.start) <= MaxSeamUnits
                   THEN Append(Interior, [
                            pStart |-> n,
                            pEnd |-> n + 1,
                            sStart |-> last.start,
                            sEnd |-> cLen,
                            absorbsTail |-> TRUE
                        ])
                   ELSE Interior
            ELSE Interior
    IN WithTail

MergeCandidates(cands) ==
    LET RECURSIVE MergeH(_, _)
        MergeH(i, acc) ==
            IF i > Len(cands) THEN acc
            ELSE IF Len(acc) = 0 THEN MergeH(i + 1, <<cands[i]>>)
            ELSE
                LET prev == acc[Len(acc)]
                    cur == cands[i]
                IN IF cur.pStart < prev.pEnd THEN
                       IF (cur.sEnd - prev.sStart) <= MaxSeamUnits THEN
                           MergeH(i + 1, SubSeq(acc, 1, Len(acc) - 1) \o <<[
                               pStart |-> prev.pStart,
                               pEnd |-> cur.pEnd,
                               sStart |-> prev.sStart,
                               sEnd |-> cur.sEnd,
                               absorbsTail |-> (prev.absorbsTail \/ cur.absorbsTail)
                           ]>>)
                       ELSE
                           MergeH(i + 1, acc)
                   ELSE
                       MergeH(i + 1, Append(acc, cur))
    IN MergeH(1, <<>>)

LastSpokenTouchesCommittedEnd(cs, cEnd) ==
    LET sp == SpokenIndices(cs)
    IN Len(sp) >= 1
       /\ cs[sp[Len(sp)]].kind = "speechQ"
       /\ cs[sp[Len(sp)]].end = cEnd

TypeOK ==
    /\ phase \in Phases
    /\ Len(chunks) <= MaxChunks
    /\ \A i \in 1..Len(chunks) :
           /\ chunks[i].kind \in ChunkKinds
           /\ chunks[i].start < chunks[i].end
    /\ committedEnd \in 0..MaxChunks
    /\ clipLen \in 0..(MaxChunks + 1)
    /\ clipLen >= committedEnd
    /\ pendingTail \in PendingTailKinds
    /\ actualTail \in ActualTailKinds
    /\ tailProbed \in BOOLEAN
    /\ hasSpokenTail \in BOOLEAN
    /\ tailHandled \in BOOLEAN
    /\ usedPendingTail \in BOOLEAN
    /\ usedExtendedTailSeam \in BOOLEAN
    /\ predecodedInterior \in [1..MaxChunks -> PredecodeStates]
    /\ nextInteriorIdx \in 1..(MaxChunks + 1)
    /\ pieceCursor \in 1..(MaxChunks + 1)
    /\ liveTempBuffers \in Nat
    /\ committedViaChunked \in BOOLEAN
    /\ wasCancelled \in BOOLEAN

Init ==
    /\ phase = "recording"
    /\ chunks = <<>>
    /\ committedEnd = 0
    /\ clipLen = 0
    /\ pendingTail = "none"
    /\ actualTail = "empty"
    /\ tailProbed = FALSE
    /\ hasSpokenTail = FALSE
    /\ tailHandled = FALSE
    /\ usedPendingTail = FALSE
    /\ usedExtendedTailSeam = FALSE
    /\ predecodedInterior = [i \in 1..MaxChunks |-> "none"]
    /\ interiorWindows = <<>>
    /\ tailWindow = NoWindow
    /\ nextInteriorIdx = 1
    /\ pieceCursor = 1
    /\ outputUnits = <<>>
    /\ liveTempBuffers = 0
    /\ committedViaChunked = FALSE
    /\ wasCancelled = FALSE

SealChunk ==
    /\ phase = "recording"
    /\ Len(chunks) < MaxChunks
    /\ \E k \in ChunkKinds :
           LET nextEnd == committedEnd + 1
           IN /\ chunks' = Append(chunks, [start |-> committedEnd, end |-> nextEnd, kind |-> k])
              /\ committedEnd' = nextEnd
              /\ clipLen' = nextEnd
              /\ pendingTail' = "none"
    /\ UNCHANGED <<
           phase, actualTail, tailProbed, hasSpokenTail, tailHandled,
           usedPendingTail, usedExtendedTailSeam, predecodedInterior,
           interiorWindows, tailWindow, nextInteriorIdx, pieceCursor,
           outputUnits, liveTempBuffers, committedViaChunked, wasCancelled
       >>

(* Speculatively pre-decode a contiguous interior `?` seam during recording *)
PredecodeInteriorSeam ==
    /\ phase = "recording"
    /\ \E k \in 1..(Len(chunks) - 1) :
           /\ predecodedInterior[k] = "none"
           /\ chunks[k].kind = "speechQ"
           /\ chunks[k + 1].kind \in {"speech", "speechQ"}
           /\ chunks[k].end = chunks[k + 1].start
           /\ (chunks[k + 1].end - chunks[k].start) <= MaxSeamUnits
           /\ \E outcome \in {"ready", "failed"} :
                  predecodedInterior' = [predecodedInterior EXCEPT ![k] = outcome]
    /\ UNCHANGED <<
           phase, chunks, committedEnd, clipLen, pendingTail, actualTail,
           tailProbed, hasSpokenTail, tailHandled, usedPendingTail, usedExtendedTailSeam,
           interiorWindows, tailWindow, nextInteriorIdx, pieceCursor,
           outputUnits, liveTempBuffers, committedViaChunked, wasCancelled
       >>

HandoffAndDrain ==
    /\ phase = "recording"
    /\ Len(chunks) >= 1
    /\ \E t \in ActualTailKinds :
           /\ actualTail' = t
           /\ clipLen' = IF t = "empty" THEN committedEnd ELSE committedEnd + 1
           /\ pendingTail' \in IF t = "empty" THEN {"none"}
                               ELSE IF t = "silent" THEN {"none", "noSpeech", "rejected"}
                               ELSE IF LastSpokenTouchesCommittedEnd(chunks, committedEnd)
                                    THEN {"none", "speech", "extendedQ", "rejected"}
                                    ELSE {"none", "speech", "rejected"}
    /\ phase' = "drained"
    /\ UNCHANGED <<
           chunks, committedEnd, tailProbed, hasSpokenTail, tailHandled,
           usedPendingTail, usedExtendedTailSeam, predecodedInterior,
           interiorWindows, tailWindow, nextInteriorIdx, pieceCursor,
           outputUnits, liveTempBuffers, committedViaChunked, wasCancelled
       >>

AwaitSealed ==
    /\ phase = "drained"
    /\ IF HasFailedChunk(chunks)
       THEN phase' = "fallbackFullClip"
       ELSE phase' = "probingTail"
    /\ UNCHANGED <<
           chunks, committedEnd, clipLen, pendingTail, actualTail,
           tailProbed, hasSpokenTail, tailHandled, usedPendingTail, usedExtendedTailSeam,
           predecodedInterior, interiorWindows, tailWindow, nextInteriorIdx,
           pieceCursor, outputUnits, liveTempBuffers, committedViaChunked, wasCancelled
       >>

ResolveTailStatus ==
    /\ phase = "probingTail"
    /\ IF pendingTail = "extendedQ" THEN
           \* Extended `?` tail covers [lastChunk.start, clipLen) with speech
           /\ hasSpokenTail' = TRUE
           /\ tailHandled' = FALSE
           /\ tailProbed' = TRUE
           /\ pendingTail' = pendingTail
       ELSE IF pendingTail = "noSpeech" THEN
           /\ hasSpokenTail' = FALSE
           /\ tailHandled' = TRUE
           /\ tailProbed' = TRUE
           /\ pendingTail' = pendingTail
       ELSE IF pendingTail = "speech" THEN
           /\ hasSpokenTail' = TRUE
           /\ IF LastSpokenTouchesCommittedEnd(chunks, committedEnd) THEN
                  /\ pendingTail' = "none"
                  /\ tailHandled' = FALSE
              ELSE
                  /\ pendingTail' = pendingTail
                  /\ tailHandled' = TRUE
           /\ tailProbed' = TRUE
       ELSE IF actualTail = "empty" THEN
           /\ hasSpokenTail' = FALSE
           /\ tailHandled' = TRUE
           /\ tailProbed' = TRUE
           /\ pendingTail' = pendingTail
       ELSE IF LastSpokenTouchesCommittedEnd(chunks, committedEnd) THEN
           /\ hasSpokenTail' = (actualTail = "speech")
           /\ tailHandled' = (actualTail # "speech")
           /\ tailProbed' = TRUE
           /\ pendingTail' = pendingTail
       ELSE
           /\ hasSpokenTail' = FALSE
           /\ tailHandled' = FALSE
           /\ tailProbed' = TRUE
           /\ pendingTail' = pendingTail
    /\ phase' = "awaitingSealed"
    /\ UNCHANGED <<
           chunks, committedEnd, clipLen, actualTail, usedPendingTail, usedExtendedTailSeam,
           predecodedInterior, interiorWindows, tailWindow, nextInteriorIdx,
           pieceCursor, outputUnits, liveTempBuffers, committedViaChunked, wasCancelled
       >>

PlanSeamWindows ==
    /\ phase = "awaitingSealed"
    /\ LET sp == SpokenIndices(chunks)
           merged == MergeCandidates(CandidateWindows(chunks, sp, committedEnd, clipLen, hasSpokenTail))
           hasTail == Len(merged) >= 1 /\ merged[Len(merged)].absorbsTail
       IN /\ interiorWindows' = IF hasTail THEN SubSeq(merged, 1, Len(merged) - 1) ELSE merged
          /\ tailWindow' = IF hasTail THEN merged[Len(merged)] ELSE NoWindow
          /\ nextInteriorIdx' = 1
          /\ pieceCursor' = 1
          /\ phase' = IF (IF hasTail THEN Len(merged) - 1 ELSE Len(merged)) > 0
                      THEN "redecodingInterior"
                      ELSE "decodingTail"
    /\ UNCHANGED <<
           chunks, committedEnd, clipLen, pendingTail, actualTail,
           tailProbed, hasSpokenTail, tailHandled, usedPendingTail, usedExtendedTailSeam,
           predecodedInterior, outputUnits, liveTempBuffers, committedViaChunked, wasCancelled
       >>

RedecodeNextInteriorSeam ==
    /\ phase = "redecodingInterior"
    /\ nextInteriorIdx <= Len(interiorWindows)
    /\ LET sp == SpokenIndices(chunks)
           w == interiorWindows[nextInteriorIdx]
           beforeUnits == [ k \in 1..(w.pStart - pieceCursor) |-> sp[pieceCursor + k - 1] ]
           winUnits == [ k \in 1..(w.pEnd - w.pStart) |-> sp[w.pStart + k - 1] ]
           isPredecoded == (w.pEnd - w.pStart = 2) /\ (predecodedInterior[sp[w.pStart]] = "ready")
       IN \/ /\ outputUnits' = outputUnits \o beforeUnits \o winUnits
             /\ nextInteriorIdx' = nextInteriorIdx + 1
             /\ pieceCursor' = w.pEnd
             /\ phase' = IF nextInteriorIdx + 1 > Len(interiorWindows)
                         THEN "decodingTail"
                         ELSE "redecodingInterior"
          \/ (~isPredecoded /\ phase' = "fallbackFullClip"
              /\ UNCHANGED <<outputUnits, nextInteriorIdx, pieceCursor>>)
    /\ UNCHANGED <<
           chunks, committedEnd, clipLen, pendingTail, actualTail,
           tailProbed, hasSpokenTail, tailHandled, usedPendingTail, usedExtendedTailSeam,
           predecodedInterior, interiorWindows, tailWindow, liveTempBuffers,
           committedViaChunked, wasCancelled
       >>

DecodeTailOrMergedTail ==
    /\ phase = "decodingTail"
    /\ LET sp == SpokenIndices(chunks)
           prefixEnd == IF tailWindow # NoWindow THEN tailWindow.pStart ELSE Len(sp) + 1
           beforeUnits == [ k \in 1..(prefixEnd - pieceCursor) |-> sp[pieceCursor + k - 1] ]
       IN IF tailWindow # NoWindow THEN
              LET winUnits == [ k \in 1..(tailWindow.pEnd - tailWindow.pStart) |-> sp[tailWindow.pStart + k - 1] ]
                  extReady == (pendingTail = "extendedQ")
                              /\ Len(sp) >= 1
                              /\ tailWindow.sStart = chunks[sp[Len(sp)]].start
              IN \/ /\ outputUnits' = outputUnits \o beforeUnits \o winUnits \o <<TailUnit>>
                    /\ usedPendingTail' = FALSE
                    /\ usedExtendedTailSeam' = extReady
                    /\ committedViaChunked' = TRUE
                    /\ phase' = "committed"
                 \/ (~extReady /\ phase' = "fallbackFullClip"
                     /\ UNCHANGED <<outputUnits, usedPendingTail, usedExtendedTailSeam, committedViaChunked>>)
          ELSE IF pendingTail = "speech" /\ tailHandled THEN
              /\ outputUnits' = outputUnits \o beforeUnits \o <<TailUnit>>
              /\ usedPendingTail' = TRUE
              /\ usedExtendedTailSeam' = FALSE
              /\ committedViaChunked' = TRUE
              /\ phase' = "committed"
          ELSE IF ~tailHandled /\ actualTail # "empty" THEN
              IF actualTail = "speech" THEN
                  \/ /\ outputUnits' = outputUnits \o beforeUnits \o <<TailUnit>>
                     /\ usedPendingTail' = FALSE
                     /\ usedExtendedTailSeam' = FALSE
                     /\ committedViaChunked' = TRUE
                     /\ phase' = "committed"
                  \/ /\ phase' = "fallbackFullClip"
                     /\ UNCHANGED <<outputUnits, usedPendingTail, usedExtendedTailSeam, committedViaChunked>>
              ELSE
                  LET finalUnits == outputUnits \o beforeUnits
                  IN /\ outputUnits' = finalUnits
                     /\ usedPendingTail' = FALSE
                     /\ usedExtendedTailSeam' = FALSE
                     /\ committedViaChunked' = (Len(finalUnits) > 0)
                     /\ phase' = IF Len(finalUnits) > 0 THEN "committed" ELSE "noSpeech"
          ELSE
              LET finalUnits == outputUnits \o beforeUnits
              IN /\ outputUnits' = finalUnits
                 /\ usedPendingTail' = FALSE
                 /\ usedExtendedTailSeam' = FALSE
                 /\ committedViaChunked' = (Len(finalUnits) > 0)
                 /\ phase' = IF Len(finalUnits) > 0 THEN "committed" ELSE "noSpeech"
    /\ UNCHANGED <<
           chunks, committedEnd, clipLen, pendingTail, actualTail,
           tailProbed, hasSpokenTail, tailHandled, predecodedInterior,
           interiorWindows, tailWindow, nextInteriorIdx, pieceCursor,
           liveTempBuffers, wasCancelled
       >>

RunFullClipFallback ==
    /\ phase = "fallbackFullClip"
    /\ LET sp == SpokenIndices(chunks)
           allUnits == IF actualTail = "speech" THEN sp \o <<TailUnit>> ELSE sp
       IN \/ /\ outputUnits' = allUnits
             /\ usedPendingTail' = FALSE
             /\ usedExtendedTailSeam' = FALSE
             /\ committedViaChunked' = FALSE
             /\ phase' = IF Len(allUnits) > 0 THEN "committed" ELSE "noSpeech"
          \/ /\ outputUnits' = <<>>
             /\ usedPendingTail' = FALSE
             /\ usedExtendedTailSeam' = FALSE
             /\ committedViaChunked' = FALSE
             /\ phase' = "failed"
    /\ UNCHANGED <<
           chunks, committedEnd, clipLen, pendingTail, actualTail,
           tailProbed, hasSpokenTail, tailHandled, predecodedInterior,
           interiorWindows, tailWindow, nextInteriorIdx, pieceCursor,
           liveTempBuffers, wasCancelled
       >>

CancelAtAnyNonTerminal ==
    /\ phase \notin TerminalPhases
    /\ phase' = "cancelled"
    /\ wasCancelled' = TRUE
    /\ liveTempBuffers' = 0
    /\ UNCHANGED <<
           chunks, committedEnd, clipLen, pendingTail, actualTail,
           tailProbed, hasSpokenTail, tailHandled, usedPendingTail, usedExtendedTailSeam,
           predecodedInterior, interiorWindows, tailWindow, nextInteriorIdx,
           pieceCursor, outputUnits, committedViaChunked
       >>

Next ==
    \/ SealChunk
    \/ PredecodeInteriorSeam
    \/ HandoffAndDrain
    \/ AwaitSealed
    \/ ResolveTailStatus
    \/ PlanSeamWindows
    \/ RedecodeNextInteriorSeam
    \/ DecodeTailOrMergedTail
    \/ RunFullClipFallback
    \/ CancelAtAnyNonTerminal
    \* Completed and cancelled sessions have no further work.
    \/ (phase \in TerminalPhases /\ UNCHANGED vars)

Spec ==
    Init /\ [][Next]_vars
    \* The chunked path assumes a first seal unless the session is cancelled.
    \* Without it, the empty recording can stutter forever before handoff.
    /\ WF_vars(SealChunk)
    /\ WF_vars(HandoffAndDrain)
    /\ WF_vars(AwaitSealed)
    /\ WF_vars(ResolveTailStatus)
    /\ WF_vars(PlanSeamWindows)
    /\ WF_vars(RedecodeNextInteriorSeam)
    /\ WF_vars(DecodeTailOrMergedTail)
    /\ WF_vars(RunFullClipFallback)

NoDoubleCoverage ==
    \A i, j \in 1..Len(outputUnits) : i # j => outputUnits[i] # outputUnits[j]

NoSilentSpeechLoss ==
    (phase = "committed") =>
        (\A u \in ExpectedSpokenUnits : \E i \in 1..Len(outputUnits) : outputUnits[i] = u)

OrderedContiguousSpans ==
    /\ \A i \in 2..Len(chunks) : chunks[i].start = chunks[i - 1].end
    /\ \A i \in 1..Len(interiorWindows) :
           /\ interiorWindows[i].pStart < interiorWindows[i].pEnd
           /\ interiorWindows[i].sStart < interiorWindows[i].sEnd
           /\ (interiorWindows[i].sEnd - interiorWindows[i].sStart) <= MaxSeamUnits
    /\ \A i \in 2..Len(interiorWindows) :
           interiorWindows[i - 1].pEnd <= interiorWindows[i].pStart
    /\ (tailWindow # NoWindow) =>
           /\ tailWindow.pStart < tailWindow.pEnd
           /\ (tailWindow.sEnd - tailWindow.sStart) <= MaxSeamUnits
           /\ (Len(interiorWindows) = 0 \/ interiorWindows[Len(interiorWindows)].pEnd <= tailWindow.pStart)
    /\ \A i \in 2..Len(outputUnits) : outputUnits[i - 1] < outputUnits[i]

NoUnresolvedQuestionSeam ==
    (phase = "committed" /\ committedViaChunked) =>
        LET sp == SpokenIndices(chunks)
            allWins == IF tailWindow # NoWindow THEN Append(interiorWindows, tailWindow) ELSE interiorWindows
            coveredByWindow(k, coversTail) ==
                \E wIdx \in 1..Len(allWins) :
                    LET w == allWins[wIdx]
                    IN IF coversTail
                       THEN w.absorbsTail /\ w.pStart <= k /\ k < w.pEnd
                       ELSE w.pStart <= k /\ (k + 1) < w.pEnd
            blockedByCap(k, nextEnd) ==
                \/ (nextEnd - chunks[sp[k]].start) > MaxSeamUnits
                \/ \E wIdx \in 1..Len(allWins) :
                       LET w == allWins[wIdx]
                       IN w.pStart < k /\ k < w.pEnd /\ (nextEnd - w.sStart) > MaxSeamUnits
        IN /\ \A k \in 1..(Len(sp) - 1) :
                  (chunks[sp[k]].kind = "speechQ" /\ chunks[sp[k]].end = chunks[sp[k + 1]].start) =>
                      (coveredByWindow(k, FALSE) \/ blockedByCap(k, chunks[sp[k + 1]].end))
           /\ (Len(sp) >= 1 /\ actualTail = "speech"
               /\ chunks[sp[Len(sp)]].kind = "speechQ"
               /\ chunks[sp[Len(sp)]].end = committedEnd) =>
                  (coveredByWindow(Len(sp), TRUE) \/ blockedByCap(Len(sp), clipLen))

NoCommitAfterCancel ==
    wasCancelled => phase # "committed"

NoUnwipedBuffersAtTerminal ==
    (phase \in TerminalPhases) => liveTempBuffers = 0

NoStaleTailReuseAcrossSeam ==
    (tailWindow # NoWindow) => ~usedPendingTail

EventualTermination ==
    <>(phase \in TerminalPhases)

=============================================================================
