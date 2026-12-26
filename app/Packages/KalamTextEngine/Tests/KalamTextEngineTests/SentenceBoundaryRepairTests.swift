import Testing
@testable import KalamTextEngine

struct SentenceBoundaryRepairTests {
    var engine = TextCleanupEngine()
    var config = TextCleanupConfiguration.defaults

    init() {
        engine.repairSentenceBoundaries = true
    }

    @Test(arguments: [
        ("I was wondering. If we could improve this.", "I was wondering if we could improve this."),
        ("Can you check. Whether the build succeeded?", "Can you check whether the build succeeded?"),
        ("I think we should. Probably ship this tomorrow.", "I think we should probably ship this tomorrow."),
        ("The issue is that. The model is too slow.", "The issue is that the model is too slow."),
        ("Please verify. whether Alice agrees.", "Please verify whether Alice agrees.")
    ])
    func repairs(input: String, expected: String) {
        let result = engine.clean(input, configuration: config)
        #expect(result.text == expected)
        #expect(result.stats.sentenceBoundaryEdits == 1)
        #expect(result.stats.totalEdits == 1)
        #expect(engine.clean(result.text, configuration: config).stats.totalEdits == 0)
    }

    @Test(arguments: [
        "I know that. The build passed.", "We should. Alice will help.",
        "I was wondering. If.", "We should. Probably.com is live.",
        "Visit example.com/check. Whether this works is unclear.",
        "Check. IF we agree.", "Please check.\nWhether we agree matters.",
        "Can you check? Whether this works matters.", "See Dr. Smith.",
        "It worked. If you like it, keep it.", "We should. ProbablyAPI failed."
    ])
    func leavesStopsAlone(input: String) {
        let baseline = TextCleanupEngine().clean(input, configuration: config)
        let result = engine.clean(input, configuration: config)
        #expect(result.text == baseline.text)
        #expect(result.stats.sentenceBoundaryEdits == 0)
    }

    @Test func requiresOptInAndPunctuation() {
        let text = "Please check. Whether it works."
        #expect(TextCleanupEngine().clean(text, configuration: config).text == text)
        var options = config
        options.punctuation = false
        #expect(engine.clean(text, configuration: options).text == text)
        options.punctuation = true
        options.enabled = false
        #expect(engine.clean(text, configuration: options).text == text)
    }

    @Test func alignedTiming() {
        var options = config
        options.backtrack = false
        let text = "Please check. Whether it works."
        func edits(_ gap: Double, _ silence: Double?, piece: String = " Whether") -> Int {
            engine.clean(text, configuration: options, timings: [
                TranscriptTiming(piece: " Please check", start: 0, end: 1),
                TranscriptTiming(piece: ".", start: 1, end: 1.1),
                TranscriptTiming(piece: piece, start: 1.1 + gap, end: 2, silenceBefore: silence),
                TranscriptTiming(piece: " it works.", start: 2, end: 3)
            ]).stats.sentenceBoundaryEdits
        }
        #expect(edits(0.1, nil) == 1)
        #expect(edits(0.1, 0.1) == 1)
        #expect(edits(0.1, 0.5) == 0)
        #expect(edits(0.5, 0.1) == 0)
        #expect(edits(0.1, .nan) == 0)
        #expect(edits(.nan, nil) == 0)
        #expect(edits(0.1, nil, piece: " weather") == 0)
    }

    @Test func chunksAndPriorEdits() {
        let transcript = TranscriptInput(chunks: [
            ("🎤 Please check.", []),
            ("Whether we agree matters. Um, I was wondering. If you can help.", []),
            ("We should. Probably try.", [])
        ])
        let result = engine.clean(transcript, configuration: config)
        #expect(result.text == "🎤 Please check. Whether we agree matters. I was wondering if you can help. We should probably try.")
        #expect(result.stats.sentenceBoundaryEdits == 2)
    }

    @Test func pairedAlternativesRequireBothBoundaries() {
        let first = "We can learn from this."
        let second = " either using whatever model they're using for cleanup."
        let third = " or the macOS APIs we're using currently for polishing."
        let text = first + second + third
        let result = engine.clean(text, configuration: config)
        #expect(result.text == "We can learn from this either using whatever model they're using for cleanup or the macOS APIs we're using currently for polishing.")
        #expect(result.stats.sentenceBoundaryEdits == 2)
        let chunks = TranscriptInput(chunks: [(first + second, []), (third, [])])
        #expect(engine.clean(chunks, configuration: config).text == text)
        let timings = [
            TranscriptTiming(piece: first, start: 0, end: 1),
            TranscriptTiming(piece: second, start: 1.1, end: 2),
            TranscriptTiming(piece: third, start: 2.1, end: 3, silenceBefore: 0.6)
        ]
        #expect(engine.clean(text, configuration: config, timings: timings).text == text)
        for other in [
            first + second, first + third, first + " Either answer is fine. Or the team can vote.",
            first + " Either using a tool. Pause here. Or the team can vote."
        ] {
            #expect(engine.clean(other, configuration: config).text == other)
        }
    }

    @Test func correctionsRunBeforeRepair() {
        let text = "Please check. Whether it works. Scratch that. Try again."
        let result = engine.clean(text, configuration: config)
        #expect(result.text == "Please check. Try again.")
        #expect(result.stats.sentenceBoundaryEdits == 0)
    }
}
