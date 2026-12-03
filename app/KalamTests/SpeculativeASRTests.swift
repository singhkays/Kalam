import XCTest
import KalamTextEngine
@testable import Kalam_test

final class SpeculativeASRTests: XCTestCase {
    private func sine(amplitude: Float, seconds: Double, sampleRate: Int = 16_000) -> [Float] {
        let count = Int(Double(sampleRate) * seconds)
        return (0..<count).map { idx in
            let phase = 2 * Float.pi * 220 * Float(idx) / Float(sampleRate)
            return amplitude * sin(phase)
        }
    }

    func testShouldTriggerRequiresTrustedQuietTailAndBounds() {
        let trustedQuiet = PostRollDecision.KeyUpRingAnalysis(snrDb: 18, trailingQuietMs: 120)
        XCTAssertTrue(SpeculativeASRPolicy.shouldTrigger(
            capturedSamples: 16_000,
            lastSpeculatedSampleCount: nil,
            ringAnalysis: trustedQuiet,
            trustSnrDb: 12,
            isBluetooth: false
        ))

        // Duplicate sample count suppressed
        XCTAssertFalse(SpeculativeASRPolicy.shouldTrigger(
            capturedSamples: 16_000,
            lastSpeculatedSampleCount: 16_000,
            ringAnalysis: trustedQuiet,
            trustSnrDb: 12,
            isBluetooth: false
        ))

        // Bluetooth never triggers speculative decode
        XCTAssertFalse(SpeculativeASRPolicy.shouldTrigger(
            capturedSamples: 16_000,
            lastSpeculatedSampleCount: nil,
            ringAnalysis: trustedQuiet,
            trustSnrDb: 12,
            isBluetooth: true
        ))

        // Too short (< 0.5 s) or over single-window cap (> 15 s)
        XCTAssertFalse(SpeculativeASRPolicy.shouldTrigger(
            capturedSamples: 4_000,
            lastSpeculatedSampleCount: nil,
            ringAnalysis: trustedQuiet,
            trustSnrDb: 12,
            isBluetooth: false
        ))
        XCTAssertFalse(SpeculativeASRPolicy.shouldTrigger(
            capturedSamples: 250_000,
            lastSpeculatedSampleCount: nil,
            ringAnalysis: trustedQuiet,
            trustSnrDb: 12,
            isBluetooth: false
        ))

        // Low SNR or insufficient trailing quiet (< 80 ms)
        XCTAssertFalse(SpeculativeASRPolicy.shouldTrigger(
            capturedSamples: 16_000,
            lastSpeculatedSampleCount: nil,
            ringAnalysis: PostRollDecision.KeyUpRingAnalysis(snrDb: 8, trailingQuietMs: 140),
            trustSnrDb: 12,
            isBluetooth: false
        ))
        XCTAssertTrue(SpeculativeASRPolicy.shouldTrigger(
            capturedSamples: 16_000,
            lastSpeculatedSampleCount: nil,
            ringAnalysis: PostRollDecision.KeyUpRingAnalysis(snrDb: 18, trailingQuietMs: 80),
            trustSnrDb: 12,
            isBluetooth: false
        ))
        XCTAssertFalse(SpeculativeASRPolicy.shouldTrigger(
            capturedSamples: 16_000,
            lastSpeculatedSampleCount: nil,
            ringAnalysis: PostRollDecision.KeyUpRingAnalysis(snrDb: 18, trailingQuietMs: 60),
            trustSnrDb: 12,
            isBluetooth: false
        ))
    }

