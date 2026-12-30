import Foundation
import Testing
@testable import KalamTextEngine

/// Exhaustive BFS state-space verifier mirroring `app/docs/specs/TextCleanupPolish.tla`.
/// Verifies all 8 safety invariants, deadlock-freedom, and termination reachability
/// with zero external dependencies (no Java/TLC required).
@Suite("TextCleanupPolishModelTests")
struct TextCleanupPolishModelTests {
    private enum Phase: Hashable {
        case initPhase
        case fillers
        case backtrack
        case boundaryRepair
        case punctuation
        case asrFormat
        case properNoun
        case converged
        case recheck
        case done
        case bypassed

        var isTerminal: Bool {
            self == .done || self == .bypassed
        }
    }

    private enum TokenKind: Hashable {
        case word
        case filler
        case cue
        case properNounCandidate
        case dateProperNoun
    }

    private enum ProtectedKind: Hashable {
        case none
        case link
        case date
        case phone
        case dict

        var isHardProtected: Bool {
            self == .link || self == .date || self == .phone
        }

        var blocksProperNoun: Bool {
            self == .link || self == .phone || self == .dict
        }
    }

    private enum WordCase: Hashable {
        case lower
        case upper
    }

    private struct Token: Hashable {
        let id: Int
        let kind: TokenKind
        let protectedKind: ProtectedKind
        var hasPauseDot: Bool
        let sameChunk: Bool
        let shortGap: Bool
        var cased: WordCase
        var punctDirty: Bool
        var asrFormatDirty: Bool = false
    }

    private struct TrackedSpan: Hashable {
        let index: Int
        let kind: ProtectedKind
    }

    private struct PendingRepair: Hashable {
        let index: Int
        let valid: Bool
        let sameChunk: Bool
        let shortGap: Bool
    }

    private enum FaultMode {
        case none
        case blockProperNounOnDateSpan
        case skipRepairInvalidationOnDelete
        case skipSpanShiftOnDelete
        case asrFormatMutatesProtectedSpan
        case asrFormatIgnoresConfigGate
    }

    private struct ModelState: Hashable {
        var phase: Phase = .initPhase
        var tokens: [Token]
        var trackedSpans: [TrackedSpan]
        var pendingRepairs: [PendingRepair]
        var appliedRepairIndices: [Int] = []
        var snapshotTokens: [Token] = []
        let cleanupEnabled: Bool
        let punctuationEnabled: Bool
        let polishEnabled: Bool
        var editCount: Int = 0
        var recheckEditCount: Int = 0
        var hardProtectedMutated: Bool = false
        var properNounBlockedHit: Bool = false
        var illegalBoundaryApplied: Bool = false
        var configViolated: Bool = false
        var nonDisjointRepair: Bool = false

        static func expectedSpans(in tokens: [Token]) -> [TrackedSpan] {
            tokens.enumerated().compactMap { idx, token in
                token.protectedKind == .none ? nil : TrackedSpan(index: idx, kind: token.protectedKind)
            }
        }

        static func initialRepairs(in tokens: [Token]) -> [PendingRepair] {
            guard tokens.count >= 2 else { return [] }
            var repairs: [PendingRepair] = []
            for idx in 0..<(tokens.count - 1) {
                let lhs = tokens[idx]
                let rhs = tokens[idx + 1]
                if lhs.hasPauseDot,
                   !lhs.protectedKind.isHardProtected,
                   !rhs.protectedKind.isHardProtected,
                   lhs.sameChunk,
                   lhs.shortGap {
                    repairs.append(PendingRepair(
                        index: idx,
                        valid: true,
                        sameChunk: lhs.sameChunk,
                        shortGap: lhs.shortGap
                    ))
                }
            }
            return repairs
        }

        static func makeInitial(
            tokens: [Token],
            cleanupEnabled: Bool,
            punctuationEnabled: Bool,
            polishEnabled: Bool
        ) -> ModelState {
            ModelState(
                tokens: tokens,
                trackedSpans: expectedSpans(in: tokens),
                pendingRepairs: initialRepairs(in: tokens),
                cleanupEnabled: cleanupEnabled,
                punctuationEnabled: punctuationEnabled,
                polishEnabled: polishEnabled
            )
        }

