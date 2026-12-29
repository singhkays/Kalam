import Foundation
import Testing
@testable import KalamTextEngine

@Suite("NaturalLanguagePolishBenchmarkTests")
struct NaturalLanguagePolishBenchmarkTests {
    @Test("Warmed production cleanup polish stays within p50 latency budget")
    func warmedProductionCleanupStaysUnderOneMsP50() {
        let config = TextCleanupConfiguration.defaults

        let engine = TextCleanupEngine.production()
        let corpus = [
            "We are looking for. A better approach on monday in tokyo and speak english.",
            "I need to. Update the spec before friday in seattle.",
            "Meet on Dec. 24 at 10:30 a.m. or call 415-555-0192.",
            "Send it to. Alice tomorrow and speak french.",
            "Plain prose sentence without any dates, links, phone numbers, or false pauses.",
            "book a flight to london in january and review the release notes",
        ]

        // Warm up NLTagger / NSDataDetector once.
        for _ in 0..<5 {
            for sample in corpus {
                _ = engine.clean(sample, configuration: config)
            }
        }

        var samplesMs: [Double] = []
        samplesMs.reserveCapacity(corpus.count * 25)
        for _ in 0..<25 {
            for sample in corpus {
                let start = ContinuousClock.now
                _ = engine.clean(sample, configuration: config)
                let elapsed = start.duration(to: .now).components
                samplesMs.append(Double(elapsed.seconds) * 1_000.0 + Double(elapsed.attoseconds) / 1e15)
            }
        }

        #if DEBUG
        // Debug (-Onone) builds include unoptimized Swift overhead and may run
        // alongside other suites under raw `swift test` on shared CI runners.
        // The §2.4 production target (< 1.0 ms p50) is enforced in Release builds
        // (`./scripts/test-engine.sh -c release --filter NaturalLanguagePolishBenchmarkTests`).
        let maxP50Ms = 2.5
        let buildMode = "Debug"
        #else
        let maxP50Ms = 1.0
        let buildMode = "Release"
        #endif

        samplesMs.sort()
        let p50 = samplesMs[samplesMs.count / 2]
        let p95 = samplesMs[Int(Double(samplesMs.count - 1) * 0.95)]
        print(String(format: "NLPolishBenchmark: p50=%.3fms p95=%.3fms (n=%d, %@, budget=<%.1fms)", p50, p95, samplesMs.count, buildMode, maxP50Ms))
        #expect(
            p50 < maxP50Ms,
            "Expected §2.4 warmed p50 < \(String(format: "%.1f", maxP50Ms)) ms (\(buildMode)), got \(String(format: "%.3f", p50)) ms"
        )
    }
}
