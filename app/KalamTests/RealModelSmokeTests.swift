import AppKit
import AVFoundation
import SwiftUI
import XCTest
@preconcurrency import FluidAudio
@testable import Kalam_test

/// Real-model Parakeet smoke tests (FluidAudio 0.15.5 adoption, Phase 1.6).
///
/// These tests load the actual CoreML model folders and transcribe a fixed
/// TTS-generated fixture (`fixtures/dictation_fixture.wav`, 9.3s @16kHz mono)
/// through the same `AsrModels`/`AsrManager` path Kalam's `ASRService` uses.
/// They prove: (1) the 0.15.5 `ModelHub` load path works offline against the
/// real artifacts, (2) transcription produces meaningful output, and (3) the
/// `ModelHub.offlineMode` invariant holds with real models on disk.
///
/// Setup: place model folders (`parakeet-tdt-0.6b-v2`, `parakeet-ultra`, `parakeet-tdt-ctc-110m`) in
/// `<repo>/Models/`, or point `KALAM_MODEL_LIBRARY` at a directory containing
/// them. Missing models skip the default smoke tests. Explicit switch replay
/// requires both V2 and Ultra. Run via
/// `./scripts/parakeet-smoke.sh`.
///
/// Report only counts and timings for the synthesized fixture.
final class RealModelSmokeTests: XCTestCase {

    private static let envModelLibrary = ProcessInfo.processInfo.environment["KALAM_MODEL_LIBRARY"]

