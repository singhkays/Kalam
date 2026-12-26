import Foundation
import Testing
@testable import KalamTextEngine

@Suite("ProperNounRestorerTests")
struct ProperNounRestorerTests {
    private func cleanupConfig(enabled: Bool = true) -> TextCleanupConfiguration {
        TextCleanupConfiguration(
            enabled: enabled,
            removeFillers: true,
            backtrack: true,
            listFormatting: true,
            punctuation: true
        )
    }

    @Test("Restores unambiguous days, months, languages, and places without forcing sentence start")
    func restoresDaysMonthsLanguagesAndPlaces() {
        let r1 = ProperNounRestorer.restore(in: "let's meet monday in tokyo and speak english")
        #expect(r1.text == "let's meet Monday in Tokyo and speak English")
        #expect(r1.edits == 3)

        let r2 = ProperNounRestorer.restore(
            in: "book a flight to seattle in january or february and speak french or hindi"
        )
        #expect(r2.text == "book a flight to Seattle in January or February and speak French or Hindi")
        #expect(r2.edits == 5)

        let r3 = ProperNounRestorer.restore(
            in: "visiting paris, london, berlin, california, france, and europe"
        )
        #expect(r3.text == "visiting Paris, London, Berlin, California, France, and Europe")
        #expect(r3.edits == 6)
    }

    @Test(".date spans do not block weekday or month restoration")
    func dateSpanDoesNotBlockWeekdayOrMonthRestoration() {
        let input = "let's meet monday on Dec. 24 at 10:30 a.m."
        let spans = ProtectedSpanDetector.detect(in: input)
        let result = ProperNounRestorer.restore(in: input, protectedSpans: spans)
        #expect(result.text == "let's meet Monday on Dec. 24 at 10:30 a.m.")
        #expect(result.edits == 1)
    }

    @Test("Does not capitalize ambiguous words, personal names, or pronouns")
    func doesNotCapitalizeAmbiguousWordsPersonalNamesOrPronouns() {
        let cases = [
            "i may go in march and august to eat turkey on china plates while i polish brass",
            "um call sam and tell me about alice or sarah",
            "apple pie, swift code, reading a book in nice weather",
        ]
        for input in cases {
            let result = ProperNounRestorer.restore(in: input)
            #expect(result.text == input, "Unexpected rewrite for: \(input)")
            #expect(result.edits == 0)
        }
    }

    @Test("Protects links, phone numbers, code paths, and case-sensitive custom dictionary triggers")
    func protectsLinksPhonesCodePathsAndCustomDictionaryTriggers() {
        let urls = "visit https://tokyo.example.com/monday or email monday@tokyo.jp"
        let urlSpans = ProtectedSpanDetector.detect(in: urls)
        #expect(ProperNounRestorer.restore(in: urls, protectedSpans: urlSpans).text == urls)
        #expect(ProperNounRestorer.restore(in: urls, protectedSpans: urlSpans).edits == 0)

        let paths = "open src/tokyo/monday_handler.swift or tokyo_config"
        #expect(ProperNounRestorer.restore(in: paths).text == paths)
        #expect(ProperNounRestorer.restore(in: paths).edits == 0)

        let dictConflict = ProperNounRestorer.restore(
            in: "meet in tokyo on monday",
            protectedLowercaseTerms: ["tokyo"]
        )
        #expect(dictConflict.text == "meet in tokyo on Monday")
        #expect(dictConflict.edits == 1)

        let engine = ReplacementCompiler.compile(entries: [
            DictionaryEntry(trigger: "tokyo", replacement: "Tokyo-HQ", isEnabled: true, caseInsensitive: false, preserveCase: false),
            DictionaryEntry(trigger: "paris", replacement: "Paris-HQ", isEnabled: true, caseInsensitive: true, preserveCase: false),
            DictionaryEntry(trigger: "london", replacement: "London-HQ", isEnabled: false, caseInsensitive: false, preserveCase: false),
            DictionaryEntry(trigger: "seattle office", replacement: "Seattle-HQ", isEnabled: true, caseInsensitive: false, preserveCase: false),
        ])
        let protectedTriggers = ProperNounRestorer.caseSensitiveTriggerWords(from: engine)
        #expect(protectedTriggers.contains("tokyo"))
        #expect(protectedTriggers.contains("seattle"))
        #expect(protectedTriggers.contains("office"))
        #expect(!protectedTriggers.contains("paris"))
        #expect(!protectedTriggers.contains("london"))
    }

    @Test("Handles emoji UTF-16 offsets and is idempotent")
    func handlesEmojiUTF16OffsetsAndIsIdempotent() {
        let input = "🎤 meet monday in tokyo"
        let first = ProperNounRestorer.restore(in: input)
        #expect(first.text == "🎤 meet Monday in Tokyo")
        #expect(first.edits == 2)

        let second = ProperNounRestorer.restore(in: first.text)
        #expect(second.text == first.text)
        #expect(second.edits == 0)
    }

    @Test("TextCleanupEngine gates proper-noun restoration behind restoreProperNouns and enabled")
    func engineIntegrationGatedByRestoreProperNounsAndEnabled() {
        let input = "meet monday in tokyo"

        let defaultEngine = TextCleanupEngine()
        #expect(defaultEngine.clean(input, configuration: cleanupConfig()).text == input)
        #expect(defaultEngine.clean(input, configuration: cleanupConfig()).stats.properNounEdits == 0)

        var enabledEngine = TextCleanupEngine()
        enabledEngine.restoreProperNouns = true
        let result = enabledEngine.clean(input, configuration: cleanupConfig())
        #expect(result.text == "meet Monday in Tokyo")
        #expect(result.stats.properNounEdits == 2)
        #expect(result.stats.totalEdits == 2)

        let disabled = enabledEngine.clean(input, configuration: cleanupConfig(enabled: false))
        #expect(disabled.text == input)
        #expect(disabled.stats.properNounEdits == 0)
    }
}
