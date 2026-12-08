import XCTest
@testable import Kalam_test

final class PostRollDecisionTests: XCTestCase {
    private func sine(amplitude: Float, seconds: Double, sampleRate: Int = 16_000) -> [Float] {
        (0..<Int(Double(sampleRate) * seconds)).map { index -> Float in
            let sample = Float(index)
            let phase = 2 * Float.pi * 220 * sample / Float(sampleRate)
            return amplitude * sin(phase)
        }
    }

    // MARK: shouldFinish

    func testNeverFinishesBeforeMinimumEvenIfSilent() {
        let config = PostRollDecision.Config(minMs: 100, maxMs: 150)
        XCTAssertFalse(PostRollDecision.shouldFinish(config: config, elapsedMs: 99, consecutiveSilentPolls: 10))
    }

    func testMaxIsHardCeilingEvenDuringSpeech() {
        let config = PostRollDecision.Config(minMs: 100, maxMs: 150)
        XCTAssertTrue(PostRollDecision.shouldFinish(config: config, elapsedMs: 150, consecutiveSilentPolls: 0))
        XCTAssertTrue(PostRollDecision.shouldFinish(config: config, elapsedMs: 200, consecutiveSilentPolls: 0))
    }

    func testRequiresConsecutiveSilentPollsBetweenMinAndMax() {
        let config = PostRollDecision.Config(minMs: 100, maxMs: 150, pollIntervalMs: 15, requiredSilentPolls: 3)
        XCTAssertFalse(PostRollDecision.shouldFinish(config: config, elapsedMs: 120, consecutiveSilentPolls: 2))
        XCTAssertTrue(PostRollDecision.shouldFinish(config: config, elapsedMs: 120, consecutiveSilentPolls: 3))
    }

    func testExactlyAtMinimumWithRequiredSilentPollsFinishes() {
        // Boundary pin: elapsed == minMs (not just >) satisfies the floor.
        let config = PostRollDecision.Config(minMs: 100, maxMs: 150)
        XCTAssertTrue(PostRollDecision.shouldFinish(config: config, elapsedMs: 100, consecutiveSilentPolls: 3))
    }

    func testZeroElapsedNeverFinishes() {
        // Boundary pin: no polls have happened yet; must not finish.
        let config = PostRollDecision.Config(minMs: 100, maxMs: 150)
        XCTAssertFalse(PostRollDecision.shouldFinish(config: config, elapsedMs: 0, consecutiveSilentPolls: 3))
    }

    func testZeroRequiredSilentPollsFinishesAsSoonAsMinimumElapses() {
        // Documented behavior: requiredSilentPolls == 0 disables the silence
        // gate entirely — finishing happens the moment the minimum elapses.
        let config = PostRollDecision.Config(minMs: 100, maxMs: 150, requiredSilentPolls: 0)
        XCTAssertFalse(PostRollDecision.shouldFinish(config: config, elapsedMs: 99, consecutiveSilentPolls: 0))
        XCTAssertTrue(PostRollDecision.shouldFinish(config: config, elapsedMs: 100, consecutiveSilentPolls: 0))
    }

    // MARK: tailIsSilent

    func testDigitalSilenceTailIsSilent() {
        let tail = [Float](repeating: 0, count: 960) // 60 ms at 16 kHz
        XCTAssertTrue(PostRollDecision.tailIsSilent(samples: tail, sampleRate: 16_000))
    }

    func testEmptyTailCountsAsSilent() {
        XCTAssertTrue(PostRollDecision.tailIsSilent(samples: [], sampleRate: 16_000))
    }

    func testSpeechTailIsNotSilent() {
        XCTAssertFalse(PostRollDecision.tailIsSilent(samples: sine(amplitude: 0.4, seconds: 0.06), sampleRate: 16_000))
    }

    func testMixedTailWithTrailingBurstIsNotSilent() {
        var tail = [Float](repeating: 0, count: 640)               // 40 ms room tone
        tail.append(contentsOf: sine(amplitude: 0.3, seconds: 0.02)) // trailing phoneme
        XCTAssertFalse(PostRollDecision.tailIsSilent(samples: tail, sampleRate: 16_000))
    }

