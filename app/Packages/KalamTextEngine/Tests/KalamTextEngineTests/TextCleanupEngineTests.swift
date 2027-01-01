import Testing
import Foundation
@testable import KalamTextEngine

@Test func fillerRemovalStandaloneAndMultiWord() {
    let result = TextCleanupEngine().clean("um I think we should, you know, ship this", configuration: config())
    #expect(!result.text.lowercased().contains("um"))
    #expect(!result.text.lowercased().contains("you know"))
    #expect(result.stats.fillerRemovals >= 2)
}

@Test func fillerRemovalDoesNotTouchEmbeddedWords() {
    let result = TextCleanupEngine().clean("aluminum forum summary", configuration: config())
    #expect(result.text == "aluminum forum summary")
}

@Test func fillerHeuristicDoesNotDeleteMum() {
    // "mum" was previously deleted because the old character-set heuristic
    // treated any token made only of {u,m} as a filler. "mum" is a real word.
    let result = TextCleanupEngine().clean("send it to mum", configuration: config())
    #expect(result.text == "send it to mum")
    #expect(result.stats.fillerRemovals == 0)
}

@Test func fillerHeuristicDoesNotDeleteHuh() {
    // "huh" was previously deleted by the same heuristic ({u,h} variant).
    let result = TextCleanupEngine().clean("huh that works", configuration: config())
    #expect(result.text == "huh that works")
    #expect(result.stats.fillerRemovals == 0)
}

@Test func fillerHeuristicStillDeletesRealFillers() {
    // Regression: ensure the allow-list still catches real fillers.
    let result = TextCleanupEngine().clean("um I think uh we should", configuration: config())
    #expect(result.text == "I think we should")
    #expect(result.stats.fillerRemovals >= 2)
}

@Test(arguments: [
    ("Um, I think, uh, we should ship it.", "I think we should ship it.", 2),
    ("We should, you know, ship it.", "We should ship it.", 1),
    ("If it works, uh ship it.", "If it works, ship it.", 1),
    ("Keep this. Um, Ship it; log the result.", "Keep this. Ship it; log the result.", 1),
    ("Um, uh, ship it.", "ship it.", 2),
    ("Ship it uh.", "Ship it.", 1),
    ("Um, Ship it!", "Ship it!", 1)
])
func fillerRemovalDropsOnlyFillerCommas(input: String, expected: String, count: Int) {
    let result = TextCleanupEngine().clean(input, configuration: config())
    #expect(result.text == expected)
    #expect(result.stats.fillerRemovals == count)
}

@Test func backtrackScratchThatRemovesPriorClause() {
    let result = TextCleanupEngine().clean("send this now scratch that send it tomorrow", configuration: config())
    #expect(result.text == "send it tomorrow")
    #expect(result.stats.backtrackEdits > 0)
}

@Test(arguments: [
    ("Send it today. Scratch that. Send it tomorrow.", "Send it tomorrow.", 1),
    ("Send it today scratch that. Send it tomorrow.", "Send it tomorrow.", 1),
    ("Keep this. Send it today. Scratch that, send it tomorrow.", "Keep this. send it tomorrow.", 1),
    ("keep this. send it today. scratch that. send it tomorrow.", "keep this. send it tomorrow.", 1),
    ("Keep this. Send it today! Scratch that.", "Keep this.", 1),
    ("Keep this; send it today. Scratch that. Send it tomorrow.", "Keep this; Send it tomorrow.", 1),
    ("Keep this. Use v1.2. Scratch that. Use v1.3.", "Keep this. Use v1.3.", 1),
    ("Keep this. Ask Dr. Rivera. Scratch that. Ask Sam.", "Keep this. Ask Sam.", 1),
    ("Keep this. Send it today — scratch that — send it tomorrow.", "Keep this. send it tomorrow.", 1),
    ("Send it today - scratch that - send it tomorrow.", "send it tomorrow.", 1),
    ("Keep this. Send it today. Scratch that. Delete that. Send it tomorrow.", "Keep this. Send it tomorrow.", 2),
    ("Keep this. Send it today. Scratch that. Send it Monday. Scratch that. Send it Friday.", "Keep this. Send it Friday.", 2),
    ("Keep this.\nScratch that. Send it tomorrow.", "Keep this.\nSend it tomorrow.", 1),
    ("We scratched that plan. Send it tomorrow.", "We scratched that plan. Send it tomorrow.", 0),
    ("plan is one get the logs two check the output. Scratch that. Two investigate the crash three ship the fix",
     "plan is:\n1. get the logs\n2. investigate the crash\n3. ship the fix", 1)
])
func backtrackRespectsCuePunctuation(input: String, expected: String, count: Int) {
    let result = TextCleanupEngine().clean(input, configuration: config())
    #expect(result.text == expected)
    #expect(result.stats.backtrackEdits == count)
}

