import Foundation
import Testing
@testable import KalamTextEngine

@Suite("ProtectedSpanDetectorTests")
struct ProtectedSpanDetectorTests {
    private let config = TextCleanupConfiguration.defaults

    @Test("Detects links, dates, and phone numbers with exact ranges")
    func detectsLinksDatesAndPhoneNumbers() {
        let input = "Call +1 (415) 555-0192 ext.123 on Dec. 24 at 10:30 a.m. or visit https://example.com"
        let ns = input as NSString
        let spans = ProtectedSpanDetector.detect(in: input)

        let phones = spans.filter { $0.kind == .phoneNumber }.map { ns.substring(with: $0.range) }
        let dates = spans.filter { $0.kind == .date }.map { ns.substring(with: $0.range) }
        let links = spans.filter { $0.kind == .link }.map { ns.substring(with: $0.range) }

        #expect(phones.contains("+1 (415) 555-0192 ext.123"))
        #expect(dates.contains("Dec. 24 at 10:30 a.m."))
        #expect(links.contains("https://example.com"))
    }

    @Test("Plain prose skips NSDataDetector via fast pre-filter")
    func plainProseSkipsDetectorViaFastPrefilter() {
        #expect(ProtectedSpanDetector.detect(in: "hello world this is plain prose").isEmpty)
        #expect(ProtectedSpanDetector.detect(in: "").isEmpty)
    }

    @Test("Filter by span kind excludes unwanted kinds")
    func filtersBySpanKind() {
        let input = "Meet monday on Dec. 24 or visit https://example.com"
        let nonDate = ProtectedSpanDetector.detect(in: input, kinds: [.link, .phoneNumber])
        #expect(nonDate.allSatisfy { $0.kind != .date })
        #expect(nonDate.contains { $0.kind == .link })
    }

    @Test("Punctuation normalization preserves dates, times, and phone numbers while fixing prose")
    func punctuationPreservesDatesTimesAndPhoneNumbers() {
        let engine = TextCleanupEngine()

        let intact = "Meet on Dec. 24 at 10:30 a.m. or call 415-555-0192."
        #expect(engine.clean(intact, configuration: config).text == intact)

        let mixed1 = "Call +1 (415) 555-0192 ext.123 on Dec.24. hello,world!!thanks."
        #expect(engine.clean(mixed1, configuration: config).text == "Call +1 (415) 555-0192 ext.123 on Dec.24. hello, world! thanks.")

        let mixed2 = "Call 415.555.0192 tomorrow ,thanks!!bye"
        #expect(engine.clean(mixed2, configuration: config).text == "Call 415.555.0192 tomorrow, thanks! bye")

        let proseDate = "hello ,world tomorrow!!this is fine"
        #expect(engine.clean(proseDate, configuration: config).text == "hello, world tomorrow! this is fine")
    }

    @Test("shift adjusts trailing spans after an edit and leaves preceding spans unchanged")
    func shiftAdjustsTrailingSpansAfterEdit() {
        var spans = [
            ProtectedSpan(range: NSRange(location: 2, length: 5), kind: .link),
            ProtectedSpan(range: NSRange(location: 20, length: 7), kind: .date),
            ProtectedSpan(range: NSRange(location: 35, length: 12), kind: .phoneNumber),
        ]
        ProtectedSpanDetector.shift(&spans, after: NSRange(location: 10, length: 4), replacementLength: 1)
        #expect(spans[0].range == NSRange(location: 2, length: 5))
        #expect(spans[1].range == NSRange(location: 17, length: 7))
        #expect(spans[2].range == NSRange(location: 32, length: 12))
    }

    @Test("containsIntersection honors optional kind filter")
    func containsIntersectionHonorsKindFilter() {
        let spans = [
            ProtectedSpan(range: NSRange(location: 5, length: 6), kind: .date),
            ProtectedSpan(range: NSRange(location: 20, length: 10), kind: .phoneNumber),
        ]
        #expect(ProtectedSpanDetector.containsIntersection(spans, with: NSRange(location: 6, length: 3)))
        #expect(!ProtectedSpanDetector.containsIntersection(spans, with: NSRange(location: 6, length: 3), kinds: [.link, .phoneNumber]))
        #expect(ProtectedSpanDetector.containsIntersection(spans, with: NSRange(location: 22, length: 3), kinds: [.link, .phoneNumber]))
    }

    @Test("Date abbreviation spans stay protected during cleanup")
    func protectsDateAbbreviationsDuringCleanup() {
        let input = "Meet on Dec. 24! Next week."
        let ns = input as NSString
        let spans = ProtectedSpanDetector.detect(in: input)
        #expect(spans.contains { $0.kind == .date && ns.substring(with: $0.range) == "Dec. 24" })
        #expect(TextCleanupEngine().clean(input, configuration: config).text == input)
    }
}
