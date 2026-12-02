import XCTest
@testable import Kalam_test

@MainActor
final class AudioPreparationTests: XCTestCase {
    private let worker = AudioPreparation()

    func testSpeechMatchesExistingAlgorithmsWithBothTransportPads() async throws {
        // Several seconds of quiet before speech lets the larger Bluetooth
        // pad reach samples that the built-in microphone pad excludes.
        let clip = toneClip(lead: 48_000, active: 19_200, tail: 8_000)
        var builtInSampleCount = 0
        for padMs in [300, 1000] {
            let expected = SilenceTrimmer.trimAndNormalize(samples: clip, sampleRate: 16_000, padMs: padMs)
            let before = CFAbsoluteTimeGetCurrent()
            let outcome = await worker.prepare(
                samples: clip.withUnsafeBufferPointer { Array($0) }, padMs: padMs
            )
            let result = try XCTUnwrap(outcome)
            XCTAssertEqual(result.samples, expected)
            XCTAssertEqual(result.originalSampleCount, clip.count)
            XCTAssertEqual(result.trimmedSampleCount, expected.count)
            if padMs == 300 {
                builtInSampleCount = result.trimmedSampleCount
            } else {
                XCTAssertGreaterThan(result.trimmedSampleCount, builtInSampleCount)
            }
            XCTAssertGreaterThanOrEqual(result.trimCompletedAt, before)
            XCTAssertLessThanOrEqual(result.trimCompletedAt, CFAbsoluteTimeGetCurrent())
            let quality = try XCTUnwrap(result.quality)
            XCTAssertTrue(quality.verdict)
            assertDiagnosticsEqual(quality, SpeechQualityGuard.diagnose(samples: expected, sampleRate: 16_000))
        }
    }

    func testShortSpeechReachesASRWithTheSameZeroPadding() async throws {
        let clip = toneClip(lead: 640, active: 2240, tail: 640)
        let trimmed = SilenceTrimmer.trimAndNormalize(samples: clip, sampleRate: 16_000)
        XCTAssertLessThan(trimmed.count, 4800)
        XCTAssertTrue(SpeechQualityGuard.diagnose(samples: trimmed, sampleRate: 16_000).verdict)
        let outcome = await worker.prepare(samples: clip, padMs: 300)
        let result = try XCTUnwrap(outcome)
        XCTAssertEqual(result.trimmedSampleCount, trimmed.count)
        XCTAssertEqual(result.samples.count, 4800)
        XCTAssertEqual(Array(result.samples.prefix(trimmed.count)), trimmed)
        XCTAssertTrue(result.samples.dropFirst(trimmed.count).allSatisfy { $0 == 0 })
    }

    func testSilenceAndUniformNoiseReturnNoPCMForDifferentReasons() async throws {
        let silent = await worker.prepare(samples: [Float](repeating: 0, count: 16_000), padMs: 300)
        let silentResult = try XCTUnwrap(silent)
        XCTAssertEqual(silentResult.originalSampleCount, 16_000)
        XCTAssertEqual(silentResult.trimmedSampleCount, 0)
        XCTAssertNil(silentResult.quality)
        XCTAssertTrue(silentResult.samples.isEmpty)

        var seed: UInt32 = 7
        let noise: [Float] = (0..<12_800).map { _ in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (Float(seed >> 24) / 255 * 2 - 1) * 0.01
        }
        let trimmed = SilenceTrimmer.trimAndNormalize(samples: noise, sampleRate: 16_000)
        let noisy = await worker.prepare(samples: noise, padMs: 300)
        let noisyResult = try XCTUnwrap(noisy)
        let quality = try XCTUnwrap(noisyResult.quality)
        XCTAssertEqual(noisyResult.trimmedSampleCount, trimmed.count)
        XCTAssertFalse(quality.verdict)
        XCTAssertTrue(noisyResult.samples.isEmpty)
        assertDiagnosticsEqual(quality, SpeechQualityGuard.diagnose(samples: trimmed, sampleRate: 16_000))
    }

    func testCancelledCallerReceivesNoPreparedSamples() async {
        let task = Task {
            await worker.prepare(samples: toneClip(lead: 640, active: 2240, tail: 640), padMs: 300)
        }
        task.cancel()
        let result = await task.value
        XCTAssertNil(result)
    }

    private func toneClip(lead: Int, active: Int, tail: Int) -> [Float] {
        var clip = [Float](repeating: 0.001, count: lead)
        clip.append(contentsOf: (0..<active).map { 0.2 * sin(2 * Float.pi * 200 * Float($0) / 16_000) })
        clip.append(contentsOf: [Float](repeating: 0.001, count: tail))
        return clip
    }

    private func assertDiagnosticsEqual(
        _ actual: SpeechQualityGuard.Diagnostics, _ expected: SpeechQualityGuard.Diagnostics,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(actual.verdict, expected.verdict, file: file, line: line)
        XCTAssertEqual(actual.noiseFloorDb, expected.noiseFloorDb, accuracy: 1e-4, file: file, line: line)
        XCTAssertEqual(actual.speechThresholdDb, expected.speechThresholdDb, accuracy: 1e-4, file: file, line: line)
        XCTAssertEqual(actual.peakDb, expected.peakDb, accuracy: 1e-4, file: file, line: line)
        XCTAssertEqual(actual.requiredWindows, expected.requiredWindows, file: file, line: line)
        XCTAssertEqual(actual.maxRunWindows, expected.maxRunWindows, file: file, line: line)
        XCTAssertEqual(actual.totalWindows, expected.totalWindows, file: file, line: line)
    }
}