@Test func backtrackCueWithFollowingWordsDoesNotCrossSentenceBoundary() {
    let result = TextCleanupEngine().clean("Keep this. Delete that file.", configuration: config())
    #expect(result.text.hasPrefix("Keep this."))
}

@Test func backtrackNoCueDoesNotDestroyNormalSentence() {
    // "no" is a common word in normal prose, not a correction cue.
    // Previously "no" was treated as a backtrack cue, which deleted the
    // preceding clause: "there is no way to do this" -> "way to do this".
    let result = TextCleanupEngine().clean("there is no way to do this", configuration: config())
    #expect(result.text == "there is no way to do this")
    #expect(result.stats.backtrackEdits == 0)
}

@Test func backtrackActuallyDoesNotDestroyNormalSentence() {
    // "actually" is also common in normal prose.
    let result = TextCleanupEngine().clean("actually that is correct", configuration: config())
    #expect(result.text == "actually that is correct")
    #expect(result.stats.backtrackEdits == 0)
}

@Test func backtrackNoCueDoesNotCancelNoProblemSentence() {
    // bare-no backtrack rule regression (user-reported on the v1.1 build): "no problem" at the end of a
    // sentence must not cancel the preceding clause.
    let result = TextCleanupEngine().clean("Yep, there is a roadmap meeting, so no problem", configuration: config())
    #expect(result.text.contains("no problem"))
    #expect(result.text.contains("roadmap meeting"))
    #expect(result.stats.backtrackEdits == 0)
}

@Test func backtrackNoCueDoesNotCancelContractedNoWay() {
    // bare-no backtrack rule regression: contraction variant of the existing "there is no way" pin.
    let result = TextCleanupEngine().clean("there's no way to do this for them", configuration: config())
    #expect(result.text.contains("no way to do this for them"))
    #expect(result.stats.backtrackEdits == 0)
}

@Test func numberedListFormatting() {
    let result = TextCleanupEngine().clean("plan is one gather logs two isolate bug three ship fix", configuration: config())
    #expect(result.text == "plan is:\n1. gather logs\n2. isolate bug\n3. ship fix")
    #expect(result.stats.listItemsFormatted == 3)
}

@Test func numberedListFormattingNumericMarkers() {
    let result = TextCleanupEngine().clean("1 item, 2 item, 3 item.", configuration: config())
    #expect(result.text == "1. item\n2. item\n3. item")
    #expect(result.stats.listItemsFormatted == 3)
}

@Test func numberedListFormattingPunctuation() {
    let result = TextCleanupEngine().clean("one item. two item. three item.", configuration: config())
    #expect(result.text == "1. item\n2. item\n3. item")
    #expect(result.stats.listItemsFormatted == 3)
}

@Test func numberedListFormattingNonSequential() {
    let result = TextCleanupEngine().clean("1 item 3 item", configuration: config())
    #expect(result.text == "1 item 3 item")
    #expect(result.stats.listItemsFormatted == 0)
}

@Test func numberedListFormattingPreservesDictationWhenThirdItemIsInvalid() {
    let longItem = "this item has way too many words to be a valid list item because it exceeds the twenty word limit set by the code"
    let input = "plan is one first valid item two second valid item three \(longItem) four fourth valid item"
    let result = TextCleanupEngine().clean(input, configuration: config())
    #expect(result.text == input)
    #expect(result.stats.listItemsFormatted == 0)
}

