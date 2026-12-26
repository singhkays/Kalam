import AVFoundation
import Foundation
import KalamTextEngine
import XCTest
@testable import Kalam_test

/// Opt-in real-ASR A/B benchmark for §2.4 (`TextCleanupEngine.production()` vs baseline).
///
/// Auto-skips unless `KALAM_NL_POLISH_BENCH=1`. Decodes:
/// - Tier A: local human & repo `.wav` fixtures (including Spanish negative control)
/// - Tier B: macOS `say`-synthesized targeted pause-period, proper-noun, date/time/phone,
///   and adversarial negative-control `.wav` clips
///
/// Writes a full side-by-side report to `/tmp/kalam-nl-polish-ab-report.txt`.
final class NaturalLanguagePolishRealModelBenchmarkTests: XCTestCase {
    private static let reportPath = "/tmp/kalam-nl-polish-ab-report.txt"
    private static let defaultFluidAudioFixtures = "/Users/k/Library/Developer/Xcode/DerivedData/Kalam-adlopkxbvetmumgmgrzqslldkdrs/SourcePackages/checkouts/FluidAudio/Tests/FluidAudioTests/ASR/Parakeet/SlidingWindow/Fixtures"

    private struct Clip {
        let tier: String
        let id: String
        let url: URL
        let note: String
    }

