import Foundation
import Testing
@testable import KalamTextEngine

/// Exhaustive BFS state-space verifier mirroring `app/docs/specs/ScreenVocabulary.tla`.
/// Verifies all safety invariants, deadlock-freedom / non-blocking finalization,
/// and termination reachability with zero external dependencies (no Java/TLC required).
@Suite("ScreenVocabularyModelTests")
struct ScreenVocabularyModelTests {
    private enum SessionPhase: Hashable {
        case idle
        case recording
        case finalizing
        case committed
        case aborted

        var isActive: Bool {
            self == .recording || self == .finalizing
        }

        var isResting: Bool {
            self == .idle || self == .committed || self == .aborted
        }
    }

    private enum SecureKind: Hashable, CaseIterable {
        case none
        case globalSecureInput
        case secureFocusedField
    }

    private enum WorkerState: Hashable {
        case idle
        case reading
        case done
        case timedOut
        case cancelled
    }

    private enum SpecState: Hashable {
        case none
        case withoutVocab
    }

    private enum FaultMode {
        case none
        case dropGenerationCheckOnWorkerDeliver
        case skipSecureFieldCheckBeforeRead
        case reuseSpeculativeWithoutVocabWhenVocabReady
        case retainStoredVocabOnAbortOrCommit
    }

    private struct ModelState: Hashable {
        let maxGen: Int

        var activeGen: Int = 0
        var sessionPhase: SessionPhase = .idle
        var secureAtPress: SecureKind = .none

        var workerState: WorkerState = .idle
        var workerGen: Int = 0
        var workerPressWasSecure: Bool = false
        var workerReadWindow: Bool = false
        var workerTermsPresent: Bool = false

        var staleWorkerGen: Int = 0
        var staleWorkerWasSecure: Bool = false

        var storedVocabGen: Int = 0
        var storedTermsPresent: Bool = false

        var specPreprocessed: SpecState = .none
        var usedSpecPreprocess: Bool = false

        var committedVocabGen: Int = 0
        var committedAppliedVocab: Bool = false
        var committedFromSecure: Bool = false
    }

    private static func checkInvariants(_ s: ModelState) -> [String] {
        var violations: [String] = []

        // 1. TypeOK
        if !(0...s.maxGen).contains(s.activeGen)
            || !(0...s.maxGen).contains(s.workerGen)
            || !(0...s.maxGen).contains(s.staleWorkerGen)
            || !(0...s.maxGen).contains(s.storedVocabGen)
            || !(0...s.maxGen).contains(s.committedVocabGen) {
            violations.append("TypeOK violated: generation out of bounds in \(s)")
        }

        // 2. NoCrossSessionLeakage
        if s.storedVocabGen != 0 {
            if s.storedVocabGen != s.activeGen || !s.sessionPhase.isActive {
                violations.append("NoCrossSessionLeakage violated (stored): storedVocabGen=\(s.storedVocabGen), activeGen=\(s.activeGen), phase=\(s.sessionPhase)")
            }
        }
        if s.sessionPhase == .committed && s.committedVocabGen != 0 && s.committedVocabGen != s.activeGen {
            violations.append("NoCrossSessionLeakage violated (committed): committedVocabGen=\(s.committedVocabGen), activeGen=\(s.activeGen)")
        }

        // 3. NoSecureFieldRead
        if s.workerPressWasSecure && (s.workerReadWindow || s.workerTermsPresent) {
            violations.append("NoSecureFieldRead violated (worker): readWindow=\(s.workerReadWindow), termsPresent=\(s.workerTermsPresent)")
        }
        if s.committedFromSecure {
            violations.append("NoSecureFieldRead violated (commit): committed from secure press")
        }

        // 4. NoPostSessionRetention
        if s.sessionPhase.isResting && (s.storedVocabGen != 0 || s.storedTermsPresent) {
            violations.append("NoPostSessionRetention violated: phase=\(s.sessionPhase), storedVocabGen=\(s.storedVocabGen), storedTermsPresent=\(s.storedTermsPresent)")
        }

        // 5. NoStaleSpeculativeCommit
        if s.sessionPhase == .committed && s.committedVocabGen == s.activeGen && s.activeGen > 0 {
            if s.usedSpecPreprocess || !s.committedAppliedVocab {
                violations.append("NoStaleSpeculativeCommit violated: usedSpecPreprocess=\(s.usedSpecPreprocess), committedAppliedVocab=\(s.committedAppliedVocab)")
            }
        }

        return violations
    }

