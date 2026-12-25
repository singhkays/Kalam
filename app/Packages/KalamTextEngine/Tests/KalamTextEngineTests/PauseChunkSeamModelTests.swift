import Foundation
import Testing
@testable import KalamTextEngine

/// Exhaustive BFS state-space verifier mirroring `app/docs/specs/PauseChunkSeamRedecode.tla`.
/// Verifies all 8 safety invariants, deadlock-freedom, and termination reachability
/// including background interior `?` seam pre-decoding and `?`-extended pendingTail reuse.
@Suite("PauseChunkSeamModelTests")
struct PauseChunkSeamModelTests {
    private enum Phase: Hashable {
        case recording
        case drained
        case probingTail
        case awaitingSealed
        case redecodingInterior
        case decodingTail
        case fallbackFullClip
        case committed
        case noSpeech
        case failed
        case cancelled

        var isTerminal: Bool {
            switch self {
            case .committed, .noSpeech, .failed, .cancelled:
                return true
            default:
                return false
            }
        }
    }

    private enum ChunkKind: Hashable, CaseIterable {
        case speech
        case speechQ
        case noSpeech
        case failed
    }

    private enum PendingTail: Hashable {
        case none
        case speech
        case noSpeech
        case rejected
        case extendedQ
    }

    private enum ActualTail: Hashable, CaseIterable {
        case empty
        case silent
        case speech
    }

    private enum PredecodeState: Hashable {
        case none
        case ready
        case failed
    }

    private struct Chunk: Hashable {
        let start: Int
        let end: Int
        let kind: ChunkKind
    }

    private struct Window: Hashable {
        let pStart: Int
        let pEnd: Int
        let sStart: Int
        let sEnd: Int
        let absorbsTail: Bool
    }

    private enum FaultMode {
        case none
        case allowEmptyInteriorSeamContinue
        case allowStalePendingTailReuse
        case allowExtendedTailAsPlainTail
    }

    private struct ModelState: Hashable {
        let maxChunks: Int
        let maxSeamUnits: Int

        var phase: Phase = .recording
        var chunks: [Chunk] = []
        var committedEnd: Int = 0
        var clipLen: Int = 0
        var pendingTail: PendingTail = .none
        var actualTail: ActualTail = .empty
        var tailProbed: Bool = false
        var hasSpokenTail: Bool = false
        var tailHandled: Bool = false
        var usedPendingTail: Bool = false
        var usedExtendedTailSeam: Bool = false
        var predecodedInterior: [PredecodeState]
        var interiorWindows: [Window] = []
        var tailWindow: Window? = nil
        var nextInteriorIdx: Int = 0
        var pieceCursor: Int = 0
        var outputUnits: [Int] = []
        var liveTempBuffers: Int = 0
        var committedViaChunked: Bool = false
        var wasCancelled: Bool = false

        init(maxChunks: Int, maxSeamUnits: Int) {
            self.maxChunks = maxChunks
            self.maxSeamUnits = maxSeamUnits
            self.predecodedInterior = Array(repeating: .none, count: maxChunks)
        }

        var tailUnit: Int { maxChunks + 1 }

        var spokenIndices: [Int] {
            chunks.indices.filter { chunks[$0].kind == .speech || chunks[$0].kind == .speechQ }
        }

        var expectedSpokenUnits: Set<Int> {
            var set = Set(spokenIndices)
            if actualTail == .speech { set.insert(tailUnit) }
            return set
        }

        var hasFailedChunk: Bool {
            chunks.contains { $0.kind == .failed }
        }

        var lastSpokenTouchesCommittedEnd: Bool {
            guard let lastIdx = spokenIndices.last else { return false }
            let last = chunks[lastIdx]
            return last.kind == .speechQ && last.end == committedEnd
        }