@Test func numberedListFormattingShortSequence() {
    let result = TextCleanupEngine().clean("1 short 2 test", configuration: config())
    #expect(result.text == "1. short\n2. test")
    #expect(result.stats.listItemsFormatted == 2)
}

@Test func numberedListFormattingLeavesDecimalOnePointTwoAlone() {
    // 2026-10-08: "How's the one point two release CI doing" became
    // "1. Point / 2. Release CI doing" — "one" + "point" is a decimal lead
    // for ITN ("1.2"), never a list marker.
    let result = TextCleanupEngine().clean("How's the one point two release CI doing", configuration: config())
    #expect(result.text == "How's the one point two release CI doing")
    #expect(result.stats.listItemsFormatted == 0)
}

@Test func numberedListFormattingLeavesBareDecimalAlone() {
    let result = TextCleanupEngine().clean("one point two", configuration: config())
    #expect(result.text == "one point two")
    #expect(result.stats.listItemsFormatted == 0)
}

@Test func numberedListFormattingLeavesVersionDecimalAlone() {
    let result = TextCleanupEngine().clean("version one point two is out", configuration: config())
    #expect(result.text == "version one point two is out")
    #expect(result.stats.listItemsFormatted == 0)
}

@Test func numberedListFormattingLeavesDotDecimalAlone() {
    let result = TextCleanupEngine().clean("one dot two", configuration: config())
    #expect(result.text == "one dot two")
    #expect(result.stats.listItemsFormatted == 0)
}

@Test func numberedListFormattingAllowsDemonstrativePronounItems() {
    // 2026-10-08: "One, let's do that. Two, let's not do that. Three, fix
    // that." never formatted — trailing "that" tripped the continuation guard
    // even though "let's do that" is a complete imperative.
    let result = TextCleanupEngine().clean("One, let's do that. Two, let's not do that. Three, fix that.", configuration: config())
    #expect(result.text == "1. let's do that\n2. let's not do that\n3. fix that")
    #expect(result.stats.listItemsFormatted == 3)
}

@Test func numberedListFormattingSkipsDanglingConjunction() {
    // The guard keeps working for genuinely incomplete items.
    let result = TextCleanupEngine().clean("One, pack socks and Two, bring boots", configuration: config())
    #expect(result.stats.listItemsFormatted == 0)
}

@Test func numberedListFormattingWithOutofSequenceNumbersAndLongPrefix() {
    let input = "From Hell to 1968 to Siri in 2011 we have come so far 1 computers now ununderstand 2 machines listen to words 3 voice controls the future in 20 thirty."
    let result = TextCleanupEngine().clean(input, configuration: config())
    let expected = """
From Hell to 1968 to Siri in 2011 we have come so far
1. computers now ununderstand
2. machines listen to words
3. voice controls the future in 20 thirty
"""
    #expect(result.text == expected)
    #expect(result.stats.listItemsFormatted == 3)
}

@Test func numberedListFormattingFalsePositives() {
    let input = "From Star Trek in 1966 to Siri in 2011 we have come far. One computers now understand. Two machines listen to words. Three voice controls the future in 2030. Four humanity speaks to AI at 5 billion devices worldwide."
    let result = TextCleanupEngine().clean(input, configuration: config())
    let expected = """
From Star Trek in 1966 to Siri in 2011 we have come far.
1. computers now understand
2. machines listen to words
3. voice controls the future in 2030
4. humanity speaks to AI at 5 billion devices worldwide
"""
    #expect(result.text == expected)
    #expect(result.stats.listItemsFormatted == 4)
}

@Test func numberedListFormattingDoesNotSplitCardinalNumbersInSentence() {
    let result = TextCleanupEngine().clean("I have one apple and two Apples and even three apple's", configuration: config())
    #expect(result.text == "I have one apple and two Apples and even three apple's")
    #expect(result.stats.listItemsFormatted == 0)
}

