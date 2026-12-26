import Testing
import KalamTextEngine

@Test func greekReviewPreservesTokenBoundariesAndRejectsDifferentWords() {
    let timings = [" Κα", "λυ", "μέρα", " και", " κε", "ρό!"].enumerated().map {
        TranscriptTiming(piece: $0.element, start: Double($0.offset), end: Double($0.offset + 1))
    }
    let corrected = GreekSpelling.review(timings, candidate: "Καλημέρα και καιρό.")
    #expect(corrected?.map(\.piece).joined() == " Καλημέρα και καιρό!")
    #expect(corrected?.map(\.start) == timings.map(\.start))
    #expect(corrected?.map(\.end) == timings.map(\.end))
    #expect(GreekSpelling.review(timings, candidate: "Καλημέρα και νερό.") == nil)
    #expect(GreekSpelling.review(timings, candidate: "Καλημέρα και καιρό σήμερα.") == nil)
    #expect(GreekSpelling.review(timings, candidate: "Καλημέρα and καιρό.") == nil)
}
