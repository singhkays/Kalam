import Foundation
import Testing
@testable import KalamTextEngine

@Suite("PauseSeamPlannerTests")
struct PauseSeamPlannerTests {
    @Test("endsInQuestion recognizes question marks with trailing quotes/brackets and rejects URLs/statements")
    func endsInQuestionCases() {
        #expect(PauseSeamPlanner.endsInQuestion("Are you sure?"))
        #expect(PauseSeamPlanner.endsInQuestion("Are you sure?   "))
        #expect(PauseSeamPlanner.endsInQuestion("准备好了吗？"))
        #expect(PauseSeamPlanner.endsInQuestion("He asked \"why?\""))
        #expect(PauseSeamPlanner.endsInQuestion("He asked “why?”"))
        #expect(PauseSeamPlanner.endsInQuestion("(really?)"))
        #expect(PauseSeamPlanner.endsInQuestion("他说「真的吗？」"))

        #expect(!PauseSeamPlanner.endsInQuestion("Done."))
        #expect(!PauseSeamPlanner.endsInQuestion("Great!"))
        #expect(!PauseSeamPlanner.endsInQuestion("Just a phrase"))
        #expect(!PauseSeamPlanner.endsInQuestion("See https://example.com/?a=1"))
        #expect(!PauseSeamPlanner.endsInQuestion("https://example.com/search?q=test"))
        #expect(!PauseSeamPlanner.endsInQuestion(""))
        #expect(!PauseSeamPlanner.endsInQuestion("   \n\t  "))
    }

    @Test("No question chunks yields empty plan")
    func noQuestionChunks() {
        let pieces = [
            SealedChunkDescriptor(sampleRange: 0..<80_000, text: "First sentence."),
            SealedChunkDescriptor(sampleRange: 80_000..<160_000, text: "Second sentence.")
        ]
        let plan = PauseSeamPlanner.plan(
            pieces: pieces,
            committedSampleOffset: 160_000,
            clipSampleCount: 220_000,
            hasSpokenTail: true
        )
        #expect(!plan.hasSeams)
        #expect(plan.interiorWindows.isEmpty)
        #expect(plan.tailWindow == nil)
        #expect(plan.tailStartSample == 160_000)
        #expect(plan.prefixPieceCount == 2)
    }

