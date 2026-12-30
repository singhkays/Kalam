import Testing
import Foundation
@testable import KalamTextEngine

@Suite("ScreenVocabularyMatcherTests")
struct ScreenVocabularyMatcherTests {
    @Test func literalTriggerWinsWithoutDisablingOtherScreenTerms() {
        let snapshot = ScreenVocabularySnapshot(generation: 1, terms: [
            term("DictationRuntime.swift", .filename), term("DictationRuntime", .identifier),
            term("AccessibilityWorker", .identifier), term("Kalam", .identifier)
        ])
        for trigger in ["dictation runtime dot swift", "dictation runtime.swift", "accessibility worker"] {
            let engine = ReplacementCompiler.compile(entries: [
                DictionaryEntry(trigger: trigger, replacement: "Custom.swift", preserveCase: false)
            ])
            let text = "open \(trigger) with kalam"
            let matched = ScreenVocabularyMatcher.apply(snapshot, to: text, excluding: engine.triggerRanges(in: text))
            let result = engine.apply(to: matched.text, initialLockedRanges: matched.editedRanges)
            #expect(result.0 == "open Custom.swift with Kalam")
            #expect(result.1 == 1)
        }
    }

    @Test func wave3BoundariesAndPaths() {
        let snapshot = ScreenVocabularySnapshot(generation: 1, terms: [term("server.go", .filename), term("Kalam", .identifier)])
        for text in ["Restart the server. Go check the logs.", "server. go now", "src/kalam", "./kalam", "(src/kalam)", "\"src/kalam\"", "../src/kalam"] {
            #expect(ScreenVocabularyMatcher.apply(snapshot, to: text).text == text)
        }
        #expect(ScreenVocabularyMatcher.apply(snapshot, to: "open server dot go").text == "open server.go")
        #expect(ScreenVocabularyMatcher.apply(snapshot, to: "open kalam").text == "open Kalam")
    }

    private func term(_ text: String, _ kind: ScreenVocabularyTerm.Kind, uncommon: Bool = true) -> ScreenVocabularyTerm {
        let stem = kind == .filename ? ScreenVocabularySnapshot.filenameStem(text) : text
        let words = ScreenVocabularyExtractor.splitIdentifier(stem)
        let fullWords: [String]
        if kind == .filename, let dot = text.lastIndex(of: "."), dot > text.startIndex {
            fullWords = words + [String(text[text.index(after: dot)...]).lowercased()]
        } else {
            fullWords = words
        }
        return ScreenVocabularyTerm(
            text: text,
            kind: kind,
            splitWords: fullWords,
            isUncommonSingleWord: uncommon
        )
    }

    @Test("Restores split PascalCase and camelCase identifiers")
    func restoresSplitCamelAndPascalCase() {
        let snapshot = ScreenVocabularySnapshot(generation: 1, terms: [
            term("AccessibilityWorker", .identifier),
            term("DictationRuntime", .identifier),
            term("setVoiceProcessingEnabled", .identifier)
        ])

        let r1 = ScreenVocabularyMatcher.apply(snapshot, to: "open accessibility worker")
        #expect(r1.text == "open AccessibilityWorker")
        #expect(r1.replacements == 1)

        let r2 = ScreenVocabularyMatcher.apply(snapshot, to: "check dictation runtime")
        #expect(r2.text == "check DictationRuntime")
        #expect(r2.replacements == 1)

        let r3 = ScreenVocabularyMatcher.apply(snapshot, to: "call set voice processing enabled")
        #expect(r3.text == "call setVoiceProcessingEnabled")
        #expect(r3.replacements == 1)
    }

    @Test("Restores split kebab-case and snake_case identifiers")
    func restoresSplitKebabAndSnakeCase() {
        let snapshot = ScreenVocabularySnapshot(generation: 1, terms: [
            term("kebab-case", .identifier),
            term("screen_vocabulary", .identifier)
        ])

        let r1 = ScreenVocabularyMatcher.apply(snapshot, to: "use kebab case here")
        #expect(r1.text == "use kebab-case here")
        #expect(r1.replacements == 1)

        let r2 = ScreenVocabularyMatcher.apply(snapshot, to: "update screen vocabulary")
        #expect(r2.text == "update screen_vocabulary")
        #expect(r2.replacements == 1)
    }