        func planWindows() -> (interior: [Window], tail: Window?) {
            let sp = spokenIndices
            var candidates: [Window] = []
            if sp.count >= 2 {
                for k in 0..<(sp.count - 1) {
                    let a = chunks[sp[k]]
                    let b = chunks[sp[k + 1]]
                    if a.kind == .speechQ && a.end == b.start && (b.end - a.start) <= maxSeamUnits {
                        candidates.append(Window(
                            pStart: k,
                            pEnd: k + 2,
                            sStart: a.start,
                            sEnd: b.end,
                            absorbsTail: false
                        ))
                    }
                }
            }
            if let lastPos = sp.indices.last, hasSpokenTail {
                let last = chunks[sp[lastPos]]
                if last.kind == .speechQ && last.end == committedEnd && (clipLen - last.start) <= maxSeamUnits {
                    candidates.append(Window(
                        pStart: lastPos,
                        pEnd: lastPos + 1,
                        sStart: last.start,
                        sEnd: clipLen,
                        absorbsTail: true
                    ))
                }
            }

            var merged: [Window] = []
            for cur in candidates {
                if let prev = merged.last, cur.pStart < prev.pEnd {
                    if (cur.sEnd - prev.sStart) <= maxSeamUnits {
                        merged[merged.count - 1] = Window(
                            pStart: prev.pStart,
                            pEnd: cur.pEnd,
                            sStart: prev.sStart,
                            sEnd: cur.sEnd,
                            absorbsTail: prev.absorbsTail || cur.absorbsTail
                        )
                    }
                } else {
                    merged.append(cur)
                }
            }

            if let last = merged.last, last.absorbsTail {
                return (Array(merged.dropLast()), last)
            }
            return (merged, nil)
        }