@Test func backtrackWithinListPreservesEarlierItems() {
    let input = "plan is one get the logs two check the scratch that two investigate the crash three ship the fix"
    let result = TextCleanupEngine().clean(input, configuration: config())
    #expect(result.text == "plan is:\n1. get the logs\n2. investigate the crash\n3. ship the fix")
    #expect(result.stats.backtrackEdits > 0)
    #expect(result.stats.listItemsFormatted == 3)
}

@Test func bareNoIsNotTreatedAsBacktrackCue() {
    // Bare "no" is common in normal prose — never a correction cue.
    let result = TextCleanupEngine().clean("book me tomorrow no book me Friday", configuration: config())
    #expect(result.text == "book me tomorrow no book me Friday")
    #expect(result.stats.backtrackEdits == 0)
}

@Test func punctuationNormalization() {
    let result = TextCleanupEngine().clean("hello ,world!!this is fine", configuration: config())
    #expect(result.text == "hello, world! this is fine")
    #expect(result.stats.punctuationEdits > 0)
}

// MARK: - decimal and time punctuation corruption: decimals, clock times, and versions must survive punctuation normalization

@Test func punctuationProtectsEmailAndURLWhileFixingSurroundingProse() {
    let url = "https://example.com:8080/a,b/c;d?q=x..y??z&next=x:y#tag"
    let input = "hello,world. Email:pat@example.com or see \(url). Thanks,friend."
    let expected = "hello, world. Email: pat@example.com or see \(url). Thanks, friend."
    let result = TextCleanupEngine().clean(input, configuration: config())
    #expect(result.text == expected)
    #expect(result.stats.punctuationEdits == 3)
}

@Test func punctuationDoesNotSplitDecimalsOrMoney() {
    let result = TextCleanupEngine().clean("it costs $3.50 today", configuration: config())
    #expect(result.text == "it costs $3.50 today")
}

@Test func punctuationDoesNotSplitVersionNumbers() {
    let result = TextCleanupEngine().clean("update to version 2.5 please", configuration: config())
    #expect(result.text == "update to version 2.5 please")
}

@Test func punctuationDoesNotSplitClockTimes() {
    let result = TextCleanupEngine().clean("meeting at 10:30 am", configuration: config())
    #expect(result.text == "meeting at 10:30 am")
}

@Test func punctuationStillFixesMissingSpaceBeforeDigitAfterWord() {
    // A period after a LETTER followed by a digit is still a real spacing error.
    let result = TextCleanupEngine().clean("step one.done5 items remain", configuration: config())
    #expect(result.text.contains("one. done"))
}

@Test func corpusSmokeSet() {
    for transcript in sampleCorpus {
        let result = TextCleanupEngine().clean(transcript, configuration: config())
        #expect(!result.text.isEmpty, "Unexpected empty output for: \(transcript)")
    }
}

@Test func configurationPersistenceRoundTrip() {
    let suiteName = "TextCleanupEngineTests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
        Issue.record("Unable to create isolated defaults suite")
        return
    }
    defer { defaults.removePersistentDomain(forName: suiteName) }

    // Legacy grammar-pass keys stored by older builds must be ignored cleanly.
    defaults.set("full", forKey: "textCleanup.grammarMode")
    defaults.set(250, forKey: "textCleanup.grammarTimeoutMs")

    var configuration = TextCleanupConfiguration.defaults
    configuration.enabled = false
    configuration.removeFillers = false
    configuration.backtrack = true
    configuration.listFormatting = false
    configuration.punctuation = true
    configuration.hexCleanupEnabled = true
    configuration.save(to: defaults)

    let loaded = TextCleanupConfiguration.load(from: defaults)
    #expect(loaded == configuration)
}

// MARK: - Helpers

private func config(
    enabled: Bool = true,
    removeFillers: Bool = true,
    backtrack: Bool = true,
    listFormatting: Bool = true,
    punctuation: Bool = true
) -> TextCleanupConfiguration {
    TextCleanupConfiguration(
        enabled: enabled,
        removeFillers: removeFillers,
        backtrack: backtrack,
        listFormatting: listFormatting,
        punctuation: punctuation
    )
}