    @Test("Restores spoken filename with dot extension")
    func restoresSpokenFilenameWithDot() {
        let snapshot = ScreenVocabularySnapshot(generation: 1, terms: [
            term("DictationRuntime.swift", .filename),
            term("package.json", .filename)
        ])

        let r1 = ScreenVocabularyMatcher.apply(snapshot, to: "edit dictation runtime dot swift")
        #expect(r1.text == "edit DictationRuntime.swift")
        #expect(r1.replacements == 1)

        let r2 = ScreenVocabularyMatcher.apply(snapshot, to: "open package dot json")
        #expect(r2.text == "open package.json")
        #expect(r2.replacements == 1)
    }

    @Test("Restores spaced filename stem with attached extension and glued lowercase filename")
    func restoresSpacedStemWithAttachedExtension() {
        let snapshot = ScreenVocabularySnapshot(generation: 1, terms: [
            term("ScreenVocabularyWorker.swift", .filename),
            term("NewFile.swift", .filename)
        ])

        let r1 = ScreenVocabularyMatcher.apply(snapshot, to: "check screen vocabulary worker.swift")
        #expect(r1.text == "check ScreenVocabularyWorker.swift")
        #expect(r1.replacements == 1)

        let r2 = ScreenVocabularyMatcher.apply(snapshot, to: "check screenvocabularyworker.swift")
        #expect(r2.text == "check ScreenVocabularyWorker.swift")
        #expect(r2.replacements == 1)

        let r3 = ScreenVocabularyMatcher.apply(snapshot, to: "open new file.swift")
        #expect(r3.text == "open NewFile.swift")
        #expect(r3.replacements == 1)

        let r4 = ScreenVocabularyMatcher.apply(snapshot, to: "visit https://example.com/worker.swift")
        #expect(r4.text == "visit https://example.com/worker.swift")
        #expect(r4.replacements == 0)
    }

    @Test("Restores filename when ASR inserts period and space before extension")
    func restoresDotSpaceFilename() {
        let snapshot = ScreenVocabularySnapshot(generation: 1, terms: [
            term("ScreenVocabularyExtractorTests.swift", .filename),
            term("package.json", .filename),
            term("NewFile.swift", .filename),
            term("fooBar", .identifier),
            term("tests.swift", .filename)
        ])

        let r1 = ScreenVocabularyMatcher.apply(snapshot, to: "Check screen vocabulary extractor tests. swift")
        #expect(r1.text == "Check ScreenVocabularyExtractorTests.swift")
        #expect(r1.replacements == 1)

        let r2 = ScreenVocabularyMatcher.apply(snapshot, to: "Check screen vocabulary extractor tests. Swift.")
        #expect(r2.text == "Check screen vocabulary extractor tests. Swift.")
        #expect(r2.replacements == 0)

        let r3 = ScreenVocabularyMatcher.apply(snapshot, to: "open package. json")
        #expect(r3.text == "open package.json")
        #expect(r3.replacements == 1)

        let r4 = ScreenVocabularyMatcher.apply(snapshot, to: "open new file. swift")
        #expect(r4.text == "open NewFile.swift")
        #expect(r4.replacements == 1)

        let r5 = ScreenVocabularyMatcher.apply(snapshot, to: "Use foo. bar")
        #expect(r5.text == "Use foo. bar")
        #expect(r5.replacements == 0)

        let r6 = ScreenVocabularyMatcher.apply(snapshot, to: "Check screen vocabulary extractor tests swift")
        #expect(r6.text == "Check screen vocabulary extractor tests swift")
        #expect(r6.replacements == 0)

        let r7 = ScreenVocabularyMatcher.apply(snapshot, to: "visit https://example.com/tests. swift")
        #expect(r7.text == "visit https://example.com/tests. swift")
        #expect(r7.replacements == 0)
    }

    @Test("Restores single-word casing for identifiers, acronyms, and uncommon proper nouns")
    func restoresSingleWordCasing() {
        let snapshot = ScreenVocabularySnapshot(generation: 1, terms: [
            term("Kalam", .properNoun),
            term("Supabase", .properNoun),
            term("GRPC", .acronym),
            term("KalamTextEngine", .identifier)
        ])

        let r1 = ScreenVocabularyMatcher.apply(snapshot, to: "we built kalam on supabase with grpc")
        #expect(r1.text == "we built Kalam on Supabase with GRPC")
        #expect(r1.replacements == 3)

        let r2 = ScreenVocabularyMatcher.apply(snapshot, to: "run kalamtextengine tests")
        #expect(r2.text == "run KalamTextEngine tests")
        #expect(r2.replacements == 1)
    }