        func nextStates(fault: FaultMode = .none) -> [ModelState] {
            if phase.isTerminal { return [] }
            var out: [ModelState] = []

            switch phase {
            case .recording:
                if chunks.count < maxChunks {
                    for kind in ChunkKind.allCases {
                        var s = self
                        let nextEnd = committedEnd + 1
                        s.chunks.append(Chunk(start: committedEnd, end: nextEnd, kind: kind))
                        s.committedEnd = nextEnd
                        s.clipLen = nextEnd
                        s.pendingTail = .none
                        out.append(s)
                    }
                }
                if chunks.count >= 2 {
                    for k in 0..<(chunks.count - 1) {
                        guard predecodedInterior[k] == .none,
                              chunks[k].kind == .speechQ,
                              chunks[k + 1].kind == .speech || chunks[k + 1].kind == .speechQ,
                              chunks[k].end == chunks[k + 1].start,
                              (chunks[k + 1].end - chunks[k].start) <= maxSeamUnits else {
                            continue
                        }
                        for outcome in [PredecodeState.ready, .failed] {
                            var s = self
                            s.predecodedInterior[k] = outcome
                            out.append(s)
                        }
                    }
                }
                if !chunks.isEmpty {
                    for tail in ActualTail.allCases {
                        let allowedPending: [PendingTail]
                        switch tail {
                        case .empty: allowedPending = [.none]
                        case .silent: allowedPending = [.none, .noSpeech, .rejected]
                        case .speech:
                            allowedPending = lastSpokenTouchesCommittedEnd
                                ? [.none, .speech, .extendedQ, .rejected]
                                : [.none, .speech, .rejected]
                        }
                        for p in allowedPending {
                            var s = self
                            s.actualTail = tail
                            s.clipLen = tail == .empty ? committedEnd : committedEnd + 1
                            s.pendingTail = p
                            s.phase = .drained
                            out.append(s)
                        }
                    }
                }

            case .drained:
                var s = self
                s.phase = hasFailedChunk ? .fallbackFullClip : .probingTail
                out.append(s)

            case .probingTail:
                var s = self
                switch pendingTail {
                case .extendedQ:
                    s.hasSpokenTail = true
                    s.tailHandled = false
                    s.tailProbed = true
                case .noSpeech:
                    s.hasSpokenTail = false
                    s.tailHandled = true
                    s.tailProbed = true
                case .speech:
                    s.hasSpokenTail = true
                    if lastSpokenTouchesCommittedEnd {
                        if fault != .allowStalePendingTailReuse {
                            s.pendingTail = .none
                            s.tailHandled = false
                        } else {
                            s.tailHandled = true
                        }
                    } else {
                        s.tailHandled = true
                    }
                    s.tailProbed = true
                case .none, .rejected:
                    if actualTail == .empty {
                        s.hasSpokenTail = false
                        s.tailHandled = true
                    } else if lastSpokenTouchesCommittedEnd {
                        s.hasSpokenTail = (actualTail == .speech)
                        s.tailHandled = (actualTail != .speech)
                    } else {
                        s.hasSpokenTail = false
                        s.tailHandled = false
                    }
                    s.tailProbed = true
                }
                s.phase = .awaitingSealed
                out.append(s)

            case .awaitingSealed:
                var s = self
                let planned = planWindows()
                s.interiorWindows = planned.interior
                s.tailWindow = planned.tail
                s.nextInteriorIdx = 0
                s.pieceCursor = 0
                s.phase = planned.interior.isEmpty ? .decodingTail : .redecodingInterior
                out.append(s)

            case .redecodingInterior:
                let sp = spokenIndices
                let w = interiorWindows[nextInteriorIdx]
                let beforeUnits = Array(sp[pieceCursor..<w.pStart])
                let winUnits = Array(sp[w.pStart..<w.pEnd])
                let isPredecoded = (w.pEnd - w.pStart == 2) && (predecodedInterior[sp[w.pStart]] == .ready)

                var ok = self
                ok.outputUnits.append(contentsOf: beforeUnits)
                ok.outputUnits.append(contentsOf: winUnits)
                ok.nextInteriorIdx += 1
                ok.pieceCursor = w.pEnd
                ok.phase = ok.nextInteriorIdx >= ok.interiorWindows.count ? .decodingTail : .redecodingInterior
                out.append(ok)

                if !isPredecoded {
                    var fb = self
                    fb.phase = .fallbackFullClip
                    out.append(fb)
                }

                if fault == .allowEmptyInteriorSeamContinue {
                    var dropped = self
                    dropped.outputUnits.append(contentsOf: beforeUnits)
                    dropped.nextInteriorIdx += 1
                    dropped.pieceCursor = w.pEnd
                    dropped.phase = dropped.nextInteriorIdx >= dropped.interiorWindows.count ? .decodingTail : .redecodingInterior
                    out.append(dropped)
                }

            case .decodingTail:
                let sp = spokenIndices
                let prefixEnd = tailWindow?.pStart ?? sp.count
                let beforeUnits = Array(sp[pieceCursor..<prefixEnd])

                if let tw = tailWindow {
                    let winUnits = Array(sp[tw.pStart..<tw.pEnd])
                    let extReady = pendingTail == .extendedQ && !sp.isEmpty && tw.sStart == chunks[sp[sp.count - 1]].start

                    var ok = self
                    ok.outputUnits.append(contentsOf: beforeUnits)
                    ok.outputUnits.append(contentsOf: winUnits)
                    ok.outputUnits.append(tailUnit)
                    ok.usedPendingTail = (fault == .allowStalePendingTailReuse && pendingTail == .speech)
                    ok.usedExtendedTailSeam = extReady
                    ok.committedViaChunked = true
                    ok.phase = .committed
                    out.append(ok)

                    if !extReady {
                        var fb = self
                        fb.phase = .fallbackFullClip
                        out.append(fb)
                    }
                } else if fault == .allowExtendedTailAsPlainTail && pendingTail == .extendedQ && !sp.isEmpty {
                    // Fault: illegally reuses extended `?` tail as plain tail, double-covering the last chunk!
                    var bad = self
                    bad.outputUnits.append(contentsOf: beforeUnits)
                    bad.outputUnits.append(sp[sp.count - 1])
                    bad.outputUnits.append(tailUnit)
                    bad.committedViaChunked = true
                    bad.phase = .committed
                    out.append(bad)
                } else if pendingTail == .speech && tailHandled {
                    var ok = self
                    ok.outputUnits.append(contentsOf: beforeUnits)
                    ok.outputUnits.append(tailUnit)
                    ok.usedPendingTail = true
                    ok.usedExtendedTailSeam = false
                    ok.committedViaChunked = true
                    ok.phase = .committed
                    out.append(ok)
                } else if !tailHandled && actualTail != .empty {
                    if actualTail == .speech {
                        var ok = self
                        ok.outputUnits.append(contentsOf: beforeUnits)
                        ok.outputUnits.append(tailUnit)
                        ok.usedPendingTail = false
                        ok.usedExtendedTailSeam = false
                        ok.committedViaChunked = true
                        ok.phase = .committed
                        out.append(ok)

                        var fb = self
                        fb.phase = .fallbackFullClip
                        out.append(fb)
                    } else {
                        var ok = self
                        ok.outputUnits.append(contentsOf: beforeUnits)
                        ok.usedPendingTail = false
                        ok.usedExtendedTailSeam = false
                        ok.committedViaChunked = !ok.outputUnits.isEmpty
                        ok.phase = ok.outputUnits.isEmpty ? .noSpeech : .committed
                        out.append(ok)
                    }
                } else {
                    var ok = self
                    ok.outputUnits.append(contentsOf: beforeUnits)
                    ok.usedPendingTail = false
                    ok.usedExtendedTailSeam = false
                    ok.committedViaChunked = !ok.outputUnits.isEmpty
                    ok.phase = ok.outputUnits.isEmpty ? .noSpeech : .committed
                    out.append(ok)
                }

            case .fallbackFullClip:
                let sp = spokenIndices
                let allUnits = actualTail == .speech ? sp + [tailUnit] : sp

                var ok = self
                ok.outputUnits = allUnits
                ok.usedPendingTail = false
                ok.usedExtendedTailSeam = false
                ok.committedViaChunked = false
                ok.phase = allUnits.isEmpty ? .noSpeech : .committed
                out.append(ok)

                var err = self
                err.outputUnits = []
                err.usedPendingTail = false
                err.usedExtendedTailSeam = false
                err.committedViaChunked = false
                err.phase = .failed
                out.append(err)

            case .committed, .noSpeech, .failed, .cancelled:
                break
            }

            var cancelled = self
            cancelled.phase = .cancelled
            cancelled.wasCancelled = true
            cancelled.liveTempBuffers = 0
            out.append(cancelled)

            return out
        }

