import Foundation
import Testing
@testable import KalamTextEngine

struct MixedInputTests {
    // Keep the seed and atom order stable. Case 35 reproduced the Unicode tagger crash.
    @Test func mixedScalarsSurviveTextProcessing() {
        var seed: UInt64 = 0x8bdec30
        func pick(_ count: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 32) % count
        }

        let atoms = [
            "👩🏽‍💻", "e\u{301}", "\u{301}", "\u{200D}", "\u{200B}", "\u{FE0F}",
            "\u{0000}", "\u{2067}", "\u{2069}", "\u{2028}", "क़", "東京", "مرحبا", "Σσς", "ß",
            "\r\n", "\t", "\u{00A0}", "  ", " ", "?", "!", "…", ".", ",", "/", "(", ")", " ", "«",
            "um", " uh ", " kind of ", " scratch that ", " one ", " two to three ", " KALAM ",
            " ../src/um/file.swift ", " X@Y.org ", "XXKALAMSPAN0XX", " “ ", "!!!", " first ", " second ", "1. "
        ]
        let engine = TextCleanupEngine.production()
        let protector = ITNSpanProtector()
        let dictionary = ReplacementCompiler.compile(entries: [
            DictionaryEntry(trigger: "KALAM", replacement: "KALAM KALAM", caseInsensitive: false, preserveCase: false)
        ])
        let screen = ScreenVocabularySnapshot(generation: 1, terms: [
            ScreenVocabularyTerm(text: "Kalam", kind: .identifier, splitWords: ["kalam"], isUncommonSingleWord: true)
        ])
        let extended = ProcessInfo.processInfo.environment["KALAM_EXTENDED_TEXT_TESTS"] == "1"
        for i in 0..<(extended ? 4096 : 128) {
            var input = ""
            for _ in 0..<pick(36) {
                if pick(5) == 0, let scalar = Unicode.Scalar(pick(0x110000)) {
                    input.unicodeScalars.append(scalar)
                } else {
                    input += atoms[pick(atoms.count)]
                }
            }
            var config = TextCleanupConfiguration.defaults
            config.removeFillers = i & 1 != 0
            config.backtrack = i & 2 != 0
            config.listFormatting = i & 4 != 0
            config.punctuation = i & 8 != 0
            let cleaned = engine.clean(input, configuration: config)
            let stats = cleaned.stats
            #expect(config.removeFillers || stats.fillerRemovals == 0, "Case \(i + 1)")
            #expect(config.backtrack || stats.backtrackEdits == 0, "Case \(i + 1)")
            #expect(config.listFormatting || stats.listItemsFormatted == 0, "Case \(i + 1)")
            #expect(config.punctuation || stats.punctuationEdits == 0, "Case \(i + 1)")

            let protected = protector.protect(cleaned.text)
            let restored = protector.restore(protected.text, spans: protected.spans)
            if protected.spans.allSatisfy({ $0.original == $0.rendered }) {
                #expect(restored.utf8.elementsEqual(cleaned.text.utf8), "Case \(i + 1)")
            }
            let matched = ScreenVocabularyMatcher.apply(screen, to: restored)
            let (output, replacements) = dictionary.apply(to: matched.text)
            // Each non-recursive replacement adds one space and five ASCII letters.
            #expect(output.utf8.count == matched.text.utf8.count + 6 * replacements, "Case \(i + 1)")
        }
    }
}
