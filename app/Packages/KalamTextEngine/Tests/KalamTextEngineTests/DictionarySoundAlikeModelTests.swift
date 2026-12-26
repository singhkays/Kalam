import Foundation
import Testing
@testable import KalamTextEngine

/// Exhaustive BFS state-space verifier mirroring `app/docs/specs/DictionarySoundAlike.tla`.
/// Verifies all 9 safety invariants, deadlock-freedom, termination reachability,
/// and 6 fault-injection pins with zero external dependencies (no Java/TLC required).
@Suite("DictionarySoundAlikeModelTests")
struct DictionarySoundAlikeModelTests {
    enum Phase: Hashable {
        case initial
        case exactPass
        case protectScan
        case fuzzyPass
        case done
    }

    enum TokenKind: Hashable, CaseIterable {
        case lowerProse
        case midCapName
        case protected
    }

    enum SepKind: Hashable, CaseIterable {
        case space
        case `break`
    }

    enum MatchStatus: Hashable, CaseIterable {
        case none
        case unique
        case ambiguous
    }

    enum EmitSource: Hashable {
        case verbatim
        case exact
        case split4
        case split3
        case split2
        case singleTier1
        case singleTier2

        var isFuzzy: Bool {
            switch self {
            case .split4, .split3, .split2, .singleTier1, .singleTier2:
                return true
            case .verbatim, .exact:
                return false
            }
        }

        var isSingle: Bool {
            self == .singleTier1 || self == .singleTier2
        }
    }

    struct Token: Hashable {
        let kind: TokenKind
        let sepBefore: SepKind
        let sentenceStart: Bool
        let knownEntity: Bool
        let exactMatch: Bool
        var split4Match: MatchStatus = .none
        var split3Match: MatchStatus = .none
        var split2Match: MatchStatus = .none
        var singleTier1Match: MatchStatus = .none
        var singleTier2Match: MatchStatus = .none
    }

    struct EmittedSpan: Hashable {
        let start: Int
        let end: Int
        let source: EmitSource
    }

    enum FaultMode {
        case none
        case allowFuzzyOnLockedExact
        case allowFuzzyOnProtectedToken
        case allowSingleWordOnLowercaseOrSentenceStart
        case allowTier2OnKnownEntity
        case allowAmbiguousRewrite
        case preferSplit2OverSplit3
    }

    struct ModelState: Hashable {
        let maxTokens: Int
        var phase: Phase = .initial
        var tokens: [Token] = []
        var locked: Set<Int> = []
        var protectedMask: Set<Int> = []
        var cursor: Int = 0
        var emitted: [EmittedSpan] = []
        var rewrittenCount: [Int] = []

        func eligibleSplit4(_ i: Int) -> Bool {
            guard i + 3 < tokens.count else { return false }
            guard !protectedMask.contains(i),
                  !protectedMask.contains(i + 1),
                  !protectedMask.contains(i + 2),
                  !protectedMask.contains(i + 3) else { return false }
            return tokens[i + 1].sepBefore == .space
                && tokens[i + 2].sepBefore == .space
                && tokens[i + 3].sepBefore == .space
        }

        func eligibleSplit3(_ i: Int) -> Bool {
            guard i + 2 < tokens.count else { return false }
            guard !protectedMask.contains(i),
                  !protectedMask.contains(i + 1),
                  !protectedMask.contains(i + 2) else { return false }
            return tokens[i + 1].sepBefore == .space && tokens[i + 2].sepBefore == .space
        }

        func eligibleSplit2(_ i: Int) -> Bool {
            guard i + 1 < tokens.count else { return false }
            guard !protectedMask.contains(i), !protectedMask.contains(i + 1) else { return false }
            return tokens[i + 1].sepBefore == .space
        }

        func eligibleSingleTier1(_ i: Int) -> Bool {
            guard i < tokens.count else { return false }
            guard !protectedMask.contains(i) else { return false }
            return tokens[i].kind == .midCapName
        }

        func eligibleSingleTier2(_ i: Int) -> Bool {
            guard i < tokens.count else { return false }
            guard !protectedMask.contains(i) else { return false }
            return tokens[i].kind == .midCapName && !tokens[i].sentenceStart && !tokens[i].knownEntity
        }

        mutating func incrementRewritten(_ lo: Int, _ hi: Int) {
            for k in lo...hi {
                rewrittenCount[k] += 1
            }
        }

