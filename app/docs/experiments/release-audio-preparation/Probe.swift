import AVFoundation
import Foundation

enum KalamDiagnosticFlags {
    static let verboseAudio = false
}

@main
struct Probe {
    static func main() throws {
        verifyRingParity()
        let fixtureFile = try AVAudioFile(forReading: URL(fileURLWithPath: CommandLine.arguments[1]))
        let buffer = AVAudioPCMBuffer(
            pcmFormat: fixtureFile.processingFormat, frameCapacity: AVAudioFrameCount(fixtureFile.length)
        )!
        try fixtureFile.read(into: buffer)
        precondition(buffer.format.sampleRate == 16_000 && buffer.format.channelCount == 1)
        let fixture = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        let silence = [Float](repeating: 0, count: 480_003)
        let repeat60 = Array(Array(repeating: fixture, count: 7).joined().prefix(960_003))

        struct RingMetrics: Equatable {
            let snr: Float
            let quiet: Int
            let drop: Float
            let last: Float
        }
        for count in [3_840, 4_096] {
            let rings = (0..<16).map { index -> [Float] in
                let offset = index * 3_817
                return Array(fixture[offset..<(offset + count)])
            }
            for samples in rings {
                precondition(BaselinePostRollDecision.estimatedSNR(samples: samples, sampleRate: 16_000)
                            == PostRollDecision.estimatedSNR(samples: samples, sampleRate: 16_000))
            }
            compare("key_up_ring_\(count)", inputs: rings, blockSize: 128) { samples in
                let x = BaselinePostRollDecision.analyzeRingAtKeyUp(samples: samples, sampleRate: 16_000)
                return RingMetrics(snr: x.snrDb, quiet: x.trailingQuietMs, drop: x.trailingEnergyDropDb, last: x.lastWindowDb)
            } current: { samples in
                let x = PostRollDecision.analyzeRingAtKeyUp(samples: samples, sampleRate: 16_000)
                return RingMetrics(snr: x.snrDb, quiet: x.trailingQuietMs, drop: x.trailingEnergyDropDb, last: x.lastWindowDb)
            }
            compare("estimated_snr_\(count)", inputs: rings, blockSize: 128) {
                BaselinePostRollDecision.estimatedSNR(samples: $0, sampleRate: 16_000)
            } current: {
                PostRollDecision.estimatedSNR(samples: $0, sampleRate: 16_000)
            }
        }
        for (label, samples) in [("fixture", fixture), ("fixture_60s", repeat60), ("silence_30s", silence)] {
            compare("stop_count_\(label)", inputs: [samples], blockSize: 16, baseline: baselineCount, current: currentCount)
        }
    }

    static func verifyRingParity() {
        var rng: UInt32 = 0x8a2c5b7c
        var checked = 0
        for (rate, ms) in [(16_000, 20), (16_000, 15), (44_100, 20), (44_100, 7)] {
            let window = rate * ms / 1000
            for remainder in 0..<window {
                for windows in [0, 1, 3, 12, 21] {
                    let samples = (0..<(windows * window + remainder)).map { i -> Float in
                        rng = 1_664_525 &* rng &+ 1_013_904_223
                        let scale: Float = i / window % 3 == 0 ? 0.003 : 0.2
                        return (Float(rng >> 8) / 8_388_608 - 1) * scale
                    }
                    let skip = windows > 0 ? remainder : 0
                    let previous = BaselineSilenceTrimmer.windowedEnergiesDb(
                        samples: Array(samples.dropFirst(skip)), sampleRate: rate, windowMs: ms
                    )
                    let current = SilenceTrimmer.windowedEnergiesDb(
                        samples: samples, sampleRate: rate, windowMs: ms, droppingLeadingSamples: skip
                    )
                    precondition(previous.map(\.bitPattern) == current.map(\.bitPattern))
                    let old = BaselinePostRollDecision.analyzeRingAtKeyUp(samples: samples, sampleRate: rate, windowMs: ms)
                    let new = PostRollDecision.analyzeRingAtKeyUp(samples: samples, sampleRate: rate, windowMs: ms)
                    precondition(old.snrDb.bitPattern == new.snrDb.bitPattern
                                && old.lastWindowDb.bitPattern == new.lastWindowDb.bitPattern
                                && old.trailingEnergyDropDb.bitPattern == new.trailingEnergyDropDb.bitPattern
                                && old.trailingQuietMs == new.trailingQuietMs)
                    checked += 1
                }
            }
        }
        print("ring_exact_parity=\(checked)/\(checked)")
    }

    static func compare<Value: Equatable>(
        _ label: String, inputs: [[Float]], blockSize: Int,
        baseline: @escaping ([Float]) -> Value, current: @escaping ([Float]) -> Value
    ) {
        let expected = inputs.map(baseline)
        precondition(expected == inputs.map(current))
        for (arm, measure) in [("before", baseline), ("after", current), ("after", current), ("before", baseline)] {
            var results = [Value]()
            results.reserveCapacity(blockSize)
            let groups = (0..<31).map { _ -> Double in
                results.removeAll(keepingCapacity: true)
                let start = DispatchTime.now().uptimeNanoseconds
                for index in 0..<blockSize { results.append(measure(inputs[index % inputs.count])) }
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                precondition(results.enumerated().allSatisfy { expected[$0.offset % inputs.count] == $0.element })
                return Double(elapsed) / Double(1_000 * blockSize)
            }.sorted()
            print(String(format: "%@ %@ p50_us=%.3f p95_us=%.3f", label, arm, groups[15], groups[29]))
        }
    }
}
