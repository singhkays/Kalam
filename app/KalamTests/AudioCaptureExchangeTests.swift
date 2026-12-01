import XCTest
import AVFoundation
@testable import Kalam_test

/// Capture integrity, render-thread contention, and stop-path timing evidence.
final class AudioCaptureExchangeTests: XCTestCase {

    func testStreamingDurationAndContinuity() {
        for rate in [16_000.0, 44_100.0, 48_000.0] {
            let exchange = AudioCaptureExchange()
            exchange.resetForNewSession()
            for index in 0..<48 {
                let buffer = makeSyntheticBuffer(sampleRate: rate, frames: 1024)
                let channel = buffer.floatChannelData![0]
                for frame in 0..<1024 {
                    channel[frame] = Float(index + 1) / 64
                }
                XCTAssertTrue(exchange.publish(buffer))
            }
            let output = exchange.stopCapture() + exchange.drainConverterRemainder()
            let framesPerBuffer = 1024 * 16_000 / rate
            let expected = Int((48 * framesPerBuffer).rounded())
            // Allow one frame for fractional rounding at 44.1 kHz and a
            // 64-frame margin around transitions for the resampling filter.
            XCTAssertEqual(output.count, expected, accuracy: rate == 44_100 ? 1 : 0, "rate \(rate)")
            for index in 0..<48 {
                let start = Int(Double(index) * framesPerBuffer) + 64
                let end = Int(Double(index + 1) * framesPerBuffer) - 64
                guard end <= output.count else { break }
                XCTAssertTrue(output[start..<end].allSatisfy { abs($0 - Float(index + 1) / 64) < 0.006 },
                              "discontinuity at buffer \(index), rate \(rate)")
            }
        }
    }

    @MainActor
    func testTopologyLossFinishesWithAudioCapturedBeforeTheChange() {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let generation = recorder.captureGeneration
        let buffer = makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)
        XCTAssertTrue(recorder.process(buffer: buffer))
        XCTAssertEqual(AudioInputTopologyAction.afterChange(starting: false, recording: true, draining: false,
                                                            streamIsLive: true), .deferRebuild)
        XCTAssertTrue(recorder.process(buffer: buffer))

