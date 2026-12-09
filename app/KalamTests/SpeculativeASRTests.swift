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

    func testEvaluateReuseReportsPeakAndFloorRejectionReasons() {
        var base = sine(amplitude: 0.4, seconds: 0.5)
        base.append(contentsOf: [Float](repeating: 0.0005, count: 2_400))
        let snapshotCount = base.count

        XCTAssertEqual(
            SpeculativeASRPolicy.evaluateReuse(snapshotSampleCount: 0, finalSamples: base),
            .rejectedEmpty
        )
        XCTAssertEqual(
            SpeculativeASRPolicy.evaluateReuse(snapshotSampleCount: snapshotCount, finalSamples: base),
            .reusable
        )

        var peaky = base
        peaky.append(contentsOf: sine(amplitude: 0.1, seconds: 0.04))
        guard case .rejectedSuffixPeak(let peakDb) = SpeculativeASRPolicy.evaluateReuse(
            snapshotSampleCount: snapshotCount, finalSamples: peaky
        ) else {
            return XCTFail("Expected peak rejection")
        }
        XCTAssertGreaterThan(peakDb, -34)

        var floorBreak = base
        floorBreak.append(contentsOf: sine(amplitude: 0.015, seconds: 0.04))
        guard case .rejectedSuffixFloor(let maxSuffixDb, let thresholdDb) = SpeculativeASRPolicy.evaluateReuse(
            snapshotSampleCount: snapshotCount, finalSamples: floorBreak
        ) else {
            return XCTFail("Expected floor rejection")
        }
        XCTAssertGreaterThan(maxSuffixDb, thresholdDb)
    }

    @MainActor
    func testSpeculativeSessionRecordsDiagnosticReasonsForMissesAndHit() async throws {
        let postProcessor = TranscriptPostProcessor(
            cleanupConfig: .defaults,
            dictionaryEngine: ReplacementCompiler.compile(entries: [])
        )
        let quality = SpeechQualityGuard.Diagnostics(
            verdict: true,
            noiseFloorDb: -70,
            speechThresholdDb: -50,
            peakDb: -8,
            requiredWindows: 3,
            maxRunWindows: 20,
            totalWindows: 40
        )

        // 1. Off when disabled
        let capture = MockSpeculativeCapture(samples: sine(amplitude: 0.4, seconds: 0.6))
        let offSession = SpeculativeASRSession(
            generation: 1,
            capture: capture,
            isReady: { true },
            decode: { _, _, _, _ in .failedOrCancelled }
        )
        offSession.watchRecording(
            enabled: false,
            isBluetooth: false,
            padMs: 300,
            snrConstants: PostRollDecision.ExtensionConstants(),
            isCurrent: { true },
            postProcessor: postProcessor
        )
        XCTAssertEqual(offSession.lastDiagnosticReason, .off)

        // 2. Post-key-up low SNR records noTriggerLowSnr
        var lowSnrAudio = sine(amplitude: 0.05, seconds: 0.7)
        lowSnrAudio.append(contentsOf: sine(amplitude: 0.05, seconds: 0.1))
        let lowSnrCapture = MockSpeculativeCapture(samples: lowSnrAudio)
        let lowSnrSession = SpeculativeASRSession(
            generation: 1,
            capture: lowSnrCapture,
            isReady: { true },
            decode: { _, _, _, _ in .failedOrCancelled }
        )
        lowSnrSession.handoff(expectedGeneration: 1)
        lowSnrSession.watchPostRoll(
            enabled: true,
            isBluetooth: false,
            padMs: 300,
            snrConstants: PostRollDecision.ExtensionConstants(),
            keyUpStartedAt: .now - .milliseconds(40),
            postProcessor: postProcessor,
            isCurrent: { true }
        )
        for _ in 0..<25 where lowSnrSession.lastDiagnosticReason == .none {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(lowSnrSession.lastDiagnosticReason, .noTriggerLowSnr)

        // 3. Successful post-roll trigger + clean reuse -> .hit
        var trustedAudio = sine(amplitude: 0.4, seconds: 0.7)
        trustedAudio.append(contentsOf: [Float](repeating: 0.0005, count: 1_600))
        let capForHit = MockSpeculativeCapture(samples: trustedAudio)
        let pendingHit = SpeculativeASRSession(
            generation: 1,
            capture: capForHit,
            isReady: { true },
            decode: { samples, snapCount, padMs, _ in
                var copy = samples
                copy.secureZero()
                return .transcribed(SpeculativeASROutcome(
                    snapshotSampleCount: snapCount,
                    padMs: padMs,
                    originalSampleCount: snapCount,
                    trimmedSampleCount: snapCount,
                    trimCompletedAt: .now,
                    quality: quality,
                    asrInputMs: 700,
                    text: "hello",
                    asrDurationMs: 12
                ))
            }
        )
        pendingHit.handoff(expectedGeneration: 1)
        pendingHit.watchPostRoll(
            enabled: true,
            isBluetooth: false,
            padMs: 300,
            snrConstants: PostRollDecision.ExtensionConstants(),
            keyUpStartedAt: .now - .milliseconds(40),
            postProcessor: postProcessor,
            isCurrent: { true }
        )
        try await Task.sleep(for: .milliseconds(30))
        _ = await pendingHit.finishCapture(after: Task { CapturedPCM([]) })
        let hitResult = await pendingHit.tailResult(finalSamples: trustedAudio, padMs: 300, floorMarginDb: 3)
        XCTAssertNotNil(hitResult)
        XCTAssertEqual(pendingHit.lastDiagnosticReason, .hit)

        // 4. Suffix peak rejection -> .rejectSuffixPeak
        let capForPeak = MockSpeculativeCapture(samples: trustedAudio)
        let peakReject = SpeculativeASRSession(
            generation: 1,
            capture: capForPeak,
            isReady: { true },
            decode: { samples, snapCount, padMs, _ in
                var copy = samples
                copy.secureZero()
                return .transcribed(SpeculativeASROutcome(
                    snapshotSampleCount: snapCount,
                    padMs: padMs,
                    originalSampleCount: snapCount,
                    trimmedSampleCount: snapCount,
                    trimCompletedAt: .now,
                    quality: quality,
                    asrInputMs: 700,
                    text: "hello",
                    asrDurationMs: 12
                ))
            }
        )
        peakReject.handoff(expectedGeneration: 1)
        peakReject.watchPostRoll(
            enabled: true,
            isBluetooth: false,
            padMs: 300,
            snrConstants: PostRollDecision.ExtensionConstants(),
            keyUpStartedAt: .now - .milliseconds(40),
            postProcessor: postProcessor,
            isCurrent: { true }
        )
        try await Task.sleep(for: .milliseconds(30))
        _ = await peakReject.finishCapture(after: Task { CapturedPCM([]) })
        var withClick = trustedAudio
        withClick.append(contentsOf: sine(amplitude: 0.1, seconds: 0.02))
        let peakResult = await peakReject.tailResult(finalSamples: withClick, padMs: 300, floorMarginDb: 5)
        XCTAssertNil(peakResult)
        XCTAssertEqual(peakReject.lastDiagnosticReason, .rejectSuffixPeak)
        XCTAssertGreaterThan(peakReject.lastDetailDb, -25)
    }

    func testEvaluateReuseAcceptsAmbientCrestPeakAndMildJitterWhileRejectingSpeech() {
        // -43 dBFS ambient noise (~0.010 sine) + speech burst before pause
        var base = sine(amplitude: 0.35, seconds: 0.5)
        base.append(contentsOf: sine(amplitude: 0.010, seconds: 0.256))
        let snapshotCount = base.count

        // Add mechanical key-up impulse (-29 dBFS = 0.035) + +4 dB room flutter
        var clickAndJitter = base
        var suffix = sine(amplitude: 0.010, seconds: 0.02)
        suffix[10] = 0.035 // -29.1 dBFS single-sample key-click crest
        suffix.append(contentsOf: sine(amplitude: 0.0158, seconds: 0.02)) // +4 dB quiet room jitter (-39 dBFS)
        clickAndJitter.append(contentsOf: suffix)

        let margin = PostRollDecision.ExtensionConstants().floorMarginDb
        XCTAssertEqual(
            SpeculativeASRPolicy.evaluateReuse(
                snapshotSampleCount: snapshotCount,
                finalSamples: clickAndJitter,
                floorMarginDb: margin
            ),
            .reusable
        )

        // Loud resumed speech (0.1 -> -20 dBFS > -24.4 dBFS) still rejects by peak
        var loudSpeech = base
        loudSpeech.append(contentsOf: sine(amplitude: 0.1, seconds: 0.04))
        guard case .rejectedSuffixPeak = SpeculativeASRPolicy.evaluateReuse(
            snapshotSampleCount: snapshotCount,
            finalSamples: loudSpeech,
            floorMarginDb: margin
        ) else {
            return XCTFail("Expected peak rejection for 0.1 speech burst")
        }

        // Sustained 0.03 sine (-33.5 dBFS RMS > -35 dBFS cap) rejects by floor
        var sustainedSpeech = base
        sustainedSpeech.append(contentsOf: sine(amplitude: 0.03, seconds: 0.04))
        guard case .rejectedSuffixFloor = SpeculativeASRPolicy.evaluateReuse(
            snapshotSampleCount: snapshotCount,
            finalSamples: sustainedSpeech,
            floorMarginDb: margin
        ) else {
            return XCTFail("Expected floor rejection for sustained -33.5 dBFS burst")
        }
    }
}

@MainActor
private final class MockSpeculativeCapture: SpeculativeASRCapture {
    private let samples: [Float]

    init(samples: [Float]) {
        self.samples = samples
    }

    func publishedCallbackCount() -> Int { 1 }

    func waitForNextBufferOrTimeout(afterCallbackCount _: Int, timeoutNanoseconds _: UInt64) async {
        try? await Task.sleep(for: .milliseconds(5))
    }

    func recentRingSnapshot(expectedGeneration _: Int, afterCallbackCount: Int?) -> AudioCaptureExchange.WaveformSnapshot? {
        if afterCallbackCount != nil { return nil }
        let ringCount = min(samples.count, 4_096)
        return AudioCaptureExchange.WaveformSnapshot(
            samples: Array(samples.suffix(ringCount)),
            callbackCount: 1,
            capturedSampleCount: samples.count
        )
    }

    func snapshotCapturedSamples(expectedGeneration _: Int, range: Range<Int>) -> [Float]? {
        guard range.lowerBound >= 0, range.upperBound <= samples.count else { return nil }
        return Array(samples[range])
    }
}
