import AVFoundation
import Foundation
import XCTest
@testable import Kalam_test

@MainActor
final class SensitiveMemoryAuditTests: XCTestCase {
    func testSecureZeroWipesFloatArrayInPlace() {
        var samples: [Float] = [0.25, -0.5, 0.75, -0.125]
        let baseBefore = samples.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        samples.secureZero()
        let baseAfter = samples.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }

        XCTAssertEqual(baseBefore, baseAfter, "Unique array should be wiped in place without CoW reallocation")
        XCTAssertTrue(samples.allSatisfy { $0 == 0 })
    }

    func testAudioCaptureExchangeFallbackResampleWipesWithoutCoWAlias() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()

        var directSamples: [Float] = (0..<320).map { sin(Float($0) * 0.05) }
        let directResult = exchange.appendResampledMonoFallbackWipesInPlaceForTesting(
            consume directSamples,
            sampleRate: 16_000
        )
        XCTAssertTrue(directResult.monoWipedInPlace)
        XCTAssertTrue(directResult.resampledWipedInPlace, "Direct fallback swap must not retain a CoW alias on mono")

        var resampledSamples: [Float] = (0..<960).map { cos(Float($0) * 0.03) }
        let resampledResult = exchange.appendResampledMonoFallbackWipesInPlaceForTesting(
            consume resampledSamples,
            sampleRate: 48_000
        )
        XCTAssertTrue(resampledResult.monoWipedInPlace, "Resampled fallback must wipe input mono buffer in place")
        XCTAssertTrue(resampledResult.resampledWipedInPlace, "Resampled fallback must wipe resampled buffer in place")

        var drained = exchange.stopCapture()
        drained.secureZero()
    }

    func testWindowReusePreparationWipesPreparedBufferOnCancelledPreviewAndStop() async {
        let preparation = SilenceTrimmer.WindowReusePreparation(padMs: 300)
        let speech = (0..<64_000).map { $0 % 3200 < 2560 ? Float(0.25) : Float(0.01) }

        let first = await preparation.preview(
            samples: speech,
            from: 0,
            snapshotEarlier: { _ in nil },
            decode: { _ in }
        )
        XCTAssertNotNil(first)
        let hasNonZeroBeforeCancel = await preparation.hasNonZeroPreparedSamplesForTesting
        XCTAssertTrue(hasNonZeroBeforeCancel)

        let cancelledPreview = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await preparation.preview(
                samples: Array(repeating: Float(0.3), count: 32_000),
                from: 64_000,
                snapshotEarlier: { _ in nil },
                decode: { _ in XCTFail("Cancelled preview must never decode") }
            )
        }
        let result = await cancelledPreview.value
        XCTAssertNil(result)

        let hasNonZeroAfterCancel = await preparation.hasNonZeroPreparedSamplesForTesting
        XCTAssertFalse(hasNonZeroAfterCancel, "Cancelled preview must discard and zero retained prepared PCM immediately")

        // Verify explicit stop() also wipes any prepared samples.
        let secondPrep = SilenceTrimmer.WindowReusePreparation(padMs: 300)
        _ = await secondPrep.preview(
            samples: speech,
            from: 0,
            snapshotEarlier: { _ in nil },
            decode: { _ in }
        )
        let beforeStop = await secondPrep.hasNonZeroPreparedSamplesForTesting
        XCTAssertTrue(beforeStop)
        await secondPrep.stop()
        let afterStop = await secondPrep.hasNonZeroPreparedSamplesForTesting
        XCTAssertFalse(afterStop)
    }

    func testAudioPreparationReturnsNilOnCancelledTaskAndEmptyOnNoise() async {
        let prep = AudioPreparation()
        let speech = (0..<16_000).map { 0.2 * sin(Float($0) * 0.08) }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await prep.prepare(samples: speech, padMs: 300)
        }
        let cancelledResult = await cancelled.value
        XCTAssertNil(cancelledResult)

        let noise = [Float](repeating: 0.0001, count: 16_000)
        let noiseResult = await prep.prepare(samples: noise, padMs: 300)
        XCTAssertNotNil(noiseResult)
        XCTAssertTrue(noiseResult?.samples.isEmpty == true)
    }

    func testAudioCaptureExchangeDiscardWipesDeferredAndActiveBuffers() {
        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession()
        let gen = exchange.currentGeneration()
        let buffer = makeSyntheticBuffer(frames: 1024)
        XCTAssertTrue(exchange.publish(buffer))
        XCTAssertTrue(exchange.hasBufferedAudioForTesting)

        exchange.discardCapture(expectedGeneration: gen)
        XCTAssertFalse(exchange.hasBufferedAudioForTesting)
        XCTAssertTrue(exchange.stopCapture(expectedGeneration: gen).isEmpty)
    }

    func testDictationRuntimeTerminateWipesActiveAudioAndHeldTranscript() throws {
        let runtime = DictationRuntime()
        let session = runtime.beginDictationForTesting(phase: .transcribing)
        let destination = PasteService.Destination(pid: 99, name: "Editor", isAlive: { true })
        XCTAssertTrue(runtime.acceptTranscribedText("Sensitive user dictation", session: session, destination: destination))
        runtime.handleEscapeEvent(try makeEscapeEvent(), defaults: makeEscapeDefaults())
        XCTAssertNotNil(runtime.heldTranscriptForTesting)

        // Start a normal (non-early-load) recording with buffered audio in AudioCaptureExchange.
        _ = runtime.beginDictationForTesting(phase: .recording(locked: false))
        let audio = AudioRecorder()
        audio.beginCollectingForTesting()
        XCTAssertTrue(audio.process(buffer: makeSyntheticBuffer(frames: 1024)))
        XCTAssertTrue(audio.hasBufferedAudioForTesting)
        audio.discardBufferedCapture()
        XCTAssertFalse(audio.hasBufferedAudioForTesting)

        // Drive DictationRuntime's own recorder via synthetic capture with buffered PCM.
        let (_, work) = runtime.releaseRecordingForTesting(buffer: makeSyntheticBuffer(frames: 1024), destination: destination)
        runtime.terminate()
        work?.cancel()

        XCTAssertFalse(runtime.hasBufferedAudioForTesting, "terminate() must wipe AudioCaptureExchange buffers unconditionally")
        XCTAssertNil(runtime.heldTranscriptForTesting, "terminate() must clear held transcript from memory")
    }

    private func makeSyntheticBuffer(frames: AVAudioFrameCount) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let ptr = buffer.floatChannelData![0]
        for i in 0..<Int(frames) {
            ptr[i] = 0.25 * sin(Float(i) * 0.05)
        }
        return buffer
    }

    private func makeEscapeEvent() throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 53
        ))
    }

    private func makeEscapeDefaults() -> UserDefaults {
        let suite = "SensitiveMemoryAuditTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: GeneralSettingsKeys.escapeCancelsRecording)
        return defaults
    }
}