        mutating func deleteToken(at index: Int, fault: FaultMode) {
            tokens.remove(at: index)
            if fault != .skipSpanShiftOnDelete {
                trackedSpans = trackedSpans.compactMap { span in
                    if span.index == index { return nil }
                    if span.index > index {
                        return TrackedSpan(index: span.index - 1, kind: span.kind)
                    }
                    return span
                }
            }
            if fault == .skipRepairInvalidationOnDelete {
                // Bug: fails to invalidate repairs touching deleted index, and leaves stale indices intact.
                return
            }
            pendingRepairs = pendingRepairs.compactMap { repair in
                if repair.index == index || repair.index + 1 == index {
                    return nil
                }
                if repair.index > index {
                    return PendingRepair(
                        index: repair.index - 1,
                        valid: repair.valid,
                        sameChunk: repair.sameChunk,
                        shortGap: repair.shortGap
                    )
                }
                return repair
            }
        }

        func nextStates(fault: FaultMode) -> [ModelState] {
            var copy = self
            switch phase {
            case .initPhase:
                copy.phase = cleanupEnabled ? .fillers : .bypassed
                return [copy]

            case .fillers:
                if let idx = tokens.firstIndex(where: { $0.kind == .filler }) {
                    copy.deleteToken(at: idx, fault: fault)
                    copy.editCount += 1
                    return [copy]
                }
                copy.phase = .backtrack
                return [copy]

            case .backtrack:
                if let cueIdx = tokens.firstIndex(where: { $0.kind == .cue }) {
                    copy.deleteToken(at: cueIdx, fault: fault)
                    if cueIdx > 0 {
                        copy.deleteToken(at: cueIdx - 1, fault: fault)
                    }
                    copy.editCount += 1
                    return [copy]
                }
                copy.phase = .boundaryRepair
                return [copy]

            case .boundaryRepair:
                if !punctuationEnabled || !polishEnabled || pendingRepairs.isEmpty {
                    copy.phase = .punctuation
                    return [copy]
                }
                let repair = copy.pendingRepairs.removeFirst()
                let idx = repair.index
                if fault == .skipRepairInvalidationOnDelete {
                    // Apply blindly using stale index after deletion to prove invariant catches it.
                    if idx >= 0 && idx < copy.tokens.count {
                        let lhs = copy.tokens[idx]
                        let rhsValid = idx + 1 < copy.tokens.count
                        let rhsProtected = rhsValid ? copy.tokens[idx + 1].protectedKind.isHardProtected : true
                        if !repair.valid || !lhs.sameChunk || !lhs.shortGap || lhs.protectedKind.isHardProtected || rhsProtected || !lhs.hasPauseDot {
                            copy.illegalBoundaryApplied = true
                        }
                        copy.tokens[idx].hasPauseDot = false
                        copy.editCount += 1
                    } else {
                        copy.illegalBoundaryApplied = true
                    }
                    return [copy]
                }
                let overlaps = appliedRepairIndices.contains { abs($0 - idx) <= 1 }
                if !repair.valid
                    || !repair.sameChunk
                    || !repair.shortGap
                    || idx < 0
                    || idx + 1 >= tokens.count
                    || tokens[idx].protectedKind.isHardProtected
                    || tokens[idx + 1].protectedKind.isHardProtected
                    || overlaps {
                    return [copy]
                }
                if !tokens[idx].sameChunk || !tokens[idx].shortGap {
                    copy.illegalBoundaryApplied = true
                }
                if !punctuationEnabled || !polishEnabled {
                    copy.configViolated = true
                }
                copy.tokens[idx].hasPauseDot = false
                copy.appliedRepairIndices.append(idx)
                copy.editCount += 1
                return [copy]

            case .punctuation:
                if punctuationEnabled,
                   let idx = tokens.firstIndex(where: { $0.punctDirty && !$0.protectedKind.isHardProtected }) {
                    copy.tokens[idx].punctDirty = false
                    copy.editCount += 1
                    return [copy]
                }
                copy.phase = .asrFormat
                return [copy]

            case .asrFormat:
                if fault == .asrFormatIgnoresConfigGate,
                   let idx = tokens.firstIndex(where: { $0.asrFormatDirty && !$0.protectedKind.blocksProperNoun }) {
                    if !punctuationEnabled || !polishEnabled {
                        copy.configViolated = true
                    }
                    copy.tokens[idx].asrFormatDirty = false
                    copy.editCount += 1
                    return [copy]
                }
                if punctuationEnabled && polishEnabled,
                   let idx = tokens.firstIndex(where: { token in
                       guard token.asrFormatDirty else { return false }
                       if fault == .asrFormatMutatesProtectedSpan {
                           return true
                       }
                       return !token.protectedKind.blocksProperNoun
                   }) {
                    if tokens[idx].protectedKind.blocksProperNoun {
                        copy.properNounBlockedHit = true
                    }
                    copy.tokens[idx].asrFormatDirty = false
                    copy.editCount += 1
                    return [copy]
                }
                copy.phase = .properNoun
                return [copy]

            case .properNoun:
                if polishEnabled,
                   let idx = tokens.firstIndex(where: { token in
                       guard token.kind == .properNounCandidate || token.kind == .dateProperNoun else { return false }
                       guard token.cased == .lower else { return false }
                       if fault == .blockProperNounOnDateSpan {
                           return !token.protectedKind.isHardProtected && token.protectedKind != .dict
                       }
                       return !token.protectedKind.blocksProperNoun
                   }) {
                    copy.tokens[idx].cased = .upper
                    copy.editCount += 1
                    return [copy]
                }
                copy.phase = .converged
                return [copy]

            case .converged:
                copy.snapshotTokens = tokens
                copy.phase = .recheck
                return [copy]

            case .recheck:
                let hasFiller = tokens.contains { $0.kind == .filler }
                let hasCue = tokens.contains { $0.kind == .cue }
                let hasPunct = punctuationEnabled && tokens.contains { $0.punctDirty && !$0.protectedKind.isHardProtected }
                let hasAsrFormat = punctuationEnabled && polishEnabled && tokens.contains { token in
                    token.asrFormatDirty && !token.protectedKind.blocksProperNoun
                }
                let hasPN = polishEnabled && tokens.contains { token in
                    (token.kind == .properNounCandidate || token.kind == .dateProperNoun)
                        && token.cased == .lower
                        && !token.protectedKind.blocksProperNoun
                }
                let hasRepair = punctuationEnabled && polishEnabled && !pendingRepairs.isEmpty
                copy.recheckEditCount = (hasFiller || hasCue || hasPunct || hasAsrFormat || hasPN || hasRepair) ? 1 : 0
                copy.phase = .done
                return [copy]

            case .done, .bypassed:
                return []
            }
        }