    func testUniformlyLoudTailCannotSelfClassifyAsSilent() {
        // Relative-threshold-only logic would call a continuous speech tail
        // "silent" (its own p5 floor tracks it). The absolute cap prevents that.
        XCTAssertFalse(PostRollDecision.tailIsSilent(samples: sine(amplitude: 0.4, seconds: 0.12), sampleRate: 16_000))
    }

    // MARK: Task 3 — SNR-aware extension (K-54)

    private func makeSnrAwareConfig(minMs: Int = 60, maxMs: Int = 150, segmentMs: Int = 2000) -> PostRollDecision.Config {
        let c = PostRollDecision.ExtensionConstants()
        return PostRollDecision.Config(minMs: minMs, maxMs: maxMs, extensionPolicy: .snrAware(c))
    }

    func testEstimatedSNR_SilenceNearZero() {
        let silence = [Float](repeating: 0, count: 3200) // 200 ms
        let snr = PostRollDecision.estimatedSNR(samples: silence, sampleRate: 16_000)
        XCTAssertLessThan(snr, 2, "pure silence should have near-zero SNR")
    }

    func testEstimatedSNR_SpeechHigh() {
        // Mix silence floor + loud sine burst => high peak-floor delta
        var samples = [Float](repeating: 0.0005, count: 1600) // low floor
        samples.append(contentsOf: sine(amplitude: 0.4, seconds: 0.1))
        let snr = PostRollDecision.estimatedSNR(samples: samples, sampleRate: 16_000)
        XCTAssertGreaterThan(snr, 12, "speech over quiet floor should be trusted SNR")
    }

    func testKeyUpRingMatchesExplicitTrailingAlignment() {
        let window = 320
        let amplitudes: [Float] = [
            0.002, 0.013, 0.05, 0.002, 0.02, 0.10, 0.015, 0.02, 0.2, 0.004, 0.0025, 0.002,
        ]
        let aligned = amplitudes.flatMap { [Float](repeating: $0, count: window) }
        let expected = PostRollDecision.analyzeRingAtKeyUp(samples: aligned, sampleRate: 16_000)
        XCTAssertEqual(expected.trailingQuietMs, 40)
        XCTAssertEqual(expected.snrDb, PostRollDecision.estimatedSNR(samples: aligned, sampleRate: 16_000))
        for remainder in [1, 3, 17, 256, window - 1] {
            let unaligned = [Float](repeating: 0.9, count: remainder) + aligned
            XCTAssertEqual(PostRollDecision.analyzeRingAtKeyUp(samples: unaligned, sampleRate: 16_000), expected)
        }
    }

    func testEffectiveMax_LowSNR_ExtendsToAbsoluteCap() {
        let config = makeSnrAwareConfig(minMs: 60, maxMs: 150, segmentMs: 800)
        XCTAssertEqual(PostRollDecision.effectiveMaxMs(config: config, segmentEstimateMs: 800, snrDb: 5), 1500)
        XCTAssertEqual(PostRollDecision.effectiveMaxMs(config: config, segmentEstimateMs: 4000, snrDb: 0), 1500)
    }

    func testEffectiveMax_TrustedRoom_CappedByRelativeCap() {
        let config = makeSnrAwareConfig(minMs: 60, maxMs: 150)
        // 2000 ms segment => relativeCap 600, max 150 => effective 600
        XCTAssertEqual(PostRollDecision.effectiveMaxMs(config: config, segmentEstimateMs: 2000, snrDb: 20), 600)
        // 800 ms => 240, max 150 => 240
        XCTAssertEqual(PostRollDecision.effectiveMaxMs(config: config, segmentEstimateMs: 800, snrDb: 20), 240)
        // 300 ms => 90, but floor is max 150, so stays 150
        XCTAssertEqual(PostRollDecision.effectiveMaxMs(config: config, segmentEstimateMs: 300, snrDb: 20), 150)
        // Very long 5000 => 1500 cap (relative 1500, absolute 1500)
        XCTAssertEqual(PostRollDecision.effectiveMaxMs(config: config, segmentEstimateMs: 5000, snrDb: 20), 1500)
    }

    func testRequiredQuietPolls_LowVsTrusted() {
        let config = makeSnrAwareConfig(minMs: 60, maxMs: 150)
        // Low SNR => 3 polls (default)
        XCTAssertEqual(PostRollDecision.requiredQuietPolls(config: config, snrDb: 5), 3)
        // Trusted => ceil(100 / 15) = 7 polls
        XCTAssertEqual(PostRollDecision.requiredQuietPolls(config: config, snrDb: 20), 7)
    }

