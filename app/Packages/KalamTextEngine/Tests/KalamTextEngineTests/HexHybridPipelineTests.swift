import Foundation
import Testing
@testable import KalamTextEngine

@Test func configurationDefaultsHexOffAndRoundTrips() throws {
    let suite = "HexConfigTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    #expect(TextCleanupConfiguration.defaults.hexCleanupEnabled == false)
    #expect(TextCleanupConfiguration.load(from: defaults).hexCleanupEnabled == false)

    var config = TextCleanupConfiguration.defaults
    config.hexCleanupEnabled = true
    config.save(to: defaults)
    #expect(TextCleanupConfiguration.load(from: defaults).hexCleanupEnabled == true)
}

@Test func hybridPipelineRunsBacktrackBeforeHexAndFormatsListsAfterHex() async {
    var config = TextCleanupConfiguration.defaults
    config.hexCleanupEnabled = true
    config.grammarMode = .off

    actor Recorder {
        var seenInput: String?
        func record(_ value: String) { seenInput = value }
    }
    let recorder = Recorder()
    let result = await HexHybridCleanupPipeline.clean(
        TranscriptInput(text: "um I think we should scratch that we must ship one logs two bugs"),
        configuration: config,
        isEnglishOnlyModel: true,
        protectedTerms: ["Kalam"]
    ) { candidate, terms in
        await recorder.record(candidate)
        #expect(terms == ["Kalam"])
        return "we must ship one logs two bugs"
    }
    let seenInput = await recorder.seenInput
    #expect(seenInput == "we must ship one logs two bugs")
    #expect(result.stats.backtrackEdits == 1)
    #expect(result.stats.hexCleanupApplied == true)
    #expect(result.text == "We must ship:\n1. logs\n2. bugs")
}

@Test func hybridPipelineCapitalizesLeadingStartWhilePreservingBrandsAndListItems() {
    let engine = TextCleanupEngine()
    var config = TextCleanupConfiguration.defaults
    config.grammarMode = .off

    let r1 = engine.applyPostHexFormatting(
        "send it tomorrow.",
        originalInput: TranscriptInput(text: "Send this now, scratch that, send it tomorrow."),
        configuration: config,
        backtrackEdits: 1
    )
    #expect(r1.text == "Send it tomorrow.")

    let r2 = engine.applyPostHexFormatting(
        "iPad is great. eBay sells books. THE QUICK BROWN FOX.",
        originalInput: TranscriptInput(text: "iPad is great. eBay sells books. THE QUICK BROWN FOX."),
        configuration: config,
        backtrackEdits: 0
    )
    #expect(r2.text == "iPad is great. eBay sells books. THE QUICK BROWN FOX.")

    let r3 = engine.applyPostHexFormatting(
        "Dr. smith met Mr. jones. github.com/singhkays/Kalam is open.",
        originalInput: TranscriptInput(text: "Dr. smith met Mr. jones. github.com/singhkays/Kalam is open."),
        configuration: config,
        backtrackEdits: 0
    )
    #expect(r3.text == "Dr. smith met Mr. jones. github.com/singhkays/Kalam is open.")

    let r4 = engine.applyPostHexFormatting(
        "10. logs\n11. bugs",
        originalInput: TranscriptInput(text: "10. logs\n11. bugs"),
        configuration: config,
        backtrackEdits: 0
    )
    #expect(r4.text == "10. logs\n11. bugs")
}

@Test func hybridPipelineSkipsHexOnGermanAndFailsOpenOnInvalidOutputs() async {
    var config = TextCleanupConfiguration.defaults
    config.hexCleanupEnabled = true
    config.grammarMode = .off

    let german = "Hallo, wir sollten das Meeting morgen um drei Uhr nachmittags planen."
    let germanResult = await HexHybridCleanupPipeline.clean(
        TranscriptInput(text: german),
        configuration: config,
        isEnglishOnlyModel: false,
        protectedTerms: []
    ) { _, _ in
        Issue.record("Hex must not run on German text")
        return "BROKEN"
    }
    #expect(!germanResult.stats.hexCleanupApplied)
    #expect(germanResult.text.contains(" um "))

    for badOutput in [nil, "", "   ", "hello\0world", "bad\u{FFFD}char"] {
        let fallback = await HexHybridCleanupPipeline.clean(
            TranscriptInput(text: "Um, I think we should ship this."),
            configuration: config,
            isEnglishOnlyModel: true,
            protectedTerms: []
        ) { _, _ in badOutput }
        #expect(!fallback.stats.hexCleanupApplied)
        #expect(fallback.text == "I think we should ship this.")
    }
}