        func nextStates(fault: FaultMode) -> [ModelState] {
            switch phase {
            case .initial:
                var out: [ModelState] = []
                if tokens.count < maxTokens {
                    let seps: [SepKind] = tokens.isEmpty ? [.break] : [.space, .break]
                    for kind in TokenKind.allCases {
                        for sep in seps {
                            let sentStarts: [Bool]
                            if tokens.isEmpty {
                                sentStarts = [true]
                            } else if sep == .space {
                                sentStarts = [false]
                            } else {
                                sentStarts = [false, true]
                            }
                            for sentStart in sentStarts {
                                let knownOpts: [Bool] = (kind == .midCapName && !sentStart) ? [false, true] : [false]
                                for knownEnt in knownOpts {
                                    for exactM in [false, true] {
                                        var next = self
                                        next.tokens.append(Token(
                                            kind: kind,
                                            sepBefore: sep,
                                            sentenceStart: sentStart,
                                            knownEntity: knownEnt,
                                            exactMatch: exactM
                                        ))
                                        next.rewrittenCount.append(0)
                                        out.append(next)
                                    }
                                }
                            }
                        }
                    }
                }
                if !tokens.isEmpty {
                    var next = self
                    next.phase = .exactPass
                    out.append(next)
                }
                return out

            case .exactPass:
                var next = self
                var lockedSet = Set<Int>()
                var counts = Array(repeating: 0, count: tokens.count)
                for i in tokens.indices where tokens[i].exactMatch {
                    lockedSet.insert(i)
                    counts[i] = 1
                }
                next.locked = lockedSet
                next.rewrittenCount = counts
                next.phase = .protectScan
                return [next]

            case .protectScan:
                var next = self
                var mask = locked
                for i in tokens.indices where tokens[i].kind == .protected {
                    mask.insert(i)
                }
                next.protectedMask = mask
                next.cursor = 0
                next.phase = .fuzzyPass
                return [next]

            case .fuzzyPass:
                guard cursor < tokens.count else {
                    var next = self
                    next.phase = .done
                    return [next]
                }

                let i = cursor
                let s4Options: [MatchStatus] = eligibleSplit4(i) ? MatchStatus.allCases : [.none]
                let s3Options: [MatchStatus] = eligibleSplit3(i) ? MatchStatus.allCases : [.none]
                let s2Options: [MatchStatus] = eligibleSplit2(i) ? MatchStatus.allCases : [.none]
                let t1EligibleForStep = eligibleSingleTier1(i)
                    || fault == .allowSingleWordOnLowercaseOrSentenceStart
                let t2EligibleForStep = eligibleSingleTier2(i)
                    || fault == .allowSingleWordOnLowercaseOrSentenceStart
                    || fault == .allowTier2OnKnownEntity
                    || (fault == .allowFuzzyOnLockedExact && locked.contains(i))
                    || (fault == .allowFuzzyOnProtectedToken && tokens[i].kind == .protected)

                var out: [ModelState] = []
                for s4 in s4Options {
                    for s3 in s3Options {
                        for s2 in s2Options {
                            let hasSplit = (s4 != .none || s3 != .none || s2 != .none)
                            let singlePairs: [(MatchStatus, MatchStatus)]
                            if hasSplit {
                                var pairs: [(MatchStatus, MatchStatus)] = [(.none, .none)]
                                if t1EligibleForStep { pairs.append((.unique, .none)) }
                                if t2EligibleForStep { pairs.append((.none, .unique)) }
                                singlePairs = pairs
                            } else {
                                var pairs: [(MatchStatus, MatchStatus)] = []
                                let t1Opts: [MatchStatus] = t1EligibleForStep ? MatchStatus.allCases : [.none]
                                let t2Opts: [MatchStatus] = t2EligibleForStep ? MatchStatus.allCases : [.none]
                                for t1 in t1Opts {
                                    for t2 in t2Opts {
                                        if t1 != .none && t2 == .ambiguous { continue }
                                        pairs.append((t1, t2))
                                    }
                                }
                                singlePairs = pairs
                            }

                            for (t1, t2) in singlePairs {
                                var next = self
                                next.tokens[i].split4Match = s4
                                next.tokens[i].split3Match = s3
                                next.tokens[i].split2Match = s2
                                next.tokens[i].singleTier1Match = t1
                                next.tokens[i].singleTier2Match = t2
                                next.applyFuzzyStep(at: i, fault: fault)
                                out.append(next)
                            }
                        }
                    }
                }
                return out

            case .done:
                return []
            }
        }

