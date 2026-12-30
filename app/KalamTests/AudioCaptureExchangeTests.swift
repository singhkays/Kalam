import XCTest
import AVFoundation
@testable import Kalam_test

/// Capture integrity, render-thread contention, and stop-path timing evidence.
final class AudioCaptureExchangeTests: XCTestCase {
    func testPrebuiltFormatReusesDeferredSlotsAcrossBursts() {
        let exchange = AudioCaptureExchange()
        let packet = makeSyntheticBuffer(sampleRate: 48_000, frames: 1024)
        XCTAssertTrue(exchange.prebuildConverter(inputFormat: packet.format))
        let allocations = CaptureAtomic()
        exchange.onDeferredAllocationForTesting = { allocations.value += 1 }
        for _ in 0..<2 {
            exchange.resetForNewSession()
            withCaptureLockHeld(exchange) {
                for _ in 0..<24 { XCTAssertTrue(exchange.publish(packet)) }
            }
            XCTAssertTrue(exchange.publish(packet))
            var audio = exchange.stopCapture()
            XCTAssertFalse(audio.isEmpty)
            audio.secureZero()
        }
        XCTAssertEqual(allocations.value, 0)
    }

    func testDeferredPublicationInvalidatesQuietStopAndHardCloseFencesLateFrames() {
        for sink in [false, true] {
            let exchange = AudioCaptureExchange()
            let buffer = makeSyntheticBuffer(sampleRate: 16_000, frames: 960)
            func send() {
                if sink {
                    _ = exchange.publish(audioBufferList: buffer.audioBufferList, frameCount: buffer.frameLength, format: buffer.format)
                } else { _ = exchange.publish(buffer) }
            }
            exchange.resetForNewSession()
            let generation = exchange.currentGeneration()
            withCaptureLockHeld(exchange) { send() }
            XCTAssertNil(exchange.stopCapture(expectedGeneration: generation, ifCallbacksEqual: 0))
            let hard = exchange.stopCapture(expectedGeneration: generation)
            XCTAssertEqual(hard.count + exchange.drainDeferredChunks(expectedGeneration: generation).count, 960)
            withCaptureLockHeld(exchange) { send() }
            XCTAssertTrue(exchange.drainDeferredChunks(expectedGeneration: generation).isEmpty)
            exchange.resetForNewSession()
            withCaptureLockHeld(exchange) { for _ in 0..<25 { send() } }
            XCTAssertEqual(exchange.stats().dropped, 1)
            exchange.resetForNewSession()
            XCTAssertEqual(exchange.stats().dropped, 0)
        }
    }

    func testTotalChannelCountSumsMultiBufferAudioBufferList() {
        let list = AudioBufferList.allocate(maximumBuffers: 3)
        defer { free(list.unsafeMutablePointer) }
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil)
        list[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: nil)
        list[2] = AudioBuffer(mNumberChannels: 4, mDataByteSize: 0, mData: nil)
        let fullByteCount = AudioBufferList.sizeInBytes(maximumBuffers: 3)
        XCTAssertEqual(AudioDeviceDebug.totalChannelCount(in: list.unsafeMutablePointer, byteCount: fullByteCount), 7)
        XCTAssertEqual(AudioDeviceDebug.totalChannelCount(in: list.unsafeMutablePointer, byteCount: fullByteCount - 1), 0)