    @Test("Preserves surrounding punctuation and possessives")
    func preservesPunctuationAndPossessives() {
        let snapshot = ScreenVocabularySnapshot(generation: 1, terms: [
            term("DictationRuntime", .identifier),
            term("Kalam", .properNoun)
        ])

        let r1 = ScreenVocabularyMatcher.apply(snapshot, to: "check dictation runtime, please.")
        #expect(r1.text == "check DictationRuntime, please.")
        #expect(r1.replacements == 1)

        let r2 = ScreenVocabularyMatcher.apply(snapshot, to: "kalam's pipeline is fast")
        #expect(r2.text == "Kalam's pipeline is fast")
        #expect(r2.replacements == 1)
    }

    @Test("Does not join ordinary 2-word English prose pairs")
    func guardsTwoWordProsePairs() {
        let snapshot = ScreenVocabularySnapshot(generation: 1, terms: [
            term("newFile", .identifier),
            term("inThe", .identifier),
            term("readOnly", .identifier),
            term("onClick", .identifier),
            term("DictationRuntime", .identifier)
        ])

        let prose = "I want to create a new file in the read only view based on click"
        let r1 = ScreenVocabularyMatcher.apply(snapshot, to: prose)
        #expect(r1.text == prose)
        #expect(r1.replacements == 0)

        let r2 = ScreenVocabularyMatcher.apply(snapshot, to: "open dictation runtime")
        #expect(r2.text == "open DictationRuntime")
        #expect(r2.replacements == 1)
    }

    @Test("Does not rewrite ordinary lowercase words even if present with uncommon=false")
    func guardsOrdinaryLowercaseWords() {
        let snapshot = ScreenVocabularySnapshot(generation: 1, terms: [
            term("Notes", .properNoun, uncommon: false),
            term("Window", .properNoun, uncommon: false),
            term("Linear", .properNoun, uncommon: false)
        ])

        let prose = "take some notes near the window in a linear way"
        let result = ScreenVocabularyMatcher.apply(snapshot, to: prose)
        #expect(result.text == prose)
        #expect(result.replacements == 0)
    }

    @Test("Skips ambiguous single-word and multi-word collisions")
    func skipsAmbiguousCollisions() {
        let snapshot = ScreenVocabularySnapshot(generation: 1, terms: [
            term("fooBar", .identifier),
            term("foo_bar", .identifier),
            term("Zyx", .properNoun),
            term("ZYX", .acronym)
        ])

        let r1 = ScreenVocabularyMatcher.apply(snapshot, to: "check foo bar and zyx")
        #expect(r1.text == "check foo bar and zyx")
        #expect(r1.replacements == 0)
    }

    @Test("Protects URLs, emails, and slash-delimited paths")
    func protectsURLsEmailsAndPaths() {
        let snapshot = ScreenVocabularySnapshot(generation: 1, terms: [
            term("Kalam", .properNoun),
            term("accessibility-worker", .identifier),
            term("DictationRuntime", .identifier)
        ])

        let input = "visit https://example.com/kalam/accessibility-worker or /tmp/dictation/runtime or kalam@example.com then open dictation runtime"
        let result = ScreenVocabularyMatcher.apply(snapshot, to: input)
        #expect(result.text == "visit https://example.com/kalam/accessibility-worker or /tmp/dictation/runtime or kalam@example.com then open DictationRuntime")
        #expect(result.replacements == 1)
    }

    @Test("Empty snapshot or empty text is a no-op")
    func emptyInputsAreNoOps() {
        let snapshot = ScreenVocabularySnapshot(generation: 1, terms: [term("Kalam", .properNoun)])
        #expect(ScreenVocabularyMatcher.apply(.empty, to: "hello kalam").replacements == 0)
        #expect(ScreenVocabularyMatcher.apply(.empty, to: "hello kalam").text == "hello kalam")
        #expect(ScreenVocabularyMatcher.apply(snapshot, to: "").replacements == 0)
        #expect(ScreenVocabularyMatcher.apply(snapshot, to: "").text == "")
    }
}
