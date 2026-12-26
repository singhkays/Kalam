import Testing
import KalamTextEngine

@Test func ultraRequiresDistinctScripts() {
    #expect(UltraScriptEvidence.nonLatinOnly("Добрий день!"))
    #expect(UltraScriptEvidence.nonLatinOnly("Καλημέρα!"))
    #expect(!UltraScriptEvidence.nonLatinOnly("Hello κόσμε"))
    #expect(!UltraScriptEvidence.nonLatinOnly("42!"))
    #expect(UltraScriptEvidence.latinPhrase("Café tomorrow!"))
    #expect(!UltraScriptEvidence.latinPhrase("Добрий день!"))
    #expect(!UltraScriptEvidence.latinPhrase("Hello κόσμε"))
    #expect(!UltraScriptEvidence.latinPhrase("Yeah."))
}

@Test func gapInsertionRequiresAlignedWordsAndMonotoneTimes() {
    let first = TranscriptTiming(piece: "bon", start: 0, end: 1)
    let last = TranscriptTiming(piece: "jour", start: 4, end: 5)
    let phrase = TranscriptTiming(piece: "Hello there", start: 0, end: 1)
    let split = UltraGapInsertion.insert(
        into: ("bonjour", [first, last]), at: 1, phrase: ("Hello there", [phrase]), offset: 1, duration: 3)
    #expect(split == nil)
    let invalid = UltraGapInsertion.insert(
        into: ("bon", [first]), at: 1,
        phrase: ("Hello there", [TranscriptTiming(piece: "Hello", start: 1, end: 2),
                                 TranscriptTiming(piece: " there", start: 0, end: 1)]),
        offset: 1, duration: 3)
    #expect(invalid == nil)
}