        mutating func applyFuzzyStep(at i: Int, fault: FaultMode) {
            let s4 = tokens[i].split4Match
            let s3 = tokens[i].split3Match
            let s2 = tokens[i].split2Match
            let t1 = tokens[i].singleTier1Match
            let t2 = tokens[i].singleTier2Match

            let treatLockedAsProtected = (fault != .allowFuzzyOnLockedExact)
            let treatKindAsProtected = (fault != .allowFuzzyOnProtectedToken)
            let isMasked = (treatLockedAsProtected && locked.contains(i))
                || (treatKindAsProtected && tokens[i].kind == .protected)

            if isMasked {
                emitted.append(EmittedSpan(
                    start: i,
                    end: i,
                    source: locked.contains(i) ? .exact : .verbatim
                ))
                cursor = i + 1
                return
            }

            let e4 = eligibleSplit4(i)
            let e3 = eligibleSplit3(i)
            let e2 = eligibleSplit2(i)
            let e1t1 = (fault == .allowSingleWordOnLowercaseOrSentenceStart)
                ? !protectedMask.contains(i)
                : eligibleSingleTier1(i)
            let e1t2: Bool = {
                if fault == .allowSingleWordOnLowercaseOrSentenceStart {
                    return !protectedMask.contains(i)
                }
                if fault == .allowTier2OnKnownEntity {
                    return !protectedMask.contains(i) && tokens[i].kind == .midCapName && !tokens[i].sentenceStart
                }
                return eligibleSingleTier2(i)
            }()

            if fault == .allowFuzzyOnLockedExact && locked.contains(i) && t2 == .unique {
                emitted.append(EmittedSpan(start: i, end: i, source: .singleTier2))
                incrementRewritten(i, i)
                cursor = i + 1
                return
            }

            if fault == .allowFuzzyOnProtectedToken && tokens[i].kind == .protected && t2 == .unique {
                emitted.append(EmittedSpan(start: i, end: i, source: .singleTier2))
                incrementRewritten(i, i)
                cursor = i + 1
                return
            }

            if fault == .preferSplit2OverSplit3 && e2 && s2 == .unique {
                emitted.append(EmittedSpan(start: i, end: i + 1, source: .split2))
                incrementRewritten(i, i + 1)
                cursor = i + 2
                return
            }

            if e4 && s4 == .unique {
                emitted.append(EmittedSpan(start: i, end: i + 3, source: .split4))
                incrementRewritten(i, i + 3)
                cursor = i + 4
            } else if e4 && s4 == .ambiguous {
                if fault == .allowAmbiguousRewrite {
                    emitted.append(EmittedSpan(start: i, end: i + 3, source: .split4))
                    incrementRewritten(i, i + 3)
                    cursor = i + 4
                } else {
                    emitted.append(EmittedSpan(start: i, end: i, source: .verbatim))
                    cursor = i + 1
                }
            } else if e3 && s3 == .unique {
                emitted.append(EmittedSpan(start: i, end: i + 2, source: .split3))
                incrementRewritten(i, i + 2)
                cursor = i + 3
            } else if e3 && s3 == .ambiguous {
                if fault == .allowAmbiguousRewrite {
                    emitted.append(EmittedSpan(start: i, end: i + 2, source: .split3))
                    incrementRewritten(i, i + 2)
                    cursor = i + 3
                } else {
                    emitted.append(EmittedSpan(start: i, end: i, source: .verbatim))
                    cursor = i + 1
                }
            } else if e2 && s2 == .unique {
                emitted.append(EmittedSpan(start: i, end: i + 1, source: .split2))
                incrementRewritten(i, i + 1)
                cursor = i + 2
            } else if e2 && s2 == .ambiguous {
                if fault == .allowAmbiguousRewrite {
                    emitted.append(EmittedSpan(start: i, end: i + 1, source: .split2))
                    incrementRewritten(i, i + 1)
                    cursor = i + 2
                } else {
                    emitted.append(EmittedSpan(start: i, end: i, source: .verbatim))
                    cursor = i + 1
                }
            } else if e1t1 && t1 == .unique {
                emitted.append(EmittedSpan(start: i, end: i, source: .singleTier1))
                incrementRewritten(i, i)
                cursor = i + 1
            } else if e1t1 && t1 == .ambiguous {
                if fault == .allowAmbiguousRewrite {
                    emitted.append(EmittedSpan(start: i, end: i, source: .singleTier1))
                    incrementRewritten(i, i)
                    cursor = i + 1
                } else {
                    emitted.append(EmittedSpan(start: i, end: i, source: .verbatim))
                    cursor = i + 1
                }
            } else if e1t2 && t2 == .unique {
                emitted.append(EmittedSpan(start: i, end: i, source: .singleTier2))
                incrementRewritten(i, i)
                cursor = i + 1
            } else if e1t2 && t2 == .ambiguous && fault == .allowAmbiguousRewrite {
                emitted.append(EmittedSpan(start: i, end: i, source: .singleTier2))
                incrementRewritten(i, i)
                cursor = i + 1
            } else {
                emitted.append(EmittedSpan(start: i, end: i, source: .verbatim))
                cursor = i + 1
            }
        }

