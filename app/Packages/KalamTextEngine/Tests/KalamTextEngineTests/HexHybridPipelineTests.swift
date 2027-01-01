import Foundation
import Testing
@testable import KalamTextEngine

@Test func postHexRespectsProtectedLowercaseTermsWhenPunctuationIsDisabled() {
    var configuration = TextCleanupConfiguration.defaults
    configuration.punctuation = false
    let input = "meet monday in tokyo"
    let engine = TextCleanupEngine.production(protectedLowercaseTerms: ["monday"])
    let result = engine.applyPostHexFormatting(input, originalInput: TranscriptInput(text: input),
                                                configuration: configuration, backtrackEdits: 0)
    #expect(result.text == "meet monday in Tokyo")
}

@Test func wave3BrandsAndListMarkers() {
    #expect(HexRepunctuationPreparer.prepare("1. Buy milk, 2. Call Sam.").contains("2. Call"))
    #expect(HexRepunctuationPreparer.prepare("I like Swift. Rust is fast.").contains("Rust"))
}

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

@Test func hybridKeepsPunctuationContextForCompleteProse() async {
    // The tagger uses punctuation at both ends of a sentence to decide
    // whether an opening clause is a false start.
    for input in [
        "Now, I remember the station, the bridge and the road home.",
        "After lunch, we visited Paris, Lyon and Nice.",
        "If they don't, we'll call tomorrow.",
    ] {
        let result = await HexHybridCleanupPipeline.clean(
            TranscriptInput(text: input), configuration: .defaults,
            isEnglishOnlyModel: true, protectedTerms: []
        ) { candidate, _ in
            #expect(candidate == input)
            return candidate
        }
        #expect(result.stats.hexCleanupApplied)
        #expect(result.text == input)
    }
}

@Test func hybridStillRepairsPausesInPunctuatedSpeech() async {
    let examples = [
        ("Um, I think we should, uh, leave.", "Um I think we should uh leave"),
        ("I called, but they didn't. Answer the phone.", "I called, but they didn't answer the phone"),
        ("We counted 1,200 pieces.", "We counted 1,200 pieces"),
        ("Meet at 9 AM, then at 11 AM.", "Meet at 9 AM then at 11 AM"),
        ("Can we ship today, please.", "Can we ship today, please"),
        ("Can we ship today, please? With the new screens?", "Can we ship today, please with the new screens"),
    ]
    for (input, expected) in examples {
        let result = await HexHybridCleanupPipeline.clean(
            TranscriptInput(text: input), configuration: .defaults,
            isEnglishOnlyModel: true, protectedTerms: []
        ) { candidate, _ in
            #expect(candidate == expected)
            return candidate
        }
        #expect(result.stats.hexCleanupApplied)
    }
}

@Test func repunctuationKeepsNumericAndCoordinatedListCommasAcrossPauses() {
    #expect(HexRepunctuationPreparer.prepare("In 2024, sales grew.") == "In 2024, sales grew")
    #expect(HexRepunctuationPreparer.prepare("After 12, we stopped.") == "After 12, we stopped")
    #expect(HexRepunctuationPreparer.prepare("In 2024, um, sales grew.") == "In 2024 um sales grew")
    #expect(HexRepunctuationPreparer.prepare("We need QA, API, and README updates. Before launch.")
        == "We need QA, API, and README updates before launch")
    #expect(HexRepunctuationPreparer.prepare("Try HTTP, HTTPS, or FTP. For now.")
        == "Try HTTP, HTTPS, or FTP for now")
}

@Test func repunctuationDistinguishesIndependentStatementsFromFragments() {
    #expect(HexRepunctuationPreparer.prepare("The build is ready. We can ship it.")
        == "The build is ready. We can ship it")
    #expect(HexRepunctuationPreparer.prepare("The build is ready. For the next step.")
        == "The build is ready for the next step")
    #expect(HexRepunctuationPreparer.prepare("The idea is that. We should wait.")
        == "The idea is that we should wait")
    #expect(HexRepunctuationPreparer.prepare("I think. We should wait.")
        == "I think we should wait")
    #expect(HexRepunctuationPreparer.prepare("When it is ready. We can ship it.")
        == "When it is ready we can ship it")
}

@Test func repunctuationKeepsNamesContractionsAndOpeningCommasAcrossPauses() {
    #expect(HexRepunctuationPreparer.prepare("Later, we visited Paris, Lyon, and Nice. With our cousins.")
        == "Later, we visited Paris, Lyon, and Nice with our cousins")
    #expect(HexRepunctuationPreparer.prepare("If they don't, we'll call. After work.")
        == "If they don't, we'll call after work")
    #expect(HexRepunctuationPreparer.prepare("If they don’t, we’ll call. After work.")
        == "If they don’t, we’ll call after work")
    #expect(HexRepunctuationPreparer.prepare("Maria, um, can you help?")
        == "Maria um can you help")
}

