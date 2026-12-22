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

    private func dampedImpulse(
        peak: Float = 0.038,
        durationMs: Int = 10,
        decayTauMs: Float = 2.0,
        floorAmplitude: Float = 0.001,
        sampleRate: Int = 16_000
    ) -> [Float] {
        let count = (sampleRate * durationMs) / 1000
        let rateF = Float(sampleRate)
        let tauSamples = max(1, (rateF * decayTauMs) / 1000.0)
        return (0..<count).map { idx in
            let env = exp(-Float(idx) / tauSamples)
            let click = peak * env * cos(2 * Float.pi * 2_400 * Float(idx) / rateF)
            let floor = floorAmplitude * sin(2 * Float.pi * 220 * Float(idx) / rateF)
            return click + floor
        }
    }

    func testKeyUpClickClassifierVerdictsAndRejectionReasons() {
        let floorDb: Float = -60
        let quietThresholdDb: Float = -55
        let preQuiet = sine(amplitude: 0.001, seconds: 0.030)
        let postQuiet = sine(amplitude: 0.001, seconds: 0.040)

        // 1. Isolated -28.4 dBFS mechanical click -> .isolatedMechanicalClick
        let validClick = preQuiet
            + sine(amplitude: 0.001, seconds: 0.010)
            + dampedImpulse(peak: 0.038, durationMs: 10, decayTauMs: 2.0)
            + postQuiet
        if case .isolatedMechanicalClick(let spanMs, let peakDb, let crestDb) = KeyUpClickClassifier.classifySuffix(
            in: validClick,
            suffixStart: preQuiet.count,
            floorDb: floorDb,
            quietThresholdDb: quietThresholdDb
        ) {
            XCTAssertLessThanOrEqual(spanMs, KeyUpClickClassifier.maxImpulseSpanMs)
            XCTAssertLessThanOrEqual(peakDb, -22)
            XCTAssertGreaterThanOrEqual(crestDb, 8)
        } else {
            XCTFail("Expected isolatedMechanicalClick for realistic -28.4 dBFS damped impulse")
        }

        // 2. Invalid bounds
        XCTAssertEqual(
            KeyUpClickClassifier.classifySuffix(in: validClick, suffixStart: 0, floorDb: floorDb, quietThresholdDb: quietThresholdDb),
            .notClick(.invalidBounds)
        )
        XCTAssertEqual(
            KeyUpClickClassifier.classifySuffix(in: validClick, suffixStart: validClick.count, floorDb: floorDb, quietThresholdDb: quietThresholdDb),
            .notClick(.invalidBounds)
        )

        // 3. No elevated energy
        let allQuiet = preQuiet + postQuiet
        XCTAssertEqual(
            KeyUpClickClassifier.classifySuffix(in: allQuiet, suffixStart: preQuiet.count, floorDb: floorDb, quietThresholdDb: quietThresholdDb),
            .notClick(.noElevatedEnergy)
        )

        // 4. Peak too high (> 0.085, e.g. -20 dBFS loud speech impulse)
        let loudImpulse = preQuiet + dampedImpulse(peak: 0.12, durationMs: 8, decayTauMs: 2.0) + postQuiet
        XCTAssertEqual(
            KeyUpClickClassifier.classifySuffix(in: loudImpulse, suffixStart: preQuiet.count, floorDb: floorDb, quietThresholdDb: quietThresholdDb),
            .notClick(.peakTooHigh)
        )

        // 5. Duration too long (>= 20 ms elevated span)
        let longBurst = preQuiet + sine(amplitude: 0.035, seconds: 0.024) + postQuiet
        XCTAssertEqual(
            KeyUpClickClassifier.classifySuffix(in: longBurst, suffixStart: preQuiet.count, floorDb: floorDb, quietThresholdDb: quietThresholdDb),
            .notClick(.durationTooLong)
        )

        // 6. Missing pre-quiet (decaying syllable continuous across cutoff boundary)
        let continuousSpeech = sine(amplitude: 0.04, seconds: 0.030)
        let continuousEdge = continuousSpeech + dampedImpulse(peak: 0.036, durationMs: 8, decayTauMs: 2.0) + postQuiet
        XCTAssertEqual(
            KeyUpClickClassifier.classifySuffix(in: continuousEdge, suffixStart: continuousSpeech.count, floorDb: floorDb, quietThresholdDb: quietThresholdDb),
            .notClick(.missingPreQuiet)
        )

        // 7. Missing post-quiet (< 20 ms quiet after impulse)
        let shortTail = preQuiet + dampedImpulse(peak: 0.038, durationMs: 8, decayTauMs: 2.0) + sine(amplitude: 0.001, seconds: 0.010)
        XCTAssertEqual(
            KeyUpClickClassifier.classifySuffix(in: shortTail, suffixStart: preQuiet.count, floorDb: floorDb, quietThresholdDb: quietThresholdDb),
            .notClick(.missingPostQuiet)
        )

        // 8. Crest too low (flat 12 ms sine burst -> crest ~5.2 dB < 7.5 dB)
        let flat12ms = preQuiet + sine(amplitude: 0.038, seconds: 0.012) + postQuiet
        XCTAssertEqual(
            KeyUpClickClassifier.classifySuffix(in: flat12ms, suffixStart: preQuiet.count, floorDb: floorDb, quietThresholdDb: quietThresholdDb),
            .notClick(.crestTooLow)
        )

        // 9. Energy too spread (two 2 ms spikes 14 ms apart -> passes crest via narrow total energy, fails 6 ms core >= 75%)
        var spreadSuffix = sine(amplitude: 0.001, seconds: 0.060)
        for offset in 0..<4 {
            spreadSuffix[160 + offset] = 0.042
            spreadSuffix[384 + offset] = 0.038
        }
        let spreadClip = preQuiet + spreadSuffix
        XCTAssertEqual(
            KeyUpClickClassifier.classifySuffix(in: spreadClip, suffixStart: preQuiet.count, floorDb: floorDb, quietThresholdDb: quietThresholdDb),
            .notClick(.energyTooSpread)
        )

        // 10. Trailing key-up ring click accepts >= 10 ms pre-quiet + >= 4 ms post-quiet and rejects rising end
        let ringWithClick = sine(amplitude: 0.35, seconds: 0.200)
            + sine(amplitude: 0.001, seconds: 0.020)
            + dampedImpulse(peak: 0.036, durationMs: 8, decayTauMs: 1.8)
            + sine(amplitude: 0.001, seconds: 0.006)
        XCTAssertTrue(KeyUpClickClassifier.isTrailingMechanicalClickAtKeyUp(
            in: ringWithClick,
            floorDb: floorDb,
            quietThresholdDb: quietThresholdDb
        ))

        let ringRisingAtEnd = sine(amplitude: 0.35, seconds: 0.200)
            + sine(amplitude: 0.001, seconds: 0.020)
            + dampedImpulse(peak: 0.036, durationMs: 6, decayTauMs: 1.8)
        XCTAssertEqual(
            KeyUpClickClassifier.classifyTrailingKeyUpRingClick(
                in: ringRisingAtEnd,
                floorDb: floorDb,
                quietThresholdDb: quietThresholdDb
            ),
            .notClick(.missingPostQuiet)
        )

        // 11. Sustained plateau (> 3 ms at >= 50% peak, e.g. final stop-consonant aspiration burst) -> .sustainedPlateau
        // Two 0.042/0.036 spikes 3.5 ms apart inside a 4 ms cluster pass crest and 4 ms core but fail half-peak span.
        var plateauSuffix = sine(amplitude: 0.001, seconds: 0.060)
        plateauSuffix[160] = 0.042
        plateauSuffix[216] = 0.036 // 56 samples = 3.5 ms > 3.0 ms maxHalfPeakSpanMs
        let plateauClip = preQuiet + plateauSuffix
        XCTAssertEqual(
            KeyUpClickClassifier.classifySuffix(in: plateauClip, suffixStart: preQuiet.count, floorDb: floorDb, quietThresholdDb: quietThresholdDb),
            .notClick(.sustainedPlateau)
        )
    }

    func testShouldTriggerImmediateKeyUpOverlapCoversCleanReleaseClickGatingAndGuards() {
        // 1. Continuous final word + 12 ms clean quiet tail -> triggers even though 20 ms trailingQuietMs == 0
        let clean12msRing = sine(amplitude: 0.35, seconds: 0.244) + sine(amplitude: 0.001, seconds: 0.012)
        let clean12msAnalysis = PostRollDecision.analyzeRingAtKeyUp(samples: clean12msRing, sampleRate: 16_000, sessionPeakDb: -12)
        XCTAssertEqual(clean12msAnalysis.trailingQuietMs, 0)
        XCTAssertTrue(SpeculativeASRPolicy.shouldTriggerImmediateKeyUpOverlap(
            uncommittedSamples: 32_000,
            ringSamples: clean12msRing,
            ringAnalysis: clean12msAnalysis,
            trustSnrDb: 12,
            sessionPeakDb: -12,
            isBluetooth: false
        ))

        // 2. Active mid-word speech right at key-up -> blocked
        let activeRing = sine(amplitude: 0.001, seconds: 0.06) + sine(amplitude: 0.35, seconds: 0.196)
        let activeAnalysis = PostRollDecision.analyzeRingAtKeyUp(samples: activeRing, sampleRate: 16_000, sessionPeakDb: -12)
        XCTAssertFalse(SpeculativeASRPolicy.shouldTriggerImmediateKeyUpOverlap(
            uncommittedSamples: 32_000,
            ringSamples: activeRing,
            ringAnalysis: activeAnalysis,
            trustSnrDb: 12,
            sessionPeakDb: -12,
            isBluetooth: false
        ))

        // 3. Noisy room (-31 dBFS floor, -22 dBFS speech -> SNR < 12 dB) -> blocked
        let noisyRing = sine(amplitude: 0.11, seconds: 0.15) + sine(amplitude: 0.04, seconds: 0.106)
        let noisyAnalysis = PostRollDecision.analyzeRingAtKeyUp(samples: noisyRing, sampleRate: 16_000, sessionPeakDb: -22)
        XCTAssertFalse(SpeculativeASRPolicy.shouldTriggerImmediateKeyUpOverlap(
            uncommittedSamples: 32_000,
            ringSamples: noisyRing,
            ringAnalysis: noisyAnalysis,
            trustSnrDb: 12,
            sessionPeakDb: -22,
            isBluetooth: false
        ))

        // 4. Bluetooth always blocked from immediate overlap
        XCTAssertFalse(SpeculativeASRPolicy.shouldTriggerImmediateKeyUpOverlap(
            uncommittedSamples: 32_000,
            ringSamples: clean12msRing,
            ringAnalysis: PostRollDecision.KeyUpRingAnalysis(snrDb: 24, trailingQuietMs: 60),
            trustSnrDb: 12,
            sessionPeakDb: -12,
            isBluetooth: true
        ))

        // 5. Trailing mechanical key-up click in trusted ring -> allowed
        let trailingClickRing = sine(amplitude: 0.001, seconds: 0.04)
            + sine(amplitude: 0.35, seconds: 0.17)
            + sine(amplitude: 0.001, seconds: 0.032)
            + dampedImpulse(peak: 0.036, durationMs: 8, decayTauMs: 1.8)
            + sine(amplitude: 0.001, seconds: 0.006)
        let clickAnalysis = PostRollDecision.analyzeRingAtKeyUp(samples: trailingClickRing, sampleRate: 16_000, sessionPeakDb: -12)
        XCTAssertTrue(SpeculativeASRPolicy.shouldTriggerImmediateKeyUpOverlap(
            uncommittedSamples: 32_000,
            ringSamples: trailingClickRing,
            ringAnalysis: clickAnalysis,
            trustSnrDb: 12,
            sessionPeakDb: -12,
            isBluetooth: false
        ))

        // 6. Steady attenuated soft ending (-42 dBFS across ring, -60 dBFS quiet floor, -10 dBFS sessionPeakDb) -> blocked at t=0
        // 60 ms quiet leaves 2 full 20 ms quiet windows after 16 ms remainder trim so p05 = -60 dBFS (qthr = -55 dBFS).
        let softEndingRing = sine(amplitude: 0.001, seconds: 0.06) + sine(amplitude: 0.0112, seconds: 0.196)
        let softEndingAnalysis = PostRollDecision.analyzeRingAtKeyUp(samples: softEndingRing, sampleRate: 16_000, sessionPeakDb: -10)
        XCTAssertEqual(softEndingAnalysis.trailingQuietMs, 0)
        XCTAssertFalse(SpeculativeASRPolicy.shouldTriggerImmediateKeyUpOverlap(
            uncommittedSamples: 32_000,
            ringSamples: softEndingRing,
            ringAnalysis: softEndingAnalysis,
            trustSnrDb: 12,
            sessionPeakDb: -10,
            isBluetooth: false
        ))

        // 7. Falling 20 ms window still actively above quietThreshold at t=0 (trailingQuietMs == 0, tail10 = -41 dBFS > qthr -55 dBFS) -> blocked at t=0
        let fallingActiveRing = sine(amplitude: 0.001, seconds: 0.06)
            + sine(amplitude: 0.20, seconds: 0.176)
            + sine(amplitude: 0.0125, seconds: 0.020) // -41 dBFS, >= 12 dB drop from -17 dBFS but still active above -55 dBFS qthr
        let fallingActiveAnalysis = PostRollDecision.analyzeRingAtKeyUp(samples: fallingActiveRing, sampleRate: 16_000, sessionPeakDb: -12)
        XCTAssertEqual(fallingActiveAnalysis.trailingQuietMs, 0)
        XCTAssertGreaterThanOrEqual(fallingActiveAnalysis.trailingEnergyDropDb, 12)
        XCTAssertLessThanOrEqual(fallingActiveAnalysis.lastWindowDb, -40)
        XCTAssertFalse(SpeculativeASRPolicy.shouldTriggerImmediateKeyUpOverlap(
            uncommittedSamples: 32_000,
            ringSamples: fallingActiveRing,
            ringAnalysis: fallingActiveAnalysis,
            trustSnrDb: 12,
            sessionPeakDb: -12,
            isBluetooth: false
        ))
    }

    func testEvaluateMidHoldPostSnapshotDistinguishesQuietTransientBlipSustainedAndLoudPeak() {
        let baseRing = sine(amplitude: 0.35, seconds: 0.15) + sine(amplitude: 0.0079, seconds: 0.106) // -45 dBFS floor

        // 1. Quiet room tone (including +3.5 dB mild jitter within floorMarginDb=5) -> .quiet
        let quietRing = baseRing + sine(amplitude: 0.0118, seconds: 0.040)
        XCTAssertEqual(
            SpeculativeASRPolicy.evaluateMidHoldPostSnapshot(ringSamples: Array(quietRing.suffix(4_096)), postSnapshotCount: 640),
            .quiet
        )

        // 2. Brief (< 20 ms) mechanical click or partial-window blip -> .parkedTransientBlip
        let blipRing = baseRing + dampedImpulse(peak: 0.038, durationMs: 8, decayTauMs: 2.0, floorAmplitude: 0.0079)
        XCTAssertEqual(
            SpeculativeASRPolicy.evaluateMidHoldPostSnapshot(ringSamples: Array(blipRing.suffix(4_096)), postSnapshotCount: 128),
            .parkedTransientBlip
        )

        // 3. Sustained (>= 20 ms) non-loud speech -> .cancelSustainedSpeech
        let softSpeechRing = baseRing + sine(amplitude: 0.035, seconds: 0.030)
        guard case .cancelSustainedSpeech = SpeculativeASRPolicy.evaluateMidHoldPostSnapshot(
            ringSamples: Array(softSpeechRing.suffix(4_096)),
            postSnapshotCount: 480
        ) else {
            return XCTFail("Expected .cancelSustainedSpeech for 30 ms soft speech")
        }

        // 4. Loud peak (> 0.085) -> .cancelPeak
        let loudRing = baseRing + sine(amplitude: 0.25, seconds: 0.020)
        guard case .cancelPeak(let peakDb) = SpeculativeASRPolicy.evaluateMidHoldPostSnapshot(
            ringSamples: Array(loudRing.suffix(4_096)),
            postSnapshotCount: 320
        ) else {
            return XCTFail("Expected .cancelPeak for 0.25 loud speech")
        }
        XCTAssertGreaterThan(peakDb, -15)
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