        func invariantViolation() -> String? {
            // 1. TypeOK
            if tokens.count > maxTokens { return "TypeOK" }
            if rewrittenCount.count != tokens.count { return "TypeOK" }
            if cursor < 0 || cursor > tokens.count { return "TypeOK" }
            for idx in locked where idx < 0 || idx >= tokens.count { return "TypeOK" }
            for idx in protectedMask where idx < 0 || idx >= tokens.count { return "TypeOK" }
            for c in rewrittenCount where c < 0 || c > 2 { return "TypeOK" }
            for span in emitted {
                if span.start < 0 || span.end >= tokens.count || span.start > span.end {
                    return "TypeOK"
                }
            }

            // 2. ProtectedImmunity
            for span in emitted where span.source.isFuzzy {
                for idx in span.start...span.end {
                    if tokens[idx].kind == .protected || locked.contains(idx) {
                        return "ProtectedImmunity"
                    }
                }
            }

            // 3. NoDoubleRewrite
            for c in rewrittenCount where c > 1 {
                return "NoDoubleRewrite"
            }

            // 4. LowercaseProseImmunity
            for span in emitted where span.source.isSingle {
                if tokens[span.start].kind == .lowerProse {
                    return "LowercaseProseImmunity"
                }
            }

            // 5. SentenceStartGuard (Tier 2 only; Tier 1 exact diacritic allowed at sentence start)
            for span in emitted where span.source == .singleTier2 {
                if tokens[span.start].sentenceStart {
                    return "SentenceStartGuard"
                }
            }

            // 6. KnownEntityImmunity (Tier 2 only)
            for span in emitted where span.source == .singleTier2 {
                if tokens[span.start].knownEntity {
                    return "KnownEntityImmunity"
                }
            }

            // 7. AmbiguityFailClosed
            for span in emitted {
                let i = span.start
                let t = tokens[i]
                switch span.source {
                case .split4:
                    if t.split4Match == .ambiguous { return "AmbiguityFailClosed" }
                case .split3:
                    if t.split3Match == .ambiguous { return "AmbiguityFailClosed" }
                    if eligibleSplit4(i) && t.split4Match == .ambiguous { return "AmbiguityFailClosed" }
                case .split2:
                    if t.split2Match == .ambiguous { return "AmbiguityFailClosed" }
                    if eligibleSplit4(i) && t.split4Match == .ambiguous { return "AmbiguityFailClosed" }
                    if eligibleSplit3(i) && t.split3Match == .ambiguous { return "AmbiguityFailClosed" }
                case .singleTier1:
                    if t.singleTier1Match == .ambiguous { return "AmbiguityFailClosed" }
                    if eligibleSplit4(i) && t.split4Match == .ambiguous { return "AmbiguityFailClosed" }
                    if eligibleSplit3(i) && t.split3Match == .ambiguous { return "AmbiguityFailClosed" }
                    if eligibleSplit2(i) && t.split2Match == .ambiguous { return "AmbiguityFailClosed" }
                case .singleTier2:
                    if t.singleTier2Match == .ambiguous { return "AmbiguityFailClosed" }
                    if eligibleSplit4(i) && t.split4Match == .ambiguous { return "AmbiguityFailClosed" }
                    if eligibleSplit3(i) && t.split3Match == .ambiguous { return "AmbiguityFailClosed" }
                    if eligibleSplit2(i) && t.split2Match == .ambiguous { return "AmbiguityFailClosed" }
                    if eligibleSingleTier1(i) && t.singleTier1Match == .ambiguous { return "AmbiguityFailClosed" }
                case .verbatim, .exact:
                    break
                }
            }

            // 8. DisjointOrderedCoverage
            if emitted.count >= 2 {
                for k in 1..<emitted.count {
                    if emitted[k - 1].end + 1 != emitted[k].start {
                        return "DisjointOrderedCoverage"
                    }
                }
            }
            if phase == .fuzzyPass || phase == .done {
                if emitted.isEmpty {
                    if cursor != 0 { return "DisjointOrderedCoverage" }
                } else {
                    if emitted.first!.start != 0 || emitted.last!.end != cursor - 1 {
                        return "DisjointOrderedCoverage"
                    }
                }
            }
            if phase == .done {
                if emitted.isEmpty || emitted.last!.end != tokens.count - 1 {
                    return "DisjointOrderedCoverage"
                }
            }

            // 9. LongestSplitPriority
            for span in emitted {
                let i = span.start
                let t = tokens[i]
                if span.source == .split3 || span.source == .split2 || span.source.isSingle || span.source == .verbatim {
                    if eligibleSplit4(i) && t.split4Match == .unique {
                        return "LongestSplitPriority"
                    }
                }
                if span.source == .split2 || span.source.isSingle || span.source == .verbatim {
                    if eligibleSplit3(i) && t.split3Match == .unique
                        && !(eligibleSplit4(i) && t.split4Match == .ambiguous) {
                        return "LongestSplitPriority"
                    }
                }
                if span.source.isSingle || span.source == .verbatim {
                    if eligibleSplit2(i) && t.split2Match == .unique
                        && !(eligibleSplit4(i) && t.split4Match == .ambiguous)
                        && !(eligibleSplit3(i) && t.split3Match == .ambiguous) {
                        return "LongestSplitPriority"
                    }
                }
            }

            return nil
        }
    }

