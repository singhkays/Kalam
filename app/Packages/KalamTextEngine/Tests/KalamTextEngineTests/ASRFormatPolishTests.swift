import Foundation
import Testing
@testable import KalamTextEngine

@Suite("ASRFormatPolishTests")
struct ASRFormatPolishTests {
    private let config = TextCleanupConfiguration(
        enabled: true,
        removeFillers: true,
        backtrack: true,
        listFormatting: true,
        punctuation: true
    )

    // MARK: - Dangling pause commas (positive)

    @Test(
        "Removes dangling pause commas after unambiguous conjunctions",
        arguments: [
            ("It failed because, the cache expired", "It failed because the cache expired"),
            ("We shipped the fix and, the tests passed.", "We shipped the fix and the tests passed."),
            ("Wait until, Tuesday morning.", "Wait until Tuesday morning."),
            ("Do you want tea or, coffee?", "Do you want tea or coffee?"),
            ("He tried, but, the server timed out.", "He tried, but the server timed out."),
            ("We can ship unless, the build fails.", "We can ship unless the build fails."),
            ("Although, the logs looked fine we checked again.", "Although the logs looked fine we checked again.")
        ]
    )
    func removesDanglingPauseCommas(input: String, expected: String) {
        var spans: [ProtectedSpan]? = nil
        let result = ASRFormatPolish.apply(in: input, protectedSpans: &spans)
        #expect(result.text == expected)
        #expect(result.edits == 1)
    }

    // MARK: - Dangling pause commas (negative / zero-FP guards)

    @Test(
        "Preserves parenthetical asides, discourse starters, and non-glue clause commas",
        arguments: [
            // Parenthetical asides with closing comma within 6 words
            "We shipped the fix and, honestly, the tests passed.",
            "It failed because, as you know, the cache expired.",
            "We tried, but, in fact, it worked.",
            "and, if it agrees with you, then we can proceed.",
            "and, on the other hand, we could wait.",
            // Discourse/parenthetical starters even without closing comma
            "and, honestly we should ship",
            "but, however it failed",
            "Yes, and, no.",
            "We stopped by, and, well left.",
            // Clause-ending words not in the glue set
            "Stay a while, the food is almost ready.",
            "He hasn't called since, the phone has been quiet.",
            "I liked it though, the ending was great.",
            "It's paid for, the receipt is here."
        ]
    )
    func preservesLegitimateCommas(input: String) {
        var spans: [ProtectedSpan]? = nil
        let result = ASRFormatPolish.apply(in: input, protectedSpans: &spans)
        #expect(result.text == input)
        #expect(result.edits == 0)
    }

    @Test("Preserves prose comma when filler is removed in full engine pipeline")
    func preservesFillerAdjacentProseComma() {
        let result = TextCleanupEngine.production().clean("If it works, uh ship it.", configuration: config)
        #expect(result.text == "If it works, ship it.")
    }

    // MARK: - Clock times (positive)

    @Test(
        "Normalizes dot/space clock times with explicit meridiem",
        arguments: [
            (
                "Meet on December 24 at 10.30 a.m. or call 415-555-0192",
                "Meet on December 24 at 10:30 a.m. or call 415-555-0192",
                1
            ),
            (
                "The stand-up is at 9.15am on Tuesday in London",
                "The stand-up is at 9:15 am on Tuesday in London",
                1
            ),
            (
                "Meet on December 24 at 10 30 a.m. or call 415-555-0192.",
                "Meet on December 24 at 10:30 a.m. or call 415-555-0192.",
                1
            ),
            (
                "The stand-up is at 9.15 a.m. on Tuesday in London.",
                "The stand-up is at 9:15 a.m. on Tuesday in London.",
                1
            ),
            (
                "Call between 9 30 a.m. and 12.45 p.m.",
                "Call between 9:30 a.m. and 12:45 p.m.",
                2
            ),
            ("Meet at 9.15\u{202F}am on Friday.", "Meet at 9:15 am on Friday.", 1),
            ("Call at 10\u{00A0}30 p.m.", "Call at 10:30 p.m.", 1),
            (
                "Alarm set for 7.05pm.",
                "Alarm set for 7:05 pm.",
                1
            )
        ]
    )
    func normalizesClockTimes(input: String, expected: String, expectedEdits: Int) {
        var spans: [ProtectedSpan]? = nil
        let result = ASRFormatPolish.apply(in: input, protectedSpans: &spans)
        #expect(result.text == expected)
        #expect(result.edits == expectedEdits)
    }

    // MARK: - Clock times (negative / zero-FP guards)