        let emptyList = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(emptyList.unsafeMutablePointer) }
        emptyList.unsafeMutablePointer.pointee.mNumberBuffers = 0
        XCTAssertEqual(AudioDeviceDebug.totalChannelCount(in: emptyList.unsafeMutablePointer, byteCount: MemoryLayout<AudioBufferList>.size), 0)
    }

    func testPrebuiltDiscreteArrayConverterPreservesChannelZero() throws {
        for channels: UInt32 in [3, 4] {
            let format = try XCTUnwrap(DeviceInput.clientFormat(rate: 48_000, channels: channels))
            let exchange = AudioCaptureExchange()
            XCTAssertTrue(exchange.prebuildConverter(inputFormat: format, replaceIfIdle: true))
            exchange.resetForNewSession()

            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
            buffer.frameLength = 4_800
            for channel in 0..<Int(channels) {
                let value: Float = channel == 0 ? 0.25 : 0
                buffer.floatChannelData![channel].update(repeating: value, count: 4_800)
            }
            defer {
                for channel in 0..<Int(channels) {
                    buffer.floatChannelData![channel].update(repeating: 0, count: 4_800)
                }
            }

            XCTAssertTrue(exchange.publish(buffer))
            var output = exchange.stopCapture() + exchange.drainConverterRemainder()
            defer { output.secureZero() }
            let nonZeroCount = output.reduce(0) { $0 + (abs($1) > 0.0001 ? 1 : 0) }
            let peak = output.reduce(Float(0)) { max($0, abs($1)) }
            XCTAssertGreaterThan(nonZeroCount, 1_500, "channels=\(channels) prebuilt converter emitted silence")
            XCTAssertGreaterThan(peak, 0.1, "channels=\(channels) prebuilt converter peak too low")
        }
    }

    func testUnobservedArrivalDoesNotAcquireTheCaptureLock() {
        let exchange = AudioCaptureExchange()
        func readCount() -> Int {
            XCTFail("A recorder without waiters must leave the producer lock alone")
            return 0
        }
        exchange.notifyArrivals(callbackCount: readCount())
    }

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

    @MainActor
    func testBoundedCaptureIncludesTheResamplerAndResetsForTheNextRecording() {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting(maxSamples: 1_000)
        XCTAssertTrue(recorder.process(buffer: makeSyntheticBuffer(sampleRate: 48_000, frames: 4_800)))

        var bounded = recorder.finishStop(expectedGeneration: recorder.captureGeneration)
        defer { bounded.secureZero() }
        XCTAssertEqual(bounded.count, 1_000)
        XCTAssertEqual(recorder.lastCaptureStats.sampleCount, 1_000)

        recorder.beginCollectingForTesting()
        XCTAssertTrue(recorder.process(buffer: makeSyntheticBuffer(sampleRate: 16_000, frames: 2_000)))
        var next = recorder.finishStop(expectedGeneration: recorder.captureGeneration)
        defer { next.secureZero() }
        XCTAssertEqual(next.count, 2_000)
    }

    @MainActor
    func testFinishedCaptureCountsBothSignsAndExcludesThresholdTies() {
        let recorder = AudioRecorder()
        let threshold: Float = 0.0001
        let values: [Float] = [
            0, -0.0, threshold, -threshold, threshold.nextDown, -threshold.nextDown,
            .infinity, -.infinity, .nan, -Float.nan, threshold.nextUp, -threshold.nextUp, -0.1,
        ]
        for count in 10...values.count {
            recorder.beginCollectingForTesting()
            let buffer = makeSyntheticBuffer(sampleRate: 16_000, frames: AVAudioFrameCount(count))
            let channel = buffer.floatChannelData![0]
            for index in 0..<count { channel[index] = values[index] }
            XCTAssertTrue(recorder.process(buffer: buffer))
            var samples = recorder.finishStop(expectedGeneration: recorder.captureGeneration)
            defer { samples.secureZero() }
            XCTAssertEqual(samples.count, count)
            XCTAssertEqual(recorder.lastCaptureStats.sampleCount, count)
            XCTAssertEqual(recorder.lastCaptureStats.nonZeroCount, count - 8)
        }
    }

    @MainActor
    func testFinishedCaptureCountsResamplerTail() {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let generation = recorder.captureGeneration
        XCTAssertTrue(recorder.process(buffer: makeSyntheticBuffer(sampleRate: 48_000, frames: 4_800)))
        let beforeDrain = recorder.capturedSampleCount(expectedGeneration: generation)
        var samples = recorder.finishStop(expectedGeneration: generation)
        defer { samples.secureZero() }
        let tail = samples.dropFirst(beforeDrain)
        XCTAssertTrue(tail.contains { abs($0) > 0.0001 })
        XCTAssertEqual(recorder.lastCaptureStats.sampleCount, samples.count)
        let scalarCount = samples.reduce(0) { $0 + (abs($1) > 0.0001 ? 1 : 0) }
        XCTAssertEqual(recorder.lastCaptureStats.nonZeroCount, scalarCount)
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

    func testPublishDefersInsteadOfDroppingWhileConsumerHoldsLock() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let generation = exchange.currentGeneration()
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
            let start = CFAbsoluteTimeGetCurrent()
            let accepted = exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 32))
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            // CHANGED 2026-10-02 (lossless capture): the render thread still must
            // NOT block while a consumer holds the lock — that invariant is
            // unchanged and is the whole reason the try-lock exists. What changed is
            // the CONSEQUENCE of contention: the buffer used to be discarded here
            // (asserted previously as `dropped == 1`), which silently deleted ~90 ms of
            // speech per collision. It is now deferred into a bounded ring and
            // recovered at stop, so `dropped` stays 0 and the samples survive.
            XCTAssertTrue(accepted, "publish must be accepted while the lock is held")
            XCTAssertLessThan(elapsed, 0.05, "publish must never block (stalled \(Int(elapsed * 1000)) ms)")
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
        XCTAssertEqual(stats.dropped, 0, "contention must defer, never discard")
        XCTAssertEqual(stats.callbacks, 1, "a deferred buffer is not counted until it is converted")
        let drained = exchange.stopCapture()
        let recovered = exchange.drainDeferredChunks(expectedGeneration: generation)
        XCTAssertEqual(drained, expectedSamples)
        XCTAssertEqual(recovered.count, 32)
    }

    /// A publish that loses the try-lock must be recoverable: the samples are
    /// held in the deferral ring and converted in order on the next successful
    /// acquisition (or at stop). This is the property that replaces the old
    /// "discard on contention" behavior that deleted speech.
    func testDeferredBufferIsRecoveredAfterContentionReleases() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let generation = exchange.currentGeneration()

        let lockHeld = expectation(description: "consumer holds the lock")
        let release = DispatchSemaphore(value: 0)
        let hog = Thread {
            exchange.withExclusiveAccess { _ in
                lockHeld.fulfill()
                release.wait()
            }
        }
        hog.start()
        wait(for: [lockHeld], timeout: 2)

        // Publish while the lock is unavailable: must defer, not drop.
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 4096)))
        // Release before reading counters: `stats()` blocks on the capture lock.
        release.signal()
        XCTAssertEqual(exchange.stats().dropped, 0)
        // Consumer-side drain may block; it must now complete and return the audio.
        let recovered = exchange.drainDeferredChunks(expectedGeneration: generation)
        XCTAssertGreaterThanOrEqual(recovered.count, 4096,
            "deferred audio must be recovered, not lost (got \(recovered.count) samples)")
        XCTAssertFalse(recovered.allSatisfy { $0 == 0 }, "recovered audio must not be silent")
    }

    func testDeferredTapMatchesLiveCapture() {
        assertDeferredCaptureMatchesLive { exchange, buffer in
            exchange.publish(buffer)
        }
    }

    func testDeferredSinkMatchesLiveCapture() {
        assertDeferredCaptureMatchesLive { exchange, buffer in
            exchange.publish(audioBufferList: buffer.audioBufferList, frameCount: buffer.frameLength, format: buffer.format)
        }
    }

    func testDeferredCaptureRespectsResetAndDiscardGenerations() {
        let exchange = AudioCaptureExchange()
        let buffer = makeSyntheticBuffer(sampleRate: 16_000, frames: 512)
        let expected = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        exchange.resetForNewSession()
        let old = exchange.currentGeneration()
        withCaptureLockHeld(exchange) { XCTAssertTrue(exchange.publish(buffer)) }

        exchange.resetForNewSession()
        let current = exchange.currentGeneration()
        XCTAssertTrue(exchange.drainDeferredChunks(expectedGeneration: current).isEmpty)
        withCaptureLockHeld(exchange) { XCTAssertTrue(exchange.publish(buffer)) }
        exchange.discardCapture(expectedGeneration: old)
        XCTAssertTrue(exchange.drainDeferredChunks(expectedGeneration: old).isEmpty)
        XCTAssertEqual(exchange.drainDeferredChunks(expectedGeneration: current), expected)

        withCaptureLockHeld(exchange) { XCTAssertTrue(exchange.publish(buffer)) }
        exchange.discardCapture(expectedGeneration: current)
        XCTAssertTrue(exchange.drainDeferredChunks(expectedGeneration: current).isEmpty)
        XCTAssertTrue(exchange.stopCapture(expectedGeneration: current).isEmpty)
    }

    private func assertDeferredCaptureMatchesLive(
        publish: (AudioCaptureExchange, AVAudioPCMBuffer) -> Bool
    ) {
        let configurations: [(AVAudioCommonFormat, Double, AVAudioChannelCount, Bool)] = [
            (.pcmFormatFloat32, 48_000, 2, false),
            (.pcmFormatFloat32, 48_000, 2, true),
            (.pcmFormatInt16, 48_000, 2, true),
            (.pcmFormatInt32, 48_000, 2, false),
            (.pcmFormatFloat32, 16_000, 1, false),
            (.pcmFormatFloat32, 44_100, 1, false),
        ]
        let formats = configurations.map { sampleType, rate, channels, interleaved in
            AVAudioFormat(
                commonFormat: sampleType, sampleRate: rate, channels: channels, interleaved: interleaved
            )!
        }
        let stableStreams = formats.map { Array(repeating: $0, count: 4) }
        for stream in stableStreams + [formats] {
            let buffers = stream.enumerated().map { makeCaptureParityBuffer(format: $0.element, index: $0.offset) }
            let live = AudioCaptureExchange()
            live.resetForNewSession()
            for buffer in buffers {
                XCTAssertTrue(publish(live, buffer))
            }
            // Even without forced contention, the arrival notification can
            // contend with the final publish. Drain in production order.
            let liveGeneration = live.currentGeneration()
            let expected = live.stopCapture(expectedGeneration: liveGeneration)
                + live.drainDeferredChunks(expectedGeneration: liveGeneration)
                + live.drainConverterRemainder()
            XCTAssertTrue(expected.contains { abs($0) > 0.05 })

            for drainAtStop in [false, true] {
                let exchange = AudioCaptureExchange()
                exchange.resetForNewSession()
                let generation = exchange.currentGeneration()
                let deferredRange = drainAtStop ? 1..<buffers.count : 1..<(buffers.count - 1)
                XCTAssertTrue(publish(exchange, buffers[0]))

                withCaptureLockHeld(exchange) {
                    for index in deferredRange {
                        XCTAssertTrue(publish(exchange, buffers[index]))
                    }
                }
                let stats = exchange.stats()
                XCTAssertEqual(stats.callbacks, 1, "All contended publishes must be deferred")
                XCTAssertEqual(stats.dropped, 0)
                if !drainAtStop {
                    XCTAssertTrue(publish(exchange, buffers.last!))
                }

                let captured = exchange.stopCapture(expectedGeneration: generation)
                let deferred = exchange.drainDeferredChunks(expectedGeneration: generation)
                let tail = exchange.drainConverterRemainder(expectedGeneration: generation)
                let actual = captured + deferred + tail
                let context = "\(stream), drainAtStop=\(drainAtStop)"
                XCTAssertEqual(actual.count, expected.count, context)
                XCTAssertTrue(zip(actual, expected).allSatisfy { abs($0 - $1) <= 0.000_01 }, context)
            }
        }
    }

    private func withCaptureLockHeld(_ exchange: AudioCaptureExchange, body: () -> Void) {
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        Thread {
            exchange.withExclusiveAccess { _ in
                held.signal()
                if release.wait(timeout: .now() + 5) != .success {
                    XCTFail("Operation blocked while the capture lock was held")
                }
            }
            finished.signal()
        }.start()
        guard held.wait(timeout: .now() + 5) == .success else {
            release.signal()
            return XCTFail("Consumer did not acquire the capture lock")
        }
        body()
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success, "Consumer did not release the capture lock")
    }

    func testPublishAfterStopIsSkippedNotDropped() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        _ = exchange.stopCapture()
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(frames: 1024)), "post-stop publishes are skipped, not dropped")
        XCTAssertEqual(exchange.stats().dropped, 0)
        XCTAssertEqual(exchange.stopCapture().count, 0)
    }

    // MARK: - Lossless capture under consumer contention (2026-10-02)

    /// THE REGRESSION PIN. A consumer polling `waveform()` every 33 ms (the
    /// overlay's meter loop) must never cost the render thread a single buffer.
    ///
    /// Before the fix, `publish` try-locked and DISCARDED on contention, so a
    /// burst of concurrent polls punched ~90 ms holes in the recording — observed
    /// live as `dropped=5` on every dictation, i.e. roughly half a second of
    /// speech deleted mid-sentence. The trimmer then bridged each hole
    /// (hangover 300 ms >> 90 ms gap), so downstream stages saw "clean
    /// continuous speech" and the ASR filled the holes with wrong syllables.
    ///
    /// This asserts the two properties that matter: no buffer is dropped, and
    /// every published sample survives the poll storm.
    func testConcurrentWaveformPollingNeverCostsAudio() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()

        // Stay within the deferral ring's capacity: this test asserts that NORMAL
        // contention loses nothing. Overflow-beyond-capacity is a separate
        // concern pinned by testDeferralRingOverflowIsBoundedAndCounted.
        let iterations = 16
        let perBufferFrames: AVAudioFrameCount = 1024
        // 16 kHz in == 16 kHz out, so sample accounting is exact per buffer.
        let expectedSamples = iterations * Int(perBufferFrames)

        // DETERMINISTIC contention: hold the capture lock across every publish,
        // forcing the deferral path 100% of the time. A thread-timing race (the
        // pre-fix version of this test) cannot reproduce the real-world
        // collision reliably and passed even on the dropping implementation.
        let lockHeld = expectation(description: "consumer holds the lock")
        let release = DispatchSemaphore(value: 0)
        let hog = Thread {
            exchange.withExclusiveAccess { _ in
                lockHeld.fulfill()
                release.wait()
            }
        }
        hog.start()
        wait(for: [lockHeld], timeout: 2)

        var published = 0
        for _ in 0..<iterations {
            if exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: perBufferFrames)) {
                published += 1
            }
        }
        // Release BEFORE reading counters: `stats()` takes the capture lock
        // (blocking by design), so reading it here would deadlock against the
        // hog thread. Counters are cumulative, so this still measures the
        // contention window above.
        release.signal()
        let statsDuringContention = exchange.stats()

        XCTAssertEqual(published, iterations, "every publish must be accepted under contention")
        XCTAssertEqual(statsDuringContention.dropped, 0,
            "contention must defer, never discard (lost \(statsDuringContention.dropped) of \(iterations))")

        // Release first: the drain is consumer-side and may block on the lock.
        let deferred = exchange.drainDeferredChunks(expectedGeneration: exchange.currentGeneration())
        let drained = exchange.stopCapture()

        // Every published sample must be accounted for: either converted on the
        // spot or recovered from the deferral ring.
        XCTAssertGreaterThanOrEqual(
            deferred.count + drained.count, expectedSamples,
            "no published sample may be lost to contention (deferred \(deferred.count) + drained \(drained.count), expected >= \(expectedSamples))"
        )
    }

    /// The deferral ring is bounded: a wedged consumer must not grow memory
    /// without limit. Overflow is counted as a drop (and only then).
    func testDeferralRingOverflowIsBoundedAndCounted() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()

        let lockHeld = expectation(description: "consumer holds the lock")
        let release = DispatchSemaphore(value: 0)
        let hog = Thread {
            exchange.withExclusiveAccess { _ in
                lockHeld.fulfill()
                release.wait()
            }
        }
        hog.start()
        wait(for: [lockHeld], timeout: 2)

        // Far more than the ring can hold, all while the lock is unavailable.
        let attempts = 400
        for _ in 0..<attempts {
            _ = exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 1024))
        }
        // Release first: `stats()` takes the capture lock and would deadlock.
        release.signal()
        let stats = exchange.stats()

        XCTAssertGreaterThan(stats.dropped, 0, "ring overflow must be counted, not silent")
        XCTAssertLessThan(stats.dropped, attempts,
            "the ring must absorb normal contention, not reject everything")
    }

    /// The waveform read itself must never block the render thread: it is a
    /// display refresh, so under contention it reuses the last value instead of
    /// holding the capture lock (which is what caused the drops above).
    func testWaveformReadDoesNotBlockRenderThread() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let lockAcquired = expectation(description: "consumer holds the lock")
        let hog = Thread {
            exchange.withExclusiveAccess { _ in
                lockAcquired.fulfill()
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
        hog.start()
        wait(for: [lockAcquired], timeout: 2)

        let start = CFAbsoluteTimeGetCurrent()
        let wave = exchange.waveform(sampleCount: 512)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertLessThan(elapsed, 0.05,
            "waveform read blocked for \(Int(elapsed * 1000)) ms — it must never stall the audio path")
        XCTAssertTrue(wave.isEmpty || !wave.allSatisfy { $0 == 0 })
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

    func testWaveformFallbackIsClearedAtCaptureBoundaries() {
        enum Boundary: String, CaseIterable { case stop, discard, reset }

        for boundary in Boundary.allCases {
            let exchange = AudioCaptureExchange()
            exchange.resetForNewSession()
            let generation = exchange.currentGeneration()
            XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)))
            let displayed = exchange.waveform(sampleCount: 512)
            XCTAssertFalse(displayed.isEmpty)
            withCaptureLockHeld(exchange) {
                XCTAssertEqual(exchange.waveform(sampleCount: 512), displayed)
                if boundary == .stop {
                    XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)))
                }
            }

            switch boundary {
            case .stop:
                _ = exchange.stopCapture(expectedGeneration: generation)
                XCTAssertEqual(exchange.drainDeferredChunks(expectedGeneration: generation).count, 1024)
            case .discard: exchange.discardCapture(expectedGeneration: generation)
            case .reset: exchange.resetForNewSession()
            }
            // A successful read would refresh the cache with an empty ring and
            // conceal a lifecycle path that left stale PCM in the fallback.
            withCaptureLockHeld(exchange) {
                XCTAssertTrue(exchange.waveform(sampleCount: 512).isEmpty, boundary.rawValue)
            }
            XCTAssertTrue(exchange.waveform(sampleCount: 512).isEmpty, boundary.rawValue)
        }
    }

    func testAnalysisSkipsContendedAndUnchangedReads() throws {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let generation = exchange.currentGeneration()
        let buffer = makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)
        XCTAssertTrue(exchange.publish(buffer))
        let display = exchange.waveform(sampleCount: 512)
        let first = try XCTUnwrap(exchange.freshWaveform(sampleCount: 512, expectedGeneration: generation))
        XCTAssertEqual(first.samples, display)
        XCTAssertEqual(first.capturedSampleCount, 1024)

        withCaptureLockHeld(exchange) {
            XCTAssertEqual(exchange.waveform(sampleCount: 512), display)
            XCTAssertNil(exchange.freshWaveform(sampleCount: 512, expectedGeneration: generation))
        }
        XCTAssertNil(exchange.freshWaveform(
            sampleCount: 512, expectedGeneration: generation, afterCallbackCount: first.callbackCount
        ))

        // An arrival that produced no PCM must not make the previous ring fresh.
        buffer.frameLength = 0
        XCTAssertTrue(exchange.publish(buffer))
        XCTAssertGreaterThan(exchange.stats().callbacks, first.callbackCount)
        XCTAssertNil(exchange.freshWaveform(
            sampleCount: 512, expectedGeneration: generation, afterCallbackCount: first.callbackCount
        ))

        buffer.frameLength = 1024
        XCTAssertTrue(exchange.publish(buffer))
        let next = try XCTUnwrap(exchange.freshWaveform(
            sampleCount: 512, expectedGeneration: generation, afterCallbackCount: first.callbackCount
        ))
        XCTAssertEqual(next.callbackCount, exchange.stats().callbacks)
        XCTAssertEqual(next.capturedSampleCount, 2048)
    }

    func testAnalysisChecksGenerationEvenWhenCallbackCountsRepeat() throws {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let firstGeneration = exchange.currentGeneration()
        let buffer = makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)
        XCTAssertTrue(exchange.publish(buffer))
        let first = try XCTUnwrap(exchange.freshWaveform(sampleCount: 512, expectedGeneration: firstGeneration))

        exchange.resetForNewSession()
        let secondGeneration = exchange.currentGeneration()
        XCTAssertNil(exchange.freshWaveform(sampleCount: 512, expectedGeneration: secondGeneration))
        XCTAssertTrue(exchange.publish(buffer))
        XCTAssertNil(exchange.freshWaveform(sampleCount: 512, expectedGeneration: firstGeneration))
        let second = try XCTUnwrap(exchange.freshWaveform(sampleCount: 512, expectedGeneration: secondGeneration))
        XCTAssertEqual(second.callbackCount, first.callbackCount)

        _ = exchange.stopCapture(expectedGeneration: firstGeneration)
        exchange.discardCapture(expectedGeneration: firstGeneration)
        XCTAssertNotNil(exchange.freshWaveform(sampleCount: 512, expectedGeneration: secondGeneration))
        exchange.discardCapture(expectedGeneration: secondGeneration)
        XCTAssertNil(exchange.freshWaveform(sampleCount: 512, expectedGeneration: secondGeneration))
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

    func testWaitForNextBufferWakesImmediatelyOnPublish() async {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let initialCallbacks = exchange.stats().callbacks

        let publisher = Task {
            try? await Task.sleep(for: .milliseconds(15))
            _ = exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 512))
        }
        defer { publisher.cancel() }

        let start = CFAbsoluteTimeGetCurrent()
        await exchange.waitForNextBufferOrTimeout(
            afterCallbackCount: initialCallbacks,
            timeoutNanoseconds: 2_000_000_000
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        XCTAssertGreaterThan(exchange.stats().callbacks, initialCallbacks)
        XCTAssertLessThan(elapsedMs, 250, "buffer arrival must wake waiter promptly without waiting full 2s timeout")
    }

    func testConcurrentArrivalWaitersSurviveUntilTheSameBuffer() async {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let initialCallbacks = exchange.stats().callbacks
        let firstRegistered = expectation(description: "first waiter registered")
        let secondRegistered = expectation(description: "second waiter registered")
        let firstWoke = expectation(description: "first waiter woke")
        let secondWoke = expectation(description: "second waiter woke")
        let timeout: UInt64 = 10_000_000_000

        let first = Task {
            await exchange.waitForNextBufferOrTimeout(
                afterCallbackCount: initialCallbacks, timeoutNanoseconds: timeout
            ) {
                firstRegistered.fulfill()
            }
            XCTAssertGreaterThan(exchange.stats().callbacks, initialCallbacks)
            firstWoke.fulfill()
        }
        defer { first.cancel() }
        await fulfillment(of: [firstRegistered], timeout: 1)

        let second = Task {
            await exchange.waitForNextBufferOrTimeout(
                afterCallbackCount: initialCallbacks, timeoutNanoseconds: timeout
            ) {
                secondRegistered.fulfill()
            }
            XCTAssertGreaterThan(exchange.stats().callbacks, initialCallbacks)
            secondWoke.fulfill()
        }
        defer { second.cancel() }
        await fulfillment(of: [secondRegistered], timeout: 1)

        XCTAssertEqual(exchange.stats().callbacks, initialCallbacks)
        XCTAssertEqual(exchange.pendingArrivalWaiterCountForTesting, 2)
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 512)))
        await fulfillment(of: [firstWoke, secondWoke], timeout: 1)
        XCTAssertEqual(exchange.pendingArrivalWaiterCountForTesting, 0)
    }

    @MainActor
    func testDeferredEngineStopReturnsSamplesAndRespectsStaleGeneration() {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let genA = recorder.captureGeneration
        XCTAssertTrue(recorder.process(buffer: makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)))

        let samplesA = recorder.finishStop(expectedGeneration: genA, deferEngineStop: true)
        XCTAssertEqual(samplesA.count, 1024)
        XCTAssertGreaterThan(recorder.lastCaptureStats.nonZeroCount, 0)

        // Rapid re-record bumps generation; stale stop must return empty and leave new session untouched.
        recorder.beginCollectingForTesting()
        let genB = recorder.captureGeneration
        XCTAssertNotEqual(genA, genB)
        XCTAssertTrue(recorder.process(buffer: makeSyntheticBuffer(sampleRate: 16_000, frames: 512)))
        XCTAssertTrue(recorder.finishStop(expectedGeneration: genA, deferEngineStop: true).isEmpty)

        let samplesB = recorder.finishStop(expectedGeneration: genB, deferEngineStop: true)
        XCTAssertEqual(samplesB.count, 512)
    }

    @MainActor
    func testPublishAudioBufferList16kDirectAnd48kResampled() {
        // 16 kHz mono Float32 direct fast path (no converter priming lag)
        do {
            let exchange = AudioCaptureExchange()
            exchange.resetForNewSession()
            let gen = exchange.currentGeneration()
            let buf16 = makeSyntheticBuffer(sampleRate: 16_000, channels: 1, frames: 512)
            XCTAssertTrue(exchange.publish(
                audioBufferList: buf16.audioBufferList,
                frameCount: buf16.frameLength,
                format: buf16.format
            ))
            XCTAssertEqual(exchange.capturedSampleCount(expectedGeneration: gen), 512)
            XCTAssertEqual(exchange.capturedSampleCount(expectedGeneration: gen + 1), 0)
            let snap = exchange.snapshotSamples(expectedGeneration: gen)
            XCTAssertEqual(snap?.count, 512)
            XCTAssertNil(exchange.snapshotSamples(expectedGeneration: gen + 1))

            let drained = exchange.stopCapture(expectedGeneration: gen)
            XCTAssertEqual(drained.count, 512)
            XCTAssertEqual(snap, drained)
        }

        // 48 kHz mono Float32 resampled via reusable scratch buffers + AudioRecorder.process(audioBufferList:)
        do {
            let recorder = AudioRecorder()
            recorder.beginCollectingForTesting()
            let gen = recorder.captureGeneration
            let small48 = makeSyntheticBuffer(sampleRate: 48_000, channels: 1, frames: 480)
            XCTAssertTrue(recorder.process(
                audioBufferList: small48.audioBufferList,
                frameCount: small48.frameLength,
                format: small48.format
            ))
            let buf48 = makeSyntheticBuffer(sampleRate: 48_000, channels: 1, frames: 4_800)
            XCTAssertTrue(recorder.process(
                audioBufferList: buf48.audioBufferList,
                frameCount: buf48.frameLength,
                format: buf48.format
            ))
            let midSnap = recorder.snapshotCapturedSamples(expectedGeneration: gen)
            XCTAssertNotNil(midSnap)
            XCTAssertGreaterThan(recorder.capturedSampleCount(expectedGeneration: gen), 1_000)

            let samples = recorder.finishStop(expectedGeneration: gen)
            XCTAssertEqual(samples.count, 1_760, accuracy: 64)
            XCTAssertGreaterThan(recorder.lastCaptureStats.nonZeroCount, 0)
        }
    }

    func testWholeSnapshotHasIndependentStorageBeforeNextPublish() throws {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let generation = exchange.currentGeneration()
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)))
        var snapshot = try XCTUnwrap(exchange.snapshotSamples(expectedGeneration: generation))
        defer { snapshot.secureZero() }

        let address = snapshot.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        let sharesStorage = exchange.withExclusiveAccess { state in
            state.sampleBuffer.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) == address }
        }
        XCTAssertFalse(sharesStorage, "A retained snapshot forces the next callback to copy the capture")
        snapshot.secureZero()
        XCTAssertTrue(exchange.publish(makeSyntheticBuffer(sampleRate: 16_000, frames: 1024)))
        var drained = exchange.stopCapture()
        defer { drained.secureZero() }
        XCTAssertTrue(drained.prefix(snapshot.count).contains { $0 != 0 })
    }

    func testFullRangeSnapshotOwnsStorageThroughPublishAndDeferredDrain() throws {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let generation = exchange.currentGeneration()
        let initial = makeSyntheticBuffer(sampleRate: 16_000, frames: 1_024)
        let next = makeSyntheticBuffer(sampleRate: 16_000, frames: 171)
        let deferred = makeSyntheticBuffer(sampleRate: 16_000, frames: 19)
        XCTAssertTrue(exchange.publish(initial))

        var snapshot = try XCTUnwrap(exchange.snapshotSamples(expectedGeneration: generation, range: 0..<1_024))
        defer { snapshot.secureZero() }
        let address = snapshot.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        let sharesStorage = exchange.withExclusiveAccess { state in
            state.sampleBuffer.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) == address }
        }
        XCTAssertFalse(sharesStorage, "A retained full-range snapshot must not force a render-thread copy")

        XCTAssertTrue(exchange.publish(next))
        withCaptureLockHeld(exchange) { XCTAssertTrue(exchange.publish(deferred)) }
        XCTAssertEqual(exchange.stats().dropped, 0)
        var captured = exchange.stopCapture(expectedGeneration: generation)
        var recovered = exchange.drainDeferredChunks(expectedGeneration: generation)
        defer {
            captured.secureZero()
            recovered.secureZero()
        }

        let expected = [initial, next, deferred].flatMap { buffer in
            UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        }
        XCTAssertGreaterThanOrEqual(recovered.count, Int(deferred.frameLength))
        XCTAssertEqual(captured + recovered, expected)
        XCTAssertEqual(snapshot, Array(expected[..<1_024]))
    }

    func testSnapshotSamplesRangeSlicesAndRejectsInvalidOrStale() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let gen = exchange.currentGeneration()
        let buf = makeSyntheticBuffer(sampleRate: 16_000, channels: 1, frames: 1_000)
        XCTAssertTrue(exchange.publish(buf))

        let full = exchange.snapshotSamples(expectedGeneration: gen)
        let prefix = exchange.snapshotSamples(expectedGeneration: gen, range: 0..<350)
        let slice = exchange.snapshotSamples(expectedGeneration: gen, range: 200..<600)
        XCTAssertEqual(prefix, Array(full![0..<350]))
        XCTAssertEqual(slice?.count, 400)
        XCTAssertEqual(slice, Array(full![200..<600]))

        XCTAssertNil(exchange.snapshotSamples(expectedGeneration: gen, range: -1..<10))
        XCTAssertNil(exchange.snapshotSamples(expectedGeneration: gen, range: 10..<10))
        XCTAssertNil(exchange.snapshotSamples(expectedGeneration: gen, range: 900..<1_001))
        XCTAssertNil(exchange.snapshotSamples(expectedGeneration: gen + 1, range: 0..<100))

        _ = exchange.stopCapture(expectedGeneration: gen)
        XCTAssertNil(exchange.snapshotSamples(expectedGeneration: gen, range: 0..<100))

        exchange.resetForNewSession()
        XCTAssertTrue(exchange.publish(buf))
        XCTAssertNil(exchange.snapshotSamples(expectedGeneration: gen, range: 0..<1_000))
        XCTAssertNotNil(exchange.snapshotSamples(expectedGeneration: exchange.currentGeneration(), range: 0..<1_000))
    }

    func testSinkPublishStereo16kHzReusesPrebuiltConverterAndDownmixesToMono() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        XCTAssertTrue(exchange.prebuildConverter(inputSampleRate: 16_000, inputChannelCount: 2))

        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 2,
            interleaved: false
        )!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        buffer.frameLength = 512
        for frame in 0..<512 {
            buffer.floatChannelData![0][frame] = 0.5
            buffer.floatChannelData![1][frame] = 0.5
        }

        XCTAssertTrue(exchange.publish(
            audioBufferList: buffer.audioBufferList,
            frameCount: buffer.frameLength,
            format: buffer.format
        ))
        let info = exchange.converterInfoForTesting
        XCTAssertEqual(info?.sampleRate, 16_000)
        XCTAssertEqual(info?.channelCount, 2)

        var output = exchange.stopCapture() + exchange.drainConverterRemainder()
        defer { output.secureZero() }
        XCTAssertEqual(output.count, 512, accuracy: 8)
        XCTAssertTrue(output.contains { abs($0 - 0.5) < 0.05 })
    }

    func testPrebuildConverterReplaceIfIdleSwapsStale48kConverterTo16kBeforeFirstCallbackOnly() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        XCTAssertTrue(exchange.prebuildConverter(inputSampleRate: 48_000, inputChannelCount: 2))
        XCTAssertEqual(exchange.converterInfoForTesting?.sampleRate, 48_000)

        // Default behavior keeps existing converter.
        XCTAssertFalse(exchange.prebuildConverter(inputSampleRate: 16_000, inputChannelCount: 2))
        XCTAssertEqual(exchange.converterInfoForTesting?.sampleRate, 48_000)

        // With replaceIfIdle == true and callbackCount == 0, stale 48 kHz converter is replaced.
        XCTAssertTrue(exchange.prebuildConverter(inputSampleRate: 16_000, inputChannelCount: 2, replaceIfIdle: true))
        XCTAssertEqual(exchange.converterInfoForTesting?.sampleRate, 16_000)
        XCTAssertEqual(exchange.converterInfoForTesting?.channelCount, 2)

        // Once audio callbacks have arrived, replaceIfIdle must not disturb the active stream.
        let buf16 = makeSyntheticBuffer(sampleRate: 16_000, channels: 2, frames: 256)
        XCTAssertTrue(exchange.publish(buf16))
        XCTAssertFalse(exchange.prebuildConverter(inputSampleRate: 48_000, inputChannelCount: 1, replaceIfIdle: true))
        XCTAssertEqual(exchange.converterInfoForTesting?.sampleRate, 16_000)
        XCTAssertEqual(exchange.converterInfoForTesting?.channelCount, 2)
    }

    func testResetForFormatRebuildWipesCorruptedPreRebuildAudioAndPreservesGeneration() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let generation = exchange.currentGeneration()

        // Simulate corrupted initial audio tagged with stale 48 kHz format before post-start rebuild.
        let stale48Format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        let staleBuf = AVAudioPCMBuffer(pcmFormat: stale48Format, frameCapacity: 256)!
        staleBuf.frameLength = 256
        for f in 0..<256 {
            staleBuf.floatChannelData![0][f] = 0.25
            staleBuf.floatChannelData![1][f] = 0.25
        }
        XCTAssertTrue(exchange.prebuildConverter(inputSampleRate: 48_000, inputChannelCount: 2, replaceIfIdle: true))
        for _ in 0..<10 {
            XCTAssertTrue(exchange.publish(audioBufferList: staleBuf.audioBufferList, frameCount: 256, format: stale48Format))
        }
        XCTAssertGreaterThan(exchange.capturedSampleCount(expectedGeneration: generation), 0)

        // Rebuild wipes stale samples & converter while preserving the session generation.
        exchange.resetForFormatRebuild(maxSamples: nil)
        XCTAssertEqual(exchange.currentGeneration(), generation)
        XCTAssertEqual(exchange.capturedSampleCount(expectedGeneration: generation), 0)
        XCTAssertNil(exchange.converterInfoForTesting)
        XCTAssertEqual(exchange.stats().callbacks, 0)

        // Now deliver 616 x 256-frame blocks at 16 kHz stereo (Shadow v3 row 31 count: 157,696 frames).
        let format16 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 2, interleaved: false)!
        let buf16 = AVAudioPCMBuffer(pcmFormat: format16, frameCapacity: 256)!
        buf16.frameLength = 256
        for f in 0..<256 {
            buf16.floatChannelData![0][f] = 0.4
            buf16.floatChannelData![1][f] = 0.4
        }
        XCTAssertTrue(exchange.prebuildConverter(inputSampleRate: 16_000, inputChannelCount: 2, replaceIfIdle: true))
        for _ in 0..<616 {
            XCTAssertTrue(exchange.publish(audioBufferList: buf16.audioBufferList, frameCount: 256, format: format16))
        }
        var output = exchange.stopCapture(expectedGeneration: generation) + exchange.drainConverterRemainder(expectedGeneration: generation)
        defer { output.secureZero() }
        XCTAssertEqual(output.count, 616 * 256, "16 kHz stereo capture must retain all 157,696 frames (not 3x downsampled 52,565)")
    }

    func testSinkPublishRejectsMismatchedAudioBufferListPlaneCountAndClampsAvailableFrames() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()

        // Stereo non-interleaved AudioBufferList (2 planes) tagged with a mono format (1 plane) must be rejected.
        let stereoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 2, interleaved: false)!
        let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let stereoBuffer = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: 256)!
        stereoBuffer.frameLength = 256
        for f in 0..<256 {
            stereoBuffer.floatChannelData![0][f] = 0.5
            stereoBuffer.floatChannelData![1][f] = 0.5
        }

        let beforeDropped = exchange.stats().dropped
        XCTAssertFalse(exchange.publish(
            audioBufferList: stereoBuffer.audioBufferList,
            frameCount: 256,
            format: monoFormat
        ))
        XCTAssertEqual(exchange.stats().dropped, beforeDropped + 1)
        XCTAssertEqual(exchange.capturedSampleCount(expectedGeneration: exchange.currentGeneration()), 0)

        // Truncated mDataByteSize (128 frames available while frameCount claims 256) must clamp to 128 frames.
        let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: 256)!
        monoBuffer.frameLength = 128
        for f in 0..<128 {
            monoBuffer.floatChannelData![0][f] = 0.3
        }
        XCTAssertTrue(exchange.publish(
            audioBufferList: monoBuffer.audioBufferList,
            frameCount: 256,
            format: monoFormat
        ))
        var captured = exchange.stopCapture()
        defer { captured.secureZero() }
        XCTAssertEqual(captured.count, 128)
    }
}

// MARK: - Helpers

private func makeCaptureParityBuffer(format: AVAudioFormat, index: Int) -> AVAudioPCMBuffer {
    let frames: AVAudioFrameCount = 4096
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    for channel in 0..<Int(format.channelCount) {
        for frame in 0..<Int(frames) {
            let phase = Float(frame + index * Int(frames))
            let sample = channel == 0 ? 0.3 * sin(phase * 0.031) : 0.6 * cos(phase * 0.017)
            let offset = frame * buffer.stride
            if let data = buffer.floatChannelData {
                data[channel][offset] = sample
            } else if let data = buffer.int16ChannelData {
                data[channel][offset] = Int16(sample * Float(Int16.max))
            } else if let data = buffer.int32ChannelData {
                data[channel][offset] = Int32(sample * Float(Int32.max))
            }
        }
    }
    return buffer
}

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