    struct ExplorationResult {
        let visitedCount: Int
        let violation: String?
        let deadlockFound: Bool
        let allCanTerminate: Bool
    }

    private func explore(maxTokens: Int, fault: FaultMode = .none) -> ExplorationResult {
        let initial = ModelState(maxTokens: maxTokens)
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

            if current.phase == .done {
                terminals.append(current)
                continue
            }

            let nexts = current.nextStates(fault: fault)
            if nexts.isEmpty {
                deadlockFound = true
            }
            for next in nexts {
                reverseEdges[next, default: []].append(current)
                if visited.insert(next).inserted {
                    queue.append(next)
                }
            }
        }

        // Reverse BFS confirms every reachable state can reach `done`.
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

    @Test("Exhaustive BFS verifies all 9 safety invariants, deadlock-freedom, and termination reachability")
    func exhaustiveBFSModelCheck() {
        let result = explore(maxTokens: 3)
        #expect(result.visitedCount > 5_000, "Expected substantive state space, got \(result.visitedCount)")
        #expect(result.violation == nil, "Invariant violated: \(result.violation ?? "")")
        #expect(!result.deadlockFound, "Unexpected deadlock found")
        #expect(result.allCanTerminate, "Found state unable to reach terminal phase")
    }

    @Test("Fault injection: fuzzy rewrite on Phase 1 locked exact span violates NoDoubleRewrite or ProtectedImmunity")
    func faultFuzzyOnLockedExact() {
        let result = explore(maxTokens: 2, fault: .allowFuzzyOnLockedExact)
        #expect(result.violation == "ProtectedImmunity" || result.violation == "NoDoubleRewrite")
    }

    @Test("Fault injection: fuzzy rewrite on protected token violates ProtectedImmunity")
    func faultFuzzyOnProtectedToken() {
        let result = explore(maxTokens: 2, fault: .allowFuzzyOnProtectedToken)
        #expect(result.violation == "ProtectedImmunity")
    }

    @Test("Fault injection: single-word rewrite ignoring lowercase/sentence-start guard violates invariant")
    func faultSingleWordOnLowercaseOrSentenceStart() {
        let result = explore(maxTokens: 2, fault: .allowSingleWordOnLowercaseOrSentenceStart)
        #expect(result.violation == "LowercaseProseImmunity" || result.violation == "SentenceStartGuard")
    }

    @Test("Fault injection: Tier 2 fuzzy rewrite on known entity violates KnownEntityImmunity")
    func faultTier2OnKnownEntity() {
        let result = explore(maxTokens: 2, fault: .allowTier2OnKnownEntity)
        #expect(result.violation == "KnownEntityImmunity")
    }