        func checkInvariants() -> String? {
            // 1. TypeOK
            if editCount < 0 || recheckEditCount < 0 {
                return "TypeOK"
            }
            // 2. ProtectedSpanImmutability
            if hardProtectedMutated || properNounBlockedHit {
                return "ProtectedSpanImmutability"
            }
            // 3. DateSpanSelectiveExclusion
            if phase == .done && cleanupEnabled && polishEnabled {
                for token in tokens where token.kind == .dateProperNoun && token.protectedKind == .date {
                    if token.cased != .upper {
                        return "DateSpanSelectiveExclusion"
                    }
                }
            }
            // 4. SpanOffsetAlignment
            if trackedSpans != Self.expectedSpans(in: tokens) {
                return "SpanOffsetAlignment"
            }
            // 5. NoCrossBoundaryOrLongPauseRepair
            if illegalBoundaryApplied {
                return "NoCrossBoundaryOrLongPauseRepair"
            }
            // 6. NonOverlappingDisjointEdits
            if nonDisjointRepair {
                return "NonOverlappingDisjointEdits"
            }
            for i in appliedRepairIndices.indices {
                for j in (i + 1)..<appliedRepairIndices.count {
                    if abs(appliedRepairIndices[i] - appliedRepairIndices[j]) <= 1 {
                        return "NonOverlappingDisjointEdits"
                    }
                }
            }
            // 7. IdempotenceAtFixpoint
            if phase == .done && (recheckEditCount != 0 || tokens != snapshotTokens) {
                return "IdempotenceAtFixpoint"
            }
            // 8. ConfigGateIsolation
            if (!cleanupEnabled && editCount != 0) || configViolated {
                return "ConfigGateIsolation"
            }
            return nil
        }
    }