    func testTrustedTailSpeechLikePreventsEarlyFinish() {
        let config = makeSnrAwareConfig(minMs: 60, maxMs: 150)
        // Trusted SNR 20, segment 2000 => effective 600, quiet polls 7
        // Tail still speech-like => must NOT finish even though silent polls >=3 and elapsed > min
        XCTAssertFalse(PostRollDecision.shouldFinishExtended(
            config: config, segmentEstimateMs: 2000, snrDb: 20,
            elapsedMs: 200, consecutiveSilentPolls: 10, tailIsSpeechLike: true))
        // Once tail quiets, need 7 polls, not 3
        XCTAssertFalse(PostRollDecision.shouldFinishExtended(
            config: config, segmentEstimateMs: 2000, snrDb: 20,
            elapsedMs: 90, consecutiveSilentPolls: 5, tailIsSpeechLike: false))
        XCTAssertTrue(PostRollDecision.shouldFinishExtended(
            config: config, segmentEstimateMs: 2000, snrDb: 20,
            elapsedMs: 110, consecutiveSilentPolls: 7, tailIsSpeechLike: false))
    }

    func testLowSNR_RunsToBackstopWithoutClipping() {
        let config = makeSnrAwareConfig(minMs: 60, maxMs: 150)
        // Low SNR 5 dB => effective 1500, quiet polls 3, but speech-like still blocks
        // At 200 ms with speech, should NOT finish (would have clipped at 150 old ceiling)
        XCTAssertFalse(PostRollDecision.shouldFinishExtended(
            config: config, segmentEstimateMs: 2000, snrDb: 5,
            elapsedMs: 200, consecutiveSilentPolls: 0, tailIsSpeechLike: true))
        // At 1400 ms still speech-like => still not finish
        XCTAssertFalse(PostRollDecision.shouldFinishExtended(
            config: config, segmentEstimateMs: 2000, snrDb: 5,
            elapsedMs: 1400, consecutiveSilentPolls: 0, tailIsSpeechLike: true))
        // Only at absolute cap does it finish regardless
        XCTAssertTrue(PostRollDecision.shouldFinishExtended(
            config: config, segmentEstimateMs: 2000, snrDb: 5,
            elapsedMs: 1500, consecutiveSilentPolls: 0, tailIsSpeechLike: true))
    }

    func testFloorStillEnforcedInAllModes() {
        let config = makeSnrAwareConfig(minMs: 60, maxMs: 150)
        // Low SNR but elapsed < min => never finish even with silence
        XCTAssertFalse(PostRollDecision.shouldFinishExtended(
            config: config, segmentEstimateMs: 2000, snrDb: 5,
            elapsedMs: 30, consecutiveSilentPolls: 10, tailIsSpeechLike: false))
        // Trusted same
        XCTAssertFalse(PostRollDecision.shouldFinishExtended(
            config: config, segmentEstimateMs: 2000, snrDb: 20,
            elapsedMs: 59, consecutiveSilentPolls: 7, tailIsSpeechLike: false))
        XCTAssertTrue(PostRollDecision.shouldFinishExtended(
            config: config, segmentEstimateMs: 2000, snrDb: 20,
            elapsedMs: 60, consecutiveSilentPolls: 7, tailIsSpeechLike: false))
    }

    func testFixedPolicyIgnoresSNR() {
        let fixed = PostRollDecision.Config(minMs: 60, maxMs: 150)
        XCTAssertEqual(PostRollDecision.effectiveMaxMs(config: fixed, segmentEstimateMs: 5000, snrDb: 0), 150)
        XCTAssertEqual(PostRollDecision.requiredQuietPolls(config: fixed, snrDb: 50), 3)
        // Fixed shouldFinish matches legacy
        XCTAssertFalse(PostRollDecision.shouldFinish(config: fixed, elapsedMs: 80, consecutiveSilentPolls: 2))
        XCTAssertTrue(PostRollDecision.shouldFinish(config: fixed, elapsedMs: 80, consecutiveSilentPolls: 3))
    }