    @Test("Fault injection: rewriting ambiguous candidate violates AmbiguityFailClosed")
    func faultAmbiguousRewrite() {
        let result = explore(maxTokens: 3, fault: .allowAmbiguousRewrite)
        #expect(result.violation == "AmbiguityFailClosed")
    }

    @Test("Fault injection: preferring split2 over eligible unique split3 violates LongestSplitPriority")
    func faultPreferSplit2OverSplit3() {
        let result = explore(maxTokens: 3, fault: .preferSplit2OverSplit3)
        #expect(result.violation == "LongestSplitPriority")
    }

    @Test("SoundAlikeMatcher parity matches TLA+ transition decisions across key token configurations")
    func soundAlikeMatcherMatchesModel() {
        let index = SoundAlikeIndex.compile(entries: [
            DictionaryEntry(trigger: "geoff", replacement: "Geoff"),
            DictionaryEntry(trigger: "zofiee", replacement: "Žofie"),
            DictionaryEntry(trigger: "julie", replacement: "Julie"),
            DictionaryEntry(trigger: "foobar", replacement: "FooBar"),
            DictionaryEntry(trigger: "foobarbaz", replacement: "FooBarBaz"),
            DictionaryEntry(trigger: "fastapi", replacement: "FastAPI"),
            DictionaryEntry(trigger: "stacey", replacement: "Stacey"),
            DictionaryEntry(trigger: "stacie", replacement: "Stacie"),
        ])

        struct ParityCase {
            let text: String
            let lockedSubstring: String?
            let expectedText: String
            let expectedCount: Int
        }

        let cases: [ParityCase] = [
            // Lowercase prose untouched
            ParityCase(text: "jeff met stacy", lockedSubstring: nil, expectedText: "jeff met stacy", expectedCount: 0),
            // Sentence-start Tier 2 untouched
            ParityCase(text: "Jeff met hello", lockedSubstring: nil, expectedText: "Jeff met hello", expectedCount: 0),
            // Sentence-start Tier 1 exact diacritic match rewritten
            ParityCase(text: "Zofie met hello", lockedSubstring: nil, expectedText: "Žofie met hello", expectedCount: 1),
            // Known calendar entity immune to Tier 2
            ParityCase(text: "Ship in July", lockedSubstring: nil, expectedText: "Ship in July", expectedCount: 0),
            // Mid-sentence single word rewritten
            ParityCase(text: "Say Jeff today", lockedSubstring: nil, expectedText: "Say Geoff today", expectedCount: 1),
            // Locked exact span immune to Phase 2 rewrite
            ParityCase(text: "Say Jeff today", lockedSubstring: "Jeff", expectedText: "Say Jeff today", expectedCount: 0),
            // Protected token (path/identifier) immune to Phase 2 rewrite
            ParityCase(text: "Edit /Users/Jeff today", lockedSubstring: nil, expectedText: "Edit /Users/Jeff today", expectedCount: 0),
            // Ambiguous single-word fails closed
            ParityCase(text: "Say Stacy today", lockedSubstring: nil, expectedText: "Say Stacy today", expectedCount: 0),
            // Split-4 exact match fires
            ParityCase(text: "fast a p i", lockedSubstring: nil, expectedText: "FastAPI", expectedCount: 1),
            // Split-3 beats Split-2
            ParityCase(text: "foo bar baz", lockedSubstring: nil, expectedText: "FooBarBaz", expectedCount: 1),
            // Break boundary blocks Split-2
            ParityCase(text: "foo, bar", lockedSubstring: nil, expectedText: "foo, bar", expectedCount: 0),
            // Split-2 fires when space-separated and unlocked
            ParityCase(text: "foo bar", lockedSubstring: nil, expectedText: "FooBar", expectedCount: 1),
            // Locked token inside Split-2 blocks joining
            ParityCase(text: "foo bar", lockedSubstring: "bar", expectedText: "foo bar", expectedCount: 0),
        ]

        for c in cases {
            let locked = c.lockedSubstring.map { [(c.text as NSString).range(of: $0)] } ?? []
            let actual = SoundAlikeMatcher.apply(index: index, to: c.text, lockedRanges: locked)
            #expect(actual.text == c.expectedText, "Input '\(c.text)' expected '\(c.expectedText)' got '\(actual.text)'")
            #expect(actual.replacements == c.expectedCount, "Input '\(c.text)' expected count \(c.expectedCount) got \(actual.replacements)")
        }
    }
}