    func testCanReuseAcceptsQuietSuffixAndRejectsPostSnapshotSpeech() {
        var base = sine(amplitude: 0.4, seconds: 0.5)
        base.append(contentsOf: [Float](repeating: 0.0005, count: 2_400)) // 150 ms quiet tail
        let snapshotCount = base.count

        // Exact match
        XCTAssertTrue(SpeculativeASRPolicy.canReuse(snapshotSampleCount: snapshotCount, finalSamples: base))

        // Quiet room-tone suffix
        var quietExtended = base
        quietExtended.append(contentsOf: [Float](repeating: 0.0005, count: 800))
        XCTAssertTrue(SpeculativeASRPolicy.canReuse(snapshotSampleCount: snapshotCount, finalSamples: quietExtended))

        // Loud speech burst after snapshot
        var loudSpeechAfter = base
        loudSpeechAfter.append(contentsOf: sine(amplitude: 0.25, seconds: 0.04))
        XCTAssertFalse(SpeculativeASRPolicy.canReuse(snapshotSampleCount: snapshotCount, finalSamples: loudSpeechAfter))

        // Subtle speech-like burst (below 0.02 peak, above floor+3 dB) at snapshot boundary
        var subtleSpeechAfter = base
        subtleSpeechAfter.append(contentsOf: sine(amplitude: 0.018, seconds: 0.04))
        XCTAssertFalse(SpeculativeASRPolicy.canReuse(snapshotSampleCount: snapshotCount, finalSamples: subtleSpeechAfter))

        // Decaying phoneme right BEFORE snapshotCount followed by quiet suffix -> suffix-only canReuse accepts
        var decayingEdge = [Float](repeating: 0.0005, count: 3_200) // 200 ms room floor context
        decayingEdge.append(contentsOf: sine(amplitude: 0.4, seconds: 0.3))
        decayingEdge.append(contentsOf: sine(amplitude: 0.018, seconds: 0.02)) // ends right at snapshotCount
        let edgeSnapshotCount = decayingEdge.count
        var cleanSuffix = decayingEdge
        cleanSuffix.append(contentsOf: [Float](repeating: 0.0005, count: 640)) // 40 ms quiet post-roll
        XCTAssertTrue(SpeculativeASRPolicy.canReuse(snapshotSampleCount: edgeSnapshotCount, finalSamples: cleanSuffix))
    }

    func testChunkedPauseTrackerAccumulatesAcrossFullRingAndResetsOnSpeech() {
        var tracker = ChunkedASRPolicy.PauseTracker()
        // Initial 120 ms quiet at 100_000 samples anchors at 98_080.
        XCTAssertEqual(tracker.observe(capturedSamples: 100_000, committedOffset: 0, trailingQuietMs: 120), 120)
        // Ring fills (240+ ms) and keeps flowing: anchor stays fixed so duration grows past 256 ms.
        XCTAssertEqual(tracker.observe(capturedSamples: 104_480, committedOffset: 0, trailingQuietMs: 240), 400)
        // New speech resets the tracker.
        XCTAssertEqual(tracker.observe(capturedSamples: 105_000, committedOffset: 0, trailingQuietMs: 0), 0)
        XCTAssertNil(tracker.quietTailStartSample)
    }

    func testShouldSealChunkRespectsWiredFourSecondAndBluetoothSixSecondThresholds() {
        let trustedQuiet = PostRollDecision.KeyUpRingAnalysis(snrDb: 18, trailingQuietMs: 240)
        // Wired too short (< 4 s uncommitted)
        XCTAssertNil(ChunkedASRPolicy.shouldSealChunk(
            committedOffset: 0,
            capturedSamples: 48_000,
            sustainedQuietMs: 360,
            ringAnalysis: trustedQuiet,
            trustSnrDb: 12,
            isBluetooth: false,
            sealedChunkCount: 0
        ))
        // Wired pause too brief (< 320 ms)
        XCTAssertNil(ChunkedASRPolicy.shouldSealChunk(
            committedOffset: 0,
            capturedSamples: 72_000,
            sustainedQuietMs: 240,
            ringAnalysis: trustedQuiet,
            trustSnrDb: 12,
            isBluetooth: false,
            sealedChunkCount: 0
        ))
        // Valid wired 4.5 s chunk at 320 ms pause -> splits 100 ms before captured end.
        XCTAssertEqual(
            ChunkedASRPolicy.shouldSealChunk(
                committedOffset: 0,
                capturedSamples: 72_000,
                sustainedQuietMs: 320,
                ringAnalysis: trustedQuiet,
                trustSnrDb: 12,
                isBluetooth: false,
                sealedChunkCount: 0
            ),
            70_400
        )
        // Bluetooth: 4.5 s rejected (< 6 s), 6.5 s with 480 ms pause rejected (< 600 ms),
        // 6.5 s with 120 ms trailing quiet rejected (< 160 ms)
        XCTAssertNil(ChunkedASRPolicy.shouldSealChunk(
            committedOffset: 0,
            capturedSamples: 72_000,
            sustainedQuietMs: 640,
            ringAnalysis: trustedQuiet,
            trustSnrDb: 12,
            isBluetooth: true,
            sealedChunkCount: 0
        ))
        XCTAssertNil(ChunkedASRPolicy.shouldSealChunk(
            committedOffset: 0,
            capturedSamples: 104_000,
            sustainedQuietMs: 480,
            ringAnalysis: trustedQuiet,
            trustSnrDb: 12,
            isBluetooth: true,
            sealedChunkCount: 0
        ))
        XCTAssertNil(ChunkedASRPolicy.shouldSealChunk(
            committedOffset: 0,
            capturedSamples: 104_000,
            sustainedQuietMs: 640,
            ringAnalysis: PostRollDecision.KeyUpRingAnalysis(snrDb: 18, trailingQuietMs: 120),
            trustSnrDb: 12,
            isBluetooth: true,
            sealedChunkCount: 0
        ))
        // Bluetooth: 6.5 s with 600 ms pause and 160 ms trailing quiet DOES seal
        XCTAssertEqual(
            ChunkedASRPolicy.shouldSealChunk(
                committedOffset: 0,
                capturedSamples: 104_000,
                sustainedQuietMs: 600,
                ringAnalysis: PostRollDecision.KeyUpRingAnalysis(snrDb: 18, trailingQuietMs: 160),
                trustSnrDb: 12,
                isBluetooth: true,
                sealedChunkCount: 0
            ),
            102_400
        )
        // Bluetooth tightens seal pause to 320 ms once >= 12 s uncommitted
        XCTAssertEqual(
            ChunkedASRPolicy.shouldSealChunk(
                committedOffset: 0,
                capturedSamples: 200_000,
                sustainedQuietMs: 320,
                ringAnalysis: PostRollDecision.KeyUpRingAnalysis(snrDb: 18, trailingQuietMs: 160),
                trustSnrDb: 12,
                isBluetooth: true,
                sealedChunkCount: 0
            ),
            198_400
        )
        // Chunk cap rejects
        XCTAssertNil(ChunkedASRPolicy.shouldSealChunk(
            committedOffset: 0,
            capturedSamples: 104_000,
            sustainedQuietMs: 420,
            ringAnalysis: trustedQuiet,
            trustSnrDb: 12,
            isBluetooth: false,
            sealedChunkCount: ChunkedASRPolicy.maxSealedChunks
        ))
    }

