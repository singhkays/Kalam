import AVFoundation
import CoreML
import FluidAudio
import XCTest
@testable import Kalam_test

// Opt-in comparison using public speech fixtures and generated noise.
final class SileroSpeechGateExperimentTests: XCTestCase {
    private static let sampleRate = 16_000

    private enum FixtureKind: String, CaseIterable {
        case speech, keyboard, fan
    }

    private struct Observation {
        let kind: FixtureKind
        let energyAccepts: Bool
        let combinedAccepts: Bool
        let addedMilliseconds: Double?
    }

    func testSecondOpinionKeepsEnergyDecisionWhenModelAbstains() {
        XCTAssertTrue(Self.secondOpinion(energyAccepts: false, probability: 0.8))
        XCTAssertFalse(Self.secondOpinion(energyAccepts: true, probability: 0.1))
        XCTAssertTrue(Self.secondOpinion(energyAccepts: true, probability: 0.3))
        XCTAssertFalse(Self.secondOpinion(energyAccepts: false, probability: 0.3))
        XCTAssertFalse(Self.secondOpinion(energyAccepts: false, probability: .nan))
    }

    @MainActor
    func testOfflineSileroSecondOpinion() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let modelPath = environment["KALAM_SILERO_MODEL"] else {
            throw XCTSkip("Set KALAM_SILERO_MODEL to run the offline Silero comparison.")
        }
        let fixturePath = try XCTUnwrap(environment["KALAM_SILERO_SPEECH_FIXTURES"])
        let modelURL = URL(fileURLWithPath: modelPath, isDirectory: true)
        let fixtureURL = URL(fileURLWithPath: fixturePath, isDirectory: true)
        XCTAssertEqual(modelURL.lastPathComponent, "silero-vad-unified-256ms-v6.2.1.mlmodelc")

        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let model = try MLModel(contentsOf: modelURL, configuration: configuration)
        let vad = VadManager(config: VadConfig(computeUnits: .cpuOnly), vadModel: model)
        // A nonzero warmup exercises prediction. FluidAudio skips all-zero chunks.
        var warmup = Self.fan(count: VadManager.chunkSize, level: 0.002, seed: 0)
        defer { warmup.secureZero() }
        _ = try await vad.process(warmup)

        let excerpts = [
            ("quilter.wav", 0.56, 1.28),
            ("quilter-possessive.wav", 1.12, 1.92),
            ("solanki.wav", 0.24, 0.96),
            ("solanki.wav", 4.40, 4.64),
        ]
        var observations: [Observation] = []
        for (index, excerpt) in excerpts.enumerated() {
            var voice = try Self.readSpeech(
                from: fixtureURL.appendingPathComponent(excerpt.0),
                start: excerpt.1, end: excerpt.2
            )
            defer { voice.secureZero() }
            let peak = try XCTUnwrap(voice.lazy.map(abs).max())
            XCTAssertGreaterThan(peak, 0)
            for level: Float in [0.003, 0.012, 0.036] {
                var samples = Self.fan(count: voice.count + 4800, level: 0.002, seed: index)
                defer { samples.secureZero() }
                let scale = level / peak
                for i in voice.indices { samples[i + 2400] += voice[i] * scale }
                observations.append(try await Self.evaluate(.speech, samples: samples, vad: vad))
            }
        }
        for seed in 0..<6 {
            var keyboard = Self.keyboard(seed: seed)
            var fan = Self.fan(count: Self.sampleRate, level: 0.006, seed: seed)
            defer {
                keyboard.secureZero()
                fan.secureZero()
            }
            if !seed.isMultiple(of: 2) {
                for i in 5000..<(6200 + seed * 360) { fan[i] *= 2.7 }
            }
            observations.append(try await Self.evaluate(.keyboard, samples: keyboard, vad: vad))
            observations.append(try await Self.evaluate(.fan, samples: fan, vad: vad))
        }

