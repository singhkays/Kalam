import XCTest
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

        // Low SNR or insufficient trailing quiet
        XCTAssertFalse(SpeculativeASRPolicy.shouldTrigger(
            capturedSamples: 16_000,
            lastSpeculatedSampleCount: nil,
            ringAnalysis: PostRollDecision.KeyUpRingAnalysis(snrDb: 8, trailingQuietMs: 140),
            trustSnrDb: 12,
            isBluetooth: false
        ))
        XCTAssertFalse(SpeculativeASRPolicy.shouldTrigger(
            capturedSamples: 16_000,
            lastSpeculatedSampleCount: nil,
            ringAnalysis: PostRollDecision.KeyUpRingAnalysis(snrDb: 18, trailingQuietMs: 80),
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

    func testShouldSealChunkRequiresSixSecondsAndFourHundredMsPause() {
        let trustedQuiet = PostRollDecision.KeyUpRingAnalysis(snrDb: 18, trailingQuietMs: 240)
        // Too short (< 6 s uncommitted)
        XCTAssertNil(ChunkedASRPolicy.shouldSealChunk(
            committedOffset: 0,
            capturedSamples: 80_000,
            sustainedQuietMs: 420,
            ringAnalysis: trustedQuiet,
            trustSnrDb: 12,
            isBluetooth: false,
            sealedChunkCount: 0
        ))
        // Pause too brief (< 400 ms)
        XCTAssertNil(ChunkedASRPolicy.shouldSealChunk(
            committedOffset: 0,
            capturedSamples: 104_000,
            sustainedQuietMs: 320,
            ringAnalysis: trustedQuiet,
            trustSnrDb: 12,
            isBluetooth: false,
            sealedChunkCount: 0
        ))
        // Valid 6.5 s chunk at 420 ms pause → splits 100 ms before captured end.
        XCTAssertEqual(
            ChunkedASRPolicy.shouldSealChunk(
                committedOffset: 0,
                capturedSamples: 104_000,
                sustainedQuietMs: 420,
                ringAnalysis: trustedQuiet,
                trustSnrDb: 12,
                isBluetooth: false,
                sealedChunkCount: 0
            ),
            102_400
        )
        // Bluetooth and cap reject
        XCTAssertNil(ChunkedASRPolicy.shouldSealChunk(
            committedOffset: 0,
            capturedSamples: 104_000,
            sustainedQuietMs: 420,
            ringAnalysis: trustedQuiet,
            trustSnrDb: 12,
            isBluetooth: true,
            sealedChunkCount: 0
        ))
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
        XCTAssertFalse(SpeculativeASRPolicy.shouldTriggerPostKeyUp(
            uncommittedSamples: 32_000,
            ringAnalysis: trustedPostQuiet,
            trustSnrDb: 12,
            isBluetooth: true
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
}