    func testJoinTranscriptsTrimsAndDropsEmptyParts() {
        XCTAssertEqual(
            ChunkedASRPolicy.joinTranscripts(["  Hello world. ", "", " \n ", "How are you?  "]),
            "Hello world. How are you?"
        )
        XCTAssertEqual(ChunkedASRPolicy.joinTranscripts(["", "   "]), "")
    }

    func testShouldTriggerPostKeyUpGuardsBluetoothLowSnrBoundsAndQuietWindow() {
        let trustedPostQuiet = PostRollDecision.KeyUpRingAnalysis(snrDb: 18, trailingQuietMs: 20)
        XCTAssertTrue(SpeculativeASRPolicy.shouldTriggerPostKeyUp(
            uncommittedSamples: 32_000,
            ringAnalysis: trustedPostQuiet,
            trustSnrDb: 12,
            isBluetooth: false
        ))
        // Bluetooth requires 40 ms trailing quiet (20 ms rejected, 40 ms allowed)
        XCTAssertFalse(SpeculativeASRPolicy.shouldTriggerPostKeyUp(
            uncommittedSamples: 32_000,
            ringAnalysis: trustedPostQuiet,
            trustSnrDb: 12,
            isBluetooth: true
        ))
        XCTAssertTrue(SpeculativeASRPolicy.shouldTriggerPostKeyUp(
            uncommittedSamples: 32_000,
            ringAnalysis: PostRollDecision.KeyUpRingAnalysis(snrDb: 18, trailingQuietMs: 40),
            trustSnrDb: 12,
            isBluetooth: true
        ))
        // 1F-1 falling-energy trigger allows wired post-key-up even at trailingQuietMs == 0 when drop >= 12 dB & last <= -40 dBFS
        XCTAssertTrue(SpeculativeASRPolicy.shouldTriggerPostKeyUp(
            uncommittedSamples: 32_000,
            ringAnalysis: PostRollDecision.KeyUpRingAnalysis(
                snrDb: 18, trailingQuietMs: 0, trailingEnergyDropDb: 14, lastWindowDb: -42
            ),
            trustSnrDb: 12,
            isBluetooth: false
        ))
        XCTAssertFalse(SpeculativeASRPolicy.shouldTriggerPostKeyUp(
            uncommittedSamples: 32_000,
            ringAnalysis: PostRollDecision.KeyUpRingAnalysis(snrDb: 8, trailingQuietMs: 40),
            trustSnrDb: 12,
            isBluetooth: false
        ))
        XCTAssertFalse(SpeculativeASRPolicy.shouldTriggerPostKeyUp(
            uncommittedSamples: 32_000,
            ringAnalysis: PostRollDecision.KeyUpRingAnalysis(snrDb: 18, trailingQuietMs: 0),
            trustSnrDb: 12,
            isBluetooth: false
        ))
        XCTAssertFalse(SpeculativeASRPolicy.shouldTriggerPostKeyUp(
            uncommittedSamples: 4_000,
            ringAnalysis: trustedPostQuiet,
            trustSnrDb: 12,
            isBluetooth: false
        ))
    }

