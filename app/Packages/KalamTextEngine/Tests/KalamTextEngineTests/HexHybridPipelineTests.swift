import Foundation
import Testing
@testable import KalamTextEngine

@Test func configurationDefaultsHexOnAndHonorsSavedOptOut() async throws {
    let suite = "HexConfigTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    var config = TextCleanupConfiguration.load(from: defaults)
    #expect(config.hexCleanupEnabled)
    config.hexCleanupEnabled = false
    config.save(to: defaults)

    let reloaded = TextCleanupConfiguration.load(from: defaults)
    #expect(!reloaded.hexCleanupEnabled)
    let result = await HexHybridCleanupPipeline.clean(
        TranscriptInput(text: "Um, ship it."), configuration: reloaded,
        isEnglishOnlyModel: true, protectedTerms: []
    ) { _, _ in
        Issue.record("An explicit opt-out must bypass Hex")
        return nil
    }
    #expect(result.text == TextCleanupEngine.production().clean("Um, ship it.", configuration: reloaded).text)
    #expect(!result.stats.hexCleanupApplied)

    config.hexCleanupEnabled = true
    config.save(to: defaults)
    #expect(TextCleanupConfiguration.load(from: defaults).hexCleanupEnabled)
}

@Test func hybridPipelineRunsBacktrackBeforeHexAndFormatsListsAfterHex() async {
    let config = TextCleanupConfiguration.defaults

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
    let config = TextCleanupConfiguration.defaults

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
    let config = TextCleanupConfiguration.defaults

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

@Test func postHexHealsSplitQuestionTailsBeforeCapitalizingAndPreservesFollowUps() {
    let engine = TextCleanupEngine()
    let config = TextCleanupConfiguration.defaults

    let positiveCases: [(String, String)] = [
        (
            "I still see the same blurry pioneer town photo. Is there a caching issue or did you miss. Updating it.",
            "I still see the same blurry pioneer town photo. Is there a caching issue or did you miss updating it?"
        ),
        (
            "I still see the same blurry pioneer town photo. Is there a caching issue or did you miss? Updating it.",
            "I still see the same blurry pioneer town photo. Is there a caching issue or did you miss updating it?"
        ),
        (
            "Can we ship this today. with the new screens.",
            "Can we ship this today with the new screens?"
        ),
        (
            "Can we ship this today? with the new screens?",
            "Can we ship this today with the new screens?"
        ),
        (
            "Did you remember to push the branch. To GitHub.",
            "Did you remember to push the branch to GitHub?"
        ),
        (
            "Why did the app freeze. While saving the file.",
            "Why did the app freeze while saving the file?"
        ),
        (
            "Is there something going on with our hex cleanup model? Or some other model?",
            "Is there something going on with our hex cleanup model or some other model?"
        ),
        (
            "Can you check if the build passed. Or did it fail on CI.",
            "Can you check if the build passed or did it fail on CI?"
        ),
        (
            "Wait, did we already ship version 2.5 or are we still waiting? On QA signoff.",
            "Wait, did we already ship version 2.5 or are we still waiting on QA signoff?"
        ),
    ]

    for (raw, expected) in positiveCases {
        let out = engine.applyPostHexFormatting(
            raw,
            originalInput: TranscriptInput(text: raw),
            configuration: config,
            backtrackEdits: 0
        ).text
        #expect(out == expected)
    }

    // Ordering check with a 400ms pause between question and detached tail.
    let paused = "Can we ship this today? with the new screens?"
    let pausedTimings = [
        TranscriptTiming(piece: "Can we ship this today?", start: 0.0, end: 1.0),
        TranscriptTiming(piece: " with the new screens?", start: 1.4, end: 2.2),
    ]
    let pausedOut = engine.applyPostHexFormatting(
        paused,
        originalInput: TranscriptInput(text: paused, timings: pausedTimings),
        configuration: config,
        backtrackEdits: 0
    ).text
    #expect(pausedOut == "Can we ship this today with the new screens?")

    // Negative guards: real follow-up sentences must NEVER merge.
    let negativeCases = [
        "Did you check the logs? I think so.",
        "Did you push the PR? Yes, it is green.",
        "Can we ship? We should wait for QA.",
        "Did it break? Updating it is risky.",
        "Can we ship? With the new screens we can.",
    ]
    for sentence in negativeCases {
        let out = engine.applyPostHexFormatting(
            sentence,
            originalInput: TranscriptInput(text: sentence),
            configuration: config,
            backtrackEdits: 0
        ).text
        #expect(out == sentence)
    }
}

@Test func repunctuationPreparerPreservesProperNounsURLsAbbreviationsAndBoundaries() {
    // Split question tail gets stripped and lowercased for Hex .parakeet re-punctuation.
    #expect(
        HexRepunctuationPreparer.prepare(
            "I still see the same blurry Pioneer Town photo. Is there a caching issue or did you miss. Updating it."
        )
        == "I still see the same blurry Pioneer Town photo. Is there a caching issue or did you miss updating it"
    )

    // Proper nouns, days, organizations, brands, acronyms, and protectedTerms stay intact even after a stripped stop.
    #expect(
        HexRepunctuationPreparer.prepare(
            "We finished early. Sarah met Google on Monday. SwiftUI, GitHub, macOS, QA, API, README, and Mytool stayed ready.",
            protectedTerms: ["Mytool"]
        )
        == "We finished early Sarah met Google on Monday SwiftUI, GitHub, macOS, QA API README and Mytool stayed ready"
    )

    // Currency, URLs, abbreviations, exclamations, and clear question/answer boundaries are preserved.
    #expect(
        HexRepunctuationPreparer.prepare(
            "That costs $5.50. See https://example.com. Dr. Rivera said this looks great! Did you check the logs? I think so. Did you push the PR? Yes, it is green."
        )
        == "That costs $5.50. See https://example.com. Dr. Rivera said this looks great! Did you check the logs? I think so. Did you push the PR? Yes it is green"
    )

    // Numbered list prefix at line start is preserved.
    #expect(
        HexRepunctuationPreparer.prepare("1. First item.\n2. Second item.")
        == "1. First item\n2. Second item"
    )

    // Terminal punctuation restoration handles prose, exclamations, currency, lists, and URLs.
    #expect(
        HexRepunctuationPreparer.restoreTerminalPunctuation(
            "That costs $5.50",
            rawInput: "That costs $5.50."
        )
        == "That costs $5.50."
    )
    #expect(
        HexRepunctuationPreparer.restoreTerminalPunctuation(
            "This looks great",
            rawInput: "This looks great!"
        )
        == "This looks great!"
    )
    #expect(
        HexRepunctuationPreparer.restoreTerminalPunctuation(
            "We must ship:\n1. logs\n2. bugs",
            rawInput: "We must ship one logs two bugs."
        )
        == "We must ship:\n1. logs\n2. bugs"
    )
    #expect(
        HexRepunctuationPreparer.restoreTerminalPunctuation(
            "Visit https://example.com",
            rawInput: "Visit https://example.com."
        )
        == "Visit https://example.com"
    )
}