private let sampleCorpus: [String] = [
    "um can you send that now",
    "uh please make a note for friday",
    "i mean i think this is fine",
    "you know we should ship today",
    "kind of feels risky",
    "sort of unclear right now",
    "actually update that deadline",
    "no move it to next week",
    "scratch that move it to Monday",
    "ignore that create a new ticket",
    "delete that add a reminder",
    "hello ,world!!this is fine",
    "one gather logs two isolate bug",
    "first draft proposal second review budget",
    "book me a flight to seattle",
    "book me a hotel in sf",
    "add a calendar event tomorrow",
    "reply to the latest email",
    "send status update to team",
    "share the document link",
    "open the pull request",
    "create a branch for fix",
    "run tests and post results",
    "ship the patch after review",
    "we need qa signoff",
    "mark this as blocked",
    "mark this as ready",
    "follow up with legal",
    "prepare the board summary",
    "schedule one on one",
    "queue release for tonight",
    "check logs for payment service",
    "check logs for auth service",
    "triage the incident quickly",
    "write a retro note",
    "capture action items",
    "capture open questions",
    "close stale issues",
    "update changelog now",
    "document the rollout steps",
    "run migration plan",
    "confirm rollback strategy",
    "alert support channel",
    "notify stakeholders",
    "publish release notes",
    "send invoice reminder",
    "confirm customer meeting",
    "follow up on proposal",
    "track weekly metrics",
    "summarize weekly metrics",
    "prepare demo script",
    "record product walkthrough",
    "send contract revision",
    "review security checklist",
    "validate backup restore",
    "update runbook entry",
    "move ticket to in progress",
    "move ticket to done",
    "create onboarding checklist",
    "draft hiring plan"
]

@Test(arguments: ["scratch", "ignore", "delete"])
func correctionKeepsEarlierSpeechAcrossPause(cue: String) {
    let timings = timedPieces(
        ["  Save", " the", " re", "port", " um", " book", " Friday", " \(cue)", " that", " book", " Monday "],
        pauseBefore: [5, 7]
    )
    let result = TextCleanupEngine().clean(
        " Save the report um book Friday \(cue) that book Monday ",
        configuration: config(), timings: timings
    )
    #expect(result.text == "Save the report book Monday")
    #expect(result.stats.backtrackEdits == 1)
}

@Test func pauseAloneDoesNotChangeText() {
    let text = "Save the report book Monday"
    let timings = timedPieces(["Save", " the", " report", " book", " Monday"], pauseBefore: [3])
    let result = TextCleanupEngine().clean(text, configuration: config(), timings: timings)
    #expect(result.text == text)
    #expect(result.stats.backtrackEdits == 0)
}

@Test func pauseInsideListItemPreservesWholeItemCorrection() {
    let pieces = ["plan", " is", " one", " get", " the", " logs", " two", " check", " this",
                  " scratch", " that", " two", " investigate", " the", " crash", " three", " ship", " the", " fix"]
    let result = TextCleanupEngine().clean(
        pieces.joined(), configuration: config(), timings: timedPieces(pieces, pauseBefore: [8])
    )
    #expect(result.text == "plan is:\n1. get the logs\n2. investigate the crash\n3. ship the fix")
}

@Test func missingAmbiguousAndInvalidTimingUseExistingCorrection() {
    let pieces = ["save", " the", " report", " book", " Friday", " scratch", " that", " book", " Monday"]
    let directCuePause = timedPieces(pieces, pauseBefore: [5])
    let adjacentPieces = timedPieces(pieces, pauseBefore: [])
    let mismatch = timedPieces(["save", " the", " report", " book", " Monday", " scratch", " that", " book", " Monday"], pauseBefore: [3])
    var invalid = timedPieces(pieces, pauseBefore: [3])
    invalid[3] = TranscriptTiming(piece: " book", start: .nan, end: 4)
    var reordered = timedPieces(pieces, pauseBefore: [3])
    reordered[4] = TranscriptTiming(piece: " Friday", start: 0.1, end: 0.2)

    for timings in [[], directCuePause, adjacentPieces, mismatch, invalid, reordered] {
        let result = TextCleanupEngine().clean(pieces.joined(), configuration: config(), timings: timings)
        #expect(result.text == "book Monday")
    }
}