    @Test("Interior question chunk contiguous with next chunk creates one interior window")
    func interiorQuestionWindow() {
        let pieces = [
            SealedChunkDescriptor(sampleRange: 0..<80_000, text: "Do you know if we should?"),
            SealedChunkDescriptor(sampleRange: 80_000..<160_000, text: "Ship it today.")
        ]
        let plan = PauseSeamPlanner.plan(
            pieces: pieces,
            committedSampleOffset: 160_000,
            clipSampleCount: 200_000,
            hasSpokenTail: false
        )
        #expect(plan.hasSeams)
        #expect(plan.interiorWindows == [
            SeamWindow(pieceIndices: 0..<2, sampleRange: 0..<160_000, absorbsTail: false)
        ])
        #expect(plan.tailWindow == nil)
        #expect(plan.tailStartSample == 160_000)
        #expect(plan.prefixPieceCount == 2)
    }

    @Test("Last chunk question with spoken tail creates merged tail window")
    func lastChunkQuestionWithSpokenTail() {
        let pieces = [
            SealedChunkDescriptor(sampleRange: 0..<80_000, text: "Earlier context."),
            SealedChunkDescriptor(sampleRange: 80_000..<160_000, text: "Should we wait?")
        ]
        let plan = PauseSeamPlanner.plan(
            pieces: pieces,
            committedSampleOffset: 160_000,
            clipSampleCount: 220_000,
            hasSpokenTail: true
        )
        #expect(plan.hasSeams)
        #expect(plan.interiorWindows.isEmpty)
        #expect(plan.tailWindow == SeamWindow(
            pieceIndices: 1..<2,
            sampleRange: 80_000..<220_000,
            absorbsTail: true
        ))
        #expect(plan.tailStartSample == 80_000)
        #expect(plan.prefixPieceCount == 1)
    }

    @Test("Last chunk question with silent tail produces no seam window")
    func lastChunkQuestionWithSilentTail() {
        let pieces = [
            SealedChunkDescriptor(sampleRange: 0..<80_000, text: "Earlier context."),
            SealedChunkDescriptor(sampleRange: 80_000..<160_000, text: "Is that okay?")
        ]
        let plan = PauseSeamPlanner.plan(
            pieces: pieces,
            committedSampleOffset: 160_000,
            clipSampleCount: 220_000,
            hasSpokenTail: false
        )
        #expect(!plan.hasSeams)
        #expect(plan.interiorWindows.isEmpty)
        #expect(plan.tailWindow == nil)
        #expect(plan.tailStartSample == 160_000)
        #expect(plan.prefixPieceCount == 2)
    }

    @Test("Consecutive question chunks merge into one interior window")
    func consecutiveQuestionsMergeInterior() {
        let pieces = [
            SealedChunkDescriptor(sampleRange: 0..<80_000, text: "First?"),
            SealedChunkDescriptor(sampleRange: 80_000..<160_000, text: "Second?"),
            SealedChunkDescriptor(sampleRange: 160_000..<240_000, text: "Third.")
        ]
        let plan = PauseSeamPlanner.plan(
            pieces: pieces,
            committedSampleOffset: 240_000,
            clipSampleCount: 280_000,
            hasSpokenTail: false
        )
        #expect(plan.interiorWindows == [
            SeamWindow(pieceIndices: 0..<3, sampleRange: 0..<240_000, absorbsTail: false)
        ])
        #expect(plan.tailWindow == nil)
        #expect(plan.prefixPieceCount == 3)
    }

    @Test("Consecutive question chunks plus spoken tail merge into one tail window")
    func consecutiveQuestionsMergeIntoTail() {
        let pieces = [
            SealedChunkDescriptor(sampleRange: 0..<80_000, text: "First?"),
            SealedChunkDescriptor(sampleRange: 80_000..<160_000, text: "Second?")
        ]
        let plan = PauseSeamPlanner.plan(
            pieces: pieces,
            committedSampleOffset: 160_000,
            clipSampleCount: 220_000,
            hasSpokenTail: true
        )
        #expect(plan.interiorWindows.isEmpty)
        #expect(plan.tailWindow == SeamWindow(
            pieceIndices: 0..<2,
            sampleRange: 0..<220_000,
            absorbsTail: true
        ))
        #expect(plan.tailStartSample == 0)
        #expect(plan.prefixPieceCount == 0)
    }

    @Test("Non-contiguous gaps do not merge across silent chunks")
    func nonContiguousGapPreventsMerge() {
        let pieces = [
            SealedChunkDescriptor(sampleRange: 0..<80_000, text: "Wait?"),
            // Gap 80_000..<160_000 represents a silent .noSpeech chunk.
            SealedChunkDescriptor(sampleRange: 160_000..<240_000, text: "Later question?")
        ]
        let plan = PauseSeamPlanner.plan(
            pieces: pieces,
            committedSampleOffset: 300_000, // Gap before committed offset too.
            clipSampleCount: 360_000,
            hasSpokenTail: true
        )
        #expect(!plan.hasSeams)
        #expect(plan.interiorWindows.isEmpty)
        #expect(plan.tailWindow == nil)
        #expect(plan.tailStartSample == 300_000)
        #expect(plan.prefixPieceCount == 2)
    }

    @Test("maxSeamSamples cap keeps earlier window closed with zero overlap and skips oversized pairs")
    func maxSeamSamplesCapEnforced() {
        let pieces = [
            SealedChunkDescriptor(sampleRange: 0..<100_000, text: "First?"),
            SealedChunkDescriptor(sampleRange: 100_000..<200_000, text: "Second?"),
            SealedChunkDescriptor(sampleRange: 200_000..<300_000, text: "Third.")
        ]
        let capped = PauseSeamPlanner.plan(
            pieces: pieces,
            committedSampleOffset: 300_000,
            clipSampleCount: 300_000,
            hasSpokenTail: false,
            maxSeamSamples: 220_000
        )
        #expect(capped.interiorWindows == [
            SeamWindow(pieceIndices: 0..<2, sampleRange: 0..<200_000, absorbsTail: false)
        ])

        let tooSmallCap = PauseSeamPlanner.plan(
            pieces: pieces,
            committedSampleOffset: 300_000,
            clipSampleCount: 300_000,
            hasSpokenTail: false,
            maxSeamSamples: 150_000
        )
        #expect(!tooSmallCap.hasSeams)
    }

    @Test("Invalid or out-of-bounds spans yield defensive empty plan")
    func invalidSpansReturnEmptyPlan() {
        let overlapping = [
            SealedChunkDescriptor(sampleRange: 0..<100_000, text: "First?"),
            SealedChunkDescriptor(sampleRange: 50_000..<150_000, text: "Second.")
        ]
        let plan1 = PauseSeamPlanner.plan(
            pieces: overlapping,
            committedSampleOffset: 150_000,
            clipSampleCount: 200_000,
            hasSpokenTail: false
        )
        #expect(!plan1.hasSeams)

        let pastClip = [
            SealedChunkDescriptor(sampleRange: 0..<250_000, text: "First?")
        ]
        let plan2 = PauseSeamPlanner.plan(
            pieces: pastClip,
            committedSampleOffset: 200_000,
            clipSampleCount: 200_000,
            hasSpokenTail: true
        )
        #expect(!plan2.hasSeams)
    }

    @Test("needsTailSpeechProbe requires trailing question touching committed offset with remaining audio")
    func needsTailSpeechProbeCases() {
        let q = [SealedChunkDescriptor(sampleRange: 0..<80_000, text: "Ready?")]
        let stmt = [SealedChunkDescriptor(sampleRange: 0..<80_000, text: "Ready.")]

        #expect(PauseSeamPlanner.needsTailSpeechProbe(pieces: q, committedSampleOffset: 80_000, clipSampleCount: 120_000))
        #expect(!PauseSeamPlanner.needsTailSpeechProbe(pieces: q, committedSampleOffset: 80_000, clipSampleCount: 80_000))
        #expect(!PauseSeamPlanner.needsTailSpeechProbe(pieces: q, committedSampleOffset: 100_000, clipSampleCount: 120_000))
        #expect(!PauseSeamPlanner.needsTailSpeechProbe(pieces: stmt, committedSampleOffset: 80_000, clipSampleCount: 120_000))
        #expect(!PauseSeamPlanner.needsTailSpeechProbe(pieces: [], committedSampleOffset: 0, clipSampleCount: 120_000))
    }
}