    /// <repo>/app/KalamTests/RealModelSmokeTests.swift → <repo>
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // KalamTests
            .deletingLastPathComponent() // app
            .deletingLastPathComponent() // <repo>
    }

    private static var modelLibrary: URL {
        if let envModelLibrary, !envModelLibrary.isEmpty {
            return URL(fileURLWithPath: envModelLibrary, isDirectory: true)
        }
        return repoRoot.appendingPathComponent("Models", isDirectory: true)
    }

    private static func fixtureURL() -> URL? {
        let repo = repoRoot.appendingPathComponent("fixtures/dictation_fixture.wav")
        return FileManager.default.fileExists(atPath: repo.path) ? repo : nil
    }

    func testParakeetV2Smoke() async throws {
        try await runSmoke(for: .v2)
    }

    @MainActor
    func testV2BackupMatchesPrimaryTranscript() async throws {
        try await checkBackupTranscripts(for: [.v2])
    }

    @MainActor
    func testUltraBackupMatchesPrimaryTranscript() async throws {
        try await checkBackupTranscripts(for: [.ultra])
    }

    @MainActor
    func testAlternatingModelsKeepBackupOutputStable() async throws {
        guard ProcessInfo.processInfo.environment["KALAM_SWITCH_REPLAY"] == "1" else {
            throw XCTSkip("Set TEST_RUNNER_KALAM_SWITCH_REPLAY=1 to exercise repeated model changes.")
        }
        XCTAssertEqual(NSApp.activationPolicy(), .prohibited, "The replay host must not activate Kalam")
        XCTAssertFalse(NSApp.windows.contains { $0.contentViewController is NSHostingController<OnboardingDeckView> })
        do {
            try Self.requireModel(.ultra)
            try await checkBackupTranscripts(for: [.v2, .ultra, .v2, .ultra])
        } catch is XCTSkip {
            XCTFail("Switch replay requires both V2 and Ultra models and the local fixture")
        }
    }

    @MainActor
    private func checkBackupTranscripts(for versions: [ASRModelVersion]) async throws {
        var samples = try Self.fixtureSamples(for: XCTUnwrap(versions.first))
        defer { samples.secureZero() }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let frames = AVAudioFrameCount(samples.count)
        let speech = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        speech.frameLength = frames
        silence.frameLength = frames
        speech.floatChannelData![0].update(from: samples, count: samples.count)
        defer { speech.floatChannelData![0].update(repeating: 0, count: samples.count) }
        silence.floatChannelData![0].update(repeating: 0, count: samples.count)

        var config = ModelsConfiguration.defaults
        try config.setModelLibraryURL(Self.modelLibrary)
        var selection = config.asrSelection
        let suite = "BackupReplay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "internal.latency.speculativeAsrEnabled")
        let service = ASRService(integrityVerifier: ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults)))
        let runtime = DictationRuntime(
            asr: service, selectedASRModel: { selection }, overlay: .offlineReplay(), defaults: defaults
        )
        defer { runtime.terminate() }
        var baselines = [ASRModelVersion: String]()
        for version in versions {
            config.asrVersion = version
            selection = config.asrSelection
            try await service.initialize(using: config)
            guard case .ready(let model) = await service.recordingAvailability(for: selection) else {
                return XCTFail("Expected initialized recording model")
            }
            let loaded = await service.currentModelVersion
            XCTAssertEqual(loaded, version)
            let text = try await compareRoutes(runtime: runtime, model: model, speech: speech, silence: silence)
            if let previous = baselines[version] {
                XCTAssertTrue(text == previous, "Switching away and back changed the transcript")
            }
            baselines[version] = text
            let queued = await service.queuedInferenceCountForTesting
            XCTAssertEqual(queued, 0)
        }
    }

    @MainActor
    private final class QuietFrame {
        let buffer: AVAudioPCMBuffer

        init(format: AVAudioFormat) throws {
            buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
            buffer.frameLength = 160
            buffer.floatChannelData![0].update(repeating: 0, count: 160)
        }
    }

    @MainActor
    private func compareRoutes(
        runtime: DictationRuntime, model: ASRService.RecordingModel,
        speech: AVAudioPCMBuffer, silence: AVAudioPCMBuffer
    ) async throws -> String {
        let destination = PasteService.Destination(pid: -1, name: "Replay", isAlive: { false })
        let quiet = try QuietFrame(format: speech.format)
        var baseline: String?
        for failover in [false, true] {
            let backup = AudioRecorder()
            backup.beginCollectingForTesting()
            XCTAssertTrue(backup.process(buffer: failover ? speech : silence))
            let session = runtime.beginSyntheticRecordingForTesting(
                recordingModel: model, destination: destination, transportTag: "usb",
                watchSpeculative: true, backup: backup
            )
            runtime.feedSyntheticBufferForTesting(failover ? silence : speech)
            // Advance from the selected recorder's first poll. A wall-clock feeder
            // can publish before key-up analysis or miss the entire drain under load.
            if failover {
                backup.replayPostRollFrame.withLock { hook in
                    hook = { [weak backup] poll in
                        backup?.process(buffer: quiet.buffer)
                        // Four callbacks arrive 45 ms late, then catch up without
                        // moving the clock backwards from the fourth arrival at 85 ms.
                        let frame = poll + 1
                        return .milliseconds(frame <= 4 ? frame * 10 + 45 : max(85, frame * 10))
                    }
                }
            } else {
                runtime.replayPrimaryPostRollForTesting { [weak runtime] poll in
                    runtime?.feedSyntheticBufferForTesting(quiet.buffer)
                    return .milliseconds((poll + 1) * 10)
                }
            }
            let work = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
            await work.value
            if failover { XCTAssertEqual(runtime.lastInteractionStageMetrics?.postRollExit, .quietSettled) }
            let held = try XCTUnwrap(runtime.heldTranscriptForTesting)
            XCTAssertEqual(held.session, session)
            XCTAssertTrue(runtime.overlay.isShowingHeldTranscriptForTesting)
            XCTAssertNil(runtime.overlay.windowFrameForTesting)
            XCTAssertNil(runtime.earlyPCMForTesting)
            XCTAssertNil(runtime.overlayWatchdogForTesting)
            XCTAssertNil(runtime.heldDeliveryForTesting)
            XCTAssertTrue(held.text.localizedCaseInsensitiveContains("quick"))
            XCTAssertTrue(held.text.localizedCaseInsensitiveContains("meeting"))
            if let baseline {
                XCTAssertTrue(held.text == baseline, "Backup must reproduce the complete primary transcript")
            } else {
                baseline = held.text
            }
        }
        return try XCTUnwrap(baseline)
    }

    @MainActor
    func testReleasedEarlyDictationKeepsItsModelAfterSelectionChanges() async throws {
        _ = try Self.fixtureSamples(for: .v2)
        let fixture = try XCTUnwrap(Self.fixtureURL())
        let file = try AVAudioFile(forReading: fixture, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)
        ))
        try file.read(into: buffer)

        var config = ModelsConfiguration.defaults
        config.asrVersion = .v2
        try config.setModelLibraryURL(Self.modelLibrary.resolvingSymlinksInPath())
        let selection = config.asrSelection
        let nextLibrary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: nextLibrary) }
        var nextConfiguration = ModelsConfiguration.defaults
        nextConfiguration.asrVersion = .ultra
        try ModelLayoutFixture.write(
            ModelSetupSupport.requiredModelFiles(for: .ultra),
            to: nextLibrary.appendingPathComponent(ASRModelVersion.ultra.repositoryFolderName)
        )
        try nextConfiguration.setModelLibraryURL(nextLibrary)
        let suite = "RealModelSmokeTests.\(UUID().uuidString)"
        let verifierDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { verifierDefaults.removePersistentDomain(forName: suite) }
        let integrityVerifier = ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: verifierDefaults))
        let (entered, publishEntered) = AsyncStream.makeStream(of: Void.self)
        let (resumeLoad, publishResume) = AsyncStream.makeStream(of: Void.self)
        let service = ASRService(loadModel: { directory, _, version, managerConfig in
            if version == .ultra { return ParakeetASRBackend(manager: AsrManager(config: managerConfig)) }
            publishEntered.yield(())
            publishEntered.finish()
            for await _ in resumeLoad { break }
            let fluidVersion = try XCTUnwrap(version.fluidAudioVersion)
            let models = try await AsrModels.load(from: directory, version: fluidVersion)
            return ParakeetASRBackend(manager: AsrManager(config: managerConfig, models: models))
        }, warmUpHook: { _ in }, integrityVerifier: integrityVerifier)
        let initialization = Task {
            defer { publishEntered.finish() }
            try await service.initialize(using: config)
        }
        defer { publishResume.finish() }
        var loaderStarted = entered.makeAsyncIterator()
        _ = await loaderStarted.next()
        guard case .loading(let load) = await service.recordingAvailability(for: selection) else {
            return XCTFail("Expected an in-flight load")
        }

        var selected = selection
        let runtime = DictationRuntime(asr: service, selectedASRModel: { selected })
        let destination = PasteService.Destination(pid: -1, name: "Recorded Editor", isAlive: { false })
        let (session, work) = runtime.releaseRecordingForTesting(load: load, buffer: buffer, destination: destination)
        XCTAssertEqual(runtime.overlayMessageForTesting, "Preparing model…")
        let deadline = ContinuousClock.now + .seconds(3)
        while await load.waiterCountForTesting == 0 {
            guard .now < deadline else { return XCTFail("Released audio never reached the pending model") }
            await Task.yield()
        }

        selected = nextConfiguration.asrSelection
        try await service.initialize(using: nextConfiguration)
        publishResume.yield(())
        publishResume.finish()
        guard case .failure(let settingsError) = await initialization.result else {
            return XCTFail("The new selection should supersede setup for the former model")
        }
        XCTAssertTrue(settingsError is CancellationError)
        await work?.value
        let currentVersion = await service.currentModelVersion
        XCTAssertEqual(currentVersion, .ultra)

        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: session, outcome: .held))
        let held = try XCTUnwrap(runtime.heldTranscriptForTesting)
        XCTAssertEqual(held.session, session)
        XCTAssertEqual(held.destination?.pid, destination.pid)
        XCTAssertEqual(held.destination?.name, destination.name)
        let words = held.text.lowercased().split { !$0.isLetter }
        XCTAssertEqual(words.filter { $0 == "meeting" }.count, 1)
        XCTAssertNil(runtime.earlyPCMForTesting)
    }

    func testParakeetUltraRecoversAfterSilenceAndTranscribesAcrossPauses() async throws {
        let samples = try Self.fixtureSamples(for: .ultra)
        var config = ModelsConfiguration.defaults
        config.asrVersion = .ultra
        try config.setModelLibraryURL(Self.modelLibrary)
        let service = ASRService()

        try await service.initialize(using: config)
        let activeModel = await service.currentModelVersion
        XCTAssertEqual(activeModel, .ultra)
        XCTAssertTrue(ModelHub.offlineMode)

        let blank = try await service.transcribe(samples: [Float](repeating: 0, count: 240_000), using: config)
        XCTAssertTrue(blank.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        let short = try await service.transcribe(samples: samples, using: config)
        XCTAssertTrue(short.text.localizedCaseInsensitiveContains("quick"))
        XCTAssertTrue(short.text.localizedCaseInsensitiveContains("meeting"))
        XCTAssertFalse(short.timings.isEmpty)

        // Three clips separated by pauses exercise multiple 15-second model windows.
        let pause = [Float](repeating: 0, count: 48_000)
        let long = samples + pause + samples + pause + samples
        XCTAssertGreaterThan(long.count, 240_000)
        for alternate in [false, true] {
            config.ultraAlternateChunking = alternate
            try await service.initialize(using: config)
            let shortDecode = try await service.transcribe(samples: samples, using: config)
            XCTAssertTrue(shortDecode.text == short.text)

            let started = ContinuousClock.now
            let transcript = try await service.transcribe(samples: long, using: config)
            let elapsed = started.duration(to: .now)
            let words = transcript.text.lowercased().split { !$0.isLetter }
            for marker in ["fox", "meeting", "tomorrow"] {
                XCTAssertEqual(words.filter { $0 == marker }.count, 3, "Alternate chunking \(alternate): missing \(marker)")
            }
            XCTAssertFalse(transcript.timings.isEmpty)
            print("[Ultra smoke] alternateChunking=\(alternate) longDecode=\(elapsed) words=\(words.count)")
        }
    }

    func testParakeetTdtCtc110mSmoke() async throws {
        try await runSmoke(for: .tdtCtc110m)
    }

    // MARK: - Core

    private static func requireModel(_ version: ASRModelVersion) throws {
        let folder = version.directory(in: modelLibrary)
        guard FileManager.default.fileExists(atPath: folder.path) else {
            throw XCTSkip(
                "No model folder at \(folder.path). Place models in <repo>/Models or set KALAM_MODEL_LIBRARY."
            )
        }
        guard let fluidVersion = version.fluidAudioVersion,
              AsrModels.modelsExist(at: folder, version: fluidVersion) else {
            throw XCTSkip("Incomplete model folder at \(folder.path).")
        }
    }

    private static func fixtureSamples(for version: ASRModelVersion) throws -> [Float] {
        try requireModel(version)
        guard let fixture = Self.fixtureURL() else {
            throw XCTSkip("Missing fixture at fixtures/dictation_fixture.wav.")
        }

        let samples = try Self.decodeWav(fixture)
        XCTAssertEqual(samples.count, 148_154, "fixture should be 9.26s at 16kHz")
        return samples
    }

    private func runSmoke(for version: ASRModelVersion) async throws {
        let samples = try Self.fixtureSamples(for: version)
        let folder = version.directory(in: Self.modelLibrary)
        // Production invariant: FluidAudio must never attempt a network fetch /
        // delete-cache-and-redownload (Kalam has no network entitlement).
        XCTAssertTrue(ModelHub.offlineMode, "ModelHub.offlineMode must be true (no network entitlement)")

        let loadStart = Date()
        let fluidVersion = try XCTUnwrap(version.fluidAudioVersion)
        let models = try await AsrModels.load(from: folder, version: fluidVersion)
        let loadTime = Date().timeIntervalSince(loadStart)

        // Mirror ASRService.initialize's production config shape exactly.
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

        let transcribeStart = Date()
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(samples, decoderState: &decoderState)
        let transcribeTime = Date().timeIntervalSince(transcribeStart)

        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let wordCount = text.split(separator: " ").count
        let report = "[RealModelSmoke] \(version.rawValue): load=\(String(format: "%.1f", loadTime))s "
            + "transcribe=\(String(format: "%.1f", transcribeTime))s words=\(wordCount)"
        let metrics = XCTAttachment(string: report)
        metrics.name = "Offline model timing and word count"
        metrics.lifetime = .keepAlways
        add(metrics)

        XCTAssertFalse(text.isEmpty, "transcript must be non-empty")
        XCTAssertGreaterThanOrEqual(wordCount, 5, "transcript implausibly short")
        let lowered = text.lowercased()
        let keywords = ["quick", "brown", "lazy", "meeting"]
        XCTAssertTrue(
            keywords.contains { lowered.contains($0) },
            "transcript missing any expected keyword"
        )
    }

    // MARK: - WAV decode (16kHz mono PCM16, hand-rolled to avoid AVAsset async)

    private enum WavError: Error {
        case notRIFF
        case unsupportedFormat
    }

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