@Test func pauseCapsPunctuatedCueAfterCommaWrappedFiller() {
    let pieces = ["Save", " the", " report", ",", " um", ",", " book", " Friday.",
                  " Scratch", " that.", " Book", " Monday."]
    let result = TextCleanupEngine().clean(
        pieces.joined(), configuration: config(), timings: timedPieces(pieces, pauseBefore: [6])
    )
    #expect(result.text == "Save the report Book Monday.")
    #expect(result.stats.backtrackEdits == 1)
}

@Test func pauseInsideSplitWordDoesNotCapCorrection() {
    let pieces = ["save", " the", " report", " book", " Fri", "day", " scratch", " that", " book", " Monday"]
    let result = TextCleanupEngine().clean(
        pieces.joined(), configuration: config(), timings: timedPieces(pieces, pauseBefore: [5])
    )
    #expect(result.text == "book Monday")
}

@Test func removedFillerAtPauseDoesNotErasePauseBoundary() {
    let pieces = ["Save", " the", " report", " you", " know", " book", " Friday",
                  " scratch", " that", " book", " Monday"]
    let result = TextCleanupEngine().clean(
        pieces.joined(), configuration: config(), timings: timedPieces(pieces, pauseBefore: [3])
    )
    #expect(result.text == "Save the report book Monday")
}

@Test func pauseOffsetsSurviveMultipleCorrections() {
    let pieces = ["Save", " the", " report", " book", " Friday", " scratch", " that",
                  " send", " the", " invoice", " call", " Taylor", " delete", " that", " call", " Sam"]
    let result = TextCleanupEngine().clean(
        pieces.joined(), configuration: config(), timings: timedPieces(pieces, pauseBefore: [3, 10])
    )
    #expect(result.text == "Save the report send the invoice call Sam")
    #expect(result.stats.backtrackEdits == 2)
}

@Test func chunkJoinTrimsEdgesAndDropsEmptyFragments() {
    let input = TranscriptInput(chunks: [("  Hello world. ", []), ("", []), (" \n ", []), ("How are you?  ", [])])
    #expect(input.text == "Hello world. How are you?")
    #expect(TranscriptInput(chunks: [("", []), ("   ", [])]).text.isEmpty)
}

@Test func chunkJoinOmitsSpaceBetweenSpacelessCJKChunksOnly() {
    let ja = TranscriptInput(chunks: [("  今日は ", []), ("", []), (" 晴れです  ", [])])
    #expect(ja.text == "今日は晴れです")

    let zh = TranscriptInput(chunks: [("你好，", []), ("世界！", [])])
    #expect(zh.text == "你好，世界！")

    let mixed = TranscriptInput(chunks: [("你好", []), ("world", []), ("こんにちは", [])])
    #expect(mixed.text == "你好 world こんにちは")
}

@Test func chunkedCorrectionKeepsPauseOffsetsAlignedAfterSpacelessCJKJoin() {
    let input = TranscriptInput(chunks: [
        ("今日は", []),
        ("晴れです", []),
        ("keep the notes book Friday scratch that call Sam", timedPieces(
            [" keep", " the", " notes", " book", " Friday", " scratch", " that", " call", " Sam"],
            pauseBefore: [3]
        ))
    ])

    #expect(input.text == "今日は晴れです keep the notes book Friday scratch that call Sam")
    let result = TextCleanupEngine().clean(input, configuration: config())

    #expect(result.text == "今日は晴れです keep the notes call Sam")
    #expect(result.stats.backtrackEdits == 1)
}

