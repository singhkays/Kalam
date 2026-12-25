import Foundation
import Testing
@testable import KalamTextEngine

@Suite("ChunkTranscriptJoinerTests")
struct ChunkTranscriptJoinerTests {
    private func joinText(_ chunks: [String], protected: Set<String> = []) -> String {
        ChunkTranscriptJoiner.join(
            chunks.map { ($0, []) },
            protectedLeadingWords: protected
        ).text
    }

    private func timedPieces(_ pieces: [String], pauseBefore: Set<Int>) -> [TranscriptTiming] {
        var end = 0.0
        return pieces.enumerated().map { index, piece in
            let start = end + (pauseBefore.contains(index) ? 0.9 : 0.02)
            end = start + 0.15
            return TranscriptTiming(piece: piece, start: start, end: end)
        }
    }

    @Test("Mid-sentence bogus capitals lowercase across chunk boundaries")
    func midSentenceLowercasing() {
        #expect(joinText(["along the lines that they", "No longer allow it."])
            == "along the lines that they no longer allow it.")
        #expect(joinText(["let someone know", "In the right place."])
            == "let someone know in the right place.")
        #expect(joinText(["the big plan for", "Maybe you should."])
            == "the big plan for maybe you should.")
        #expect(joinText(["and then he said", "How will that work?"])
            == "and then he said how will that work?")
        #expect(joinText(["maybe store", "These best practices."])
            == "maybe store these best practices.")
        #expect(joinText(["comparing to the phone", "Various other things."])
            == "comparing to the phone various other things.")
        #expect(joinText(["he told me", "It's fine."])
            == "he told me it's fine.")
        #expect(joinText(["he said", "\"Yeah, sure.\""])
            == "he said \"yeah, sure.\"")
        #expect(joinText(["I said", "\"3 items\"."])
            == "I said \"3 items\".")
    }

    @Test("Sentence-ending boundaries preserve chunk-start capitals")
    func sentenceBoundariesPreserveCapitalization() {
        #expect(joinText(["finish the work.", "No longer needed."])
            == "finish the work. No longer needed.")
        #expect(joinText(["Is it done?", "No."])
            == "Is it done? No.")
        #expect(joinText(["we are done!", "Then we ship."])
            == "we are done! Then we ship.")
        #expect(joinText(["he said \"stop.\"", "Then left."])
            == "he said \"stop.\" Then left.")
        #expect(joinText(["完成了。", "No."])
            == "完成了。No.")
    }

    @Test("Protected tokens and Custom Dictionary words stay capitalized mid-sentence")
    func protectedTokensStayCapitalized() {
        #expect(joinText(["talk to", "I think so."]) == "talk to I think so.")
        #expect(joinText(["talk to", "I'm sure."]) == "talk to I'm sure.")
        #expect(joinText(["swap the", "API keys."]) == "swap the API keys.")
        #expect(joinText(["merge on", "GitHub later."]) == "merge on GitHub later.")
        #expect(joinText(["open it in", "OpenCode now."]) == "open it in OpenCode now.")
        #expect(joinText(["ask", "Alice about it."]) == "ask Alice about it.")
        #expect(joinText(["meet on", "Monday morning."]) == "meet on Monday morning.")
        #expect(joinText(["speak", "English only."]) == "speak English only.")
        #expect(joinText(["write it in", "Rust today."]) == "write it in Rust today.")
        #expect(joinText(["ship it in", "Swift soon."]) == "ship it in Swift soon.")
        #expect(joinText(["open", "Slack right now."]) == "open Slack right now.")
        #expect(joinText(["use", "Kalam every day."]) == "use Kalam every day.")
        #expect(joinText(["and", "Not yet."], protected: ["not"]) == "and Not yet.")
        #expect(joinText(["use", "Mint today."], protected: ["mint"]) == "use Mint today.")
    }

    @Test("CJK and punctuation boundary spacing omits bogus ASCII spaces")
    func cjkAndPunctuationSpacing() {
        #expect(joinText(["帮我把这个功能", "测试一下", "再合并"])
            == "帮我把这个功能测试一下再合并")
        #expect(joinText(["帮我把这个", "PR merge 一下"])
            == "帮我把这个 PR merge 一下")
        #expect(joinText(["Bonjour déjà vu.", "明天见 mañana."])
            == "Bonjour déjà vu. 明天见 mañana.")
        #expect(joinText(["hello", ", world"])
            == "hello, world")
        #expect(joinText(["  First.", "", " \n ", "Second.  "])
            == "First. Second.")
        #expect(joinText(["", "   "]).isEmpty)
    }

    @Test("Chunk boundaries preserve missing-period sentence starters and Title Case phrases")
    func preservesTitlesAndSentenceStarters() {
        // Real Parakeet v2 regressions observed on fluidaudio-vocab-pause-heavy:
        #expect(joinText(["welcome his Gospel", "Police Superintendent Chandra said."])
            == "welcome his Gospel Police Superintendent Chandra said.")
        #expect(joinText(["over the lazy dog", "Please schedule a meeting."])
            == "over the lazy dog Please schedule a meeting.")
        // Title Case phrase protection ("In Bruges", "Into the Wild"):
        #expect(joinText(["we watched", "In Bruges yesterday."])
            == "we watched In Bruges yesterday.")
        #expect(joinText(["I read", "Into the Wild last night."])
            == "I read Into the Wild last night.")
        // Control: pronoun I'm follower must NOT block lowercasing a conjunction.
        #expect(joinText(["we left", "Because I'm tired."])
            == "we left because I'm tired.")
    }

    @Test("Lowercased chunk start keeps aligned TranscriptTiming for pause-shortened backtrack")
    func lowercasedChunkStartKeepsTimingAlignment() {
        let config = TextCleanupConfiguration.defaults

        let chunk1 = ("we should", timedPieces([" we", " should"], pauseBefore: []))
        let chunk2 = (
            "And book Friday scratch that call Sam",
            timedPieces([" And", " book", " Friday", " scratch", " that", " call", " Sam"], pauseBefore: [1])
        )
        let input = TranscriptInput(chunks: [chunk1, chunk2])
        #expect(input.text == "we should and book Friday scratch that call Sam")

        let result = TextCleanupEngine().clean(input, configuration: config)
        #expect(result.text == "we should and call Sam")
        #expect(result.stats.backtrackEdits == 1)
    }

    @Test("Zero-space CJK chunk joins preserve exact TranscriptPauses baseOffset for later chunks")
    func cjkZeroSpaceJoinPreservesLaterPauseOffsets() {
        let config = TextCleanupConfiguration.defaults

        let input = TranscriptInput(chunks: [
            ("帮我把这个功能", []),
            ("测试一下", []),
            (
                "keep the notes book Friday scratch that call Sam",
                timedPieces([" keep", " the", " notes", " book", " Friday", " scratch", " that", " call", " Sam"], pauseBefore: [3])
            )
        ])
        #expect(input.text == "帮我把这个功能测试一下 keep the notes book Friday scratch that call Sam")

        let result = TextCleanupEngine().clean(input, configuration: config)
        #expect(result.text == "帮我把这个功能测试一下 keep the notes call Sam")
        #expect(result.stats.backtrackEdits == 1)
    }
}