@Test func repunctuationDoesNotLockCommasAroundHesitations() {
    #expect(HexRepunctuationPreparer.prepare("Um, so I think we should, uh, ship the release tomorrow morning.")
        == "Um so I think we should uh ship the release tomorrow morning")
    #expect(HexRepunctuationPreparer.prepare("We can, UMM, ask mum, then go.")
        == "We can UMM ask mum, then go")
}

@Test func repunctuationKeepsInternalProseCommasForHex() {
    #expect(HexRepunctuationPreparer.prepare("Let's eat, Grandma.")
        == "Let's eat, Grandma")
    #expect(HexRepunctuationPreparer.prepare("When it rains, bring boots, gloves, and a coat.")
        == "When it rains, bring boots, gloves, and a coat")
    #expect(HexRepunctuationPreparer.prepare("I called, but they didn't. Answer the phone.")
        == "I called, but they didn't answer the phone")
    #expect(HexRepunctuationPreparer.prepare("I was saying,\nplease stop,")
        == "I was saying\nplease stop")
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

@Test func hybridFallsBackWhenTaggerDeletesLiteralVerb() async {
    var config = TextCleanupConfiguration.defaults
    config.hexCleanupEnabled = true
    let input = TranscriptInput(text: "I mean every word of it.")
    let result = await HexHybridCleanupPipeline.clean(
        input, configuration: config, isEnglishOnlyModel: true, protectedTerms: []
    ) { _, _ in "Every word of it." }
    #expect(result.text == input.text)
    #expect(!result.stats.hexCleanupApplied)
}

@Test func hybridRepairsRepeatedNounBeforeTaggingWithoutGateExemption() async {
    var config = TextCleanupConfiguration.defaults
    config.hexCleanupEnabled = true
    let result = await HexHybridCleanupPipeline.clean(
        TranscriptInput(text: "Choose the blue folder, I mean the green folder."),
        configuration: config, isEnglishOnlyModel: true, protectedTerms: []
    ) { text, _ in
        #expect(!text.lowercased().contains("blue"))
        return text
    }
    #expect(result.text == "Choose the green folder.")
    #expect(result.stats.backtrackEdits == 0)
    #expect(result.stats.hexCleanupApplied)
}

@Test func deterministicCorrectionsSurviveUnavailableHex() async {
    let cases = [
        ("You know the password already.", "You know the password already."),
        ("Do you know my address?", "Do you know my address?"),
        ("Bring the black bag, sorry, the brown bag.", "Bring the brown bag."),
        ("Take the blue coat, sorry, the red coat.", "Take the red coat."),
        ("Send it to Carlos, sorry, to Nina.", "Send it to Nina."),
        ("Forward this to Rina, sorry, to Mei.", "Forward this to Mei."),
        ("Book a table for four, no, for six.", "Book a table for six."),
        ("Reserve a table for 3, no, for 5.", "Reserve a table for 5."),
        ("Meet me on Sunday, I mean Saturday.", "Meet me on Saturday."),
        ("Meet us on Tuesday, I mean Friday.", "Meet us on Friday.")
    ]
    for (raw, expected) in cases {
        var config = TextCleanupConfiguration.defaults
        let plain = TextCleanupEngine.production().clean(raw, configuration: config)
        #expect(plain.text == expected)
        #expect(plain.stats.backtrackEdits == 0)
        #expect(ValidationGate.verdict(raw: raw, cleaned: plain.text) == .accept)
        config.hexCleanupEnabled = true
        let fallback = await HexHybridCleanupPipeline.clean(
            TranscriptInput(text: raw), configuration: config,
            isEnglishOnlyModel: true, protectedTerms: []
        ) { _, _ in nil }
        #expect(fallback.text == expected)
        #expect(!fallback.stats.hexCleanupApplied)
    }
}

@Test func deterministicCorrectionsLeaveAmbiguousCommandsAlone() {
    let engine = TextCleanupEngine()
    var config = TextCleanupConfiguration.defaults
    for input in [
        "Do not send it to Carlos, sorry, to Nina.", "Send it to Carlos, sorry, to nobody.",
        "Send it to Carlos, sorry, to Nina and Jo.", "I am sorry for the delay.",
        "Bring the black bag, sorry, the brown coat.", "Book a table for four, no, for six days.",
        "No, I cannot book that.", "We should, you know, ship it."
    ] {
        let expected = input.contains("you know") ? "We should ship it." : input
        #expect(engine.clean(input, configuration: config).text == expected)
    }
    config.backtrack = false
    config.removeFillers = false
    for input in ["Meet me on Sunday, I mean Saturday.", "Send it to Carlos, sorry, to Nina.",
                  "Book a table for four, no, for six.", "Bring the black bag, sorry, the brown bag."] {
        #expect(engine.clean(input, configuration: config).text == input)
    }
}

