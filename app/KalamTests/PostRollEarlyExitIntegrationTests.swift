import AppKit
import XCTest
import AVFoundation
@testable import Kalam_test

// Direct recorder tests bypass the activity held by DictationRuntime.
@MainActor
func beginAudioTimingTest() -> AppNapActivityGuard {
    if ProcessInfo.processInfo.environment["KALAM_AUDIO_TIMING"] == "1" {
        XCTAssertEqual(NSApp.activationPolicy(), .prohibited, "Expected an isolated audio test host")
    }
    let activity = AppNapActivityGuard()
    activity.sync(active: true, keepAlwaysAwake: false)
    return activity
}

final class PostRollEarlyExitIntegrationTests: XCTestCase {
    @MainActor
    func testStalledBackupStopsAtRelativeCapAndKeepsOriginalWorkerEntry() async throws {
        let activity = beginAudioTimingTest()
        defer { activity.endIfNeeded() }

        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        recorder.process(buffer: buffer(seconds: 0.15, amplitude: 0.4))
        recorder.process(buffer: buffer(seconds: 0.10, amplitude: 0))
        let backup = BackupMicrophone(synthetic: recorder)
        let start = ContinuousClock.now
        let trace = CaptureDrainTrace(released: start - .milliseconds(25))
        let entry = start - .milliseconds(20)
        trace.mark { $0.submitted = start - .milliseconds(22); $0.entered = entry }

        // No more callbacks. Exaggerate the interval so waiting a full extra
        // poll is distinguishable from normal scheduler jitter at the cap.
        let config = PostRollDecision.Config(
            minMs: 60, maxMs: 150, pollIntervalMs: 1_500, extensionPolicy: .snrAware(.init())
        )
        let pcm = await backup.finish(config: config, segmentMs: 500, trace: trace)
        defer { pcm?.discard() }
        let received = ContinuousClock.now
        let elapsed = start.duration(to: received)
        XCTAssertGreaterThan(pcm?.count ?? 0, 0)
        XCTAssertEqual(recorder.lastPostRollDiagnostics.exitReason, .relativeCap)
        XCTAssertNil(trace.marks.fresh)
        XCTAssertEqual(trace.fields(received: .now).queueUs, 2_000)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(150))
        XCTAssertLessThan(elapsed, .milliseconds(750), "\(trace.fields(received: received)), \(trace.contentionFields())")
    }

    @MainActor
    func testPostRollBoundsRespectEarlyExitFloorAndInjectedDefaults() throws {
        let name = "PostRoll.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let runtime = DictationRuntime(defaults: defaults)
        defaults.set(50, forKey: "internal.latency.postRollMinMs")
        defaults.set(55, forKey: "internal.latency.postRollMaxMs")
        XCTAssertEqual(runtime.postRollBoundsForTesting, 60...60)
        defaults.set(85, forKey: "internal.latency.postRollMinMs")
        defaults.set(175, forKey: "internal.latency.postRollMaxMs")
        XCTAssertEqual(runtime.postRollBoundsForTesting, 85...175)
    }

    private func buffer(seconds: Double, amplitude: Float, sampleRate: Double = 16_000) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let frames = AVAudioFrameCount(sampleRate * seconds)
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buf.frameLength = frames
        let rateF = Float(sampleRate)
        for i in 0..<Int(frames) {
            // All-Float arithmetic: mixed Double/Float literals time out the
            // Swift 6 type checker in this toolchain (known repo pitfall).
            let phase = (Float(i) / rateF) * (2 * Float.pi) * 220
            buf.floatChannelData![0][i] = amplitude * sin(phase)
        }
        return buf
    }

    @MainActor
    private func feed(
        _ recorder: AudioRecorder, seconds: Double, amplitude: Float,
        count: Int, every interval: Duration, delay: Duration = .zero
    ) -> Task<Void, Never> {
        let frame = buffer(seconds: seconds, amplitude: amplitude)
        let task = Task { @MainActor in
            do {
                if delay > .zero { try await Task.sleep(for: delay) }
                for _ in 0..<count {
                    try Task.checkCancellation()
                    recorder.process(buffer: frame)
                    try await Task.sleep(for: interval)
                }
            } catch is CancellationError {
                return
            } catch {
                XCTFail("Unexpected feeder error")
            }
        }
        addTeardownBlock {
            task.cancel()
            await task.value
        }
        return task
    }

    @MainActor
    func testCancelledFeederDoesNotFloodTheNextRecording() async {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let feeder = feed(recorder, seconds: 0.03, amplitude: 0, count: 400, every: .milliseconds(8))
        // Both run on MainActor. Cancel before the first suspension and start
        // a new generation before giving the stale producer a turn.
        feeder.cancel()
        recorder.beginCollectingForTesting()
        await feeder.value
        XCTAssertEqual(recorder.publishedCallbackCount(), 0)
        recorder.discardBufferedCapture()
    }

    @MainActor
    func testSilentTailFinishesBeforeTheOldFixedSleepWould() async throws {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let generation = recorder.captureGeneration
        // Speech-like level fills the ring, mirroring a just-ended utterance.
        recorder.process(buffer: buffer(seconds: 1.0, amplitude: 0.4))
        // Trailing silence arrives as a CONTINUOUS stream from the mic tap in
        // production, so mirror that: feed zeros on a timer instead of one
        // synthetic buffer (a lone follow-up buffer can be swallowed by
        // AVAudioConverter inter-buffer priming, which never happens on a
        // live stream).
        let feeder = feed(recorder, seconds: 0.03, amplitude: 0, count: 400, every: .milliseconds(8))
        defer { feeder.cancel() }
        // Give the feeder enough beats for the ring's 960-sample tail to be
        // genuinely zeros: AVAudioConverter batches small inputs and can
        // withhold converted output for many calls before releasing it in a
        // burst (observed live: zeros surfaced only after ~250 ms of feeding).
        try await Task.sleep(nanoseconds: 300_000_000)

        let config = PostRollDecision.Config(minMs: 60, maxMs: 150)
        let start = CFAbsoluteTimeGetCurrent()
        let samples = await recorder.stopWithEarlyExit(pinnedGeneration: generation, config: config)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000

        XCTAssertFalse(samples.isEmpty)
        // Early exit must finish at/below the old fixed-sleep ceiling (150)
        // with generous margin for VM scheduling noise.
        XCTAssertLessThan(elapsedMs, 145)
    }

    @MainActor
    func testTimeoutsWithoutNewCallbacksDoNotCountAsQuietPolls() async {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let generation = recorder.captureGeneration
        recorder.process(buffer: buffer(seconds: 0.06, amplitude: 0))

        let ceilingMs = 160
        let config = PostRollDecision.Config(minMs: 20, maxMs: ceilingMs)
        let clock = ContinuousClock()
        let start = clock.now
        let samples = await recorder.stopWithEarlyExit(pinnedGeneration: generation, config: config)

        XCTAssertFalse(samples.isEmpty)
        XCTAssertGreaterThanOrEqual(start.duration(to: clock.now), .milliseconds(ceilingMs - 1))
    }

    @MainActor
    func testActiveSpeechWaitsToTheCeiling() async throws {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let generation = recorder.captureGeneration

        // Keep the tail loud for longer than the ceiling.
        let feeder = feed(recorder, seconds: 0.06, amplitude: 0.4, count: 40, every: .milliseconds(30))
        defer { feeder.cancel() }

        let config = PostRollDecision.Config(minMs: 40, maxMs: 150)
        let start = CFAbsoluteTimeGetCurrent()
        _ = await recorder.stopWithEarlyExit(pinnedGeneration: generation, config: config)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000

        // Ceiling honored (plus generous scheduling slack); never EARLY.
        XCTAssertGreaterThanOrEqual(elapsedMs, 130)
    }

    @MainActor
    func testSupersededStopStillReturnsEmptyWithoutTouchingNewerSession() async throws {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()          // session A
        recorder.process(buffer: buffer(seconds: 0.2, amplitude: 0.4))
        let staleGeneration = recorder.captureGeneration
        recorder.beginCollectingForTesting()          // rapid re-record bumps the session
        recorder.process(buffer: buffer(seconds: 0.2, amplitude: 0.4))
        let currentGeneration = recorder.captureGeneration
        XCTAssertNotEqual(staleGeneration, currentGeneration)

        let config = PostRollDecision.Config(minMs: 10, maxMs: 40)
        let staleResult = await recorder.stopWithEarlyExit(pinnedGeneration: staleGeneration, config: config)
        XCTAssertTrue(staleResult.isEmpty)

        let currentResult = await recorder.finishStop(expectedGeneration: currentGeneration)
        XCTAssertFalse(currentResult.isEmpty)
    }

    @MainActor
    func testSnrAwareTrustedQuietTailFinishesNearTightenedQuietBudget() async throws {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let generation = recorder.captureGeneration

        // Fill the 256 ms ring (4096 samples) with speech + trailing silence so
        // p95 - p05 gives trusted SNR (>= 12 dB) while the 960-sample tail is quiet.
        recorder.process(buffer: buffer(seconds: 0.15, amplitude: 0.4))
        recorder.process(buffer: buffer(seconds: 0.10, amplitude: 0.0))
        XCTAssertGreaterThanOrEqual(recorder.estimateRoomSNR(expectedGeneration: generation), 12)

        let feeder = feed(recorder, seconds: 0.03, amplitude: 0.0, count: 200, every: .milliseconds(8))
        defer { feeder.cancel() }

        let config = PostRollDecision.Config(
            minMs: 60,
            maxMs: 150,
            extensionPolicy: .snrAware(PostRollDecision.ExtensionConstants())
        )
        let start = CFAbsoluteTimeGetCurrent()
        let samples = await recorder.stopWithEarlyExit(
            pinnedGeneration: generation,
            config: config,
            segmentEstimateMs: 2000
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000

        XCTAssertFalse(samples.isEmpty)
        XCTAssertGreaterThanOrEqual(recorder.lastPostRollSNR, 12)
        XCTAssertGreaterThanOrEqual(elapsedMs, 12)
        // Pre-key-up silence credit + buffer-driven wakeups finish well under 65 ms
        // (vs 105+ ms uncredited and 255+ ms pre-Track-1).
        XCTAssertLessThan(elapsedMs, 65)
    }

    @MainActor
    func testSnrAwareActiveSpeechAtKeyUpDoesNotCreditEarlyExit() async throws {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let generation = recorder.captureGeneration

        // Earlier silence sets p05 floor (trusted room SNR >= 12 dB), while
        // loud speech right at the end ensures 0 ms pre-key-up quiet credit.
        recorder.process(buffer: buffer(seconds: 0.06, amplitude: 0.0))
        recorder.process(buffer: buffer(seconds: 0.18, amplitude: 0.4))
        XCTAssertGreaterThanOrEqual(recorder.estimateRoomSNR(expectedGeneration: generation), 12)

        // Sample the active speech at key-up before feeding silence.
        let feeder = feed(
            recorder, seconds: 0.03, amplitude: 0.0, count: 200, every: .milliseconds(8), delay: .milliseconds(20)
        )
        defer { feeder.cancel() }

        let config = PostRollDecision.Config(
            minMs: 60,
            maxMs: 150,
            extensionPolicy: .snrAware(PostRollDecision.ExtensionConstants())
        )
        let start = CFAbsoluteTimeGetCurrent()
        let samples = await recorder.stopWithEarlyExit(
            pinnedGeneration: generation,
            config: config,
            segmentEstimateMs: 2000
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000

        XCTAssertFalse(samples.isEmpty)
        XCTAssertGreaterThanOrEqual(recorder.lastPostRollSNR, 12)
        // Active speech at key-up must receive zero credit (effectiveMinMs stays 60 ms
        // and high-SNR quiet window waits the full 65 ms post-speech quiet duration).
        XCTAssertGreaterThanOrEqual(elapsedMs, 60)
    }

    @MainActor
    func testSnrAwareHighSnrRoomExitsFasterThanModerateSnrRoom() async throws {
        // Widen quietToStopMs (260 ms vs 65 ms high-SNR tier) so CI VM scheduling
        // jitter cannot invert the two tiers. Exact default constants (100 ms vs
        // 65 ms) are pinned in PostRollDecisionTests.
        var constants = PostRollDecision.ExtensionConstants()
        constants.quietToStopMs = 260

        func runCapture(noiseAmplitude: Float, speechAmplitude: Float) async -> (elapsedMs: Double, diagnostics: PostRollDecision.Diagnostics) {
            let recorder = AudioRecorder()
            recorder.beginCollectingForTesting()
            let generation = recorder.captureGeneration

            recorder.process(buffer: buffer(seconds: 0.06, amplitude: noiseAmplitude))
            recorder.process(buffer: buffer(seconds: 0.18, amplitude: speechAmplitude))

            let feeder = Task { [weak recorder] in
                let quietChunk = buffer(seconds: 0.03, amplitude: noiseAmplitude)
                // Wait until stopWithEarlyExit reads the key-up ring snapshot so
                // early quiet writes cannot race ahead of SNR estimation.
                while recorder?.lastPostRollSNR == 0 {
                    do { try await Task.sleep(for: .milliseconds(1)) }
                    catch { return }
                }
                for _ in 0..<200 {
                    if Task.isCancelled { return }
                    recorder?.process(buffer: quietChunk)
                    try? await Task.sleep(nanoseconds: 8_000_000)
                }
            }

            let config = PostRollDecision.Config(
                minMs: 60,
                maxMs: 400,
                extensionPolicy: .snrAware(constants)
            )
            let start = ContinuousClock.now
            _ = await recorder.stopWithEarlyExit(
                pinnedGeneration: generation,
                config: config,
                segmentEstimateMs: 2000
            )
            let elapsedMs = start.duration(to: .now).millisecondsDouble
            feeder.cancel()
            await feeder.value
            return (
                elapsedMs: elapsedMs,
                diagnostics: recorder.lastPostRollDiagnostics
            )
        }

        // High SNR (>= 18 dB) + deep-quiet tail (0.0 -> -120 dBFS <= -45 dBFS) uses 65 ms quiet target.
        let high = await runCapture(noiseAmplitude: 0.0, speechAmplitude: 0.4)
        // Moderate SNR (~16.5 dB: 0.08 vs 0.012, tail -41.4 dBFS) keeps the 260 ms quiet target.
        let moderate = await runCapture(noiseAmplitude: 0.012, speechAmplitude: 0.08)

        XCTAssertEqual(high.diagnostics.exitReason, .quietSettled)
        XCTAssertEqual(moderate.diagnostics.exitReason, .quietSettled)
        XCTAssertGreaterThanOrEqual(Float(high.diagnostics.keyUpSnrDb), constants.highSnrDb)
        XCTAssertLessThanOrEqual(Float(high.diagnostics.tailMaxDb), constants.highSnrTailPeakCapDb)
        XCTAssertGreaterThanOrEqual(Float(moderate.diagnostics.keyUpSnrDb), constants.trustSnrDb)
        XCTAssertLessThan(Float(moderate.diagnostics.keyUpSnrDb), constants.highSnrDb)
        XCTAssertGreaterThan(Float(moderate.diagnostics.tailMaxDb), constants.highSnrTailPeakCapDb)

        XCTAssertGreaterThanOrEqual(moderate.elapsedMs, 240)
        XCTAssertLessThan(high.elapsedMs + 80, moderate.elapsedMs)
    }

    @MainActor
    func testLastPostRollDiagnosticsReportsQuietSettledAndCapExits() async throws {
        // 1. Trusted quiet tail settles cleanly with .quietSettled
        let quietRecorder = AudioRecorder()
        quietRecorder.beginCollectingForTesting()
        let quietGen = quietRecorder.captureGeneration
        quietRecorder.process(buffer: buffer(seconds: 0.15, amplitude: 0.4))
        quietRecorder.process(buffer: buffer(seconds: 0.10, amplitude: 0.0))

        let quietFeeder = feed(quietRecorder, seconds: 0.03, amplitude: 0.0, count: 200, every: .milliseconds(8))

        let snrConfig = PostRollDecision.Config(
            minMs: 60,
            maxMs: 150,
            extensionPolicy: .snrAware(PostRollDecision.ExtensionConstants())
        )
        _ = await quietRecorder.stopWithEarlyExit(
            pinnedGeneration: quietGen,
            config: snrConfig,
            segmentEstimateMs: 2000
        )
        quietFeeder.cancel()
        await quietFeeder.value
        let settledDiag = quietRecorder.lastPostRollDiagnostics
        XCTAssertEqual(settledDiag.exitReason, .quietSettled)
        XCTAssertGreaterThanOrEqual(settledDiag.keyUpSnrDb, 12)
        XCTAssertEqual(settledDiag.quietResetCount, 0)

        // 2. Continuous loud tail hits relative cap under SNR-aware policy with resets counted
        let noisyRecorder = AudioRecorder()
        noisyRecorder.beginCollectingForTesting()
        let noisyGen = noisyRecorder.captureGeneration
        noisyRecorder.process(buffer: buffer(seconds: 0.25, amplitude: 0.3))
        let noisyFeeder = feed(noisyRecorder, seconds: 0.06, amplitude: 0.3, count: 40, every: .milliseconds(25))
        defer { noisyFeeder.cancel() }

        var fastCapConstants = PostRollDecision.ExtensionConstants()
        fastCapConstants.trustSnrDb = 0 // Force trusted branch so relativeCap (min 150 ms on 200 ms segment) applies cleanly
        let capConfig = PostRollDecision.Config(
            minMs: 60,
            maxMs: 150,
            extensionPolicy: .snrAware(fastCapConstants)
        )
        _ = await noisyRecorder.stopWithEarlyExit(
            pinnedGeneration: noisyGen,
            config: capConfig,
            segmentEstimateMs: 200
        )
        let capDiag = noisyRecorder.lastPostRollDiagnostics
        XCTAssertEqual(capDiag.exitReason, .relativeCap)
        XCTAssertGreaterThan(capDiag.quietResetCount, 0)
    }

    @MainActor
    func testSessionPeakPreservesTrustedSNRAfterLongQuietPause() async throws {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let generation = recorder.captureGeneration

        // 0.5 s speech burst followed by 0.35 s ambient floor (> 256 ms ring length)
        recorder.process(buffer: buffer(seconds: 0.5, amplitude: 0.35))
        recorder.process(buffer: buffer(seconds: 0.35, amplitude: 0.008))

        var ringSnapshot = try XCTUnwrap(recorder.recentRingSnapshot(expectedGeneration: generation))
        defer { ringSnapshot.samples.secureZero() }
        XCTAssertGreaterThan(ringSnapshot.sessionPeakDb ?? -120, -20)

        let feeder = feed(recorder, seconds: 0.03, amplitude: 0.008, count: 200, every: .milliseconds(8))
        defer { feeder.cancel() }

        let config = PostRollDecision.Config(
            minMs: 60,
            maxMs: 150,
            extensionPolicy: .snrAware(PostRollDecision.ExtensionConstants())
        )
        _ = await recorder.stopWithEarlyExit(
            pinnedGeneration: generation,
            config: config,
            segmentEstimateMs: 2000
        )

        let diag = recorder.lastPostRollDiagnostics
        XCTAssertEqual(diag.exitReason, .quietSettled)
        XCTAssertGreaterThanOrEqual(diag.keyUpSnrDb, 18)
        XCTAssertEqual(diag.quietResetCount, 0)
    }
}
