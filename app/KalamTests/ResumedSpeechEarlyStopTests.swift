import AVFoundation
import KalamTextEngine
import XCTest
@testable import Kalam_test

/// Diagnostic + regression suite for Open Capture Item 1:
/// early stops in `AudioRecorder.stopWithEarlyExit` when speech resumes after a pause.
///
/// Separates **capture completeness** (whether the drained PCM retains the resumed
/// speech burst) from **recognition parity** (whether `SpeculativeASRSession` +
/// `AudioPreparation` retain and decode both bursts once captured), and measures
/// the explicit quiet-room latency tradeoff of extending the post-roll silence gate.
@MainActor
final class ResumedSpeechEarlyStopTests: XCTestCase {
    private func buffer(seconds: Double, amplitude: Float, sampleRate: Double = 16_000) -> sending AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let frames = AVAudioFrameCount(sampleRate * seconds)
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buf.frameLength = frames
        if amplitude > 0 {
            let rateF = Float(sampleRate)
            for i in 0..<Int(frames) {
                let phase = (Float(i) / rateF) * (2 * Float.pi) * 220
                buf.floatChannelData![0][i] = amplitude * sin(phase)
            }
        } else {
            buf.floatChannelData![0].update(repeating: 0, count: Int(frames))
        }
        return buf
    }

    private func streamPostKeyUp(
        recorder: AudioRecorder,
        segments: [(seconds: Double, amplitude: Float)],
        waitForKeyUpSnapshot: Bool = false
    ) -> Task<Void, Never> {
        Task { [weak recorder] in
            // The fresh tone-and-silence fixture publishes positive SNR after
            // reading the ring. Earlier writes can change or block that snapshot.
            while waitForKeyUpSnapshot && recorder?.lastPostRollSNR == 0 {
                do { try await Task.sleep(for: .milliseconds(1)) }
                catch { return }
            }
            for segment in segments {
                let stepSeconds = 0.02
                let steps = max(1, Int((segment.seconds / stepSeconds).rounded()))
                for _ in 0..<steps {
                    if Task.isCancelled { return }
                    recorder?.process(buffer: buffer(seconds: stepSeconds, amplitude: segment.amplitude))
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }
            while !Task.isCancelled {
                recorder?.process(buffer: buffer(seconds: 0.02, amplitude: 0.0))
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
    }

    private func countActiveSamples(in samples: ArraySlice<Float>, threshold: Float = 0.05) -> Int {
        samples.reduce(0) { $0 + (abs($1) > threshold ? 1 : 0) }
    }

    func testPreKeyUpPauseCreditStopsEarlyBeforeResumedSpeechArrives() async {
        // Pre-key-up: 400 ms speech + 100 ms pause -> preKeyUpCredit shrinks
        // effectiveMinMs to 15 ms, minPostKeyUpChecks to 2, and credits 100 ms.
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let generation = recorder.captureGeneration
        recorder.process(buffer: buffer(seconds: 0.40, amplitude: 0.4))
        recorder.process(buffer: buffer(seconds: 0.10, amplitude: 0.0))
        let preKeyUpSamples = recorder.capturedSampleCount(expectedGeneration: generation)

        let feeder = streamPostKeyUp(recorder: recorder, segments: [
            (0.06, 0.0),  // 60 ms more pause after key-up
            (0.24, 0.4),  // resumed speech burst
            (0.16, 0.0),  // trailing silence
        ])
        defer { feeder.cancel() }

        let config = PostRollDecision.Config(
            minMs: 60,
            maxMs: 150,
            extensionPolicy: .snrAware(PostRollDecision.ExtensionConstants())
        )
        var captured = await recorder.stopWithEarlyExit(
            pinnedGeneration: generation,
            config: config,
            segmentEstimateMs: 1500
        )
        defer { captured.secureZero() }

        // Assert which samples were captured. Runner scheduling can delay stop completion.
        let postKeyUpTail = captured.dropFirst(preKeyUpSamples)
        XCTAssertEqual(countActiveSamples(in: postKeyUpTail), 0, "Pre-key-up credit exited before resumed speech arrived")
    }

    func testPostKeyUpInsertedPauseExceedingHighSnrGateStopsEarlyWithinEffectiveMax() async {
        await checkInsertedPause(replayLateWakes: false)
    }

    func testInsertedPauseWithLateTimerWakes() async {
        // Model the first four timer wakes arriving 50 ms late.
        // Four relative sleeps would stretch 80 ms of callbacks past 280 ms.
        await checkInsertedPause(replayLateWakes: true)
    }

    @MainActor
    private final class LateWakeReplay {
        let silence: AVAudioPCMBuffer
        let speech: AVAudioPCMBuffer
        private(set) var elapsedMs = 0

        init(silence: AVAudioPCMBuffer, speech: AVAudioPCMBuffer) {
            self.silence = silence
            self.speech = speech
        }

        func publish(_ frame: Int, to recorder: AudioRecorder) -> Duration {
            let delay = (1...4).contains(frame) ? 50 : 0
            elapsedMs = max(elapsedMs, frame * 20 + delay)
            recorder.process(buffer: (10..<22).contains(frame) ? speech : silence)
            return .milliseconds(elapsedMs)
        }
    }

    // Real microphone callbacks continue while the main actor handles UI work.
    // Keep the simulated input off MainActor and give it sole ownership of its buffers.
    private actor PauseInput {
        let silence: AVAudioPCMBuffer
        let speech: AVAudioPCMBuffer

        init(silence: sending AVAudioPCMBuffer, speech: sending AVAudioPCMBuffer) {
            self.silence = silence
            self.speech = speech
        }

        func play(into recorder: AudioRecorder, after ready: AsyncStream<ContinuousClock.Instant>) async {
            for await origin in ready {
                let clock = ContinuousClock()
                for frame in 0..<30 {
                    if frame > 0 {
                        do { try await clock.sleep(until: origin + .milliseconds(frame * 20)) }
                        catch { return }
                    }
                    guard !Task.isCancelled else { return }
                    XCTAssertFalse(Thread.isMainThread, "Microphone callbacks must be independent of UI work")
                    recorder.process(buffer: (10..<22).contains(frame) ? speech : silence)
                }
            }
        }
    }

    private func checkInsertedPause(replayLateWakes: Bool) async {
        let activity = beginAudioTimingTest()
        defer { activity.endIfNeeded() }

        // Active speech right up to key-up (0 ms pre-key-up credit, effectiveMaxMs = 450 ms),
        // followed by a 200 ms inserted pause before resumed speech.
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let generation = recorder.captureGeneration
        recorder.process(buffer: buffer(seconds: 0.06, amplitude: 0.0))
        recorder.process(buffer: buffer(seconds: 0.18, amplitude: 0.4))
        let preKeyUpSamples = recorder.capturedSampleCount(expectedGeneration: generation)

        let replay = replayLateWakes ? LateWakeReplay(
            silence: buffer(seconds: 0.02, amplitude: 0),
            speech: buffer(seconds: 0.02, amplitude: 0.4)
        ) : nil
        var feeder: Task<Void, Never>?
        if let replay {
            // A stalled runner can deliver all overdue frames in one burst.
            // Step the same recorder one wake at a time so each intended quiet
            // observation is distinct. The first four wakes arrive 50 ms late.
            recorder.replayPostRollFrame.withLock { hook in
                hook = { [weak recorder] frame in
                    guard let recorder else { return .seconds(1) }
                    return replay.publish(frame, to: recorder)
                }
            }
        } else {
            // Keep the independent wall-clock integration test, including the
            // real arrival waiter, actor hops and teardown in its latency budget.
            let ready = AsyncStream<ContinuousClock.Instant>.makeStream()
            recorder.syntheticPostRoll.withLock { hook in
                hook = { ready.continuation.yield(.now); ready.continuation.finish() }
            }
            let input = PauseInput(
                silence: buffer(seconds: 0.02, amplitude: 0),
                speech: buffer(seconds: 0.02, amplitude: 0.4)
            )
            feeder = Task { await input.play(into: recorder, after: ready.stream) }
        }

        let config = PostRollDecision.Config(
            minMs: 60,
            maxMs: 150,
            extensionPolicy: .snrAware(PostRollDecision.ExtensionConstants())
        )
        let start = ContinuousClock.now
        let trace = CaptureDrainTrace(released: start)
        var captured = await recorder.stopWithEarlyExit(
            pinnedGeneration: generation,
            config: config,
            segmentEstimateMs: 1500,
            trace: trace
        )
        let received = ContinuousClock.now
        feeder?.cancel()
        await feeder?.value
        let wallMs = start.duration(to: received).millisecondsDouble
        let elapsedMs = replay.map { Double($0.elapsedMs) } ?? wallMs
        defer { captured.secureZero() }

        let timing = "\(trace.fields(received: received)), \(trace.contentionFields())"
        // The replay must finish on the fifth callback, before overdue frames catch up.
        if let replay {
            XCTAssertEqual(replay.elapsedMs, 130)
            XCTAssertEqual(captured.count - preKeyUpSamples, 5 * 320)
            XCTAssertLessThan(wallMs, 220, timing)
        }
        let diagnostics = recorder.lastPostRollDiagnostics
        XCTAssertEqual(diagnostics.exitReason, .quietSettled)
        XCTAssertEqual(diagnostics.keyUpQuietMs, 0)
        XCTAssertGreaterThanOrEqual(diagnostics.keyUpSnrDb, Int(PostRollDecision.ExtensionConstants().highSnrDb))
        print("Gate elapsedMs=\(Int(elapsedMs)) tailFrames=\(captured.count - preKeyUpSamples) resets=\(diagnostics.quietResetCount)")
        XCTAssertGreaterThanOrEqual(elapsedMs, 55)
        XCTAssertLessThan(elapsedMs, 220, "Tail frames=\(captured.count - preKeyUpSamples), \(timing)")
        let postKeyUpTail = captured.dropFirst(preKeyUpSamples)
        XCTAssertGreaterThanOrEqual(postKeyUpTail.count, 5 * 320, "Clear the 60 ms tail and observe three fresh quiet callbacks")
        XCTAssertLessThanOrEqual(postKeyUpTail.count, 10 * 320)
        XCTAssertEqual(countActiveSamples(in: postKeyUpTail), 0, "High-SNR quiet gate exited during inserted pause")
    }

    func testWaitingThroughPauseRecoversCaptureCompletenessAndRecognitionParityButRegressesQuietLatency() async throws {
        // 1. Capture completeness with relaxed quiet gate (waiting past 140 ms pause)
        let relaxedConstants = PostRollDecision.ExtensionConstants(
            quietToStopMs: 220,
            highSnrQuietToStopMs: 220,
            creditedMinMs: 60
        )
        let relaxedConfig = PostRollDecision.Config(
            minMs: 60,
            maxMs: 150,
            extensionPolicy: .snrAware(relaxedConstants)
        )

        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let generation = recorder.captureGeneration
        recorder.process(buffer: buffer(seconds: 0.06, amplitude: 0.0))
        recorder.process(buffer: buffer(seconds: 0.18, amplitude: 0.4))
        let preKeyUpSamples = recorder.capturedSampleCount(expectedGeneration: generation)

        // Start the fixture after the key-up snapshot. Seven relative sleeps
        // can stretch a 140 ms pause beyond the 220 ms gate on a busy runner.
        let ready = AsyncStream<Void>.makeStream()
        recorder.syntheticPostRoll.withLock { hook in
            hook = { ready.continuation.yield(); ready.continuation.finish() }
        }
        let feeder = Task { @MainActor in
            for await _ in ready.stream {
                let resumeAt = ContinuousClock.now + .milliseconds(140)
                recorder.process(buffer: buffer(seconds: 0.14, amplitude: 0))
                do { try await ContinuousClock().sleep(until: resumeAt) }
                catch { return }
                recorder.process(buffer: buffer(seconds: 0.24, amplitude: 0.4))
                while !Task.isCancelled {
                    recorder.process(buffer: buffer(seconds: 0.02, amplitude: 0))
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
        }
        var completeCapture = await recorder.stopWithEarlyExit(
            pinnedGeneration: generation,
            config: relaxedConfig,
            segmentEstimateMs: 2000
        )
        feeder.cancel()
        defer { completeCapture.secureZero() }

        let postKeyUpActive = countActiveSamples(in: completeCapture.dropFirst(preKeyUpSamples))
        XCTAssertGreaterThan(postKeyUpActive, 2_000, "Waiting past the pause must retain the resumed speech burst")

        // 2. Recognition parity on complete capture: stale pre-pause speculative decode
        // is rejected by `canReuse`, and full-clip AudioPreparation keeps both bursts.
        XCTAssertFalse(SpeculativeASRPolicy.canReuse(
            snapshotSampleCount: preKeyUpSamples,
            finalSamples: completeCapture,
            floorMarginDb: relaxedConstants.floorMarginDb
        ))
        let preparation = AudioPreparation()
        let prepInput = completeCapture
        let preparedOpt = await preparation.prepare(samples: consume prepInput, padMs: 300)
        var prepared = try XCTUnwrap(preparedOpt)
        defer { prepared.samples.secureZero() }
        XCTAssertEqual(prepared.quality?.verdict, true)
        XCTAssertGreaterThan(prepared.trimmedSampleCount, 10_000)

        // 3. Explicit causal latency tradeoff: the same relaxed constants add >100 ms
        // even with pre-key-up quiet credit (violating the < 65 ms quiet-room budget
        // pinned by PostRollEarlyExitIntegrationTests), and >180 ms when speech is active at key-up.
        let quietRecorder = AudioRecorder()
        quietRecorder.beginCollectingForTesting()
        let quietGen = quietRecorder.captureGeneration
        quietRecorder.process(buffer: buffer(seconds: 0.15, amplitude: 0.4))
        quietRecorder.process(buffer: buffer(seconds: 0.10, amplitude: 0.0))
        let quietFeeder = streamPostKeyUp(recorder: quietRecorder, segments: [], waitForKeyUpSnapshot: true)
        defer { quietFeeder.cancel() }

        let quietStart = ContinuousClock.now
        var quietSamples = await quietRecorder.stopWithEarlyExit(
            pinnedGeneration: quietGen,
            config: relaxedConfig,
            segmentEstimateMs: 2000
        )
        let elapsed = quietStart.duration(to: .now)
        quietSamples.secureZero()
        let diagnostics = quietRecorder.lastPostRollDiagnostics
        XCTAssertEqual(diagnostics.keyUpQuietMs, 100)
        XCTAssertGreaterThanOrEqual(Float(diagnostics.keyUpSnrDb), relaxedConstants.trustSnrDb)
        XCTAssertEqual(diagnostics.exitReason, .quietSettled)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(100))
    }

    func testResumedSpeechArrivingBeforeQuietGateClosesResetsCreditAndPreservesAudio() async {
        // When speech resumes at +35 ms after active key-up (before the 60 ms min
        // and 65 ms quiet gate expire), analyzeTail resets quiet tracking and keeps it.
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let generation = recorder.captureGeneration
        recorder.process(buffer: buffer(seconds: 0.06, amplitude: 0.0))
        recorder.process(buffer: buffer(seconds: 0.18, amplitude: 0.4))
        let preKeyUpSamples = recorder.capturedSampleCount(expectedGeneration: generation)

        let feeder = streamPostKeyUp(recorder: recorder, segments: [
            (0.03, 0.0),  // brief 30 ms gap (< 65 ms gate)
            (0.16, 0.4),  // resumed speech arrives while post-roll is still open
            (0.12, 0.0),
        ])
        defer { feeder.cancel() }

        let config = PostRollDecision.Config(
            minMs: 60,
            maxMs: 150,
            extensionPolicy: .snrAware(PostRollDecision.ExtensionConstants())
        )
        let start = CFAbsoluteTimeGetCurrent()
        var captured = await recorder.stopWithEarlyExit(
            pinnedGeneration: generation,
            config: config,
            segmentEstimateMs: 2000
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        defer { captured.secureZero() }

        XCTAssertGreaterThanOrEqual(elapsedMs, 150)
        XCTAssertGreaterThan(countActiveSamples(in: captured.dropFirst(preKeyUpSamples)), 1_500)
    }
}
