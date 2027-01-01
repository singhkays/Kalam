import Foundation
import XCTest
@preconcurrency import FluidAudio
import KalamTextEngine
@testable import Kalam_test

/// Automated real-Parakeet audio A/B replay test for §2.2 (sound-alike &
/// split-compound dictionary matching).
///
/// Render the test prompts locally to private WAVs only when a model is available.
/// Compare both matchers on the same decode. Only aggregate counts leave the test.
final class SoundAlikeRealModelReplayTests: XCTestCase {
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // KalamTests
            .deletingLastPathComponent() // app
            .deletingLastPathComponent() // <repo>
    }

    private static var modelLibrary: URL {
        if let override = ProcessInfo.processInfo.environment["KALAM_MODEL_LIBRARY"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let localModels = repoRoot.appendingPathComponent("Models", isDirectory: true)
        if FileManager.default.fileExists(atPath: localModels.path) {
            return localModels
        }
        // Fallback when running inside a git worktree at `<repo>/.worktrees/<name>`.
        let parentModels = repoRoot
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Models", isDirectory: true)
        return FileManager.default.fileExists(atPath: parentModels.path) ? parentModels : localModels
    }

    private struct Clip {
        let prompt: String
        let expectedTerms: [String] // empty = control sentence (must not be rewritten by §2.2)
        var isControl: Bool { expectedTerms.isEmpty }
    }

    private static let clips: [Clip] = [
        // 12 target utterances
        Clip(prompt: "Please ask Stacy and Jeff to call me back.", expectedTerms: ["Stacey", "Geoff"]),
        Clip(prompt: "I have a meeting with Zofie this morning.", expectedTerms: ["Žofie"]),
        Clip(prompt: "Meghan and Catherine are coming over.", expectedTerms: ["Meghan", "Katherine"]),
        Clip(prompt: "Open Callum for dictation.", expectedTerms: ["Kalam"]),
        Clip(prompt: "Stephen and Jon will join the call.", expectedTerms: ["Steven", "John"]),
        Clip(prompt: "Send the invitation to Lucas and Soren.", expectedTerms: ["Łukasz", "Søren"]),
        Clip(prompt: "Open the hive mind project.", expectedTerms: ["HiveMind"]),
        Clip(prompt: "Run kube control to list the pods.", expectedTerms: ["kubectl"]),
        Clip(prompt: "The model was trained in pie torch.", expectedTerms: ["PyTorch"]),
        Clip(prompt: "Deploy to Vercel and open X code.", expectedTerms: ["Vercel", "Xcode"]),
        Clip(prompt: "Our fast API service uses graph Q L.", expectedTerms: ["GraphQL", "FastAPI"]),
        Clip(prompt: "Use tail wind and ray cast.", expectedTerms: ["Tailwind", "Raycast"]),
        // 6 control utterances (must have 0 false rewrites between Arm A and Arm B)
        Clip(prompt: "The meeting moved from June to July.", expectedTerms: []),
        Clip(prompt: "We work from Monday to Friday.", expectedTerms: []),
        Clip(prompt: "The train goes from London to Paris.", expectedTerms: []),
        Clip(prompt: "Joan is talking to Jean.", expectedTerms: []),
        Clip(prompt: "Beth and Mark are on the call.", expectedTerms: []),
        Clip(prompt: "Please put the blue folder on the desk.", expectedTerms: []),
    ]

    private static func identity(_ term: String) -> DictionaryEntry {
        DictionaryEntry(trigger: term, replacement: term, caseInsensitive: true, preserveCase: true)
    }

    private static let dictionaryEntries: [DictionaryEntry] = [
        // Intended vocabulary targets (identity Smart rules — realistic customer UX)
        identity("Stacey"), identity("Geoff"), identity("Žofie"),
        identity("Meghan"), identity("Katherine"), identity("Kalam"),
        identity("Steven"), identity("John"), identity("Łukasz"), identity("Søren"),
        identity("HiveMind"), identity("kubectl"), identity("PyTorch"),
        identity("Vercel"), identity("Xcode"), identity("GraphQL"),
        identity("FastAPI"), identity("Tailwind"), identity("Raycast"),
        // Crowded trap entries that must NOT fire on control utterances
        identity("Julie"), identity("Jane"), identity("Mandy"), identity("Freddy"),
        identity("Landon"), identity("Parris"), identity("Chyna"),
        identity("Pete"), identity("Park"),
    ]

    func testParakeetV2SoundAlikeABReplay() async throws {
        try await runReplay(for: .v2)
    }

    func testParakeetUltraSoundAlikeABReplay() async throws {
        try await runReplay(for: .ultra)
    }

    private func runReplay(for version: ASRModelVersion) async throws {
        let modelDir = version.directory(in: Self.modelLibrary)
        guard FileManager.default.fileExists(atPath: modelDir.path),
              let fluidVersion = version.fluidAudioVersion,
              AsrModels.modelsExist(at: modelDir, version: fluidVersion) else {
            throw XCTSkip("Model not installed at \(modelDir.path).")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertTrue(ModelHub.offlineMode, "ModelHub.offlineMode must be true (zero-network invariant)")

        let fullEngine = ReplacementCompiler.compile(entries: Self.dictionaryEntries)
        let exactOnlyEngine = CompiledReplacementEngine(rules: fullEngine.rules, soundAlikeIndex: .empty)

        var cleanupConfig = TextCleanupConfiguration.defaults
        cleanupConfig.hexCleanupEnabled = false
        let armA = TranscriptPostProcessor(cleanupConfig: cleanupConfig, dictionaryEngine: exactOnlyEngine)
        let armB = TranscriptPostProcessor(cleanupConfig: cleanupConfig, dictionaryEngine: fullEngine)

        let models = try await AsrModels.load(from: modelDir, version: fluidVersion)

        var asrConfig = ASRConfig.default
        asrConfig = ASRConfig(
            sampleRate: asrConfig.sampleRate,
            tdtConfig: asrConfig.tdtConfig,
            encoderHiddenSize: asrConfig.encoderHiddenSize,
            parallelChunkConcurrency: 4,
            streamingEnabled: asrConfig.streamingEnabled,
            streamingThreshold: asrConfig.streamingThreshold
        )
        let manager = AsrManager(config: asrConfig, models: models)
        let decoderLayers = await manager.decoderLayerCount

        var totalTargetTerms = 0
        var armAHits = 0
        var armBHits = 0
        var controlFalseRewrites = 0
        var targetDiffs = 0
        for (index, clip) in Self.clips.enumerated() {
            let url = folder.appendingPathComponent("\(index).wav")
            let speech = Process()
            speech.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            speech.arguments = ["-v", "Samantha", "-o", url.path, "--data-format=LEI16@16000", clip.prompt]
            try speech.run()
            speech.waitUntilExit()
            guard speech.terminationStatus == 0 else { return XCTFail("Could not render dictionary fixture") }
            var samples = try Self.decodeWav(url)
            defer { samples.secureZero() }
            var state = TdtDecoderState.make(decoderLayers: decoderLayers)
            let result = try await manager.transcribe(samples, decoderState: &state)
            let rawText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)

            let outA = armA.process(rawText).text
            let outB = armB.process(rawText).text

            if clip.isControl {
                if outB != outA { controlFalseRewrites += 1 }
            } else {
                for term in clip.expectedTerms {
                    totalTargetTerms += 1
                    if Self.containsExactTerm(term, in: outA) { armAHits += 1 }
                    if Self.containsExactTerm(term, in: outB) { armBHits += 1 }
                }
                if outB != outA { targetDiffs += 1 }
            }
        }

        print("Dictionary \(version.rawValue) targets=\(totalTargetTerms) exact=\(armAHits) smart=\(armBHits) changed=\(targetDiffs) falseRewrites=\(controlFalseRewrites)")
        XCTAssertEqual(controlFalseRewrites, 0, "Control false rewrites detected on \(version.rawValue).")
        XCTAssertGreaterThan(armBHits, armAHits, "Expected §2.2 Arm B to beat exact-only Arm A on \(version.rawValue).")
    }

    private static func containsExactTerm(_ term: String, in text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: term)
        let pattern = "(?<!\\p{L})" + escaped + "(?!\\p{L})"
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else {
            return text.contains(term)
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return re.firstMatch(in: text, range: range) != nil
    }

    // Hand-rolled 16 kHz mono PCM16 WAV decoder (matches RealModelSmokeTests).
    private enum WavError: Error { case notRIFF, unsupportedFormat }

    private static func decodeWav(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        guard data.count > 44, Array(data[0..<4]) == Array("RIFF".utf8) else {
            throw WavError.notRIFF
        }
        var offset = 12
        var sampleRate = 0
        var channels = 0
        var bits = 0
        var audio: Data?
        while offset + 8 <= data.count {
            let chunkID = String(bytes: data[offset..<(offset + 4)], encoding: .ascii) ?? ""
            let chunkSize = Int(data[offset + 4])
                | (Int(data[offset + 5]) << 8)
                | (Int(data[offset + 6]) << 16)
                | (Int(data[offset + 7]) << 24)
            switch chunkID {
            case "fmt ":
                channels = Int(data[offset + 10]) | (Int(data[offset + 11]) << 8)
                sampleRate = Int(data[offset + 12])
                    | (Int(data[offset + 13]) << 8)
                    | (Int(data[offset + 14]) << 16)
                    | (Int(data[offset + 15]) << 24)
                bits = Int(data[offset + 22]) | (Int(data[offset + 23]) << 8)
            case "data":
                audio = data.subdata(in: (offset + 8)..<(offset + 8 + chunkSize))
            default:
                break
            }
            offset += 8 + chunkSize + (chunkSize % 2)
        }
        guard let audio, sampleRate == 16_000, bits == 16, channels == 1 else {
            throw WavError.unsupportedFormat
        }
        var samples = [Float](repeating: 0, count: audio.count / 2)
        audio.withUnsafeBytes { raw in
            let ints = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count {
                samples[i] = Float(ints[i]) / 32768.0
            }
        }
        return samples
    }
}