    func testPostKeyUpDelaySatisfiedSupportsImmediateQuietFallingEnergyAndBluetooth() {
        // Already >= 40 ms quiet at key-up -> launch immediately at t = 0
        XCTAssertTrue(SpeculativeASRPolicy.postKeyUpDelaySatisfied(elapsedMs: 0, trailingQuietMs: 40))
        // 1F-1: Falling energy (>= 12 dB drop & <= -40 dBFS) triggers at t = 5 ms
        XCTAssertFalse(SpeculativeASRPolicy.postKeyUpDelaySatisfied(
            elapsedMs: 3, trailingQuietMs: 0, trailingEnergyDropDb: 14, lastWindowDb: -42
        ))
        XCTAssertTrue(SpeculativeASRPolicy.postKeyUpDelaySatisfied(
            elapsedMs: 5, trailingQuietMs: 0, trailingEnergyDropDb: 14, lastWindowDb: -42
        ))
        // 20 ms trailing quiet waits until postKeyUpTriggerDelayMs (15 ms)
        XCTAssertFalse(SpeculativeASRPolicy.postKeyUpDelaySatisfied(elapsedMs: 10, trailingQuietMs: 20))
        XCTAssertTrue(SpeculativeASRPolicy.postKeyUpDelaySatisfied(elapsedMs: 15, trailingQuietMs: 20))
        // Active trailing speech (0 ms quiet, no energy drop) never satisfies delay
        XCTAssertFalse(SpeculativeASRPolicy.postKeyUpDelaySatisfied(elapsedMs: 50, trailingQuietMs: 0))
        // 1F-3 Bluetooth requires >= 90 ms elapsed and >= 40 ms trailing quiet
        XCTAssertFalse(SpeculativeASRPolicy.postKeyUpDelaySatisfied(
            elapsedMs: 85, trailingQuietMs: 60, isBluetooth: true
        ))
        XCTAssertFalse(SpeculativeASRPolicy.postKeyUpDelaySatisfied(
            elapsedMs: 95, trailingQuietMs: 20, isBluetooth: true
        ))
        XCTAssertTrue(SpeculativeASRPolicy.postKeyUpDelaySatisfied(
            elapsedMs: 90, trailingQuietMs: 40, isBluetooth: true
        ))
    }

    func testChunkedPolicyLowersSealPauseForLongUncommittedSpeech() {
        let trustedQuiet = PostRollDecision.KeyUpRingAnalysis(snrDb: 18, trailingQuietMs: 160)
        // At 6.5 s (104k samples), 160 ms pause does NOT seal (requires 400 ms)
        XCTAssertNil(ChunkedASRPolicy.shouldSealChunk(
            committedOffset: 0,
            capturedSamples: 104_000,
            sustainedQuietMs: 160,
            ringAnalysis: trustedQuiet,
            trustSnrDb: 12,
            isBluetooth: false,
            sealedChunkCount: 0
        ))
        // At 12.5 s (200k samples >= longUncommittedSamples), 160 ms pause DOES seal
        XCTAssertEqual(
            ChunkedASRPolicy.shouldSealChunk(
                committedOffset: 0,
                capturedSamples: 200_000,
                sustainedQuietMs: 160,
                ringAnalysis: trustedQuiet,
                trustSnrDb: 12,
                isBluetooth: false,
                sealedChunkCount: 0
            ),
            198_400
        )
    }

