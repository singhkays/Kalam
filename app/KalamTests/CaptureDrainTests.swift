import AVFoundation
import XCTest
@testable import Kalam_test

@MainActor
final class CaptureDrainTests: XCTestCase {
    func testDeferredContentionAfterStopIsNotADrop() throws {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let held = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let busy = DispatchSemaphore(value: 0), unlock = DispatchSemaphore(value: 0)
        Thread {
            exchange.withExclusiveAccess { _ in
                held.signal()
                XCTAssertEqual(release.wait(timeout: .now() + 3), .success)
            }
        }.start()
        XCTAssertEqual(held.wait(timeout: .now() + 3), .success)
        exchange.afterDeferredCopyForTesting = { [weak exchange] in
            guard let exchange else { return }
            release.signal()
            _ = exchange.stopCapture()
            Thread {
                exchange.withDeferredLockForTesting {
                    busy.signal()
                    XCTAssertEqual(unlock.wait(timeout: .now() + 3), .success)
                }
            }.start()
            XCTAssertEqual(busy.wait(timeout: .now() + 3), .success)
        }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: exchange.targetFormat, frameCapacity: 960))
        buffer.frameLength = 960
        buffer.floatChannelData![0].update(repeating: 0, count: 960)
        XCTAssertTrue(exchange.publish(buffer))
        unlock.signal()
        XCTAssertEqual(exchange.stats().dropped, 0)
    }

    func testSupersededCompletionCannotReleaseNewCaptureOwners() {
        let coordinator = AudioCaptureCoordinator<NSObject>()
        let old = NSObject(), current = NSObject()
        coordinator.beginDrain(old)
        coordinator.beginStart(current)
        XCTAssertFalse(coordinator.endStart(old))
        XCTAssertTrue(coordinator.pendingStart === current)
        XCTAssertTrue(coordinator.endDrain(old))
        XCTAssertTrue(coordinator.endStart(current))
        coordinator.beginDrain(current)
        XCTAssertFalse(coordinator.endDrain(old))
        XCTAssertTrue(coordinator.drainingSession === current)
        XCTAssertFalse(coordinator.isIdle(recording: false, pending: false))
        XCTAssertTrue(coordinator.endDrain(current))
        XCTAssertTrue(coordinator.isIdle(recording: false, pending: false))
    }

    func testResetDuringContendedCopyFencesBothCaptureInputs() throws {
        for sink in [false, true] {
            for rebuild in [false, true] {
                let exchange = AudioCaptureExchange()
                exchange.resetForNewSession()
                let held = DispatchSemaphore(value: 0)
                let release = DispatchSemaphore(value: 0)
                Thread {
                    exchange.withExclusiveAccess { _ in
                        held.signal()
                        XCTAssertEqual(release.wait(timeout: .now() + 3), .success)
                    }
                }.start()
                XCTAssertEqual(held.wait(timeout: .now() + 3), .success)
                exchange.afterDeferredCopyForTesting = { [weak exchange] in
                    release.signal()
                    if rebuild { exchange?.resetForFormatRebuild() }
                    else { exchange?.resetForNewSession() }
                }
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: exchange.targetFormat, frameCapacity: 960))
                buffer.frameLength = 960
                buffer.floatChannelData![0].update(repeating: 0.4, count: 960)
                if sink {
                    exchange.publish(audioBufferList: buffer.audioBufferList, frameCount: 960, format: buffer.format)
                } else { exchange.publish(buffer) }
                release.signal()
                XCTAssertTrue(exchange.stopCapture().isEmpty)
                XCTAssertTrue(exchange.drainDeferredChunks(expectedGeneration: nil).isEmpty)
                XCTAssertEqual(exchange.stats().dropped, 0)
            }
        }
    }

    func runtime(timing: Bool = true) -> DictationRuntime {
        let suite = "CaptureDrainTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "internal.latency.enableStageTiming")
        defaults.set(timing, forKey: "internal.latency.captureDrain")
        defaults.set(false, forKey: "internal.latency.speculativeAsrEnabled")
        defaults.set(false, forKey: "internal.latency.snrAwareEnabled")
        defaults.set(100, forKey: "internal.latency.postRollMinMs")
        defaults.set(150, forKey: "internal.latency.postRollMaxMs")
        return DictationRuntime(defaults: defaults)
    }

    // Never yield MainActor. The deadline only bounds failure on an actor-bound implementation.
    private func startsDuringHandler(_ trace: CaptureDrainTrace) -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        while trace.marks.polling == nil && ContinuousClock.now < deadline { usleep(500) }
        return trace.marks.polling != nil
    }

    func testPollingCanStartBeforeMainActorReturnsAndCancellationStillDrains() async throws {
        let runtime = runtime()
        _ = runtime.beginSyntheticRecordingForTesting()
        let work = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        let trace = try XCTUnwrap(runtime.drainTraceForTesting)
        let drain = try XCTUnwrap(runtime.drainTaskForTesting)
        XCTAssertTrue(startsDuringHandler(trace))
        XCTAssertNil(trace.marks.finishing)
        XCTAssertEqual(runtime.drainTaskForTesting, drain)
        // Inject the final callback after release while the UI actor is still held.
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let tail = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
        tail.frameLength = 1600
        tail.floatChannelData![0].update(repeating: 0.25, count: 1600)
        runtime.feedSyntheticBufferForTesting(tail)
        work.cancel()
        drain.cancel()
        await work.value
        XCTAssertEqual(runtime.captureStatsForTesting.sampleCount, 1600)
        XCTAssertEqual(runtime.captureStatsForTesting.dropped, 0)
        XCTAssertNotNil(trace.marks.finished)
        XCTAssertNotNil(trace.marks.delivered)
        XCTAssertNil(runtime.drainTaskForTesting)
    }

    func testInterruptedStopSkipsPollingAndNextGenerationCanDrain() async throws {
        let runtime = runtime()
        for interrupted in [true, false] {
            _ = runtime.beginSyntheticRecordingForTesting()
            let work = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting(interrupted: interrupted))
            let trace = try XCTUnwrap(runtime.drainTraceForTesting)
            await work.value
            XCTAssertEqual(trace.marks.polling == nil, interrupted)
            XCTAssertNotNil(trace.marks.delivered)
            XCTAssertNil(runtime.drainTaskForTesting)
        }
    }

    func testDrainTraceSeparatesTheFreshObservationFromTheWait() {
        let start = ContinuousClock.now
        let trace = CaptureDrainTrace(released: start)
        trace.mark {
            $0.submitted = start + .microseconds(100)
            $0.entered = start + .microseconds(120)
            $0.polling = start + .microseconds(150)
            $0.fresh = start + .microseconds(400)
            $0.decided = start + .microseconds(1150)
            $0.finishing = start + .microseconds(1200)
            $0.finished = start + .microseconds(1300)
            $0.delivered = start + .microseconds(1500)
        }
        XCTAssertEqual(trace.fields(received: start + .microseconds(1800)),
            .init(entryUs: 120, submitUs: 100, queueUs: 20,
                  setupUs: 30, freshUs: 250, rollUs: 1000, finishQueueUs: 50,
                  finishUs: 100, handoffUs: 200, receiveUs: 300, deferredFrames: 0,
                  converterFrames: 0, quietRetries: 0))
    }

    func testCancelledDrainCompletesOnceAndCannotConsumeANewerGeneration() async throws {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let old = recorder.captureGeneration
        let trace = CaptureDrainTrace(released: .now)
        var completions = 0
        let drain = recorder.startDrain(
            generation: old, config: .init(minMs: 60, maxMs: 150),
            segmentEstimateMs: 500, trace: trace
        ) { pcm, _ in
            completions += 1
            return pcm
        }
        XCTAssertTrue(startsDuringHandler(trace))
        drain.cancel()
        // Force a generation change while finishStop cannot acquire MainActor.
        recorder.beginCollectingForTesting()
        let current = recorder.captureGeneration
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
        input.frameLength = 1600
        input.floatChannelData![0].update(repeating: 0.25, count: 1600)
        recorder.process(buffer: input)
        let result = await drain.value
        let repeated = await drain.value
        XCTAssertTrue(result === repeated)
        XCTAssertEqual(result.count, 0)
        XCTAssertEqual(completions, 1)
        var retained = recorder.finishStop(expectedGeneration: current)
        defer { retained.secureZero() }
        XCTAssertEqual(retained.count, 1600)
        XCTAssertTrue(retained.allSatisfy { $0 == 0.25 })
    }

    func testPostReleaseTailMatchesUninterruptedCapture() async throws {
        let recorder = AudioRecorder()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        input.frameLength = 4800
        func feed(_ value: Float) {
            input.floatChannelData![0].update(repeating: value, count: 4800)
            recorder.process(buffer: input)
        }
        recorder.beginCollectingForTesting()
        feed(0.25)
        feed(-0.25)
        var reference = recorder.finishStop(expectedGeneration: recorder.captureGeneration)
        defer { reference.secureZero() }
        XCTAssertTrue(reference.contains { $0 < -0.2 })
        recorder.beginCollectingForTesting()
        feed(0.25)
        let trace = CaptureDrainTrace(released: .now)
        let drain = recorder.startDrain(
            generation: recorder.captureGeneration,
            config: .init(minMs: 60, maxMs: 100, extensionPolicy: .snrAware(.init())),
            segmentEstimateMs: 200, trace: trace
        ) { pcm, _ in pcm }
        XCTAssertTrue(startsDuringHandler(trace))
        feed(-0.25)
        let pcm = await drain.value
        var actual = pcm.take()
        defer { actual.secureZero() }
        XCTAssertTrue(actual == reference)
        XCTAssertEqual(recorder.lastCaptureStats.dropped, 0)
        XCTAssertNotNil(trace.marks.fresh)
        let start = try XCTUnwrap(trace.marks.polling)
        let end = try XCTUnwrap(trace.marks.decided)
        XCTAssertGreaterThanOrEqual(start.duration(to: end), .milliseconds(60))
    }

    func testQueuedQuietStopRechecksAudioPublishedBeforeTeardown() async throws {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
        input.frameLength = 1600
        let trace = CaptureDrainTrace(released: .now)
        let drain = recorder.startDrain(
            generation: recorder.captureGeneration,
            config: .init(minMs: 0, maxMs: 1500, requiredSilentPolls: 1),
            segmentEstimateMs: 500, trace: trace
        ) { pcm, _ in pcm }
        XCTAssertTrue(startsDuringHandler(trace))
        input.floatChannelData![0].update(repeating: 0, count: 1600)
        recorder.process(buffer: input)
        // Hold MainActor between the worker's decision and the capture boundary.
        let deadline = ContinuousClock.now + .seconds(1)
        while trace.marks.decided == nil && ContinuousClock.now < deadline { usleep(500) }
        XCTAssertNotNil(trace.marks.decided)
        XCTAssertNil(trace.marks.finishing)
        input.floatChannelData![0].update(repeating: 0.25, count: 1600)
        recorder.process(buffer: input)
        // Continued speech must keep the window open until the configured cap.
        let pcm = await drain.value
        defer { pcm.discard() }
        XCTAssertEqual(pcm.count, 3200)
        XCTAssertEqual(trace.marks.quietRetries, 1)
        let m = trace.marks
        XCTAssertEqual(m.firstDelta, 1)
        let times = try [m.firstDecision, m.firstVisit, m.firstReject, m.decided, m.finishing, m.closed, m.finished].map { try XCTUnwrap($0) }
        XCTAssertEqual(times, times.sorted())
        XCTAssertEqual(trace.contentionFields().callbackDelta, 1)
        XCTAssertEqual(trace.contentionFields().retries, 1)
        XCTAssertEqual(recorder.lastPostRollDiagnostics.exitReason, .fixedCap)
    }

    func testOnlyOverlappingWorkIsChargedToFirstWait() {
        let t = ContinuousClock.now
        let trace = CaptureDrainTrace(released: t)
        trace.mark {
            $0.firstDecision = t + .milliseconds(10)
            $0.firstVisit = t + .milliseconds(40)
            $0.duckStart = t + .milliseconds(5)
            $0.duckEnd = t + .milliseconds(12)
            $0.overlayEnd = t + .milliseconds(20)
            $0.finalizeStart = t + .milliseconds(30)
            $0.watchStart = t + .milliseconds(45)
        }
        let fields = trace.contentionFields()
        XCTAssertEqual(fields.firstWaitUs, 30000)
        XCTAssertEqual(fields.duckOverlapUs, 2000)
        XCTAssertEqual(fields.overlayOverlapUs, 8000)
        XCTAssertEqual(fields.prepareOverlapUs, 10000)
        XCTAssertEqual(fields.unattributedUs, 10000)
        XCTAssertEqual(fields.retryToCloseUs, -1)
    }

    func testOnlyStartPlaysCue() async throws {
        for mode in ["normal", "interrupt", "cancel", "bluetooth"] {
            let runtime = runtime()
            var events = 0
            runtime.chimeProbe = { events += 1 }
            _ = runtime.beginSyntheticRecordingForTesting()
            runtime.presentReadyForTesting(bluetooth: mode == "bluetooth")
            let expected = mode == "bluetooth" ? 0 : 1
            XCTAssertEqual(events, expected)
            let work = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting(interrupted: mode == "interrupt"))
            let trace = try XCTUnwrap(runtime.drainTraceForTesting)
            if mode == "cancel" { work.cancel() }
            await work.value
            XCTAssertNotNil(trace.marks.delivered)
            XCTAssertEqual(events, expected, mode)
        }
    }

    func testGapSeparatesWallClockFromThreadCPU() {
        let t = ContinuousClock.now
        let trace = CaptureDrainTrace(released: t)
        trace.mark {
            $0.handlerEnd = t
            $0.handlerCPU = 1_000_000
            $0.queueTurn = t + .milliseconds(3)
        }
        trace.recordVisit(t + .milliseconds(32), cpu: 6_000_000, accepted: false)
        trace.recordVisit(t + .milliseconds(80), cpu: 10_000_000, accepted: true)
        let fields = trace.gapFields()
        XCTAssertEqual(fields.gapUs, 32000)
        XCTAssertEqual(fields.mainCPUUs, 5000)
        XCTAssertEqual(fields.offCPUUs, 27000)
        XCTAssertEqual(fields.mainQueueUs, 3000)
        XCTAssertEqual(fields.idleUs, -1)
    }
}