    func testTailIsSpeechLike_DetectsTrailingPhoneme() {
        var tail = [Float](repeating: 0, count: 640)
        tail.append(contentsOf: sine(amplitude: 0.3, seconds: 0.02))
        XCTAssertTrue(PostRollDecision.tailIsSpeechLike(samples: tail, sampleRate: 16_000))
        let silence = [Float](repeating: 0, count: 960)
        XCTAssertFalse(PostRollDecision.tailIsSpeechLike(samples: silence, sampleRate: 16_000))
    }

    func testAnalyzeTailMatchesSeparatePredicates() {
        var trailingBurst = [Float](repeating: 0, count: 640)
        trailingBurst.append(contentsOf: sine(amplitude: 0.3, seconds: 0.02))

        var subtleTail = [Float](repeating: 0.001, count: 640)
        subtleTail.append(contentsOf: [Float](repeating: 0.0018, count: 320)) // ~+5.1 dB over floor

        let samplesList: [[Float]] = [
            [],
            [Float](repeating: 0, count: 960),
            sine(amplitude: 0.4, seconds: 0.12),
            trailingBurst,
            subtleTail
        ]
        for samples in samplesList {
            for margin: Float in [3, 6, 9] {
                let status = PostRollDecision.analyzeTail(
                    samples: samples, sampleRate: 16_000, floorMarginDb: margin
                )
                XCTAssertEqual(
                    status.isSilent,
                    PostRollDecision.tailIsSilent(samples: samples, sampleRate: 16_000)
                )
                XCTAssertEqual(
                    status.isSpeechLike,
                    PostRollDecision.tailIsSpeechLike(samples: samples, sampleRate: 16_000, floorMarginDb: margin)
                )
            }
        }
    }

    func testGoldensUnchanged_FixedConfigMatchesLegacy() {
        // The new ExtensionPolicy defaults to .fixed, so existing goldens (which use
        // fixed) are unaffected. This pins that the snrAware path is opt-in via
        // defaults and does not alter fixed behavior.
        let legacy = PostRollDecision.Config(minMs: 100, maxMs: 150)
        let newDefault = PostRollDecision.Config(minMs: 100, maxMs: 150)
        XCTAssertEqual(legacy.extensionPolicy, .fixed)
        XCTAssertEqual(newDefault.extensionPolicy, .fixed)
        for elapsed in [0, 50, 99, 100, 120, 150, 200] {
            for polls in [0, 2, 3, 10] {
                XCTAssertEqual(
                    PostRollDecision.shouldFinish(config: legacy, elapsedMs: elapsed, consecutiveSilentPolls: polls),
                    PostRollDecision.shouldFinish(config: newDefault, elapsedMs: elapsed, consecutiveSilentPolls: polls)
                )
            }
        }
    }

    func testAnalyzeRingAtKeyUpMeasuresSNRAndTrailingQuietMs() {
        let empty = PostRollDecision.analyzeRingAtKeyUp(samples: [], sampleRate: 16_000)
        XCTAssertEqual(empty, PostRollDecision.KeyUpRingAnalysis(snrDb: 0, trailingQuietMs: 0))

        let pureSpeech = sine(amplitude: 0.4, seconds: 0.25)
        let speechEnd = PostRollDecision.analyzeRingAtKeyUp(samples: pureSpeech, sampleRate: 16_000)
        XCTAssertEqual(speechEnd.trailingQuietMs, 0)

        var speechThenQuiet = sine(amplitude: 0.4, seconds: 0.15)
        speechThenQuiet.append(contentsOf: [Float](repeating: 0, count: 1600)) // 100 ms silence
        let quietEnd = PostRollDecision.analyzeRingAtKeyUp(samples: speechThenQuiet, sampleRate: 16_000)
        XCTAssertGreaterThanOrEqual(quietEnd.snrDb, 12)
        XCTAssertGreaterThanOrEqual(quietEnd.trailingQuietMs, 80)
    }

