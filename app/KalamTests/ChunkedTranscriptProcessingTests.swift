import XCTest
@testable import Kalam_test
import KalamTextEngine

final class ChunkedTranscriptProcessingTests: XCTestCase {
    @MainActor
    func testChunkBoundariesUseTheWholeTranscriptPipeline() async throws {
        try XCTSkipUnless(NemoTextProcessing.isAvailable)
        var config = TextCleanupConfiguration.defaults
        config.grammarMode = .off
        let dictionary = ReplacementCompiler.compile(entries: [
            DictionaryEntry(trigger: "open ai", replacement: "OpenAI", preserveCase: false),
            DictionaryEntry(trigger: "café 東京", replacement: "Café Tokyo", preserveCase: false)
        ])
        let processor = TranscriptPostProcessor(cleanupConfig: config, dictionaryEngine: dictionary)
        let cases: [(name: String, chunks: [String], expected: String)] = [
            ("dictionary", ["check with open", "ai tomorrow"], "check with OpenAI tomorrow"),
            ("currency", ["the total is two hundred and", "thirty five dollars"], "the total is $235"),
            ("decimal", ["the version is two point", "five."], "the version is 2.5."),
            ("date", ["the meeting is january", "fifth twenty twenty five."], "the meeting is january 5 2025."),
            ("correction", ["save the report. book Friday scratch", "that book Monday"], "save the report. book Monday"),
            ("repeated word", ["it was very", "very good"], "it was very very good"),
            ("repeated digits", ["the code is nine nine", "nine nine"], "the code is nine nine nine nine"),
            ("punctuation", ["hello", ", world!!this is fine"], "hello, world! this is fine"),
            ("mixed-language phrase", ["on se voit au café", "東京 mañana, gracias"], "on se voit au Café Tokyo mañana, gracias"),
            ("mixed-language control", ["Bonjour déjà vu.", "明天见 mañana."], "Bonjour déjà vu. 明天见 mañana.")
        ]

        for fixture in cases {
            let chunks: [(text: String, timings: [TranscriptTiming])] = fixture.chunks.map { ($0, []) }
            let actual = await processor.processOffMain(TranscriptInput(chunks: chunks))
            let whole = processor.process(fixture.chunks.joined(separator: " "))
            XCTAssertEqual(actual.text, fixture.expected, fixture.name)
            XCTAssertEqual(actual.text, whole.text, fixture.name)
            XCTAssertEqual(actual.gateVerdict, whole.gateVerdict, fixture.name)
            XCTAssertEqual(actual.replacements, whole.replacements, fixture.name)
        }
    }

    @MainActor
    func testJoinedTextUsesSuppliedCleanupAndDictionary() async {
        var config = TextCleanupConfiguration.defaults
        config.enabled = false
        let dictionary = ReplacementCompiler.compile(entries: [
            DictionaryEntry(trigger: "open ai", replacement: "OpenAI", preserveCase: false)
        ])
        let processor = TranscriptPostProcessor(cleanupConfig: config, dictionaryEngine: dictionary)
        let transcript = TranscriptInput(chunks: [("um open", []), ("ai costs five dollars", [])])

        let result = await processor.processOffMain(transcript)

        XCTAssertEqual(result.text, "um OpenAI costs five dollars")
        XCTAssertEqual(result.replacements, 1)
        XCTAssertFalse(result.itnEnabled)
    }
}