    private static func nextStates(from s: ModelState, fault: FaultMode) -> [ModelState] {
        var out: [ModelState] = []

        // 1. PressStart
        if s.activeGen < s.maxGen {
            let nextGen = s.activeGen + 1
            let keepStale = s.workerState == .reading
            for sec in SecureKind.allCases {
                var n = s
                n.activeGen = nextGen
                n.sessionPhase = .recording
                n.secureAtPress = sec
                n.workerGen = nextGen
                n.workerPressWasSecure = (sec != .none)
                n.workerReadWindow = false
                n.workerTermsPresent = false
                if sec == .none || fault == .skipSecureFieldCheckBeforeRead {
                    n.workerState = .reading
                } else {
                    n.workerState = .cancelled
                }
                if keepStale {
                    n.staleWorkerGen = s.workerGen
                    n.staleWorkerWasSecure = s.workerPressWasSecure
                }
                n.storedVocabGen = 0
                n.storedTermsPresent = false
                n.specPreprocessed = .none
                n.usedSpecPreprocess = false
                n.committedVocabGen = 0
                n.committedAppliedVocab = false
                n.committedFromSecure = false
                out.append(n)
            }
        }

        // 2. WorkerComplete
        if s.workerState == .reading && (!s.workerPressWasSecure || fault == .skipSecureFieldCheckBeforeRead) {
            for hasTerms in [false, true] {
                var n = s
                n.workerState = .done
                n.workerReadWindow = true
                n.workerTermsPresent = hasTerms
                if hasTerms && n.workerGen == n.activeGen && n.sessionPhase == .recording {
                    n.storedVocabGen = n.workerGen
                    n.storedTermsPresent = true
                }
                out.append(n)
            }
        }

        // 3. WorkerTimeout
        if s.workerState == .reading {
            var n = s
            n.workerState = .timedOut
            n.workerReadWindow = false
            n.workerTermsPresent = false
            out.append(n)
        }

        // 4. LateStaleWorkerComplete
        if s.staleWorkerGen != 0 {
            var n = s
            let finishingGen = s.staleWorkerGen
            n.staleWorkerGen = 0
            n.staleWorkerWasSecure = false
            if fault == .dropGenerationCheckOnWorkerDeliver {
                n.storedVocabGen = finishingGen
                n.storedTermsPresent = true
            }
            out.append(n)
        }

        // 5. SpeculativePreprocess
        if s.sessionPhase == .recording && s.specPreprocessed == .none {
            var n = s
            n.specPreprocessed = .withoutVocab
            out.append(n)
        }

        // 6. KeyUpBeginFinalize (non-blocking cancel)
        if s.sessionPhase == .recording {
            if s.workerState == .reading {
                var cleanCancel = s
                cleanCancel.sessionPhase = .finalizing
                cleanCancel.workerState = .cancelled
                cleanCancel.workerReadWindow = false
                cleanCancel.workerTermsPresent = false
                out.append(cleanCancel)

                var unwindingCancel = cleanCancel
                unwindingCancel.staleWorkerGen = s.workerGen
                unwindingCancel.staleWorkerWasSecure = s.workerPressWasSecure
                out.append(unwindingCancel)
            } else {
                var n = s
                n.sessionPhase = .finalizing
                out.append(n)
            }
        }

        // 7. CommitFinalization
        if s.sessionPhase == .finalizing {
            let term = ScreenVocabularyTerm(text: "BuildTool", kind: .identifier,
                                            splitWords: ["build", "tool"], isUncommonSingleWord: false)
            let snapshot = ScreenVocabularySnapshot(generation: UInt64(s.storedVocabGen),
                                                     terms: s.storedTermsPresent ? [term] : [])
            let hasValidVocab = snapshot.matching(generation: UInt64(s.activeGen)) != nil
            #expect(hasValidVocab == (s.storedTermsPresent && s.storedVocabGen == s.activeGen))
            #expect(snapshot.matching(generation: UInt64(s.activeGen + 1)) == nil)
            var n = s
            n.sessionPhase = .committed
            if fault != .retainStoredVocabOnAbortOrCommit {
                n.storedVocabGen = 0
                n.storedTermsPresent = false
            }
            if hasValidVocab {
                if fault == .reuseSpeculativeWithoutVocabWhenVocabReady && s.specPreprocessed == .withoutVocab {
                    n.usedSpecPreprocess = true
                    n.committedVocabGen = n.activeGen
                    n.committedAppliedVocab = false
                    n.committedFromSecure = (s.secureAtPress != .none)
                } else {
                    n.usedSpecPreprocess = false
                    n.committedVocabGen = n.activeGen
                    n.committedAppliedVocab = true
                    n.committedFromSecure = (s.secureAtPress != .none)
                }
            } else {
                n.usedSpecPreprocess = (s.specPreprocessed == .withoutVocab)
                n.committedVocabGen = 0
                n.committedAppliedVocab = false
                n.committedFromSecure = false
            }
            out.append(n)
        }

        // 8. AbortSession (Escape, screen lock, screens sleep, session resign, terminate)
        if s.sessionPhase.isActive {
            var base = s
            base.sessionPhase = .aborted
            if fault != .retainStoredVocabOnAbortOrCommit {
                base.storedVocabGen = 0
                base.storedTermsPresent = false
            }
            if s.workerState == .reading {
                base.workerState = .cancelled
                base.workerReadWindow = false
                base.workerTermsPresent = false
                out.append(base)

                var unwinding = base
                unwinding.staleWorkerGen = s.workerGen
                unwinding.staleWorkerWasSecure = s.workerPressWasSecure
                out.append(unwinding)
            } else {
                out.append(base)
            }
        }

        // 9. ReturnToIdle
        if s.sessionPhase == .committed || s.sessionPhase == .aborted {
            var n = s
            n.sessionPhase = .idle
            out.append(n)
        }

        return out
    }

