import XCTest
import KalamTextEngine
@testable import Kalam_test

final class UltraGapRecoveryTests: XCTestCase {
    private enum Gap: CaseIterable { case none, prefix, suffix, interior, both }
    private enum Acoustic: CaseIterable { case reject, pause, continuous }
    private enum Outcome: CaseIterable { case latin, nonLatin, empty, error, cancel }
    private actor Counter {
        var calls = 0
        func next() -> Int { defer { calls += 1 }; return calls }
    }

    /// Exercise all 540 inputs from UltraGapRecovery.tla against the actual retry policy.
    func testRecoveryModel() async throws {
        for ultra in [false, true] {
            for valid in [false, true] {
                for gap in Gap.allCases {
                    for acoustic in Acoustic.allCases {
                        for outcome in Outcome.allCases {
                            if gap == .both {
                                for second in Outcome.allCases {
                                    try await check(ultra, valid, gap, acoustic, [outcome, second])
                                }
                            } else {
                                try await check(ultra, valid, gap, acoustic, [outcome])
                            }
                        }
                    }
                }
            }
        }
    }

    private func check(_ ultra: Bool, _ valid: Bool, _ gap: Gap, _ acoustic: Acoustic, _ outcomes: [Outcome]) async throws {
        let prefix = gap == .prefix || gap == .both
        let suffix = gap == .suffix || gap == .both
        let left = "Добрий."
        let original = left + " День."
        let base = ASRTranscript(text: original, timings: [
            TranscriptTiming(piece: left, start: valid ? (prefix ? 2 : 0) : -1, end: gap == .interior ? 2 : 3),
            TranscriptTiming(piece: " День.", start: gap == .interior ? 4 : 3, end: suffix ? 4 : 6)
        ])
        var pcm = [Float](repeating: 0, count: 96_000)
        defer { pcm.secureZero() }
        let ranges = gap == .both ? [0, 64_000] : [prefix ? 0 : (suffix ? 64_000 : 32_000)]
        for start in ranges {
            switch acoustic {
            case .reject: break
            case .pause:
                let onset = start + (start == 0 ? 0 : 8_000)
                for i in onset..<(onset + 24_000) { pcm[i] = 0.2 }
            case .continuous:
                for i in 0..<32_000 { pcm[start + i] = i % 6400 < 4800 ? 0.2 : 0.02 }
            }
        }
        let eligible = ultra && valid && acoustic != .reject && gap != .none
        let failure = outcomes.firstIndex { $0 != .latin }
        let cancelled = eligible && failure.map { outcomes[$0] == .cancel } == true
        let counter = Counter()
        do {
            let result = try await UltraGapRecovery.recover(base, samples: pcm, version: ultra ? .ultra : .v2) { edge in
                let index = await counter.next()
                guard index < outcomes.count else { throw ASRError.notInitialized }
                XCTAssertEqual(edge.count, 32_000)
                let text: String
                switch outcomes[index] {
                case .latin: text = index == 0 ? "Hello there." : "Good morning."
                case .nonLatin: text = "Доброго ранку."
                case .empty: text = ""
                case .error: throw ASRError.notInitialized
                case .cancel: throw CancellationError()
                }
                return ASRTranscript(text: text, timings: [TranscriptTiming(piece: text, start: 0, end: 2)])
            }
            if eligible && failure == nil {
                let expected = gap == .both ? "Good morning. Добрий. День. Hello there." : prefix ? "Hello there. Добрий. День." :
                    (suffix ? "Добрий. День. Hello there." : "Добрий. Hello there. День.")
                XCTAssertEqual(result.text, expected)
                XCTAssertEqual(result.timings.map(\.piece).joined(), result.text)
                let starts: [Double] = gap == .both ? [0, 2, 3, 4] : prefix ? [0, 2, 3] : (suffix ? [0, 3, 4] : [0, 2, 4])
                XCTAssertEqual(result.timings.map(\.start), starts)
                XCTAssertEqual(result.timings.last?.end, 6)
            } else {
                XCTAssertFalse(cancelled)
                XCTAssertEqual(result.text, original)
            }
        } catch is CancellationError {
            XCTAssertTrue(cancelled)
        }
        let calls = await counter.calls
        XCTAssertEqual(calls, eligible ? (failure.map { $0 + 1 } ?? outcomes.count) : 0)
    }

    func testNoRetryForSteadySoundWithoutSeparatingPause() async throws {
        var pcm = [Float](repeating: 0.2, count: 96_000)
        defer { pcm.secureZero() }
        for i in 0..<8000 { pcm[i] = 0 }
        let base = ASRTranscript(text: "Καλημέρα", timings: [TranscriptTiming(piece: "Καλημέρα", start: 2, end: 6)])
        _ = try await UltraGapRecovery.recover(base, samples: pcm, version: .ultra) { _ in
            XCTFail("Unbroken activity at the boundary")
            return base
        }
    }
}
