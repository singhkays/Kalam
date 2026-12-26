import Foundation
import Testing
@testable import KalamTextEngine

@Suite("SmartSpacingTests")
struct SmartSpacingTests {
    @Test("Search fields drop one final period without erasing punctuation-only input")
    func searchQuery() {
        #expect(SmartSpacing.searchQuery("version 1.2.") == "version 1.2")
        for query in ["", ".", " .", "wait...", "where?", "file.txt", "done!"] {
            #expect(SmartSpacing.searchQuery(query) == query)
        }
    }

    private func adjustAtEnd(_ before: String, _ text: String, protected: Set<String> = []) -> String {
        SmartSpacing.adjust(
            text,
            in: before,
            selection: NSRange(location: before.utf16.count, length: 0),
            protectedLeadingWords: protected
        )
    }

    @Test("Basic leading space insertion")
    func basicSpacing() {
        #expect(adjustAtEnd("hello", "world") == " world")
        #expect(adjustAtEnd("hello.", "Next") == " Next")
        #expect(adjustAtEnd("hello!", "Great.") == " Great.")
        #expect(adjustAtEnd("hello?", "Yes.") == " Yes.")
        #expect(adjustAtEnd("hello,", "world") == " world")
        #expect(adjustAtEnd("hello", ", world") == ", world")
        #expect(adjustAtEnd("hello", ". Next") == ". Next")
        #expect(adjustAtEnd("hello", "?") == "?")
        #expect(adjustAtEnd("hello", ") next") == ") next")
        #expect(adjustAtEnd("123", "items") == " items")
        #expect(adjustAtEnd("(test)", "next") == " next")
        #expect(adjustAtEnd("He said “hi”", "then") == " then")
    }

    @Test("No double-spacing or empty-document insertion")
    func noDoubleSpacing() {
        #expect(adjustAtEnd("hello ", "world") == "world")
        #expect(adjustAtEnd("hello\n", "World") == "World")
        #expect(adjustAtEnd("hello\t", "world") == "world")
        #expect(adjustAtEnd("", "World") == "World")
        #expect(adjustAtEnd("hello", " already spaced") == " already spaced")
        #expect(adjustAtEnd("hello", "") == "")
        #expect(SmartSpacing.adjust("world", in: "hello", selection: NSRange(location: 0, length: 0)) == "world")
    }

    @Test("No space after opening punctuation or symbols")
    func noSpaceAfterOpenersAndSymbols() {
        for opener in ["(", "[", "{", "“", "‘", "\"", "'", "@", "$", "#", "/", "\\", "-", "_", "+", "=", "*"] {
            #expect(adjustAtEnd(opener, "World") == "World", "Should not space after \(opener)")
        }
    }

    @Test("Non-empty selection leaves text untouched")
    func nonEmptySelection() {
        let doc = "We should replace this"
        let range = NSRange(location: 10, length: 7)
        #expect(SmartSpacing.adjust("Ship it.", in: doc, selection: range) == "Ship it.")
        #expect(SmartSpacing.adjust("And more.", in: doc, selection: range) == "And more.")
    }

    @Test("CJK boundary spacing")
    func cjkSpacing() {
        #expect(adjustAtEnd("看", "这个问题") == "这个问题")
        #expect(adjustAtEnd("。", "Next") == "Next")
        #expect(adjustAtEnd("，", "然后") == "然后")
        #expect(adjustAtEnd("看", "PR") == " PR")
        #expect(adjustAtEnd("R", "一下") == " 一下")
        #expect(adjustAtEnd("」", "Next") == "Next")
        #expect(adjustAtEnd("你好", "，世界") == "，世界")
    }

    @Test("UTF-16 emoji surrogate offsets and invalid ranges")
    func utf16SurrogateAndInvalidRanges() {
        let doc = "Hello 😀"
        #expect(doc.utf16.count == 8)
        #expect(SmartSpacing.adjust("World", in: doc, selection: NSRange(location: 8, length: 0)) == " World")
        // Mid-surrogate offset inside 😀 (index 7 of UTF-16 units)
        #expect(SmartSpacing.adjust("World", in: doc, selection: NSRange(location: 7, length: 0)) == "World")
        // Out of bounds
        #expect(SmartSpacing.adjust("World", in: doc, selection: NSRange(location: 99, length: 0)) == "World")
        #expect(SmartSpacing.adjust("World", in: doc, selection: NSRange(location: -1, length: 0)) == "World")
    }

    @Test("Layer 1 glue words lowercase mid-sentence with and without trailing space")
    func glueWordsLowercaseMidSentence() {
        #expect(adjustAtEnd("We should", "And ship it.") == " and ship it.")
        #expect(adjustAtEnd("Let me know ", "If that works.") == "if that works.")
        #expect(adjustAtEnd("He told me", "It's fine.") == " it's fine.")
        #expect(adjustAtEnd("Talk about", "The plan.") == " the plan.")
        #expect(adjustAtEnd("I left ", "Because it broke.") == "because it broke.")
        #expect(adjustAtEnd("We are done,", "So let's go.") == " so let's go.")
    }

