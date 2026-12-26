import Testing
import KalamTextEngine

@Test func greekSigmaBoundaryModel() {
    for aligned in [false, true] {
        for word in ["καλό", "καλός", "πριν"] {
            for competing in [false, true] {
                for burst in [false, true] {
                    let next = competing ? " σου" : " μου"
                    let pieces = [TranscriptTiming(piece: word, start: 0, end: 0.4, silenceBefore: 1),
                                  TranscriptTiming(piece: next, start: 0.5, end: 0.8)]
                    let original = word + next + (aligned ? "" : ".")
                    let output = GreekFinalSigma.restore(text: original, timings: pieces) { window in
                        burst && window.contains(0.4)
                    }
                    let insert = aligned && word == "καλό" && burst && !competing
                    #expect((output?.text ?? original) == (insert ? "καλός" + next : original))
                    if let output {
                        #expect(output.timings.first?.silenceBefore == 1)
                        #expect(output.timings.first?.end == 0.4)
                        #expect(GreekFinalSigma.restore(text: output.text, timings: output.timings) { window in
                            burst && window.contains(0.4)
                        } == nil)
                    }
                }
            }
        }
    }
}

@Test func greekSigmaPreservesPunctuationAndOtherScripts() {
    let parts = ["  Test ", "κα", "λό!", " Мир 42"]
    let tokens = parts.map { TranscriptTiming(piece: $0, start: 0, end: 0.5) }
    let output = GreekFinalSigma.restore(text: "Test καλό! Мир 42", timings: tokens) { _ in true }
    #expect(output?.text == "Test καλός! Мир 42")
    #expect(output?.timings.map(\.piece) == ["  Test ", "κα", "λός!", " Мир 42"])
}

@Test func oneBurstCannotSupplyTwoEndings() {
    let tokens = [TranscriptTiming(piece: "καιρό", start: 0, end: 0.4),
                  TranscriptTiming(piece: " μέρα", start: 0.48, end: 0.56)]
    let output = GreekFinalSigma.restore(text: "καιρό μέρα", timings: tokens) { $0.contains(0.54) }
    #expect(output?.text == "καιρός μέρα")
    if let output {
        #expect(GreekFinalSigma.restore(text: output.text, timings: output.timings) { $0.contains(0.54) } == nil)
    }
}