    private struct BFSResult {
        let visitedCount: Int
        let maxDepth: Int
        let violations: [String]
        let deadlockedActiveStates: Int
    }

    private static func explore(maxGen: Int, fault: FaultMode = .none) -> BFSResult {
        let initial = ModelState(maxGen: maxGen)
        var visited: Set<ModelState> = [initial]
        var queue: [(ModelState, Int)] = [(initial, 0)]
        var head = 0
        var maxDepth = 0
        var adjacency: [ModelState: [ModelState]] = [:]

        while head < queue.count {
            let (state, depth) = queue[head]
            head += 1
            if depth > maxDepth { maxDepth = depth }

            let found = checkInvariants(state)
            if !found.isEmpty {
                return BFSResult(
                    visitedCount: visited.count,
                    maxDepth: maxDepth,
                    violations: found,
                    deadlockedActiveStates: 0
                )
            }

            let successors = nextStates(from: state, fault: fault)
            adjacency[state] = successors
            for succ in successors {
                if visited.insert(succ).inserted {
                    queue.append((succ, depth + 1))
                }
            }
        }

        // Reverse BFS from resting states to verify EventualSessionResolution
        // (every active state can reach idle/committed/aborted even with slow/wedged AX).
        var reverseAdj: [ModelState: [ModelState]] = [:]
        for (src, dsts) in adjacency {
            for dst in dsts {
                reverseAdj[dst, default: []].append(src)
            }
        }
        var canReachRest: Set<ModelState> = []
        var revQueue: [ModelState] = []
        for state in visited where state.sessionPhase.isResting {
            canReachRest.insert(state)
            revQueue.append(state)
        }
        var rHead = 0
        while rHead < revQueue.count {
            let dst = revQueue[rHead]
            rHead += 1
            for src in reverseAdj[dst, default: []] {
                if canReachRest.insert(src).inserted {
                    revQueue.append(src)
                }
            }
        }

        let deadlocked = visited.filter { $0.sessionPhase.isActive && !canReachRest.contains($0) }.count
        return BFSResult(
            visitedCount: visited.count,
            maxDepth: maxDepth,
            violations: [],
            deadlockedActiveStates: deadlocked
        )
    }

    @Test("Exhaustive BFS satisfies all safety invariants and liveness for MaxGen=3")
    func exhaustiveBFSAllInvariantsHold() {
        let result = Self.explore(maxGen: 3, fault: .none)
        #expect(result.violations.isEmpty, "Unexpected invariant violations: \(result.violations)")
        #expect(result.deadlockedActiveStates == 0, "Found active states unable to reach resting phase")
        #expect(result.visitedCount > 50, "State space unexpectedly tiny: \(result.visitedCount)")
    }

    @Test("Fault injection: dropping generation check violates NoCrossSessionLeakage")
    func faultDropGenerationCheckIsCaught() {
        let result = Self.explore(maxGen: 2, fault: .dropGenerationCheckOnWorkerDeliver)
        #expect(result.violations.contains { $0.contains("NoCrossSessionLeakage") }, "got: \(result.violations)")
    }

    @Test("Fault injection: skipping secure field check violates NoSecureFieldRead")
    func faultSkipSecureFieldCheckIsCaught() {
        let result = Self.explore(maxGen: 2, fault: .skipSecureFieldCheckBeforeRead)
        #expect(result.violations.contains { $0.contains("NoSecureFieldRead") }, "got: \(result.violations)")
    }

    @Test("Fault injection: reusing speculative output without vocab violates NoStaleSpeculativeCommit")
    func faultReuseSpeculativeWithoutVocabIsCaught() {
        let result = Self.explore(maxGen: 2, fault: .reuseSpeculativeWithoutVocabWhenVocabReady)
        #expect(result.violations.contains { $0.contains("NoStaleSpeculativeCommit") }, "got: \(result.violations)")
    }

    @Test("Fault injection: retaining stored vocab after commit/abort violates NoPostSessionRetention")
    func faultRetainStoredVocabIsCaught() {
        let result = Self.explore(maxGen: 2, fault: .retainStoredVocabOnAbortOrCommit)
        #expect(result.violations.contains { $0.contains("NoPostSessionRetention") }, "got: \(result.violations)")
    }
}