    @Test(
        "Preserves prices, versions, invalid clock times, URLs, and already-normalized times",
        arguments: [
            "It costs $3.50 today.",
            "It costs $3.50 am.",
            "It costs £3.50 am.",
            "It costs €3.50 am.",
            "It costs ₹3.50 am.",
            "It costs $ 3.50 am.",
            "It costs €\u{202F}3.50 am.",
            "It costs ₹  3.50 am.",
            "The offset is +3.50 am.",
            "The offset is −3.50 am.",
            "Split 1:02.30 pm.",
            "Update to version 2.5 please.",
            "Release v2.50 am build.",
            "Version 1.2.30 am.",
            "Invalid 13.30 pm and 0.30 am and 9.65 am.",
            "The 10.30 amp fuse blew.",
            "Visit https://example.com/10.30am today.",
            "Meeting at 10:30 a.m. and 9:15 am."
        ]
    )
    func preservesNonClockNumbersAndNormalizedTimes(input: String) {
        var spans: [ProtectedSpan]? = nil
        let result = ASRFormatPolish.apply(in: input, protectedSpans: &spans)
        #expect(result.text == input)
        #expect(result.edits == 0)
    }

    // MARK: - Spelled-out honorifics (positive)

    @Test(
        "Normalizes spelled-out honorifics before capitalized surnames",
        arguments: [
            (
                "mister Quilter is the Apostle of the Middle Classes.",
                "Mr. Quilter is the Apostle of the Middle Classes.",
                1
            ),
            (
                "Nor is mister Quilter's manner less interesting than his matter.",
                "Nor is Mr. Quilter's manner less interesting than his matter.",
                1
            ),
            (
                "Ask missus Smith about the schedule.",
                "Ask Mrs. Smith about the schedule.",
                1
            ),
            (
                "Ask Mister O'Connor and Missus McDonald.",
                "Ask Mr. O'Connor and Mrs. McDonald.",
                2
            )
        ]
    )
    func normalizesHonorifics(input: String, expected: String, expectedEdits: Int) {
        var spans: [ProtectedSpan]? = nil
        let result = ASRFormatPolish.apply(in: input, protectedSpans: &spans)
        #expect(result.text == expected)
        #expect(result.edits == expectedEdits)
    }

    // MARK: - Spelled-out honorifics (negative / zero-FP guards)

    @Test(
        "Preserves non-surname honorific uses and protected links",
        arguments: [
            "Hey mister, wait!",
            "My mister is here.",
            "The mister I met yesterday.",
            "He works for mister NASA.",
            "Visit https://example.com/mister%20Quilter"
        ]
    )
    func preservesNonSurnameHonorifics(input: String) {
        var spans: [ProtectedSpan]? = nil
        let result = ASRFormatPolish.apply(in: input, protectedSpans: &spans)
        #expect(result.text == input)
        #expect(result.edits == 0)
    }

    @Test("Respects case-sensitive dictionary trigger protection for honorific and surname")
    func respectsProtectedLowercaseTerms() {
        var spans1: [ProtectedSpan]? = nil
        let r1 = ASRFormatPolish.apply(in: "mister Quilter", protectedSpans: &spans1, protectedLowercaseTerms: ["mister"])
        #expect(r1.text == "mister Quilter")
        #expect(r1.edits == 0)

        var spans2: [ProtectedSpan]? = nil
        let r2 = ASRFormatPolish.apply(in: "mister Quilter", protectedSpans: &spans2, protectedLowercaseTerms: ["quilter"])
        #expect(r2.text == "mister Quilter")
        #expect(r2.edits == 0)

        var spans3: [ProtectedSpan]? = nil
        let r3 = ASRFormatPolish.apply(in: "mister Quilter's", protectedSpans: &spans3, protectedLowercaseTerms: ["quilter"])
        #expect(r3.text == "mister Quilter's")
        #expect(r3.edits == 0)
    }

    // MARK: - Config gating, span alignment & idempotence

    @Test("Default TextCleanupEngine does not apply ASRFormatPolish")
    func defaultEngineSkipsASRFormatPolish() {
        let input = "mister Quilter called at 9.15am because, the server crashed."
        let result = TextCleanupEngine().clean(input, configuration: config)
        #expect(result.text == input)
        #expect(result.stats.totalEdits == 0)
    }

    @Test("Production engine skips ASRFormatPolish when punctuation or cleanup is disabled")
    func respectsConfigGating() {
        let input = "mister Quilter called at 9.15am because, the server crashed."
        var noPunct = config
        noPunct.punctuation = false
        let r1 = TextCleanupEngine.production().clean(input, configuration: noPunct)
        #expect(r1.text == input)

        var disabled = config
        disabled.enabled = false
        let r2 = TextCleanupEngine.production().clean(input, configuration: disabled)
        #expect(r2.text == input)
    }

    @Test("Combined utterance preserves link spans, aligns proper-noun restoration, and is idempotent")
    func combinedUtteranceSpanAlignmentAndIdempotence() {
        let input = "mister Quilter called at 9.15am because, the meeting in tokyo moved to https://example.com/10.30am"
        let expected = "Mr. Quilter called at 9:15 am because the meeting in Tokyo moved to https://example.com/10.30am"
        let engine = TextCleanupEngine.production()

        let first = engine.clean(input, configuration: config)
        #expect(first.text == expected)
        #expect(first.stats.punctuationEdits == 3)
        #expect(first.stats.properNounEdits == 1)

        let second = engine.clean(first.text, configuration: config)
        #expect(second.text == expected)
        #expect(second.stats.totalEdits == 0)
    }
}