        func invariantViolation() -> String? {
            if chunks.count > maxChunks || committedEnd < 0 || clipLen < committedEnd || liveTempBuffers < 0 {
                return "TypeOK"
            }
            if Set(outputUnits).count != outputUnits.count {
                return "NoDoubleCoverage"
            }
            if phase == .committed && !expectedSpokenUnits.isSubset(of: Set(outputUnits)) {
                return "NoSilentSpeechLoss"
            }
            if chunks.count >= 2 {
                for i in 1..<chunks.count where chunks[i].start != chunks[i - 1].end {
                    return "OrderedContiguousSpans"
                }
            }
            for w in interiorWindows {
                if w.pStart >= w.pEnd || w.sStart >= w.sEnd || (w.sEnd - w.sStart) > maxSeamUnits {
                    return "OrderedContiguousSpans"
                }
            }
            if interiorWindows.count >= 2 {
                for i in 1..<interiorWindows.count where interiorWindows[i - 1].pEnd > interiorWindows[i].pStart {
                    return "OrderedContiguousSpans"
                }
            }
            if let tw = tailWindow {
                if tw.pStart >= tw.pEnd || (tw.sEnd - tw.sStart) > maxSeamUnits {
                    return "OrderedContiguousSpans"
                }
                if let lastInt = interiorWindows.last, lastInt.pEnd > tw.pStart {
                    return "OrderedContiguousSpans"
                }
            }
            if outputUnits.count >= 2 {
                for i in 1..<outputUnits.count where outputUnits[i - 1] >= outputUnits[i] {
                    return "OrderedContiguousSpans"
                }
            }
            if phase == .committed && committedViaChunked {
                let sp = spokenIndices
                let allWins = interiorWindows + (tailWindow.map { [$0] } ?? [])

                func coveredByWindow(_ k: Int, coversTail: Bool) -> Bool {
                    allWins.contains { w in
                        if coversTail {
                            return w.absorbsTail && w.pStart <= k && k < w.pEnd
                        }
                        return w.pStart <= k && (k + 1) < w.pEnd
                    }
                }

                func blockedByCap(_ k: Int, nextEnd: Int) -> Bool {
                    if (nextEnd - chunks[sp[k]].start) > maxSeamUnits { return true }
                    return allWins.contains { w in
                        w.pStart < k && k < w.pEnd && (nextEnd - w.sStart) > maxSeamUnits
                    }
                }

                if sp.count >= 2 {
                    for k in 0..<(sp.count - 1) {
                        let a = chunks[sp[k]]
                        let b = chunks[sp[k + 1]]
                        if a.kind == .speechQ && a.end == b.start {
                            if !coveredByWindow(k, coversTail: false) && !blockedByCap(k, nextEnd: b.end) {
                                return "NoUnresolvedQuestionSeam"
                            }
                        }
                    }
                }
                if let lastPos = sp.indices.last,
                   actualTail == .speech,
                   chunks[sp[lastPos]].kind == .speechQ,
                   chunks[sp[lastPos]].end == committedEnd {
                    if !coveredByWindow(lastPos, coversTail: true) && !blockedByCap(lastPos, nextEnd: clipLen) {
                        return "NoUnresolvedQuestionSeam"
                    }
                }
            }
            if wasCancelled && phase == .committed {
                return "NoCommitAfterCancel"
            }
            if phase.isTerminal && liveTempBuffers != 0 {
                return "NoUnwipedBuffersAtTerminal"
            }
            if tailWindow != nil && usedPendingTail {
                return "NoStaleTailReuseAcrossSeam"
            }
            return nil
        }
    }