    func testPreKeyUpCreditAppliesOnlyToTrustedNonBluetoothWithQuietTail() {
        let snrConfig = makeSnrAwareConfig(minMs: 60, maxMs: 150)

        // Trusted builtin room with 100 ms trailing quiet => credited down to 15 ms floor
        let trusted = PostRollDecision.preKeyUpCredit(
            config: snrConfig, snrDb: 20, trailingQuietMs: 100, isBluetooth: false
        )
        XCTAssertEqual(trusted.effectiveMinMs, 15)
        XCTAssertEqual(trusted.creditedQuietMs, 100)
        XCTAssertEqual(trusted.minPostKeyUpChecks, 2)

        // Bluetooth never credits pre-key-up silence
        let bt = PostRollDecision.preKeyUpCredit(
            config: snrConfig, snrDb: 20, trailingQuietMs: 100, isBluetooth: true
        )
        XCTAssertEqual(bt.effectiveMinMs, 60)
        XCTAssertEqual(bt.creditedQuietMs, 0)
        XCTAssertEqual(bt.minPostKeyUpChecks, 3)

        // Low-SNR room never credits
        let lowSnr = PostRollDecision.preKeyUpCredit(
            config: snrConfig, snrDb: 5, trailingQuietMs: 100, isBluetooth: false
        )
        XCTAssertEqual(lowSnr.effectiveMinMs, 60)
        XCTAssertEqual(lowSnr.creditedQuietMs, 0)

        // Active speech right up to key-up (0 ms quiet) never credits
        let noQuiet = PostRollDecision.preKeyUpCredit(
            config: snrConfig, snrDb: 20, trailingQuietMs: 0, isBluetooth: false
        )
        XCTAssertEqual(noQuiet.effectiveMinMs, 60)
        XCTAssertEqual(noQuiet.creditedQuietMs, 0)

        // Fixed policy never credits
        let fixed = PostRollDecision.Config(minMs: 60, maxMs: 150)
        let fixedCredit = PostRollDecision.preKeyUpCredit(
            config: fixed, snrDb: 20, trailingQuietMs: 100, isBluetooth: false
        )
        XCTAssertEqual(fixedCredit.effectiveMinMs, 60)
        XCTAssertEqual(fixedCredit.creditedQuietMs, 0)
    }

    func testShouldFinishWithSilenceDurationHonorsCreditAndSpeechReset() {
        let snrConfig = makeSnrAwareConfig(minMs: 60, maxMs: 150)

        // Credited path finishes at 15 ms floor once >= 2 post-key-up checks and >= 100 ms continuous quiet hold
        XCTAssertTrue(PostRollDecision.shouldFinishWithSilenceDuration(
            config: snrConfig, segmentEstimateMs: 2000, snrDb: 20,
            elapsedMs: 15, continuousQuietMs: 110, postKeyUpQuietChecks: 2,
            tailIsSpeechLike: false, effectiveMinMs: 15, minPostKeyUpChecks: 2
        ))

        // Blocked if fewer than 2 post-key-up quiet checks
        XCTAssertFalse(PostRollDecision.shouldFinishWithSilenceDuration(
            config: snrConfig, segmentEstimateMs: 2000, snrDb: 20,
            elapsedMs: 15, continuousQuietMs: 110, postKeyUpQuietChecks: 1,
            tailIsSpeechLike: false, effectiveMinMs: 15, minPostKeyUpChecks: 2
        ))

        // Blocked if below effectiveMinMs
        XCTAssertFalse(PostRollDecision.shouldFinishWithSilenceDuration(
            config: snrConfig, segmentEstimateMs: 2000, snrDb: 20,
            elapsedMs: 10, continuousQuietMs: 110, postKeyUpQuietChecks: 2,
            tailIsSpeechLike: false, effectiveMinMs: 15, minPostKeyUpChecks: 2
        ))

        // Blocked if tail still speech-like
        XCTAssertFalse(PostRollDecision.shouldFinishWithSilenceDuration(
            config: snrConfig, segmentEstimateMs: 2000, snrDb: 20,
            elapsedMs: 40, continuousQuietMs: 120, postKeyUpQuietChecks: 3,
            tailIsSpeechLike: true, effectiveMinMs: 15, minPostKeyUpChecks: 2
        ))
    }

    func testQuietStartAfterTailClearBackdatesWithoutCrossingKeyUpStart() {
        let keyUp = ContinuousClock.now + .seconds(100)
        // Speech stopped right at keyUp; tail (960 samples = 60 ms) finishes clearing at +75 ms.
        XCTAssertEqual(
            PostRollDecision.quietStartAfterTailClear(now: keyUp + .milliseconds(75), start: keyUp, tailSampleCount: 960),
            keyUp + .milliseconds(15)
        )
        // If tail clears earlier than 60 ms after keyUp, quiet start clamps cleanly to keyUp.
        XCTAssertEqual(
            PostRollDecision.quietStartAfterTailClear(now: keyUp + .milliseconds(40), start: keyUp, tailSampleCount: 960),
            keyUp
        )
    }

