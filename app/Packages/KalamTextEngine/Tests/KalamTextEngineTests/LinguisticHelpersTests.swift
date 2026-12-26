import Foundation
import Testing
@testable import KalamTextEngine

@Suite("LinguisticHelpersTests")
struct LinguisticHelpersTests {
    @Test("foldForMatching normalizes diacritics, ligatures, and scripts")
    func foldForMatchingNormalizesDiacriticsLigaturesAndScripts() {
        #expect(LinguisticHelpers.foldForMatching("Žofie") == "zofie")
        #expect(LinguisticHelpers.foldForMatching("café") == "cafe")
        #expect(LinguisticHelpers.foldForMatching("naïve") == "naive")
        #expect(LinguisticHelpers.foldForMatching("résumé") == "resume")
        #expect(LinguisticHelpers.foldForMatching("über") == "uber")
        #expect(LinguisticHelpers.foldForMatching("Ångström") == "angstrom")
        #expect(LinguisticHelpers.foldForMatching("Łódź") == "lodz")
        #expect(LinguisticHelpers.foldForMatching("straße") == "strasse")
        #expect(LinguisticHelpers.foldForMatching("Ægir") == "aegir")
        #expect(LinguisticHelpers.foldForMatching("Øresund") == "oresund")
        #expect(LinguisticHelpers.foldForMatching("  Café  ") == "cafe")
        #expect(LinguisticHelpers.foldForMatching("") == "")
    }

    @Test("extractScreenVocabulary finds identifiers, acronyms, proper nouns, and OOV tokens")
    func extractScreenVocabularyFindsIdentifiersAcronymsProperNounsAndOOV() {
        let input = "Open KalamTextEngine.swift and inspect FluidAudio or ParakeetTdt in Tokyo with Alice Rivera and camelCaseVar or kebab-case-id and HTTPServer."
        let terms = LinguisticHelpers.extractScreenVocabulary(from: input)

        for expected in [
            "KalamTextEngine",
            "FluidAudio",
            "ParakeetTdt",
            "Tokyo",
            "Alice",
            "Rivera",
            "camelCaseVar",
            "kebab-case-id",
            "HTTPServer",
        ] {
            #expect(terms.contains(expected), "Expected '\(expected)' in \(terms)")
        }

        for excluded in ["Open", "open", "and", "inspect", "or", "in", "with"] {
            #expect(!terms.contains(excluded), "Did not expect '\(excluded)' in \(terms)")
        }
    }

    @Test("extractScreenVocabulary respects limit, deduplicates case-insensitively, and bounds large input")
    func extractScreenVocabularyRespectsLimitDeduplicatesCaseInsensitivelyAndBoundsLargeInput() {
        let dup = "FluidAudio fluidaudio FLUIDAUDIO KalamEngine kalamengine SwiftPM TestRunner BuildGraph"
        let deduped = LinguisticHelpers.extractScreenVocabulary(from: dup)
        let fluidCount = deduped.filter { $0.lowercased() == "fluidaudio" }.count
        #expect(fluidCount == 1)
        #expect(deduped.first == "FluidAudio")

        #expect(LinguisticHelpers.extractScreenVocabulary(from: dup, limit: 3).count == 3)
        #expect(LinguisticHelpers.extractScreenVocabulary(from: dup, limit: 0).isEmpty)

        let huge = String(repeating: "Inspect KalamTextEngine.swift and FluidAudio in Tokyo with camelCaseVar. ", count: 700)
        #expect(huge.count > 50_000)
        let start = ContinuousClock.now
        let extracted = LinguisticHelpers.extractScreenVocabulary(from: huge, limit: 24)
        let elapsed = start.duration(to: .now).components
        let ms = Double(elapsed.seconds) * 1_000.0 + Double(elapsed.attoseconds) / 1e15
        #expect(!extracted.isEmpty)
        #expect(extracted.count <= 24)
        #expect(ms < 50.0, "Expected bounded extraction on 50 KB input, took \(ms) ms")
    }
}