    func testTranscriptPostProcessorOutputMergedAggregatesTextAndStats() {
        XCTAssertNil(TranscriptPostProcessor.Output.merged([]))

        var stats1 = TextCleanupStats()
        stats1.fillerRemovals = 1
        stats1.punctuationEdits = 2
        stats1.durationMs = 1.5
        stats1.grammarAttempted = true
        let out1 = TranscriptPostProcessor.Output(
            text: "First chunk.",
            replacements: 1,
            stats: stats1,
            itnEnabled: true,
            itnAvailable: true,
            itnChanged: true,
            itnSpansMasked: 1,
            itnMs: 2,
            gateVerdict: .accept,
            gateMetrics: GateMetrics(lengthRatio: 0.95, tokenContainment: 1.0, trigramOverlap: 1.0),
            gateRawFallback: false
        )

        var stats2 = TextCleanupStats()
        stats2.grammarEdits = 1
        stats2.durationMs = 2.0
        stats2.grammarAttempted = true
        let out2 = TranscriptPostProcessor.Output(
            text: "  Second chunk. ",
            replacements: 2,
            stats: stats2,
            itnEnabled: true,
            itnAvailable: true,
            itnChanged: false,
            itnSpansMasked: 0,
            itnMs: 1,
            gateVerdict: .accept,
            gateMetrics: GateMetrics(lengthRatio: 1.0, tokenContainment: 1.0, trigramOverlap: 1.0),
            gateRawFallback: false
        )

        let merged = TranscriptPostProcessor.Output.merged([out1, out2])
        XCTAssertEqual(merged?.text, "First chunk. Second chunk.")
        XCTAssertEqual(merged?.replacements, 3)
        XCTAssertEqual(merged?.stats.fillerRemovals, 1)
        XCTAssertEqual(merged?.stats.punctuationEdits, 2)
        XCTAssertEqual(merged?.stats.grammarEdits, 1)
        XCTAssertEqual(merged?.stats.totalEdits, 4)
        XCTAssertEqual(merged?.itnMs, 3)
        XCTAssertEqual(merged?.itnChanged, true)
        XCTAssertEqual(merged?.gateVerdict, .accept)
    }

    func testBatchWindowReusePolicyTriggersAtSixteenSecondsAndAdvancesByStride() {
        XCTAssertFalse(BatchWindowReusePolicy.shouldSchedulePreview(
            uncommittedSamples: 240_000, lastPreviewSampleCount: nil, previewCount: 0
        ))
        XCTAssertTrue(BatchWindowReusePolicy.shouldSchedulePreview(
            uncommittedSamples: 256_000, lastPreviewSampleCount: nil, previewCount: 0
        ))
        XCTAssertFalse(BatchWindowReusePolicy.shouldSchedulePreview(
            uncommittedSamples: 450_000, lastPreviewSampleCount: 256_000, previewCount: 1
        ))
        XCTAssertTrue(BatchWindowReusePolicy.shouldSchedulePreview(
            uncommittedSamples: 464_000, lastPreviewSampleCount: 256_000, previewCount: 1
        ))
        XCTAssertFalse(BatchWindowReusePolicy.shouldSchedulePreview(
            uncommittedSamples: 800_000,
            lastPreviewSampleCount: nil,
            previewCount: BatchWindowReusePolicy.maxPreviewCount
        ))
    }

    func testSilenceTrimmerWindowReuseAnchorKeepsPrefixIdenticalAndRejectsLargePeakSpike() {
        let previewSpeech = sine(amplitude: 0.2, seconds: 16.0)
        var longSpeech = [Float](repeating: 0, count: 16_000) // 1.0 s leading silence
        longSpeech.append(contentsOf: previewSpeech)
        longSpeech.append(contentsOf: sine(amplitude: 0.2, seconds: 14.0)) // 31 s total

        let prefixSlice = Array(longSpeech.prefix(272_000)) // 1 s silence + 16 s speech
        let anchor = SilenceTrimmer.computeWindowReuseAnchor(
            samples: prefixSlice,
            sampleRate: 16_000,
            startSampleOffset: 0,
            padMs: 300
        )
        XCTAssertNotNil(anchor)

        let preparedPreview = SilenceTrimmer.prepareWithLockedAnchor(
            samples: prefixSlice, anchor: anchor!, sampleRate: 16_000
        )
        let preparedFull = SilenceTrimmer.prepareWithLockedAnchor(
            samples: longSpeech, anchor: anchor!, sampleRate: 16_000
        )
        XCTAssertNotNil(preparedPreview)
        XCTAssertNotNil(preparedFull)
        XCTAssertEqual(
            Array(preparedFull!.samples.prefix(preparedPreview!.samples.count)),
            preparedPreview!.samples,
            "Prefix samples must stay bit-identical for BatchWindowReuseContext cache hits"
        )

        // A later spike (> 1.25x normalized peak) must return nil so fallback re-normalizes safely
        var spiked = longSpeech
        spiked[spiked.count - 500] = 0.5 // ~2.5x preview amplitude
        XCTAssertNil(SilenceTrimmer.prepareWithLockedAnchor(
            samples: spiked, anchor: anchor!, sampleRate: 16_000
        ))
    }
}
