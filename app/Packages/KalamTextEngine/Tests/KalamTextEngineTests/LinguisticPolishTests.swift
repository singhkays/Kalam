import Testing
@testable import KalamTextEngine

struct LinguisticPolishTests {
    var engine = TextCleanupEngine()
    var config = TextCleanupConfiguration.defaults

    init() {
        engine.repairSentenceBoundaries = true
        engine.linguisticPolish = true
    }

    @Test(arguments: [
        ("We need to. Review the changes.", "We need to review the changes."),
        ("I want to. Keep the current model.", "I want to keep the current model."),
        ("I am trying to. Understand the problem.", "I am trying to understand the problem."),
        ("I’m going to. Send it now.", "I’m going to send it now.")
    ])
    func appleTaggerSupportsVerbAndObject(input: String, expected: String) {
        let result = engine.clean(input, configuration: config)
        #expect(result.text == expected)
        #expect(result.stats.sentenceBoundaryEdits == 1)
        #expect(result.stats.totalEdits == 1)
        #expect(engine.clean(result.text, configuration: config).stats.totalEdits == 0)
    }

    @Test(arguments: [
        "We need to. Review is tomorrow.", "I want to. Keep working.",
        "I want to. Review they will.", "We need to. Keep we must.",
        "I want to. Mark the task.", "I am trying to. Alice will help.",
        "I want to. REVIEW the changes.", "I want to. ReviewAPI is ready.",
        "We need to. Review.com is offline.", "We need to. Reviewing the changes.",
        "I know where to. Review the changes.", "I want to.\nReview the changes.",
        "I want to! Review the changes.", "We did what we had to. Review the changes."
    ])
    func preservesStops(input: String) {
        let baseline = TextCleanupEngine().clean(input, configuration: config)
        let result = engine.clean(input, configuration: config)
        #expect(result.text == baseline.text)
        #expect(result.stats.sentenceBoundaryEdits == 0)
    }

    @Test func requiresBothFlagsAndPunctuation() {
        let input = "We need to. Review the changes."
        var candidate = engine
        candidate.linguisticPolish = false
        #expect(candidate.clean(input, configuration: config).text == input)
        candidate = engine
        candidate.repairSentenceBoundaries = false
        #expect(candidate.clean(input, configuration: config).text == input)
        var options = config
        options.punctuation = false
        #expect(engine.clean(input, configuration: options).text == input)
        options.punctuation = true
        options.enabled = false
        #expect(engine.clean(input, configuration: options).text == input)
    }

    @Test func respectsChunkAndAcousticBoundaries() {
        let left = "We need to."
        let right = " Review the changes."
        let split = TranscriptInput(chunks: [(left, []), (right, [])])
        #expect(engine.clean(split, configuration: config).text == left + right)
        func timed(_ silence: Double) -> String {
            engine.clean(left + right, configuration: config, timings: [
                TranscriptTiming(piece: left, start: 0, end: 1),
                TranscriptTiming(piece: right, start: 1.1, end: 2, silenceBefore: silence)
            ]).text
        }
        #expect(timed(0.1) == "We need to review the changes.")
        #expect(timed(0.6) == left + right)
    }

    @Test func sharesOffsetsWithEarlierEditsAndRuleRepairs() {
        let input = TranscriptInput(chunks: [
            ("🎤 Please check. Whether this works.", []),
            ("Um, I want to. Keep the current model.", [])
        ])
        let result = engine.clean(input, configuration: config)
        #expect(result.text == "🎤 Please check whether this works. I want to keep the current model.")
        #expect(result.stats.sentenceBoundaryEdits == 2)
    }

    @Test(arguments: [
        ("We are looking for. A better approach.", "We are looking for a better approach."),
        ("I need to. Update the spec.", "I need to update the spec."),
        ("We were working with. A great team.", "We were working with a great team."),
        ("Wait for. The build to pass.", "Wait for the build to pass."),
        ("We shipped the fix and. The tests passed.", "We shipped the fix and the tests passed."),
        ("It happened because. The cache expired.", "It happened because the cache expired."),
        ("Check the. Remaining build warnings.", "Check the remaining build warnings."),
        ("Review our. Latest release notes.", "Review our latest release notes.")
    ])
    func repairsDanglingPrepositionDeterminerAndConjunctionPeriods(input: String, expected: String) {
        let result = engine.clean(input, configuration: config)
        #expect(result.text == expected)
        #expect(result.stats.sentenceBoundaryEdits == 1)
        #expect(engine.clean(result.text, configuration: config).stats.sentenceBoundaryEdits == 0)
    }

    @Test(arguments: [
        ("Send it to. Alice tomorrow.", "Send it to Alice tomorrow."),
        ("We are looking for. Tokyo hotels.", "We are looking for Tokyo hotels."),
        ("We are working with. Swift today.", "We are working with Swift today."),
        ("Waiting for. I think the build.", "Waiting for I think the build.")
    ])
    func preservesProperNounsBrandsAndIOnDanglingPeriodJoin(input: String, expected: String) {
        let result = engine.clean(input, configuration: config)
        #expect(result.text == expected)
        #expect(result.stats.sentenceBoundaryEdits == 1)
    }

    @Test func preservesCustomDictionaryLeadingWordOnDanglingPeriodJoin() {
        var customEngine = engine
        customEngine.protectedLeadingWords = ["customtool"]
        let result = customEngine.clean("We are working with. CustomTool today.", configuration: config)
        #expect(result.text == "We are working with CustomTool today.")
        #expect(result.stats.sentenceBoundaryEdits == 1)
    }

    @Test(arguments: [
        "What are you looking for. That sounds great.",
        "Where are you from. Nice to meet you.",
        "Log in. Then restart the app.",
        "Turn it on. It should boot now.",
        "Put it in. Close the lid.",
        "Check it out. We can ship tomorrow.",
        "Yes I can. Let's do it.",
        "Meet on Dec. 24. Next week.",
        "See Dr. Smith today.",
        "We are looking for. Then we ship."
    ])
    func blocksPhrasalVerbsWhStrandingEllipsisAndProtectedSpans(input: String) {
        let result = engine.clean(input, configuration: config)
        #expect(result.text == input)
        #expect(result.stats.sentenceBoundaryEdits == 0)
    }

    @Test func respectsEmojiOffsetsChunkBoundariesAndAcousticPausesForDanglingWords() {
        let emoji = "🎤 We are looking for. A better approach."
        #expect(engine.clean(emoji, configuration: config).text == "🎤 We are looking for a better approach.")

        let left = "We are looking for."
        let right = " A better approach."
        let split = TranscriptInput(chunks: [(left, []), (right, [])])
        #expect(engine.clean(split, configuration: config).text == left + right)

        func timed(_ silence: Double) -> String {
            engine.clean(left + right, configuration: config, timings: [
                TranscriptTiming(piece: left, start: 0, end: 1),
                TranscriptTiming(piece: right, start: 1.1, end: 2, silenceBefore: silence)
            ]).text
        }
        #expect(timed(0.1) == "We are looking for a better approach.")
        #expect(timed(0.6) == left + right)

        let invalidated = "We are looking for. Scratch that. A better approach."
        let invalidResult = engine.clean(invalidated, configuration: config)
        #expect(invalidResult.stats.sentenceBoundaryEdits == 0)
        #expect(invalidResult.text == "A better approach.")
    }
}