        XCTAssertEqual(observations.count, 24)
        for kind in FixtureKind.allCases {
            let group = observations.filter { $0.kind == kind }
            let expected = kind == .speech
            let energyErrors = group.filter { $0.energyAccepts != expected }.count
            let combinedErrors = group.filter { $0.combinedAccepts != expected }.count
            let scored = group.compactMap(\.addedMilliseconds).count
            print("Silero \(kind.rawValue) count=\(group.count) scored=\(scored) energyErrors=\(energyErrors) combinedErrors=\(combinedErrors)")
        }
        let timings = observations.compactMap(\.addedMilliseconds).sorted()
        let first = try XCTUnwrap(timings.first, "Expected at least one borderline fixture.")
        let last = try XCTUnwrap(timings.last)
        let median = (timings[(timings.count - 1) / 2] + timings[timings.count / 2]) / 2
        print(String(format: "Silero scored=%d addedMs min=%.3f median=%.3f max=%.3f", timings.count, first, median, last))
    }

    @MainActor
    private static func evaluate(_ kind: FixtureKind, samples: [Float], vad: VadManager) async throws -> Observation {
        var prepared = SilenceTrimmer.trimAndNormalize(samples: samples, sampleRate: sampleRate, padMs: 300)
        defer { prepared.secureZero() }
        let quality = SpeechQualityGuard.diagnose(samples: prepared, sampleRate: sampleRate)
        guard !prepared.isEmpty, abs(quality.maxRunWindows - quality.requiredWindows) <= 2 else {
            return Observation(
                kind: kind, energyAccepts: quality.verdict,
                combinedAccepts: quality.verdict, addedMilliseconds: nil
            )
        }

        // Silero sees the original level and context. Only the energy gate sees peak-normalized PCM.
        let start = DispatchTime.now().uptimeNanoseconds
        let probability = try await vad.process(samples).map(\.probability).max()
        let combined = secondOpinion(energyAccepts: quality.verdict, probability: try XCTUnwrap(probability))
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        return Observation(
            kind: kind, energyAccepts: quality.verdict, combinedAccepts: combined, addedMilliseconds: elapsed
        )
    }

    private static func secondOpinion(energyAccepts: Bool, probability: Float) -> Bool {
        guard probability.isFinite, (0...1).contains(probability) else { return energyAccepts }
        if probability >= 0.5 { return true }
        if probability <= 0.2 { return false }
        return energyAccepts
    }

    private static func readSpeech(from url: URL, start: Double, end: Double) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.processingFormat.sampleRate, Double(sampleRate))
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let count = AVAudioFrameCount(((end - start) * Double(sampleRate)).rounded())
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
        file.framePosition = AVAudioFramePosition((start * Double(sampleRate)).rounded())
        try file.read(into: buffer, frameCount: count)
        XCTAssertEqual(buffer.frameLength, count)
        let pcm = try XCTUnwrap(buffer.floatChannelData?[0])
        defer { memset(pcm, 0, Int(buffer.frameLength) * MemoryLayout<Float>.size) }
        return Array(UnsafeBufferPointer(start: pcm, count: Int(buffer.frameLength)))
    }

    private static func fan(count: Int, level: Float, seed: Int) -> [Float] {
        var random = Noise(seed: seed)
        return (0..<count).map { i in
            let phase = Float(i) * 0.029
            return level * (0.60 * sin(phase) + 0.24 * sin(2.03 * phase) + 0.16 * random.sample())
        }
    }

    private static func keyboard(seed: Int) -> [Float] {
        var samples = fan(count: sampleRate, level: 0.002, seed: seed)
        var random = Noise(seed: seed)
        let level = 0.015 + Float(seed) * 0.006
        let interval = seed.isMultiple(of: 2) ? 2100 : 620
        let decay: Float = seed.isMultiple(of: 2) ? 160 : 340
        for offset in stride(from: 2400, to: samples.count - 1200, by: interval) {
            for i in 0..<1000 {
                samples[offset + i] += level * random.sample() * exp(-Float(i) / decay)
            }
        }
        return samples
    }

    private struct Noise {
        var state: UInt64

        init(seed: Int) { state = UInt64(seed) + 1 }

        mutating func sample() -> Float {
            state = state &* 6364136223846793005 &+ 1
            return Float(state >> 40) / Float(1 << 23) - 1
        }
    }
}
