import Foundation
import Testing
@testable import KalamTextEngine

@Suite("Generated text properties")
struct GeneratedTextPropertiesTests {
    @Test func fillerRemovalPreservesTechnicalText() {
        let engine = TextCleanupEngine.production()
        for word in ["um", "umm", "uh", "uhh", "uhm", "erm", "ah"] {
            for token in [
                "https://example.org/\(word)/42", "https://example.org/#\(word)",
                "https://example.org/?tag=\(word)&v=1", "\(word)@example.org",
                "src/\(word)/main.swift", "./\(word)/Build", "../\(word)/Build", "/\(word)",
                "user-\(word)-id", "user_\(word)_id", "config.\(word).yaml"
            ] {
                let result = engine.clean("Um, Open \(token) now.", configuration: .defaults)
                #expect(result.text == "Open \(token) now.")
                #expect(result.stats.fillerRemovals == 1)
            }
        }
    }

    @Test func cleanupPreservesUnicodeAroundProtectedPaths() {
        let engine = TextCleanupEngine.production()
        let fragments = ["👩🏽‍💻", "👨‍👩‍👦", "e\u{301}", "ıİ", "Σσς", "東京", "क़", "مرحبا", "a\u{200B}b"]
        for left in fragments {
            for right in fragments {
                let text = "Copy \(left) “../kind of/uh” \(right)."
                let result = engine.clean("Um, \(text)", configuration: .defaults)
                #expect(result.text.utf8.elementsEqual(text.utf8))
                #expect(result.stats.fillerRemovals == 1)
            }
        }
    }

    @Test func punctuationDistinguishesFilenamesFromProse() {
        let engine = TextCleanupEngine.production()
        for file in ["./Build", "../Build", "../../Build", "config.local.yaml", "src/thing.test.js"] {
            let result = engine.clean("Open \(file) ,then check it!!", configuration: .defaults)
            #expect(result.text == "Open \(file), then check it!")
        }
        let prose = engine.clean("Um, Check one.Done now!", configuration: .defaults)
        #expect(prose.text == "Check one. Done now!")
        #expect(prose.stats.fillerRemovals == 1)
    }

    @Test func unmodifiedITNPlaceholdersRoundTripAlongsideLiteralTokens() {
        let protector = ITNSpanProtector()
        for literal in [
            "XXKALAMSPAN0XX", "XXKALAMSPAN1XX", "XXKALAMSPAN0XX XXKALAMSPAN1XX",
            "XXKALAMSPAN0XX\u{200D}", "XXKALAMSPAN1XX\u{FE0F}", "XX\u{212A}ALAMSPAN0XX"
        ] {
            for separator in [" ", " — ", "\n", " 👩🏽‍💻 ", " e\u{301} ", " 東京 ", " مرحبا "] {
                let text = ["two to three", literal, "twelve through fourteen"].joined(separator: separator)
                let protected = protector.protect(text)
                #expect(protected.spans.count == 2)
                #expect(protected.text.contains(literal))
                #expect(protector.restore(protected.text, spans: protected.spans).utf8.elementsEqual(text.utf8))
            }
        }
    }

    @Test func pathsAndSentencesSurviveFilenameMatching() {
        let screen = ScreenVocabularySnapshot(generation: 1, terms: [
            ScreenVocabularyTerm(text: "server.go", kind: .filename,
                                 splitWords: ["server", "go"], isUncommonSingleWord: true),
            ScreenVocabularyTerm(text: "Kalam", kind: .identifier,
                                 splitWords: ["kalam"], isUncommonSingleWord: true)
        ])
        for boundary in [". ", ".\t", ".\n", ".\r\n", "! ", "? ", "\n", "… "] {
            for prefix in ["", "👩🏽‍💻 ", "cafe\u{301} "] {
                let text = "\(prefix)Restart the server\(boundary)Go now."
                #expect(ScreenVocabularyMatcher.apply(screen, to: text).text == text)
            }
        }
        for path in ["src/kalam", "./kalam", "../kalam/src", "/tmp/kalam", "kalam/src", "~/src/kalam"] {
            for (left, right) in [("(", ")"), ("\"", "\""), ("“", "”"), ("", ",")] {
                let text = "\(left)\(path)\(right) and kalam"
                #expect(ScreenVocabularyMatcher.apply(screen, to: text).text == "\(left)\(path)\(right) and Kalam")
            }
        }
        #expect(ScreenVocabularyMatcher.apply(screen, to: "open server dot go").text == "open server.go")
    }

    @Test func dictionaryExpandsEachOriginalMatchOnlyOncePerRule() {
        for word in ["alpha", "café", "κείμενο", "delta42"] {
            let engine = ReplacementCompiler.compile(entries: [
                DictionaryEntry(trigger: word, replacement: "\(word) \(word)",
                                caseInsensitive: false, preserveCase: false),
                DictionaryEntry(trigger: "untouched", replacement: "oops", isEnabled: false)
            ])
            for count in 1...6 {
                let input = Array(repeating: word, count: count).joined(separator: " ")
                let expected = Array(repeating: word, count: 2 * count).joined(separator: " ")
                let (out, edits) = engine.apply(to: "\(input) untouched")
                #expect(out == "\(expected) untouched")
                #expect(edits == count)
            }
        }
    }

    @Test func disabledCleanupPreservesInteriorScalars() {
        let engine = TextCleanupEngine.production()
        var config = TextCleanupConfiguration.defaults
        config.enabled = false
        for token in ["café", "cafe\u{301}", "💻", "👨‍👩‍👦", "ıİ", "Σσς", "東京", "क़", "\u{200D}", "é\u{200B}"] {
            for gap in [" ", "\t", "\r\n", "\u{00A0}", "\u{2009}", "  "] {
                let input = "uh\(gap)\(token)\(gap)scratch that."
                let result = engine.clean(" \n" + input + "\t", configuration: config)
                #expect(result.text.utf8.elementsEqual(input.utf8))
                #expect(result.stats.totalEdits == 0)
            }
        }
    }
}