    private struct ExplorationResult {
        let visitedCount: Int
        let violation: String?
        let deadlockFound: Bool
        let allCanTerminate: Bool
    }

    private func explore(maxChunks: Int, maxSeamUnits: Int, fault: FaultMode = .none) -> ExplorationResult {
        let initial = ModelState(maxChunks: maxChunks, maxSeamUnits: maxSeamUnits)
        var visited: Set<ModelState> = [initial]
        var queue: [ModelState] = [initial]
        var reverseEdges: [ModelState: [ModelState]] = [:]
        var terminals: [ModelState] = []
        var deadlockFound = false

        var idx = 0
        while idx < queue.count {
            let current = queue[idx]
            idx += 1

            if let violation = current.invariantViolation() {
                return ExplorationResult(
                    visitedCount: visited.count,
                    violation: violation,
                    deadlockFound: deadlockFound,
                    allCanTerminate: false
                )
            }

            if current.phase.isTerminal {
                terminals.append(current)
                continue
            }

            let nexts = current.nextStates(fault: fault)
            if nexts.isEmpty { deadlockFound = true }
            for next in nexts {
                reverseEdges[next, default: []].append(current)
                if visited.insert(next).inserted {
                    queue.append(next)
                }
            }
        }

        var canTerminate: Set<ModelState> = Set(terminals)
        var revQueue = terminals
        var rIdx = 0
        while rIdx < revQueue.count {
            let cur = revQueue[rIdx]
            rIdx += 1
            for pred in reverseEdges[cur] ?? [] {
                if canTerminate.insert(pred).inserted {
                    revQueue.append(pred)
                }
            }
        }

        return ExplorationResult(
            visitedCount: visited.count,
            violation: nil,
            deadlockFound: deadlockFound,
            allCanTerminate: canTerminate.count == visited.count
        )
    }