@Test func chunkedCorrectionUsesAlignedPausesWithLocalClocks() {
    let input = TranscriptInput(chunks: [
        ("  save the café  ", timedPieces([" wrong", " text"], pauseBefore: [1])),
        ("keep the notes book Friday scratch", timedPieces(
            [" keep", " the", " notes", " book", " Friday", " scratch"], pauseBefore: [3]
        )),
        ("that call Sam", timedPieces([" that", " call", " Sam"], pauseBefore: []))
    ])

    let result = TextCleanupEngine().clean(input, configuration: config())

    #expect(result.text == "save the café keep the notes call Sam")
    #expect(result.stats.backtrackEdits == 1)
}

@Test func chunkBoundaryDoesNotCreateARecognizedPause() {
    let tail = timedPieces([" book", " Friday", " scratch", " that", " call", " Sam"], pauseBefore: [])
        .map { TranscriptTiming(piece: $0.piece, start: $0.start + 4, end: $0.end + 4) }
    let input = TranscriptInput(chunks: [
        ("save the report", timedPieces([" save", " the", " report"], pauseBefore: [])),
        ("book Friday scratch that call Sam", tail)
    ])

    let result = TextCleanupEngine().clean(input, configuration: config())

    #expect(result.text == "call Sam")
    #expect(result.stats.backtrackEdits == 1)
}

private func timedPieces(_ pieces: [String], pauseBefore: Set<Int>) -> [TranscriptTiming] {
    var end = 0.0
    return pieces.enumerated().map { index, piece in
        let start = end + (pauseBefore.contains(index) ? 0.9 : 0.02)
        end = start + 0.15
        return TranscriptTiming(piece: piece, start: start, end: end)
    }
}

@Test func narrowSpokenChoiceCorrections() {
    let engine = TextCleanupEngine()
    for (spoken, intended) in [
        ("Use the north entrance, actually the south entrance.", "Use the south entrance."),
        ("Choose the white box, I mean the yellow box.", "Choose the yellow box."),
        ("Take the east route, actually, the west route!", "Take the west route!"),
        ("Select the blue folder, I mean the green folder.", "Select the green folder.")
    ] {
        let result = engine.clean(spoken, configuration: .defaults)
        #expect(result.text == intended)
        #expect(result.stats.backtrackEdits == 0)
        #expect(ValidationGate.verdict(raw: spoken, cleaned: result.text) == .accept)
    }
    for literal in ["I mean every word of it.", "I mean it.", "I mean what I said.",
                    "We actually need both files.", "The north gate, actually the south gate, was closed.",
                    "Use the red box, actually the blue folder.", "Do not use the east door, actually the west door.",
                    "Choose the first box, actually the second box.", "Use the north entrance, actually the south entrance is shut."] {
        #expect(engine.clean(literal, configuration: .defaults).text == literal)
    }
    var disabled = TextCleanupConfiguration.defaults
    disabled.backtrack = false
    let input = "Use the north entrance, actually the south entrance."
    #expect(engine.clean(input, configuration: disabled).text == input)
}

@Test func filenameExtensionsAreNotSentenceBreaks() {
    let engine = TextCleanupEngine.production()
    for name in ["buildIndex.swift", "README.md", "data.json", "sheet.csv"] {
        let raw = "Please rename the file to " + name + "."
        #expect(engine.clean(raw, configuration: .defaults).text == raw)
    }
    #expect(TextCleanupEngine().clean("First.Second", configuration: .defaults).text == "First. Second")
}

@Test func punctuationPreservesDotfilesAndMixedCaseExtensions() {
    let engine = TextCleanupEngine.production()
    for file in [".gitignore", ".env", ".env.local", ".github/workflows/release.yml",
                 ".config/karabiner", "README.MD", "PHOTO.JPG", "Kalam.dmg", "Cargo.toml",
                 "Kalam.xcodeproj", "Info.plist", "Kalam.app", "main.rs", "index.tsx",
                 "test.jsx", "run.sh", "archive.tar.Gz", "src/.hidden", "input.SwIfT"] {
        let input = "Please check \(file), then stop."
        #expect(engine.clean(input, configuration: .defaults).text == input)
    }
    #expect(TextCleanupEngine().clean("First.Second . Third,then go.", configuration: .defaults).text
        == "First. Second. Third, then go.")
}
