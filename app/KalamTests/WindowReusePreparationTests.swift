import AVFoundation
import XCTest
@testable import Kalam_test

@MainActor
final class WindowReusePreparationTests: XCTestCase {
    typealias Preparation = SilenceTrimmer.WindowReusePreparation

    func testReusesPreparedPrefixAcrossPartialWindows() async throws {
        let input = Input(samples: Self.modulatedSpeech(count: 700_211))
        let preparation = Preparation(padMs: 300)

        let first = try await check(preparation, input, from: 0, to: 256_113)
        let second = try await check(preparation, input, from: 256_000, to: 464_251)
        let third = try await check(preparation, input, from: 464_000, to: 700_211)

        XCTAssertEqual(first.reusedSamples, 0)
        XCTAssertEqual(second.reusedSamples, 256_113)
        XCTAssertEqual(third.reusedSamples, 464_251)
        XCTAssertTrue(input.earlierRequests.isEmpty)
    }

    func testLatePeakBelowOldClipCeilingRebuildsWithAdaptiveGain() async throws {
        var samples = Self.modulatedSpeech(count: 500_000)
        samples[420_013] = 0.27 // 0.96 with the old gain, still changes the adaptive gain.
        let input = Input(samples: samples)
        let preparation = Preparation(padMs: 300)

        _ = try await check(preparation, input, from: 0, to: 256_000)
        let second = try await check(preparation, input, from: 256_000, to: 480_000)
        XCTAssertEqual(second.reusedSamples, 0)
        XCTAssertEqual(input.earlierRequests, [0..<256_000])
    }

    func testLowerNoiseFloorChangesLeadingAndInteriorTrimming() async throws {
        for silence: Float in [0.002, 0.005] {
            var samples = Self.modulatedSpeech(count: 720_000)
            // The very quiet tail lowers the floor. At 0.002 the new plan
            // keeps the earlier start and fills an interior gap. At 0.005
            // it also keeps the former leading silence.
            for range in [0..<24_000, 70_400..<92_800] {
                samples.replaceSubrange(range, with: repeatElement(silence, count: range.count))
            }
            for i in 480_000..<samples.count where i % 3_200 >= 1_920 {
                samples[i] = 0.000_05
            }
            let input = Input(samples: samples)
            let preparation = Preparation(padMs: 300)

            let first = try await check(preparation, input, from: 0, to: 464_000)
            let second = try await check(preparation, input, from: 464_000, to: 720_000)
            XCTAssertLessThan(first.normalizedSamples, 464_000)
            XCTAssertEqual(second.reusedSamples, silence == 0.002 ? 56_000 : 0)
            XCTAssertEqual(input.earlierRequests, [(silence == 0.002 ? 75_200 : 0)..<464_000])
        }
    }

    func testMissingRepairPCMAndInvalidOffsetsNeverSubmitStaleAudio() async throws {
        var samples = Self.modulatedSpeech(count: 680_000)
        samples[350_000] = 0.9
        let input = Input(samples: samples)
        let preparation = Preparation(padMs: 300)
        _ = try await check(preparation, input, from: 0, to: 256_000)

        input.available = false
        let missed = await preparation.preview(
            samples: Array(samples[256_000..<464_000]), from: 256_000,
            snapshotEarlier: { input.snapshot($0) }, decode: { _ in XCTFail("PCM repair unavailable") }
        )
        XCTAssertNil(missed)
        let invalid = await preparation.preview(
            samples: Array(samples[256_000..<464_000]), from: 256_000,
            snapshotEarlier: { input.snapshot($0) }, decode: { _ in XCTFail("Stale snapshot offset") }
        )
        XCTAssertNil(invalid)

        input.available = true
        let recovered = try await check(preparation, input, from: 464_000, to: 680_000)
        XCTAssertEqual(recovered.reusedSamples, 0)
        XCTAssertEqual(input.earlierRequests, [0..<256_000, 0..<464_000])
    }

    func testStationaryNoiseRejectedWithQuietSpeechRecoveredOnNextPreview() async throws {
        let noise = [Float](repeating: 0.0001, count: 256_000)
        let input = Input(samples: noise + Self.modulatedSpeech(count: 300_000).map { $0 / 60 })
        let preparation = Preparation(padMs: 300)
        let rejected = await preparation.preview(
            samples: noise, from: 0, snapshotEarlier: { input.snapshot($0) },
            decode: { _ in XCTFail("Stationary room tone reached ASR") }
        )
        XCTAssertNil(rejected)
        _ = try await check(preparation, input, from: noise.count, to: input.samples.count)
    }

    func testNoisySpeechFixtureMatchesAdaptivePCM() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let file = try AVAudioFile(forReading: root.appendingPathComponent("fixtures/dictation_fixture.wav"))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)
        ))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData)[0]
        let fixture = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        let samples: [Float] = (0..<480_000).map { index in
            let speech = index < 472_000 ? fixture[index % fixture.count] : 0
            return speech + 0.035 * sin(Float(index % 800) * (2 * .pi * 3 / 800))
        }
        let input = Input(samples: samples)
        let preparation = Preparation(padMs: 300)
        _ = await preparation.preview(
            samples: Array(samples[..<256_151]), from: 0,
            snapshotEarlier: { input.snapshot($0) },
            decode: { _ in XCTFail("Adaptive preparation of this prefix fits in a single model window") }
        )
        _ = try await check(preparation, input, from: 256_000, to: 480_000)
    }

    private func check(
        _ preparation: Preparation, _ input: Input, from: Int, to: Int,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> Preparation.Work {
        let reference = await AudioPreparation().prepare(samples: Array(input.samples[..<to]), padMs: 300)
        let expected = try XCTUnwrap(reference?.samples, file: file, line: line)
        XCTAssertGreaterThan(expected.count, 240_000, file: file, line: line)

        let work = await preparation.preview(
            samples: Array(input.samples[from..<to]), from: from,
            snapshotEarlier: { input.snapshot($0) },
            decode: { actual in
                let matches = actual.withUnsafeBytes { bytes in
                    expected.withUnsafeBytes { bytes.elementsEqual($0) }
                }
                XCTAssertTrue(matches, "Prepared PCM differs from full adaptive preparation", file: file, line: line)
            }
        )
        let finished = try XCTUnwrap(work, file: file, line: line)
        XCTAssertTrue(finished.submitted, file: file, line: line)
        return finished
    }

    private static func modulatedSpeech(count: Int) -> [Float] {
        (0..<count).map { $0 % 3200 < 2560 ? 0.2 : 0.01 }
    }

    @MainActor
    private final class Input {
        let samples: [Float]
        var available = true
        private(set) var earlierRequests: [Range<Int>] = []

        init(samples: [Float]) { self.samples = samples }

        func snapshot(_ range: Range<Int>) -> [Float]? {
            earlierRequests.append(range)
            return available ? Array(samples[range]) : nil
        }
    }
}