    @Test("Exhaustive BFS verifies all 8 safety invariants, deadlock-freedom, and termination reachability")
    func exhaustiveBFSModelCheck() {
        for maxSeamUnits in [2, 3] {
            let result = explore(maxChunks: 3, maxSeamUnits: maxSeamUnits)
            #expect(result.visitedCount > 500)
            #expect(result.violation == nil, "Invariant violated: \(result.violation ?? "")")
            #expect(!result.deadlockFound)
            #expect(result.allCanTerminate)
        }
    }

    @Test("Fault injection: skipping empty-redecode fallback violates NoSilentSpeechLoss")
    func faultEmptyInteriorSeamViolatesNoSilentSpeechLoss() {
        let result = explore(maxChunks: 3, maxSeamUnits: 2, fault: .allowEmptyInteriorSeamContinue)
        #expect(result.violation == "NoSilentSpeechLoss")
    }

    @Test("Fault injection: reusing plain pendingTail across tail seam violates NoStaleTailReuseAcrossSeam")
    func faultStalePendingTailReuseViolatesInvariant() {
        let result = explore(maxChunks: 3, maxSeamUnits: 2, fault: .allowStalePendingTailReuse)
        #expect(result.violation == "NoStaleTailReuseAcrossSeam")
    }

    @Test("Fault injection: reusing extendedQ tail as plain tail violates NoDoubleCoverage")
    func faultExtendedTailAsPlainTailViolatesNoDoubleCoverage() {
        let result = explore(maxChunks: 3, maxSeamUnits: 2, fault: .allowExtendedTailAsPlainTail)
        #expect(result.violation == "NoDoubleCoverage")
    }

    @Test("PauseSeamPlanner matches TLA+ model planner across all chunk/tail configurations")
    func pauseSeamPlannerMatchesModel() {
        let kinds: [ChunkKind] = [.speech, .speechQ, .noSpeech]
        for maxSeamUnits in [2, 3] {
            for k0 in kinds {
                for k1 in kinds {
                    for k2 in kinds {
                        let rawKinds = [k0, k1, k2]
                        for length in 1...3 {
                            let chunks = (0..<length).map { i in Chunk(start: i, end: i + 1, kind: rawKinds[i]) }
                            for hasTail in [false, true] {
                                var modelState = ModelState(maxChunks: 3, maxSeamUnits: maxSeamUnits)
                                modelState.chunks = chunks
                                modelState.committedEnd = length
                                modelState.clipLen = hasTail ? length + 1 : length
                                modelState.hasSpokenTail = hasTail
                                let expected = modelState.planWindows()

                                let descriptors = chunks.compactMap { chunk -> SealedChunkDescriptor? in
                                    switch chunk.kind {
                                    case .speech: return SealedChunkDescriptor(sampleRange: chunk.start..<chunk.end, text: "Done.")
                                    case .speechQ: return SealedChunkDescriptor(sampleRange: chunk.start..<chunk.end, text: "Why?")
                                    case .noSpeech, .failed: return nil
                                    }
                                }
                                let actual = PauseSeamPlanner.plan(
                                    pieces: descriptors,
                                    committedSampleOffset: modelState.committedEnd,
                                    clipSampleCount: modelState.clipLen,
                                    hasSpokenTail: hasTail,
                                    maxSeamSamples: maxSeamUnits
                                )
                                let actualInterior = actual.interiorWindows.map {
                                    Window(pStart: $0.pieceIndices.lowerBound, pEnd: $0.pieceIndices.upperBound, sStart: $0.sampleRange.lowerBound, sEnd: $0.sampleRange.upperBound, absorbsTail: $0.absorbsTail)
                                }
                                let actualTail = actual.tailWindow.map {
                                    Window(pStart: $0.pieceIndices.lowerBound, pEnd: $0.pieceIndices.upperBound, sStart: $0.sampleRange.lowerBound, sEnd: $0.sampleRange.upperBound, absorbsTail: $0.absorbsTail)
                                }
                                #expect(actualInterior == expected.interior)
                                #expect(actualTail == expected.tail)
                            }
                        }
                    }
                }
            }
        }
    }
}