    func testEffectiveQuietToStopMsUsesHighSnrTierOnlyInDeepQuietNonBluetoothRooms() {
        let c = PostRollDecision.ExtensionConstants()
        // High SNR (>= 18 dB) + deep-quiet tail (<= -45 dBFS) + non-BT → 65 ms
        XCTAssertEqual(
            PostRollDecision.effectiveQuietToStopMs(constants: c, snrDb: 22, tailMaxWindowDb: -48, isBluetooth: false),
            65
        )
        // Moderate SNR (14 dB) stays at 100 ms
        XCTAssertEqual(
            PostRollDecision.effectiveQuietToStopMs(constants: c, snrDb: 14, tailMaxWindowDb: -48, isBluetooth: false),
            100
        )
        // Elevated tail (-40 dBFS) stays at 100 ms
        XCTAssertEqual(
            PostRollDecision.effectiveQuietToStopMs(constants: c, snrDb: 22, tailMaxWindowDb: -40, isBluetooth: false),
            100
        )
        // Bluetooth always stays at 100 ms
        XCTAssertEqual(
            PostRollDecision.effectiveQuietToStopMs(constants: c, snrDb: 22, tailMaxWindowDb: -48, isBluetooth: true),
            100
        )
    }

    func testShouldFinishWithSilenceDurationHonorsTwoTierHighSnrGate() {
        let snrConfig = makeSnrAwareConfig(minMs: 60, maxMs: 150)
        // High SNR + deep-quiet tail finishes at 65 ms
        XCTAssertTrue(PostRollDecision.shouldFinishWithSilenceDuration(
            config: snrConfig, segmentEstimateMs: 2000, snrDb: 20,
            elapsedMs: 65, continuousQuietMs: 65, postKeyUpQuietChecks: 2,
            tailIsSpeechLike: false, effectiveMinMs: 15, minPostKeyUpChecks: 2,
            tailMaxWindowDb: -50, isBluetooth: false
        ))
        // Moderate SNR (14 dB) waits until 100 ms
        XCTAssertFalse(PostRollDecision.shouldFinishWithSilenceDuration(
            config: snrConfig, segmentEstimateMs: 2000, snrDb: 14,
            elapsedMs: 65, continuousQuietMs: 65, postKeyUpQuietChecks: 2,
            tailIsSpeechLike: false, effectiveMinMs: 15, minPostKeyUpChecks: 2,
            tailMaxWindowDb: -50, isBluetooth: false
        ))
        XCTAssertTrue(PostRollDecision.shouldFinishWithSilenceDuration(
            config: snrConfig, segmentEstimateMs: 2000, snrDb: 14,
            elapsedMs: 100, continuousQuietMs: 100, postKeyUpQuietChecks: 2,
            tailIsSpeechLike: false, effectiveMinMs: 15, minPostKeyUpChecks: 2,
            tailMaxWindowDb: -50, isBluetooth: false
        ))
    }

    func testAnalyzeRingAtKeyUpRequiresFullTrailingWindowOn4096Ring() {
        // 4096 = 12 * 320 + 256: 255 quiet samples (< 1 full 20 ms window) must report 0 ms
        var subWindowRing = [Float](repeating: 0, count: 1_600)
        subWindowRing.append(contentsOf: sine(amplitude: 0.4, seconds: Double(2_241) / 16_000.0))
        subWindowRing.append(contentsOf: [Float](repeating: 0, count: 255))
        XCTAssertEqual(subWindowRing.count, 4_096)
        let subAnalysis = PostRollDecision.analyzeRingAtKeyUp(samples: subWindowRing, sampleRate: 16_000)
        XCTAssertEqual(subAnalysis.trailingQuietMs, 0)

        // Exact 320 trailing quiet samples (1 full 20 ms window) must report 20 ms
        var fullWindowRing = [Float](repeating: 0, count: 1_600)
        fullWindowRing.append(contentsOf: sine(amplitude: 0.4, seconds: Double(2_176) / 16_000.0))
        fullWindowRing.append(contentsOf: [Float](repeating: 0, count: 320))
        XCTAssertEqual(fullWindowRing.count, 4_096)
        let fullAnalysis = PostRollDecision.analyzeRingAtKeyUp(samples: fullWindowRing, sampleRate: 16_000)
        XCTAssertGreaterThanOrEqual(fullAnalysis.snrDb, 12)
        XCTAssertEqual(fullAnalysis.trailingQuietMs, 20)
        XCTAssertGreaterThanOrEqual(fullAnalysis.trailingEnergyDropDb, 12)
        XCTAssertLessThanOrEqual(fullAnalysis.lastWindowDb, -40)
    }

