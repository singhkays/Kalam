import XCTest
import KalamTextEngine
@testable import Kalam_test

final class LanguageAllowlistTests: XCTestCase {
    func testAsyncCleanupFiltersBeforeHexAndFallback() async {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["English"], forKey: ASRModelVersion.ultraLanguagesKey)
        let processor = TranscriptPostProcessor(
            cleanupConfig: .defaults, dictionaryEngine: ReplacementCompiler.compile(entries: []),
            defaults: defaults, modelVersion: .ultra, hexCleaner: { _, _ in nil }
        )
        let result = await processor.processOffMain(TranscriptInput(text: "Привет!"))
        XCTAssertTrue(result.text.isEmpty)
    }

    func testEnglishUltraFiltersBeforeCleanupAndFallback() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("ultra", forKey: "models.asrVersion")
        defaults.set(["English"], forKey: "models.ultraLanguages")
        let processor = TranscriptPostProcessor(
            cleanupConfig: .defaults, dictionaryEngine: ReplacementCompiler.compile(entries: []),
            defaults: defaults
        )
        XCTAssertEqual(processor.process("hello Привет 世界 42!").text, "hello 42!")
        XCTAssertEqual(processor.process("Привет 世界").text, "")
        XCTAssertTrue(processor.process("Привет!").text.isEmpty)
        let fillers = String(repeating: "um ", count: 30) + "hello"
        let fallback = processor.process("Привет " + fillers)
        XCTAssertTrue(fallback.gateRawFallback)
        XCTAssertEqual(fallback.text, fillers)
    }
}
