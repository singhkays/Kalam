import AVFoundation
import XCTest
@testable import Kalam_test

@MainActor
final class ReleaseAudioFixtureReplay: XCTestCase {
    func testCaptureToCleanedTranscript() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let file = try AVAudioFile(forReading: root.appendingPathComponent("fixtures/dictation_fixture.wav"))
        let format = file.processingFormat
        XCTAssertEqual(format.sampleRate, 16_000)
        XCTAssertEqual(format.channelCount, 1)
        let fileBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: fileBuffer)
        let fixtureBase = try XCTUnwrap(fileBuffer.floatChannelData?[0])
        var fixture = Array(UnsafeBufferPointer(start: fixtureBase, count: Int(fileBuffer.frameLength)))
        defer {
            fixture.secureZero()
            fixtureBase.update(repeating: 0, count: Int(fileBuffer.frameLength))
        }

        var configuration = ModelsConfiguration.defaults
        configuration.asrVersion = .v2
        let modelPath = try XCTUnwrap(ProcessInfo.processInfo.environment["KALAM_AUDIO_MODEL_LIBRARY"])
        try configuration.setModelLibraryURL(URL(fileURLWithPath: modelPath, isDirectory: true))
        let service = ASRService()
        try await service.initialize(using: configuration)
        let preparation = AudioPreparation()
        let processor = TranscriptPostProcessor(cleanupConfig: .defaults, dictionaryEngine: .empty)
        let recorder = AudioRecorder()
        var constants = PostRollDecision.ExtensionConstants()
        constants.absoluteCapMs = 0
        let config = PostRollDecision.Config(minMs: 0, maxMs: 0, pollIntervalMs: 1, extensionPolicy: .snrAware(constants))

        func decode(_ samples: consuming [Float], padMs: Int) async throws -> (raw: String, cleaned: String) {
            let result = await preparation.prepare(samples: consume samples, padMs: padMs)
            var prepared = try XCTUnwrap(result)
            defer { prepared.samples.secureZero() }
            XCTAssertEqual(prepared.quality?.verdict, true)
            var normalized: [Float] = []
            swap(&normalized, &prepared.samples)
            let text = try await service.transcribe(samples: consume normalized, using: configuration)
            let cleaned = await processor.processOffMain(text.text, timings: text.timings)
            return (text.text, cleaned.text)
        }

        for clips in [1, 3] {
            var reference = [Float]()
            defer { reference.secureZero() }
            for _ in 0..<clips { reference.append(contentsOf: fixture) }
            for (frames, padMs) in [(320, 300), (1280, 1000)] {
                // Direct batch reference for this input and pad. Compare text in memory.
                let copy = reference.withUnsafeBufferPointer { Array($0) }
                let expected = try await decode(consume copy, padMs: padMs)
                XCTAssertFalse(expected.cleaned.isEmpty)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
                let channel = try XCTUnwrap(buffer.floatChannelData?[0])
                defer { channel.update(repeating: 0, count: frames) }
                var drainUs = [Double]()
                var totalMs = [Double]()
                for _ in 0..<5 {
                    recorder.beginCollectingForTesting()
                    let generation = recorder.captureGeneration
                    for offset in stride(from: 0, to: reference.count, by: frames) {
                        let count = min(frames, reference.count - offset)
                        buffer.frameLength = AVAudioFrameCount(count)
                        reference.withUnsafeBufferPointer { channel.update(from: $0.baseAddress! + offset, count: count) }
                        XCTAssertTrue(recorder.process(buffer: buffer))
                        channel.update(repeating: 0, count: count)
                    }

                    let start = ContinuousClock.now
                    var captured = await recorder.stopWithEarlyExit(
                        pinnedGeneration: generation, config: config, segmentEstimateMs: reference.count / 16
                    )
                    defer { captured.secureZero() }
                    drainUs.append((ContinuousClock.now - start) / .microseconds(1))
                    XCTAssertTrue(captured.elementsEqual(reference), "Capture PCM parity")
                    let stats = recorder.lastCaptureStats
                    XCTAssertEqual(stats.sampleCount, reference.count)
                    XCTAssertEqual(stats.nonZeroCount, reference.reduce(0) { $0 + (abs($1) > 0.0001 ? 1 : 0) })

                    var input: [Float] = []
                    swap(&input, &captured)
                    let actual = try await decode(consume input, padMs: padMs)
                    totalMs.append((ContinuousClock.now - start) / .milliseconds(1))
                    XCTAssertTrue(actual.raw == expected.raw, "Raw ASR parity")
                    XCTAssertTrue(actual.cleaned == expected.cleaned, "Cleaned transcript parity")
                }
                print(String(format: "RELEASE_REPLAY clips=%d frames=%d trials=%d drain_p50_us=%.1f total_p50_ms=%.1f",
                             clips, frames, drainUs.count, drainUs.sorted()[2], totalMs.sorted()[2]))
            }
        }
    }
}