    func testAnalyzeRingAtKeyUpMeasuresFallingEnergyDropBelowPriorPeak() {
        // Prior active speech (~ -11 dBFS) dropping cleanly into a trailing decayed window (~ -44 dBFS)
        var decayingRing = sine(amplitude: 0.4, seconds: 0.20) // 3200 samples
        decayingRing.append(contentsOf: sine(amplitude: 0.0085, seconds: 0.056)) // 896 samples (~ -44.4 dBFS)
        XCTAssertEqual(decayingRing.count, 4_096)
        let analysis = PostRollDecision.analyzeRingAtKeyUp(samples: decayingRing, sampleRate: 16_000)
        XCTAssertGreaterThanOrEqual(analysis.trailingEnergyDropDb, 20)
        XCTAssertLessThanOrEqual(analysis.lastWindowDb, -40)
    }

    func testAnalyzeRingAtKeyUpPreservesTrustedSNRAfterPauseViaSessionPeak() {
        // 256 ms uniform -45 dBFS room-floor ring (speech peak scrolled off ring during ~0.3 s pause)
        let floorRing = sine(amplitude: 0.0079, seconds: 0.256) // RMS ~ -45 dBFS
        XCTAssertEqual(floorRing.count, 4_096)

        let withoutSessionPeak = PostRollDecision.analyzeRingAtKeyUp(
            samples: floorRing,
            sampleRate: 16_000,
            sessionPeakDb: nil
        )
        XCTAssertLessThan(withoutSessionPeak.snrDb, 5)

        let withSessionPeak = PostRollDecision.analyzeRingAtKeyUp(
            samples: floorRing,
            sampleRate: 16_000,
            sessionPeakDb: -15
        )
        XCTAssertGreaterThanOrEqual(withSessionPeak.snrDb, 25)

        // Truly noisy room (-26 dBFS floor, -18 dBFS speech peak) remains below trustSnrDb (< 12 dB)
        let noisyFloorRing = sine(amplitude: 0.0708, seconds: 0.256) // RMS ~ -26 dBFS
        let noisyAnalysis = PostRollDecision.analyzeRingAtKeyUp(
            samples: noisyFloorRing,
            sampleRate: 16_000,
            sessionPeakDb: -18
        )
        XCTAssertLessThan(noisyAnalysis.snrDb, 12)
    }

    func testAnalyzeTailWithDefaultFloorMarginIgnoresThreePointFiveDbQuietRoomJitter() {
        // 60 ms tail: two -45 dBFS windows + one -41.5 dBFS jitter window (+3.5 dB jitter)
        var jitterTail = sine(amplitude: 0.0079, seconds: 0.04)
        jitterTail.append(contentsOf: sine(amplitude: 0.0119, seconds: 0.02))
        XCTAssertEqual(jitterTail.count, 960)

        let constants = PostRollDecision.ExtensionConstants()
        let jitterStatus = PostRollDecision.analyzeTail(
            samples: jitterTail,
            sampleRate: 16_000,
            floorMarginDb: constants.floorMarginDb
        )
        XCTAssertFalse(jitterStatus.isSpeechLike, "3.5 dB quiet-room jitter must not reset quietSince")

        // Real trailing phoneme at -28 dBFS stays speech-like
        var phonemeTail = sine(amplitude: 0.0079, seconds: 0.04)
        phonemeTail.append(contentsOf: sine(amplitude: 0.056, seconds: 0.02))
        let phonemeStatus = PostRollDecision.analyzeTail(
            samples: phonemeTail,
            sampleRate: 16_000,
            floorMarginDb: constants.floorMarginDb
        )
        XCTAssertTrue(phonemeStatus.isSpeechLike)
    }
}