    private static func scenarioTokenStreams() -> [[Token]] {
        var streams: [[Token]] = []
        // 1. Date proper noun ("monday") with dirty punctuation + dangling pause period
        streams.append([
            Token(id: 1, kind: .dateProperNoun, protectedKind: .date, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: true),
            Token(id: 2, kind: .word, protectedKind: .none, hasPauseDot: true, sameChunk: true, shortGap: true, cased: .lower, punctDirty: true),
            Token(id: 3, kind: .properNounCandidate, protectedKind: .none, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
        ])
        // 2. Filler before candidate repair + proper noun (tests invalidation + offset shift)
        streams.append([
            Token(id: 1, kind: .filler, protectedKind: .none, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
            Token(id: 2, kind: .word, protectedKind: .none, hasPauseDot: true, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
            Token(id: 3, kind: .properNounCandidate, protectedKind: .none, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
        ])
        // 3. Filler directly on a repair endpoint (must invalidate repair)
        streams.append([
            Token(id: 1, kind: .word, protectedKind: .none, hasPauseDot: true, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
            Token(id: 2, kind: .filler, protectedKind: .none, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
            Token(id: 3, kind: .word, protectedKind: .none, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
        ])
        // 4. Backtrack cue deleting preceding word + shifting trailing link/phone spans
        streams.append([
            Token(id: 1, kind: .word, protectedKind: .none, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
            Token(id: 2, kind: .cue, protectedKind: .none, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
            Token(id: 3, kind: .word, protectedKind: .link, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: true),
            Token(id: 4, kind: .word, protectedKind: .phone, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: true),
        ])
        // 5. Case-sensitive dict trigger colliding with proper noun candidate
        streams.append([
            Token(id: 1, kind: .properNounCandidate, protectedKind: .dict, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
            Token(id: 2, kind: .dateProperNoun, protectedKind: .date, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
            Token(id: 3, kind: .word, protectedKind: .link, hasPauseDot: true, sameChunk: true, shortGap: true, cased: .lower, punctDirty: true),
        ])
        // 6. Long pause and chunk boundary candidates (must not repair)
        streams.append([
            Token(id: 1, kind: .word, protectedKind: .none, hasPauseDot: true, sameChunk: false, shortGap: true, cased: .lower, punctDirty: false),
            Token(id: 2, kind: .word, protectedKind: .none, hasPauseDot: true, sameChunk: true, shortGap: false, cased: .lower, punctDirty: false),
            Token(id: 3, kind: .word, protectedKind: .none, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
        ])
        // 7. Adjacent candidate repairs (must apply disjointly)
        streams.append([
            Token(id: 1, kind: .word, protectedKind: .none, hasPauseDot: true, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
            Token(id: 2, kind: .word, protectedKind: .none, hasPauseDot: true, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
            Token(id: 3, kind: .word, protectedKind: .none, hasPauseDot: true, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
            Token(id: 4, kind: .word, protectedKind: .none, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false),
        ])
        // 8. ASR formatting dirty tokens: date (allowed), plain (allowed), link (blocked), dict (blocked)
        streams.append([
            Token(id: 1, kind: .word, protectedKind: .date, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false, asrFormatDirty: true),
            Token(id: 2, kind: .word, protectedKind: .none, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false, asrFormatDirty: true),
            Token(id: 3, kind: .word, protectedKind: .link, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false, asrFormatDirty: true),
            Token(id: 4, kind: .word, protectedKind: .dict, hasPauseDot: false, sameChunk: true, shortGap: true, cased: .lower, punctDirty: false, asrFormatDirty: true),
        ])
        return streams
    }

    private static func runBFS(fault: FaultMode) -> (visited: Int, terminalCount: Int, violation: String?) {
        var initial: [ModelState] = []
        for stream in scenarioTokenStreams() {
            for cleanup in [false, true] {
                for punct in [false, true] {
                    for polish in [false, true] {
                        initial.append(ModelState.makeInitial(
                            tokens: stream,
                            cleanupEnabled: cleanup,
                            punctuationEnabled: punct,
                            polishEnabled: polish
                        ))
                    }
                }
            }
        }

        var visited = Set<ModelState>()
        var queue = initial
        var cursor = 0
        var terminalCount = 0

        for state in initial {
            visited.insert(state)
        }

        while cursor < queue.count {
            let state = queue[cursor]
            cursor += 1

            if let violation = state.checkInvariants() {
                return (visited.count, terminalCount, violation)
            }

            if state.phase.isTerminal {
                var config = TextCleanupConfiguration.defaults
                config.enabled = state.cleanupEnabled
                config.punctuation = state.punctuationEnabled
                config.removeFillers = true
                let sample = "um please visit https://example.org/path"
                let result = TextCleanupEngine().clean(sample, configuration: config)
                #expect(result.text.contains("https://example.org/path"))
                #expect(result.stats.fillerRemovals == (state.cleanupEnabled ? 1 : 0))
                if !state.cleanupEnabled { #expect(result.text == sample) }
                terminalCount += 1
                continue
            }

            let next = state.nextStates(fault: fault)
            if next.isEmpty {
                return (visited.count, terminalCount, "Deadlock")
            }
            for candidate in next {
                if visited.insert(candidate).inserted {
                    queue.append(candidate)
                }
            }
        }

        return (visited.count, terminalCount, nil)
    }

    @Test("Exhaustive BFS verifies all 8 safety invariants, deadlock-freedom, and termination reachability")
    func verifiesAllInvariants() {
        let result = Self.runBFS(fault: .none)
        #expect(result.violation == nil, "Unexpected invariant violation: \(result.violation ?? "")")
        #expect(result.visited > 100)
        #expect(result.terminalCount == 64)
    }

    @Test("Fault injection: blocking proper nouns on .date spans violates DateSpanSelectiveExclusion")
    func faultDateSpanBlocksProperNoun() {
        let result = Self.runBFS(fault: .blockProperNounOnDateSpan)
        #expect(result.violation == "DateSpanSelectiveExclusion")
    }

    @Test("Fault injection: skipping repair invalidation after deletion violates NoCrossBoundaryOrLongPauseRepair")
    func faultSkipRepairInvalidation() {
        let result = Self.runBFS(fault: .skipRepairInvalidationOnDelete)
        #expect(result.violation == "NoCrossBoundaryOrLongPauseRepair")
    }

    @Test("Fault injection: omitting span offset shift after deletion violates SpanOffsetAlignment")
    func faultSkipSpanOffsetShift() {
        let result = Self.runBFS(fault: .skipSpanShiftOnDelete)
        #expect(result.violation == "SpanOffsetAlignment")
    }

    @Test("Fault injection: ASRFormatPolish mutating link/phone/dict violates ProtectedSpanImmutability")
    func faultASRFormatMutatesProtectedSpan() {
        let result = Self.runBFS(fault: .asrFormatMutatesProtectedSpan)
        #expect(result.violation == "ProtectedSpanImmutability")
    }

    @Test("Fault injection: ASRFormatPolish ignoring config gate violates ConfigGateIsolation")
    func faultASRFormatIgnoresConfigGate() {
        let result = Self.runBFS(fault: .asrFormatIgnoresConfigGate)
        #expect(result.violation == "ConfigGateIsolation")
    }
}
