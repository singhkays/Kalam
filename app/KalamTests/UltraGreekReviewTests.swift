import XCTest
import KalamTextEngine
@testable import Kalam_test

final class UltraGreekReviewTests: XCTestCase {
    private enum Outcome: CaseIterable { case strong, weak, different, invalid, error, cancel, skip }
    private actor Counter {
        var count = 0
        func record() { count += 1 }
    }

    func testGreekReviewModel() async throws {
        for eligible in [false, true] {
            for left in Outcome.allCases {
                for right in Outcome.allCases {
                    try await check(eligible, [left, right])
                }
            }
        }
    }

    private func check(_ eligible: Bool, _ outcomes: [Outcome]) async throws {
        let before = "Καλυμέρα σε όλους."
        let after = "Καλημέρα σε όλους."
        let middle = " Good morning."
        let base = ASRTranscript(text: before + middle + " " + before, timings: [
            TranscriptTiming(piece: before, start: 0, end: 1),
            TranscriptTiming(piece: middle, start: 1, end: 2),
            TranscriptTiming(piece: " " + before, start: 2, end: 3)
        ], confidences: [outcomes[0] == .skip ? 0.99 : 0.9, 1, outcomes[1] == .skip ? 0.99 : 0.9])
        var pcm = [Float](repeating: 0, count: 48_000)
        defer { pcm.secureZero() }
        pcm[32_000] = 1
        let counter = Counter()
        do {
            let result = try await UltraGapRecovery.recover(base, samples: pcm, version: eligible ? .ultra : .v2) { slice in
                await counter.record()
                XCTAssertEqual(slice.count, 16_000)
                let outcome = outcomes[slice.first == 1 ? 1 : 0]
                switch outcome {
                case .error: throw ASRError.notInitialized
                case .cancel: throw CancellationError()
                case .skip: XCTFail("Strong first pass must bypass review")
                default: break
                }
                let phrase = outcome == .different ? "Καλημέρα σε φίλους." : after
                return ASRTranscript(text: phrase, timings: [TranscriptTiming(piece: phrase, start: 0, end: 1)],
                                     confidences: outcome == .invalid ? [] : [outcome == .weak ? 0.91 : 0.99])
            }
            XCTAssertFalse(eligible && outcomes.contains(.cancel))
            let expected = outcomes.map { eligible && $0 == .strong ? after : before }
            XCTAssertEqual(result.text, expected.joined(separator: middle + " "))
            XCTAssertEqual(result.timings.map(\.piece).joined(), result.text)
        } catch is CancellationError {
            XCTAssertTrue(eligible && outcomes.contains(.cancel))
        }
        let calls = await counter.count
        let attempted = outcomes.prefix(outcomes[0] == .cancel ? 1 : 2).filter { $0 != .skip }
        XCTAssertEqual(calls, eligible ? attempted.count : 0)
    }
}