@Test func hybridPipelineRepunctuatesByDefaultAndRespectsPunctuationOff() async {
    actor Recorder {
        var seen: String?
        func record(_ value: String) { seen = value }
    }

    var onConfig = TextCleanupConfiguration.defaults
    onConfig.hexCleanupEnabled = true
    onConfig.punctuation = true

    let onRecorder = Recorder()
    let onResult = await HexHybridCleanupPipeline.clean(
        TranscriptInput(text: "Can we ship this today. With the new screens."),
        configuration: onConfig,
        isEnglishOnlyModel: true,
        protectedTerms: []
    ) { candidate, _ in
        await onRecorder.record(candidate)
        return candidate
    }
    let onSeen = await onRecorder.seen
    #expect(onSeen == "Can we ship this today with the new screens")
    #expect(onResult.text == "Can we ship this today with the new screens?")
    #expect(onResult.stats.punctuationEdits > 0)

    var offConfig = TextCleanupConfiguration.defaults
    offConfig.hexCleanupEnabled = true
    offConfig.punctuation = false

    let offRecorder = Recorder()
    let offResult = await HexHybridCleanupPipeline.clean(
        TranscriptInput(text: "Can we ship this today. With the new screens."),
        configuration: offConfig,
        isEnglishOnlyModel: true,
        protectedTerms: []
    ) { candidate, _ in
        await offRecorder.record(candidate)
        return candidate
    }
    let offSeen = await offRecorder.seen
    #expect(offSeen == "Can we ship this today. With the new screens.")
    #expect(offResult.text == "Can we ship this today. With the new screens.")
}
