import Foundation
import KalamTextEngine
import XCTest
@testable import Kalam_test

final class TranscriptPostProcessorHexTests: XCTestCase {
    func testUnavailableHexPreservesProductionCleanup() async {
        let entry = DictionaryEntry(trigger: "tokyo", replacement: "Tokyo-HQ", caseInsensitive: false, preserveCase: false)
        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = true
        let processor = TranscriptPostProcessor(
            cleanupConfig: config, dictionaryEngine: ReplacementCompiler.compile(entries: [entry]),
            libraryURL: nil
        )
        let input = "meet in tokyo on monday"
        let output = await processor.processOffMain(input)
        XCTAssertFalse(output.stats.hexCleanupApplied)
        XCTAssertEqual(output.text, processor.process(input).text)
        XCTAssertEqual(output.text, "meet in Tokyo-HQ on Monday")
    }

    func testSingleITNPreventsValidationGateRejectOnCurrency() async throws {
        try XCTSkipUnless(NemoTextProcessing.isAvailable, "NemoTextProcessing unavailable")

        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = true

        // Hex (with strict single-ITN) leaves words intact; NeMo ITN converts them once downstream.
        let processor = TranscriptPostProcessor(
            cleanupConfig: config,
            dictionaryEngine: .empty,
            isEnglishOnlyModel: true,
            hexCleaner: { candidate, _ in candidate }
        )

        let output = await processor.processOffMain("That costs five dollars and fifty cents.")
        XCTAssertFalse(output.gateRawFallback, "ValidationGate must not reject currency ITN")
        XCTAssertTrue(output.stats.hexCleanupApplied)
        XCTAssertEqual(output.text, "That costs $5.50.")
    }

    func testDictionaryProtectedTermsForwardedAndMultilingualSkipped() async {
        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = true

        let entries = [
            DictionaryEntry(trigger: "kalam app", replacement: "Kalam", isEnabled: true),
            DictionaryEntry(trigger: "disabled term", replacement: "Secret", isEnabled: false),
        ]
        let compiled = ReplacementCompiler.compile(entries: entries)

        actor Capture {
            var seenTerms: [String] = []
            var callCount = 0
            func record(terms: [String]) {
                callCount += 1
                seenTerms = terms
            }
        }

        let enCapture = Capture()
        let englishProcessor = TranscriptPostProcessor(
            cleanupConfig: config,
            dictionaryEngine: compiled,
            isEnglishOnlyModel: false,
            hexCleaner: { text, terms in
                await enCapture.record(terms: terms)
                return text
            }
        )
        _ = await englishProcessor.processOffMain("Um, please open kalam app today.")
        let count = await enCapture.callCount
        let seenTerms = await enCapture.seenTerms
        XCTAssertEqual(count, 1)
        XCTAssertTrue(seenTerms.contains("kalam app"))
        XCTAssertTrue(seenTerms.contains("Kalam"))
        XCTAssertFalse(seenTerms.contains("Secret"))

        let deCapture = Capture()
        let multilingualProcessor = TranscriptPostProcessor(
            cleanupConfig: config,
            dictionaryEngine: compiled,
            isEnglishOnlyModel: false,
            hexCleaner: { text, terms in
                await deCapture.record(terms: terms)
                return text
            }
        )
        let german = "Hallo, wir sollten das Meeting morgen um drei Uhr nachmittags planen."
        let deOutput = await multilingualProcessor.processOffMain(german)
        let deCount = await deCapture.callCount
        XCTAssertEqual(deCount, 0)
        XCTAssertFalse(deOutput.stats.hexCleanupApplied)
        XCTAssertTrue(deOutput.text.contains(" um "))
    }

    func testBacktrackExemptionPreservedWithHybridHexPipeline() async {
        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = true

        let processor = TranscriptPostProcessor(
            cleanupConfig: config,
            dictionaryEngine: .empty,
            isEnglishOnlyModel: true,
            hexCleaner: { candidate, _ in candidate }
        )
        let output = await processor.processOffMain("Let's check that and with the issue scratch that make that first.")
        XCTAssertFalse(output.gateRawFallback)
        XCTAssertEqual(output.stats.backtrackEdits, 1)
        XCTAssertTrue(output.stats.hexCleanupApplied)
        XCTAssertEqual(output.text, NemoTextProcessing.isAvailable ? "Make that 1st." : "Make that first.")
    }
}