@Test func ambiguousCountsPreserveBothPhrasesBeforeHexAndInDeterministicCleanup() async {
    let engine = TextCleanupEngine.production()
    for input in [
        "Allow 12 calls a minute, make that 6 per client per day.",
        "Limit uploads to 40 files per day, make that 20 per user per week.",
        "The concert sold 500 tickets. Sorry, no, 400 tickets were refunded.",
        "There were not 500 people, sorry, no, 400 people.",
        "We expect 10 to 20 people, sorry, no, 30 people tomorrow.",
        "Limit traffic to ten calls a minute, make that five per client.",
        "Allow 12 requests a second, make that 6 per account.",
        "We spent about 2,500 pounds. Sorry, no, 2,300 pounds, on equipment.",
        "We sold 480 tickets, sorry, no, 440 tickets yesterday."
    ] {
        let result = engine.clean(input, configuration: .defaults)
        #expect(result.text == input)
        #expect(result.stats.backtrackEdits == 0)
        #expect(ValidationGate.verdict(raw: input, cleaned: result.text) == .accept)

        let hybrid = await HexHybridCleanupPipeline.clean(
            TranscriptInput(text: input), configuration: .defaults, isEnglishOnlyModel: true, protectedTerms: []
        ) { candidate, _ in
            // Allow punctuation preparation, but never drop either quantity before the model sees it.
            #expect(candidate == input || candidate == HexRepunctuationPreparer.prepare(input))
            return input
        }
        #expect(hybrid.stats.hexCleanupApplied)
        #expect(hybrid.text == input)
        #expect(hybrid.stats.backtrackEdits == 0)
    }
}

@Test func correctionGuardsKeepUnrelatedNumbers() {
    let engine = TextCleanupEngine()
    var config = TextCleanupConfiguration.defaults
    for input in [
        "Allow 12 calls a minute, make that 6 hours.",
        "Allow 12 calls a minute, make that 6 per second.",
        "Allow 12 calls a minute, make that 6 per hour.",
        "Allow 12 calls a minute, make that 6 per business day.",
        "Allow 12 calls a minute, make that twenty five per client.",
        "Allow 2.5 calls a minute, make that 3 per client.",
        "They spent 500 pounds, sorry, no, 400 euros.",
        "They spent 500 pounds, sorry, no, 400 poundsworth.",
        "They shipped 10–20 units, sorry, no, 40 units.",
        "They shipped 1/2 units, sorry, no, 40 units.",
        "I am sorry, no, the meeting is tomorrow."
    ] {
        #expect(engine.clean(input, configuration: config).text == input)
    }
    config.backtrack = false
    let input = "Allow 12 calls a minute, make that 6 per client."
    #expect(engine.clean(input, configuration: config).text == input)
}

@Test func questionBeforeRepeatedSubjectKeepsRestartContext() {
    #expect(HexRepunctuationPreparer.prepare("Can you help me? I plan I plan to finish soon.")
        == "Can you help me? I plan I plan to finish soon")
}

@Test func postHexRepairsPauseCommasWithoutRewritingListsOrQuestions() async {
    let afterHesitation = "So, I think we should wait."
    let hesitant = TranscriptInput(text: "Um, so I think we should, uh, wait.")
    #expect(EnglishSentencePolish.afterHex(afterHesitation, input: hesitant) == afterHesitation)
    let cases = [
        ("We met at, a small cafe.", "We met at a small cafe."),
        ("So, I sent it. So, we met at, the station.", "So, I sent it. So, we met at the station."),
        ("So, I called, and she answered.", "So, I called, and she answered."),
        ("So, I should leave?", "So, I should leave?"),
        ("So, if it rains, stay home.", "So, if it rains, stay home."),
        ("So, Maria, let's go.", "So, Maria, let's go."),
        ("We met at, ahem, the station.", "We met at, ahem, the station."),
        ("In 2024, we bought pens, ink, and paper.", "In 2024, we bought pens, ink, and paper."),
        ("`So, I sent it.`", "`So, I sent it.`")
    ]
    for (raw, expected) in cases {
        let input = TranscriptInput(text: raw)
        let polished = EnglishSentencePolish.afterHex(raw, input: input)
        #expect(polished == expected)
        #expect(EnglishSentencePolish.afterHex(polished, input: input) == expected)
        var config = TextCleanupConfiguration.defaults
        config.punctuation = false
        let result = await HexHybridCleanupPipeline.clean(
            input, configuration: config, isEnglishOnlyModel: true, protectedTerms: []
        ) { _, _ in raw }
        #expect(result.text == raw)
    }
}