    @Test("Layer 2 NLTagger lowercases verbs, adjectives, adverbs, and common nouns mid-sentence")
    func contextAwareLowercasing() {
        #expect(adjustAtEnd("We should", "Ship it tomorrow.") == " ship it tomorrow.")
        #expect(adjustAtEnd("We need to ", "Update the docs.") == "update the docs.")
        #expect(adjustAtEnd("The", "Database is slow.") == " database is slow.")
        #expect(adjustAtEnd("Fix the ", "Bug in production.") == "bug in production.")
        #expect(adjustAtEnd("This is", "Really important.") == " really important.")
        #expect(adjustAtEnd("That is", "Great news.") == " great news.")
        #expect(adjustAtEnd("We are", "Running late.") == " running late.")
        #expect(adjustAtEnd("The plan is to", "Merge this PR.") == " merge this PR.")
    }

    @Test("Sentence boundaries, quotes, bullets, and newlines keep capitalization")
    func boundariesKeepCapitalization() {
        #expect(adjustAtEnd("Done.", "Next step.") == " Next step.")
        #expect(adjustAtEnd("Done. ", "Ship it.") == "Ship it.")
        #expect(adjustAtEnd("Is it ready?", "Yes.") == " Yes.")
        #expect(adjustAtEnd("He said \"stop.\"", "Then left.") == " Then left.")
        #expect(adjustAtEnd("He said \"stop.\" ", "Then left.") == "Then left.")
        #expect(adjustAtEnd("- ", "Ship it.") == "Ship it.")
        #expect(adjustAtEnd("> ", "Ship it.") == "Ship it.")
        #expect(adjustAtEnd("He said \"", "Hello.") == "Hello.")
        #expect(adjustAtEnd("Hello\n", "Ship it.") == "Ship it.")
        #expect(adjustAtEnd("Note:", "Ship it.") == " Ship it.")
    }

    @Test("Proper nouns, brands, acronyms, camelCase, and I stay capitalized mid-sentence")
    func protectedWordsStayCapitalized() {
        let cases: [(String, String, String)] = [
            ("Talk to", "I think so.", " I think so."),
            ("Talk to", "I'm sure.", " I'm sure."),
            ("Swap the", "API keys.", " API keys."),
            ("Merge on", "GitHub later.", " GitHub later."),
            ("Ask", "Alice about it.", " Alice about it."),
            ("I work at", "Apple in Cupertino.", " Apple in Cupertino."),
            ("Open it in", "Slack right now.", " Slack right now."),
            ("Built with", "Swift and Metal.", " Swift and Metal."),
            ("Deploy to", "Chrome today.", " Chrome today."),
            ("Write it in", "Rust today.", " Rust today."),
            ("See you in", "May or June.", " May or June."),
            ("Meet on", "Monday morning.", " Monday morning."),
            ("Talk to", "Will about it.", " Will about it."),
            ("Speak", "English only.", " English only."),
            ("I use", "Kalam every day.", " Kalam every day."),
            ("Open it in", "Figma right now.", " Figma right now."),
            ("Use", "Docker and Postgres.", " Docker and Postgres."),
            ("I visited", "Tokyo last year.", " Tokyo last year."),
            ("Open", "Linear to check.", " Linear to check.")
        ]
        for (before, after, expected) in cases {
            #expect(adjustAtEnd(before, after) == expected, "Case '\(before)|\(after)'")
        }
    }

    @Test("Custom Dictionary replacement words are protected from lowercasing")
    func customDictionaryProtection() {
        let engine = ReplacementCompiler.compile(entries: [
            DictionaryEntry(trigger: "mint app", replacement: "Mint", isEnabled: true),
            DictionaryEntry(trigger: "disabled term", replacement: "Disabled", isEnabled: false),
            DictionaryEntry(trigger: "lower term", replacement: "flux", isEnabled: true)
        ])
        let protected = SmartSpacing.protectedLeadingWords(from: engine)
        #expect(protected.contains("mint"))
        #expect(!protected.contains("disabled"))
        #expect(!protected.contains("flux"))

        #expect(adjustAtEnd("Use ", "Mint today.", protected: protected) == "Mint today.")
        #expect(adjustAtEnd("Use ", "Mint's API.", protected: protected) == "Mint's API.")
    }

    @Test("Large 100 KB document stays fast via bounded windowing")
    func largeDocumentPerformance() {
        let padding = String(repeating: "Lorem ipsum dolor sit amet consectetur. ", count: 2_600)
        let doc = padding + "We should"
        let selection = NSRange(location: doc.utf16.count, length: 0)

        // Warm up NLTagger once outside timed loop.
        _ = SmartSpacing.adjust("Ship it tomorrow.", in: doc, selection: selection)

        let start = ContinuousClock.now
        for _ in 0..<50 {
            let result = SmartSpacing.adjust("Ship it tomorrow.", in: doc, selection: selection)
            #expect(result == " ship it tomorrow.")
        }
        let elapsed = start.duration(to: .now)
        #expect(elapsed < .milliseconds(500), "50 calls on 100 KB doc took \(elapsed)")
    }
}