        let action = AudioInputTopologyAction.afterChange(starting: false, recording: true, draining: false,
                                                         streamIsLive: false)
        XCTAssertEqual(action, .finishCapture)
        let samples = recorder.finishStop(expectedGeneration: generation)
        XCTAssertEqual(samples.count, 2048)
        XCTAssertGreaterThan(recorder.lastCaptureStats.nonZeroCount, 0)
        XCTAssertTrue(CaptureHealthGuard.assess(
            stats: recorder.lastCaptureStats, holdMs: 5000, allowInterruptedCapture: true).healthy)
        XCTAssertEqual(CaptureHealthGuard.assess(
            stats: recorder.lastCaptureStats, holdMs: 5000).reason, .shortfall)
    }

    func testStopUnderProducerLoadPreservesPreloadedCapture() async {
        let recorder = AudioRecorder()
        // Activate capture state without the audio engine: the test host has no
        // input device, so AVAudioEngine input-graph access asserts. The engine
        // is not needed — the render-thread entry (`process`) and the stop path
        // are driven directly.
        recorder.beginCollectingForTesting()

        // Preload 480 seconds of PCM to exercise stop with a large capture.
        XCTAssertTrue(recorder.process(buffer: makeSyntheticBuffer(frames: AVAudioFrameCount(48_000 * 480))))

        let producerStarted = DispatchSemaphore(value: 0)
        let producerDone = DispatchSemaphore(value: 0)
        let iterationTiming = StallMeter()
        let bufferTiming = StallMeter()
        let callbackTiming = StallMeter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { producerDone.signal() }
            recorder.process(buffer: makeSyntheticBuffer(frames: 1024)) // warm-up
            producerStarted.signal()
            for _ in 0..<10_000 {
                let start = DispatchTime.now().uptimeNanoseconds
                let buffer = makeSyntheticBuffer(frames: 1024)
                let prepared = DispatchTime.now().uptimeNanoseconds
                recorder.process(buffer: buffer)
                let finished = DispatchTime.now().uptimeNanoseconds
                iterationTiming.record(finished - start)
                bufferTiming.record(prepared - start)
                callbackTiming.record(finished - prepared)
            }
        }

        XCTAssertEqual(producerStarted.wait(timeout: .now() + 5), .success)
        let samples = await recorder.stopAndFetchSamples(postRollMs: 0)
        XCTAssertEqual(producerDone.wait(timeout: .now() + 30), .success)

        // Wall time includes time descheduled by the host. Lock ordering is
        // asserted separately with the consumer held behind a release signal.
        print("Audio stop probe (10,000 iterations) — total \(iterationTiming.summary), "
              + "buffer preparation \(bufferTiming.summary), recorder callback \(callbackTiming.summary)")
        // The preload must be fully captured (480 s × 16 kHz = 7,680,000 samples;
        // the resampler tail adds a little, and a live mic adds more — lower
        // bound only, to stay deterministic).
        XCTAssertGreaterThanOrEqual(samples.count, 7_680_000, "preload must be fully captured")
    }

    // MARK: - AudioCaptureExchange

    func testPublishAndDrainPreserveOrderAndContent() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        for _ in 0..<3 {
            XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)))
        }
        let drained = exchange.stopCapture()
        // Every published frame must arrive; AVAudioConverter pads each call up
        // to capacity (1024 in → 1088 out observed; verbatim pre-render-thread audio lock fix behavior),
        // so bound between no-loss (3072) and fully-padded (3264).
        XCTAssertGreaterThanOrEqual(drained.count, 3072, "no published samples may be lost")
        XCTAssertLessThanOrEqual(drained.count, 3264)
        XCTAssertFalse(drained.allSatisfy { $0 == 0 }, "content must not be silent")
    }

    func testPublishReturnsCountedDropWhileConsumerHoldsLock() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let retained = makeSyntheticBuffer(sampleRate: 16_000, frames: 16)
        let expectedSamples = Array(UnsafeBufferPointer(start: retained.floatChannelData![0], count: 16))
        XCTAssertTrue(exchange.publish(retained))

        let lockAcquired = DispatchSemaphore(value: 0)
        let releaseConsumer = DispatchSemaphore(value: 0)
        let consumerFinished = DispatchSemaphore(value: 0)
        Thread {
            exchange.withExclusiveAccess { _ in
                lockAcquired.signal()
                releaseConsumer.wait()
            }
            consumerFinished.signal()
        }.start()
        guard lockAcquired.wait(timeout: .now() + 5) == .success else {
            releaseConsumer.signal()
            XCTFail("Consumer did not acquire the capture lock")
            return
        }

        let producerFinished = DispatchSemaphore(value: 0)
        Thread {
            let dropped = !exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 32))
            XCTAssertTrue(dropped, "A publish with the capture lock held must drop")
            producerFinished.signal()
        }.start()

        let returnedWhileLocked = producerFinished.wait(timeout: .now() + 5)
        releaseConsumer.signal()
        XCTAssertEqual(returnedWhileLocked, .success, "Publish must return before the consumer releases the capture lock")
        guard consumerFinished.wait(timeout: .now() + 5) == .success else {
            XCTFail("Consumer did not finish after release")
            return
        }
        if returnedWhileLocked != .success {
            // Join a producer that was blocked so the failure stays in this test.
            _ = producerFinished.wait(timeout: .now() + 5)
            return
        }

        let stats = exchange.stats()
        XCTAssertEqual(stats.dropped, 1)
        XCTAssertEqual(stats.callbacks, 1)
        XCTAssertEqual(exchange.stopCapture(), expectedSamples)
    }

    func testPublishAfterStopIsSkippedNotDropped() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        _ = exchange.stopCapture()
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(frames: 1024)), "post-stop publishes are skipped, not dropped")
        XCTAssertEqual(exchange.stats().dropped, 0)
        XCTAssertEqual(exchange.stopCapture().count, 0)
    }

    func testStopCaptureIncludesPublishInFlight() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)))
        let drained = exchange.stopCapture()
        XCTAssertGreaterThanOrEqual(drained.count, 1024, "no published samples may be lost")
        XCTAssertLessThanOrEqual(drained.count, 1088) // converter padding (see testPublishAndDrain...)
        // A publish after stop is skipped: nothing more to drain.
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)))
        XCTAssertEqual(exchange.stopCapture().count, 0)
    }

    func testConverterRebuildsWhenSampleRateChanges() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 48_000, frames: 48_000)))   // 1 s @48 kHz → ~16 k out
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 44_100, frames: 44_100)))   // 1 s @44.1 kHz → ~16 k out
        let drained = exchange.stopCapture()
        // 1 s + 1 s of 16 kHz mono; converter priming allows a small tolerance.
        XCTAssertEqual(Double(drained.count), 32_000, accuracy: 256)
    }

    func testDrainConverterRemainderFlushesTail() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 48_000, frames: 4_800))) // 0.1 s
        _ = exchange.stopCapture()
        let tail = exchange.drainConverterRemainder()
        XCTAssertFalse(tail.isEmpty, "resampler tail must be flushed at stream end")
    }

    func testWaveformReturnsRecentSamples() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 4096)))
        let wave = exchange.waveform(sampleCount: 512)
        XCTAssertEqual(wave.count, 512)
        XCTAssertFalse(wave.allSatisfy { $0 == 0 })
    }

    // MARK: - Session-generation guard (rapid re-record; 2026-08-15)

    func testStaleStopDoesNotDrainNewerSession() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let firstGen = exchange.currentGeneration()

        // A newer session starts before the old stop runs.
        exchange.resetForNewSession()
        let secondGen = exchange.currentGeneration()
        XCTAssertGreaterThan(secondGen, firstGen)

        // The stale stop must no-op; the new session keeps its samples.
        let stale = exchange.stopCapture(expectedGeneration: firstGen)
        XCTAssertTrue(stale.isEmpty)
        let current = exchange.stopCapture(expectedGeneration: secondGen)
        XCTAssertTrue(current.isEmpty, "new session has no samples yet")
    }

    func testStaleStopLeavesNewSessionSamplesIntact() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let firstGen = exchange.currentGeneration()
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)))

        exchange.resetForNewSession()
        let secondGen = exchange.currentGeneration()
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)))

        // Old stop must not touch the new session's buffer.
        XCTAssertTrue(exchange.stopCapture(expectedGeneration: firstGen).isEmpty)

        let drained = exchange.stopCapture(expectedGeneration: secondGen)
        XCTAssertGreaterThanOrEqual(drained.count, 1024, "new session samples must survive a stale stop")
    }

    func testDiscardFromOldGenerationLeavesCurrentPCMIntact() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let old = exchange.currentGeneration()
        exchange.resetForNewSession()
        let current = exchange.currentGeneration()
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)))
        exchange.discardCapture(expectedGeneration: old)
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)))
        XCTAssertEqual(exchange.stopCapture(expectedGeneration: current).count, 2048)
    }

    @MainActor
    func testStoppedPCMTransfersOnce() {
        let result = CapturedPCM([0.5, -0.5])
        var owned = result.take()
        XCTAssertEqual(owned, [0.5, -0.5])
        XCTAssertTrue(result.take().isEmpty)
        owned.secureZero()
        XCTAssertEqual(owned, [0, 0])
    }

    func testUnconditionalStopStillWorks() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)))
        let drained = exchange.stopCapture()
        XCTAssertGreaterThanOrEqual(drained.count, 1024)
    }

    func testStaleDrainDoesNotResetNewSessionConverter() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let firstGen = exchange.currentGeneration()
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 48_000, frames: 4_800)))

        exchange.resetForNewSession()
        XCTAssertTrue(exchange.drainConverterRemainder(expectedGeneration: firstGen).isEmpty,
                      "a stale drain must not flush the new session's converter")
        // The new session's tail is still flushable.
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 48_000, frames: 4_800)))
        XCTAssertFalse(exchange.drainConverterRemainder().isEmpty)
    }

    // MARK: K-49 lever (b): eager converter construction

    func testPrebuildConverterCreatesConverterForRequestedFormat() {
        let exchange = AudioCaptureExchange()
        XCTAssertNil(exchange.converterInfoForTesting)
        let ok = exchange.prebuildConverter(inputSampleRate: 48_000, inputChannelCount: 2)
        XCTAssertTrue(ok)
        let info = exchange.converterInfoForTesting
        XCTAssertEqual(info?.sampleRate, 48_000)
        XCTAssertEqual(info?.channelCount, 2)
    }

    func testFirstPublishedBufferReusesPrebuiltConverter() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        XCTAssertTrue(exchange.prebuildConverter(inputSampleRate: 48_000, inputChannelCount: 2))
        // 0.01 s @ 48 kHz stereo. AVAudioConverter batches small inputs, so a
        // single tiny publish may yield 0 output frames (fallback path) — the
        // assertions below only pin that the PRE-BUILT converter stayed in
        // place, not on produced sample counts.
        let buffer = makeSyntheticBuffer(sampleRate: 48_000, channels: 2, frames: 480)
        let before = exchange.stats().callbacks
        XCTAssertTrue(exchange.publish(buffer))
        // Same rate/channel pair after publish proves processLocked did NOT
        // rebuild (a rebuild would rewrite the recorded input format — and a
        // failed conversion would have taken the PCM-fallback path instead).
        let info = exchange.converterInfoForTesting
        XCTAssertEqual(info?.sampleRate, 48_000)
        XCTAssertEqual(info?.channelCount, 2)
        XCTAssertEqual(exchange.stats().callbacks, before + 1)
    }

    func testMismatchedFormatStillRebuildsLazily() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        XCTAssertTrue(exchange.prebuildConverter(inputSampleRate: 44_100, inputChannelCount: 1))
        let buffer = makeSyntheticBuffer(sampleRate: 48_000, channels: 1, frames: 480)
        XCTAssertTrue(exchange.publish(buffer))
        let info = exchange.converterInfoForTesting
        XCTAssertEqual(info?.sampleRate, 48_000)  // lazy path intact
        XCTAssertEqual(info?.channelCount, 1)
    }
}

// MARK: - Helpers

/// Deterministic non-silent PCM buffer at the given format (sine wave).
private func makeSyntheticBuffer(sampleRate: Double = 48_000, channels: Int = 1, frames: AVAudioFrameCount) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: AVAudioChannelCount(channels), interleaved: false)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    if let channel = buffer.floatChannelData?[0] {
        for i in 0..<Int(frames) {
            channel[i] = sin(Float(i) * 0.01)
        }
    }
    return buffer
}

/// Wall-time observations for the stress run, read after the producer exits.
private final class StallMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var maxNanoseconds: UInt64 = 0
    private var countOverFiveMilliseconds = 0

    func record(_ nanoseconds: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        maxNanoseconds = max(maxNanoseconds, nanoseconds)
        if nanoseconds > 5_000_000 { countOverFiveMilliseconds += 1 }
    }

    var summary: String {
        lock.lock()
        defer { lock.unlock() }
        return "\(countOverFiveMilliseconds) over 5 ms (max \(Double(maxNanoseconds) / 1_000_000) ms)"
    }
}