    private struct ArmRecord {
        let model: String
        let tier: String
        let id: String
        let note: String
        let raw: String
        let timingCount: Int
        let baseline: TextCleanupResult
        let polishTimed: TextCleanupResult
        let polishUntimed: TextCleanupResult
        let gateTimed: GateVerdict
        let gateUntimed: GateVerdict
    }

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // KalamTests
            .deletingLastPathComponent() // app
            .deletingLastPathComponent() // <repo>
    }

    private static var modelLibrary: URL {
        if let env = ProcessInfo.processInfo.environment["KALAM_MODEL_LIBRARY"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        return URL(fileURLWithPath: "/Users/k/Developer/Models", isDirectory: true)
    }

    func testRealASRPolishABBenchmark() async throws {
        guard ProcessInfo.processInfo.environment["KALAM_NL_POLISH_BENCH"] == "1" else {
            throw XCTSkip("Set KALAM_NL_POLISH_BENCH=1 to run the real-ASR §2.4 A/B benchmark.")
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kalam-nl-polish-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clips = try buildTierAClips() + buildTierBClips(in: tempDir) + buildTierCClips(in: tempDir)
        XCTAssertFalse(clips.isEmpty, "Expected at least one benchmark clip.")

        let decodedClips = try clips.map { clip in
            (clip: clip, samples: try loadMono16kSamples(from: clip.url))
        }

        var reportLines: [String] = []
        reportLines.append("# §2.4 Real-ASR A/B Benchmark Report")
        reportLines.append("Generated: \(ISO8601DateFormatter().string(from: Date()))")
        reportLines.append("Model library: \(Self.modelLibrary.path)")
        reportLines.append("Clips: \(clips.count)")
        reportLines.append("")

        let candidateVersions: [ASRModelVersion]
        if let rawFilter = ProcessInfo.processInfo.environment["KALAM_NL_POLISH_MODELS"], !rawFilter.isEmpty {
            let requested = Set(rawFilter.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
            candidateVersions = [ASRModelVersion.v2, .ultra, .cohere2Nano].filter {
                requested.contains($0.rawValue.lowercased())
            }
        } else {
            candidateVersions = [.v2, .ultra, .cohere2Nano]
        }
        var testedModels = 0

        for version in candidateVersions {
            let folder = Self.modelLibrary.appendingPathComponent(version.repositoryFolderName, isDirectory: true)
            guard FileManager.default.fileExists(atPath: folder.path) else {
                reportLines.append("## \(version.rawValue): SKIPPED (folder missing at \(folder.path))")
                reportLines.append("")
                continue
            }

            let suite = "NaturalLanguagePolishRealModelBench.\(UUID().uuidString)"
            let verifierDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { verifierDefaults.removePersistentDomain(forName: suite) }

            var config = ModelsConfiguration.defaults
            config.asrVersion = version
            try config.setModelLibraryURL(Self.modelLibrary.resolvingSymlinksInPath())

            let service = ASRService(
                integrityVerifier: ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: verifierDefaults))
            )

            let loadStart = ContinuousClock.now
            do {
                try await service.initialize(using: config)
            } catch {
                reportLines.append("## \(version.rawValue): SKIPPED (initialize failed: \(error.localizedDescription))")
                reportLines.append("")
                continue
            }
            let loadSec = loadStart.duration(to: .now).millisecondsDouble / 1_000.0
            testedModels += 1

            let baselineEngine = TextCleanupEngine()
            let productionEngine = TextCleanupEngine.production()
            var records: [ArmRecord] = []

            for (clip, samples) in decodedClips {
                let transcript = try await service.transcribe(samples: samples, using: config)
                let raw = transcript.text
                let timings = transcript.timings

                let baseline = baselineEngine.clean(raw, configuration: .defaults, timings: timings)
                let polishTimed = productionEngine.clean(raw, configuration: .defaults, timings: timings)
                let polishUntimed = productionEngine.clean(raw, configuration: .defaults, timings: [])

                let gateTimed: GateVerdict = polishTimed.stats.backtrackEdits > 0
                    ? .accept
                    : ValidationGate.verdict(raw: raw, cleaned: polishTimed.text)
                let gateUntimed: GateVerdict = polishUntimed.stats.backtrackEdits > 0
                    ? .accept
                    : ValidationGate.verdict(raw: raw, cleaned: polishUntimed.text)

                records.append(ArmRecord(
                    model: version.rawValue,
                    tier: clip.tier,
                    id: clip.id,
                    note: clip.note,
                    raw: raw,
                    timingCount: timings.count,
                    baseline: baseline,
                    polishTimed: polishTimed,
                    polishUntimed: polishUntimed,
                    gateTimed: gateTimed,
                    gateUntimed: gateUntimed
                ))
            }

            appendModelSection(version: version, loadSec: loadSec, records: records, to: &reportLines)
        }

        let report = reportLines.joined(separator: "\n") + "\n"
        try report.write(toFile: Self.reportPath, atomically: true, encoding: .utf8)
        print(report)
        XCTAssertGreaterThan(testedModels, 0, "Expected at least one installed ASR model to run.")
    }

    // MARK: - Corpus construction

    private func buildTierAClips() -> [Clip] {
        var clips: [Clip] = []
        let fm = FileManager.default

        let repoFixture = Self.repoRoot.appendingPathComponent("fixtures/dictation_fixture.wav")
        if fm.fileExists(atPath: repoFixture.path) {
            clips.append(Clip(tier: "A", id: "dictation_fixture", url: repoFixture, note: "repo TTS fixture"))
        }

        let fluidRootPath = ProcessInfo.processInfo.environment["KALAM_FLUIDAUDIO_FIXTURES"]
            ?? Self.defaultFluidAudioFixtures
        let fluidRoot = URL(fileURLWithPath: fluidRootPath, isDirectory: true)
        let relativeFixtures: [(String, String, String)] = [
            ("01-validation-request-21.4s.wav", "01-validation-request", "human long-form"),
            ("02-release-readiness-19.8s.wav", "02-release-readiness", "human long-form"),
            ("03-diff-explanation-16.9s.wav", "03-diff-explanation", "human long-form"),
            ("dral-es-002-3.34-3s-16k-mono.wav", "dral-es-002", "Spanish negative control"),
            ("Vocabulary/quilter.wav", "vocab-quilter", "human vocab"),
            ("Vocabulary/quilter-possessive.wav", "vocab-quilter-possessive", "human vocab"),
            ("Vocabulary/solanki.wav", "vocab-solanki", "human vocab"),
            ("Vocabulary/sort-of-shell.wav", "vocab-sort-of-shell", "human vocab"),
        ]
        for (rel, id, note) in relativeFixtures {
            let url = fluidRoot.appendingPathComponent(rel)
            if fm.fileExists(atPath: url.path) {
                clips.append(Clip(tier: "A", id: id, url: url, note: note))
            }
        }
        return clips
    }

    private func buildTierBClips(in dir: URL) throws -> [Clip] {
        let specs: [(id: String, text: String, note: String)] = [
            ("pause-for-280", "We are looking for [[slnc 280]] a better approach.", "dangling prep 280ms"),
            ("pause-for-450", "We are looking for [[slnc 450]] a better approach.", "dangling prep 450ms"),
            ("pause-to-inf-280", "I need to [[slnc 280]] update the spec before Friday.", "infinitive to 280ms"),
            ("pause-to-inf-450", "I need to [[slnc 450]] update the spec before Friday.", "infinitive to 450ms"),
            ("pause-to-name-280", "Send it to [[slnc 280]] Alice tomorrow morning.", "dangling to + name 280ms"),
            ("pause-with-280", "We were working with [[slnc 280]] a great team in Seattle.", "dangling with 280ms"),
            ("pause-and-280", "We shipped the fix and [[slnc 280]] the tests passed.", "dangling and 280ms"),
            ("pause-because-280", "It failed because [[slnc 280]] the cache expired.", "dangling because 280ms"),
            ("proper-nouns", "Let's meet Monday in Tokyo and speak English, then fly to Paris in January.", "proper nouns"),
            ("date-time-phone", "Meet on December 24 at 10:30 AM or call 415 555 0192.", "date/time/phone"),
            ("abbreviated-time", "The standup is at 9:15 a.m. on Tuesday in London.", "abbrev time + day + city"),
            ("neg-phrasal", "Log in. Then restart the app. Turn it on. It should boot now.", "negative: phrasal verbs"),
            ("neg-wh-ellipsis", "What are you looking for? That sounds great. Yes I can. Let's do it.", "negative: wh + ellipsis"),
            ("neg-ambiguous", "I may go in March to eat a turkey sandwich on fine china plates while I polish the brass.", "negative: ambiguous words"),
            ("neg-personal-name", "Call Sam tomorrow and check with Alice about the Swift code.", "negative: personal names"),
        ]

        var clips: [Clip] = []
        for spec in specs {
            let wavURL = dir.appendingPathComponent("\(spec.id).wav")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            proc.arguments = ["-o", wavURL.path, "--data-format=LEI16@16000", spec.text]
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0, "say failed for \(spec.id)")
            clips.append(Clip(tier: "B", id: spec.id, url: wavURL, note: spec.note))
        }
        return clips
    }

    private func buildTierCClips(in dir: URL) throws -> [Clip] {
        let specs: [(id: String, text: String, note: String)] = [
            ("pause-for-700", "We are looking for [[slnc 700]] a better approach.", "dangling prep 700ms"),
            ("pause-for-1000", "We are looking for [[slnc 1000]] a better approach.", "dangling prep 1000ms"),
            ("pause-for-1400", "We are looking for [[slnc 1400]] a better approach.", "dangling prep 1400ms"),
            ("pause-to-inf-1000", "I need to [[slnc 1000]] update the spec before Friday.", "infinitive to 1000ms"),
            ("pause-with-1000", "We were working with [[slnc 1000]] a great team in Seattle.", "dangling with 1000ms"),
            ("pause-and-1000", "We shipped the fix and [[slnc 1000]] the tests passed.", "dangling and 1000ms"),
            ("pause-because-1000", "It failed because [[slnc 1000]] the cache expired.", "dangling because 1000ms"),
            ("pause-because-1400", "It failed because [[slnc 1400]] the cache expired.", "dangling because 1400ms"),
        ]

        var clips: [Clip] = []
        for spec in specs {
            let wavURL = dir.appendingPathComponent("\(spec.id).wav")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            proc.arguments = ["-o", wavURL.path, "--data-format=LEI16@16000", spec.text]
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0, "say failed for \(spec.id)")
            clips.append(Clip(tier: "C", id: spec.id, url: wavURL, note: spec.note))
        }
        return clips
    }

    // MARK: - Reporting

    private func appendModelSection(
        version: ASRModelVersion,
        loadSec: Double,
        records: [ArmRecord],
        to lines: inout [String]
    ) {
        let changedTimed = records.filter { $0.polishTimed.text != $0.baseline.text }
        let changedUntimed = records.filter { $0.polishUntimed.text != $0.baseline.text }
        let suppressedByTiming = records.filter { $0.polishUntimed.text != $0.polishTimed.text }
        let totalBoundaryTimed = records.reduce(0) { $0 + $1.polishTimed.stats.sentenceBoundaryEdits }
        let totalBoundaryUntimed = records.reduce(0) { $0 + $1.polishUntimed.stats.sentenceBoundaryEdits }
        let totalProperTimed = records.reduce(0) { $0 + $1.polishTimed.stats.properNounEdits }
        let gateRejectTimed = records.filter {
            if case .reject = $0.gateTimed { return true }
            return false
        }.count

        let baseMs = records.map(\.baseline.stats.durationMs).sorted()
        let prodMs = records.map(\.polishTimed.stats.durationMs).sorted()
        let baseP50 = baseMs.isEmpty ? 0 : baseMs[baseMs.count / 2]
        let prodP50 = prodMs.isEmpty ? 0 : prodMs[prodMs.count / 2]

        lines.append("## Model: \(version.rawValue) (load=\(String(format: "%.2f", loadSec))s, clips=\(records.count))")
        lines.append("- Changed vs baseline (timed):   \(changedTimed.count)/\(records.count) (boundaryEdits=\(totalBoundaryTimed), properNounEdits=\(totalProperTimed), gateRejects=\(gateRejectTimed))")
        lines.append("- Changed vs baseline (untimed): \(changedUntimed.count)/\(records.count) (boundaryEdits=\(totalBoundaryUntimed))")
        lines.append("- Suppressed by 0.35s timing:    \(suppressedByTiming.count)/\(records.count)")
        lines.append(String(format: "- Cleanup p50 latency: baseline=%.3fms vs §2.4=%.3fms (delta=%+.3fms)", baseP50, prodP50, prodP50 - baseP50))
        lines.append("")

        for r in records {
            let status: String
            if r.polishTimed.text != r.baseline.text {
                status = "CHANGED(timed)"
            } else if r.polishUntimed.text != r.baseline.text {
                status = "SUPPRESSED_BY_TIMING"
            } else {
                status = "UNCHANGED"
            }
            lines.append("### [\(r.tier)] \(r.id) (\(r.note)) — \(status) [timings=\(r.timingCount), b=\(r.polishTimed.stats.sentenceBoundaryEdits)/\(r.polishUntimed.stats.sentenceBoundaryEdits), pn=\(r.polishTimed.stats.properNounEdits), punc=\(r.baseline.stats.punctuationEdits)->\(r.polishTimed.stats.punctuationEdits)]")
            lines.append("  RAW:       \(r.raw)")
            if r.baseline.text != r.raw {
                lines.append("  ARM_A:     \(r.baseline.text)")
            }
            if r.polishTimed.text != r.baseline.text {
                lines.append("  ARM_B:     \(r.polishTimed.text)")
            }
            if r.polishUntimed.text != r.polishTimed.text {
                lines.append("  B_UNTIMED: \(r.polishUntimed.text)")
            }
        }
        lines.append("")
    }

    // MARK: - Audio loading

    private func loadMono16kSamples(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(file.length)
        ) else {
            XCTFail("Unable to allocate PCM buffer for fixture: \(url.path)")
            return []
        }
        try file.read(into: buffer)

        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        let sourceRate = buffer.format.sampleRate
        let mono: [Float]
        if let floatChannels = buffer.floatChannelData {
            if channelCount == 1 {
                mono = Array(UnsafeBufferPointer(start: floatChannels[0], count: frameCount))
            } else {
                mono = (0..<frameCount).map { i in
                    (0..<channelCount).reduce(Float(0)) { $0 + floatChannels[$1][i] } / Float(channelCount)
                }
            }
        } else if let int16Channels = buffer.int16ChannelData {
            if channelCount == 1 {
                mono = (0..<frameCount).map { Float(int16Channels[0][$0]) / 32768.0 }
            } else {
                mono = (0..<frameCount).map { i in
                    let sum = (0..<channelCount).reduce(Float(0)) { $0 + Float(int16Channels[$1][i]) / 32768.0 }
                    return sum / Float(channelCount)
                }
            }
        } else {
            XCTFail("Unsupported PCM format for \(url.path)")
            return []
        }

        guard !mono.isEmpty, sourceRate > 0, abs(sourceRate - 16_000) > 1 else {
            return mono
        }
        let ratio = sourceRate / 16_000
        let targetCount = max(1, Int((Double(mono.count) / ratio).rounded()))
        return (0..<targetCount).map { index in
            let pos = Double(index) * ratio
            let lo = min(Int(pos), mono.count - 1)
            let hi = min(lo + 1, mono.count - 1)
            let frac = Float(pos - Double(lo))
            return lo == hi ? mono[lo] : mono[lo] + (mono[hi] - mono[lo]) * frac
        }
    }
}
