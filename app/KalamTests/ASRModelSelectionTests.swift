import AppKit
import AVFoundation
import Foundation
@preconcurrency import FluidAudio
import XCTest
@testable import Kalam_test

@MainActor
final class ASRModelSelectionTests: XCTestCase {
    func testAlreadyCancelledTranscriptionDoesNotReplaceReadyModel() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let ready = try makeConfiguration(.v2, in: library)
        let service = ASRService(loadModel: { _, _, _, config in
            AsrManager(config: config)
        }, warmUpHook: { _ in })
        try await service.initialize(using: ready)

        let decode = Task {
            // Set the flag before entering ASRService, independent of executor timing.
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.transcribe(samples: [0], using: .defaults)
        }
        guard case .failure(let error) = await decode.result else {
            return XCTFail("Expected the already-cancelled decode to fail")
        }
        XCTAssertTrue(error is CancellationError)
        let modelVersion = await service.currentModelVersion
        let status = await service.status
        XCTAssertEqual(modelVersion, .v2)
        XCTAssertTrue(status.isReady)
        XCTAssertFalse(status.isSetupIssue)
    }

    func testSelectedModelCanRecordWhileItsExistingLoadIsSuspended() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfiguration(.v2, in: library)
        let other = try makeConfiguration(.ultra, in: library)
        let loader = ControlledModelLoader()
        let service = ASRService(loadModel: loader.load, warmUpHook: { _ in })
        let initialization = Task { try await service.initialize(using: config) }
        try await loader.waitForStart(.v2)

        let availability = await service.recordingAvailability(for: config.asrSelection)
        if case .loading = availability {} else {
            XCTFail("The selected model should admit recording during its existing load")
        }
        let otherAvailability = await service.recordingAvailability(for: other.asrSelection)
        XCTAssertEqual(otherAvailability, .blocked)

        await loader.finish(.v2, fails: false)
        try await initialization.value
        let readyAvailability = await service.recordingAvailability(for: config.asrSelection)
        XCTAssertEqual(readyAvailability, .ready)
    }

    func testRerecordingDiscardsTheOlderClipAndWaitsForTheSameLoad() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfiguration(.v2, in: library)
        let loader = ControlledModelLoader()
        let service = ASRService(loadModel: loader.load, warmUpHook: { _ in })
        let initialization = Task { try await service.initialize(using: config) }
        try await loader.waitForStart(.v2)
        guard case .loading(let load) = await service.recordingAvailability(for: config.asrSelection) else {
            await loader.finish(.v2, fails: true)
            return XCTFail("Expected an in-flight load")
        }

        let delegate = AppDelegate(asr: service, selectedASRModel: { config.asrSelection })
        let (oldSession, oldWork) = delegate.releaseEarlyRecordingForTesting(load: load, buffer: try makeAudioBuffer())
        XCTAssertEqual(delegate.overlayMessageForTesting, "Preparing model…")
        await waitForRecordingWaiter(on: service)
        XCTAssertEqual(delegate.dictationStateForTesting, .finalizing(session: oldSession))
        let firstPCM = try XCTUnwrap(delegate.earlyPCMForTesting)
        XCTAssertEqual(firstPCM.count, 16_000)

        let (session, work) = delegate.releaseEarlyRecordingForTesting(load: load, buffer: try makeAudioBuffer())
        XCTAssertNotEqual(session, oldSession)
        XCTAssertEqual(firstPCM.count, 0)
        await oldWork?.value
        await waitForRecordingWaiter(on: service)
        let secondPCM = try XCTUnwrap(delegate.earlyPCMForTesting)
        XCTAssertEqual(secondPCM.count, 16_000)
        XCTAssertEqual(delegate.dictationStateForTesting, .finalizing(session: session))

        await loader.finish(.v2, fails: true)
        _ = await initialization.result
        await work?.value
        XCTAssertEqual(delegate.dictationStateForTesting, .cancelled(session: session, reason: .abandoned))
        XCTAssertEqual(delegate.overlayMessageForTesting, "Model initialization failed")
        XCTAssertEqual(secondPCM.count, 0)
        XCTAssertNil(delegate.earlyPCMForTesting)
        XCTAssertNil(delegate.heldTranscriptForTesting)
        let starts = await loader.startCount
        XCTAssertEqual(starts, 1)
    }

    func testEscapeReleasesPendingAudioBeforeTheLoadFinishes() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfiguration(.v2, in: library)
        let loader = ControlledModelLoader()
        let service = ASRService(loadModel: loader.load, warmUpHook: { _ in })
        let initialization = Task { try await service.initialize(using: config) }
        try await loader.waitForStart(.v2)
        guard case .loading(let load) = await service.recordingAvailability(for: config.asrSelection) else {
            await loader.finish(.v2, fails: true)
            return XCTFail("Expected an in-flight load")
        }

        let delegate = AppDelegate(asr: service, selectedASRModel: { config.asrSelection })
        let (session, work) = delegate.releaseEarlyRecordingForTesting(load: load, buffer: try makeAudioBuffer())
        await waitForRecordingWaiter(on: service)
        let pendingPCM = try XCTUnwrap(delegate.earlyPCMForTesting)
        XCTAssertEqual(pendingPCM.count, 16_000)
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 53
        ))
        let suite = "KalamEarlyEscape-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: GeneralSettingsKeys.escapeCancelsRecording)
        delegate.handleEscapeEvent(event, defaults: defaults)
        XCTAssertEqual(pendingPCM.count, 0, "Escape must wipe PCM synchronously")
        XCTAssertNil(delegate.earlyPCMForTesting)
        XCTAssertEqual(delegate.dictationStateForTesting, .cancelled(session: session, reason: .userEsc))

        // Teardown must finish with the loader deliberately still suspended.
        await waitForRecordingWaiter(on: service, count: 0)
        let availability = await service.recordingAvailability(for: config.asrSelection)
        XCTAssertEqual(availability, .loading(load))
        await loader.finish(.v2, fails: false)
        try await initialization.value
        await work?.value
        XCTAssertNil(delegate.heldTranscriptForTesting)
    }

    func testRecordingWaitTimesOutWithoutStartingAnotherLoad() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfiguration(.v2, in: library)
        let loader = ControlledModelLoader()
        let service = ASRService(loadModel: loader.load, warmUpHook: { _ in })
        let initialization = Task { try await service.initialize(using: config) }
        try await loader.waitForStart(.v2)
        guard case .loading(let load) = await service.recordingAvailability(for: config.asrSelection) else {
            await loader.finish(.v2, fails: true)
            return XCTFail("Expected an in-flight load")
        }

        let result = await service.waitForRecordingLoad(load, timeout: .milliseconds(10))
        XCTAssertEqual(result, .timedOut)
        let count = await service.recordingWaiterCountForTesting
        XCTAssertEqual(count, 0)
        let availability = await service.recordingAvailability(for: config.asrSelection)
        XCTAssertEqual(availability, .loading(load))

        await loader.finish(.v2, fails: false)
        try await initialization.value
        let starts = await loader.startCount
        XCTAssertEqual(starts, 1)
    }

    private func makeAudioBuffer() throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
        ))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<Int(buffer.frameLength) {
            channel[index] = 0.2 * sin(Float(index) * 0.08)
        }
        return buffer
    }

    private func waitForRecordingWaiter(on service: ASRService, count: Int = 1) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while await service.recordingWaiterCountForTesting != count {
            guard .now < deadline else {
                return XCTFail("Expected \(count) active recording waiters")
            }
            await Task.yield()
        }
    }

    func testOlderSuccessCannotReplaceNewerSelection() async throws {
        try await verifySupersededLoad(fails: false)
    }

    func testOlderFailureCannotClearNewerSelection() async throws {
        try await verifySupersededLoad(fails: true)
    }

    func testMissingUltraReturnsSetupErrorWithoutLoading() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }

        var config = ModelsConfiguration.defaults
        config.asrVersion = .ultra
        try config.setModelLibraryURL(library)
        let service = ASRService { _, _, _, _ in
            XCTFail("An absent Ultra model must never reach the loader")
            throw Kalam_test.ASRError.notInitialized
        }

        do {
            try await service.initialize(using: config)
            XCTFail("Expected a missing Ultra model error")
        } catch Kalam_test.ASRError.modelFolderMissing(let version, let path) {
            XCTAssertEqual(version, .ultra)
            XCTAssertEqual(path, version.directory(in: library).path)
        }

        let status = await service.status
        XCTAssertFalse(status.isReady)
        XCTAssertTrue(status.isSetupIssue)
        XCTAssertTrue(ModelHub.offlineMode)
    }

    func testIncompleteUltraReturnsSetupErrorAndPreservesDownloadedFiles() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }

        let folder = ASRModelVersion.ultra.directory(in: library)
        let vocab = ModelNames.ASR.vocabularyFile
        try ModelLayoutFixture.write([vocab], to: folder)
        let vocabURL = folder.appendingPathComponent(vocab)
        let original = try Data(contentsOf: vocabURL)

        var config = ModelsConfiguration.defaults
        config.asrVersion = .ultra
        try config.setModelLibraryURL(library)
        let service = ASRService { _, _, _, _ in
            XCTFail("An incomplete Ultra model must never reach the loader")
            throw Kalam_test.ASRError.notInitialized
        }

        do {
            try await service.initialize(using: config)
            XCTFail("Expected an invalid Ultra model error")
        } catch Kalam_test.ASRError.invalidModelFiles(let version, let path) {
            XCTAssertEqual(version, .ultra)
            XCTAssertTrue(path.hasPrefix(folder.path))
            XCTAssertTrue(path.contains("missing: Encoder.mlmodelc"))
        }

        let status = await service.status
        XCTAssertFalse(status.isReady)
        XCTAssertTrue(status.isSetupIssue)
        XCTAssertTrue(ModelHub.offlineMode)
        XCTAssertEqual(try Data(contentsOf: vocabURL), original)
    }

    func testAlternateChunkingReplacesOnlyUltraManagers() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        var ultra = try makeConfiguration(.ultra, in: library)
        var v2 = try makeConfiguration(.v2, in: library)
        let probe = ASRConfigurationProbe()
        let service = ASRService { _, _, version, config in
            await probe.record(version: version, config: config)
            return AsrManager(config: config)
        }

        try await service.initialize(using: ultra)
        ultra.ultraAlternateChunking = true
        try await service.initialize(using: ultra)
        try await service.initialize(using: ultra)
        ultra.ultraAlternateChunking = false
        try await service.initialize(using: ultra)

        try await service.initialize(using: v2)
        v2.ultraAlternateChunking = true
        try await service.initialize(using: v2)
        var ctc = try makeConfiguration(.tdtCtc110m, in: library)
        ctc.ultraAlternateChunking = true
        try await service.initialize(using: ctc)

        let entries = await probe.entries
        XCTAssertEqual(entries.map(\.version), [.ultra, .ultra, .ultra, .v2, .tdtCtc110m])
        XCTAssertEqual(entries.map { $0.config.dualDecodeArbitration }, [false, true, false, false, false])
        for entry in entries {
            XCTAssertNil(entry.config.melChunkContextOverride)
            XCTAssertEqual(entry.config.parallelChunkConcurrency, 4)
        }
    }

    private func makeEmptyLibrary() throws -> URL {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamUltra-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        return library
    }

    private func verifySupersededLoad(fails: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamLoad-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = try makeConfiguration(.v2, in: directory.appendingPathComponent("Old"))
        let new = try makeConfiguration(.ultra, in: directory.appendingPathComponent("New"))
        let loader = ControlledModelLoader()
        let service = ASRService(loadModel: loader.load)
        let first = Task { try await service.initialize(using: old) }
        try await loader.waitForStart(.v2)
        guard case .loading(let oldLoad) = await service.recordingAvailability(for: old.asrSelection) else {
            await loader.finish(.v2, fails: fails)
            return XCTFail("Expected an in-flight load")
        }
        let waiting = Task { await service.waitForRecordingLoad(oldLoad) }
        await waitForRecordingWaiter(on: service)
        let second = Task { try await service.initialize(using: new) }
        try await loader.waitForStart(.ultra)
        let recordingResult = await waiting.value
        XCTAssertEqual(recordingResult, .superseded)
        await loader.finish(.ultra, fails: false)
        try await second.value
        await loader.finish(.v2, fails: fails)
        do {
            try await first.value
            XCTFail("Superseded loads must report cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        do {
            _ = try await service.transcribe(samples: [0], recordingLoad: oldLoad)
            XCTFail("The old dictation must never use the replacement model")
        } catch Kalam_test.ASRError.notInitialized {
            // The recording is bound to the original generation.
        }
        let starts = await loader.startCount
        XCTAssertEqual(starts, 2)
        let status = await service.status
        let model = await service.currentModelVersion
        XCTAssertTrue(status.isReady)
        XCTAssertFalse(status.isSetupIssue)
        XCTAssertEqual(model, .ultra)
    }

    private func makeConfiguration(_ version: ASRModelVersion, in library: URL) throws -> ModelsConfiguration {
        let directory = library.appendingPathComponent(version.repositoryFolderName)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: version), to: directory)
        var config = ModelsConfiguration.defaults
        config.asrVersion = version
        try config.setModelLibraryURL(library)
        return config
    }

    func testParseVocabularyDataSupportsDictionaryAndArrayFormats() throws {
        let dictData = Data(#"{"0": "<unk>", "42": "hello"}"#.utf8)
        let dictVocab = try ASRService.parseVocabularyData(dictData)
        XCTAssertEqual(dictVocab[0], "<unk>")
        XCTAssertEqual(dictVocab[42], "hello")

        let arrayData = Data(#"["<unk>", "world"]"#.utf8)
        let arrayVocab = try ASRService.parseVocabularyData(arrayData)
        XCTAssertEqual(arrayVocab[0], "<unk>")
        XCTAssertEqual(arrayVocab[1], "world")

        XCTAssertThrowsError(try ASRService.parseVocabularyData(Data("123".utf8)))
    }

    func testTranscribeCancelsPendingWarmupTaskBeforeFirstUtterance() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamWarmupPreempt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try makeConfiguration(.v2, in: directory)

        let started = ExpectationFlag()
        let cancelled = ExpectationFlag()
        let service = ASRService(
            loadModel: { _, _, _, _ in AsrManager() },
            warmUpHook: { _ in
                await started.mark()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                await cancelled.mark()
            }
        )

        try await service.initialize(using: config)
        await started.waitUntilTrue()
        // Transcribe on an uninitialized AsrManager throws after preempting warmupTask.
        _ = try? await service.transcribe(samples: [0, 0, 0], using: config)
        await cancelled.waitUntilTrue()
        let wasCancelled = await cancelled.value
        XCTAssertTrue(wasCancelled, "First real transcribe must preempt an in-flight background warmup")
    }

    func testWarmUpSampleCountsSupportSingleShapeAndMultifunctionLadderBuckets() {
        XCTAssertEqual(ASRService.warmUpSampleCounts(forLadderSeconds: []), [240_000])
        XCTAssertEqual(
            ASRService.warmUpSampleCounts(forLadderSeconds: [15.0, 3.0, 7.0, 7.0]),
            [46_400, 110_400, 240_000]
        )
        XCTAssertEqual(
            ASRService.warmUpSampleCounts(forLadderSeconds: [3.0, 7.0]),
            [46_400, 110_400, 240_000]
        )
    }
}

private actor ExpectationFlag {
    private(set) var value = false

    func mark() {
        value = true
    }

    func waitUntilTrue() async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !value && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}

private actor ControlledModelLoader {
    private(set) var startCount = 0
    private var loads: [ASRModelVersion: CheckedContinuation<AsrManager, Error>] = [:]

    func load(_ directory: URL, _ library: URL, _ version: ASRModelVersion, _: ASRConfig) async throws -> AsrManager {
        XCTAssertEqual(directory.deletingLastPathComponent().path, library.path)
        startCount += 1
        return try await withCheckedThrowingContinuation { continuation in
            loads[version] = continuation
        }
    }

    func waitForStart(_ version: ASRModelVersion) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while loads[version] == nil {
            guard .now < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func finish(_ version: ASRModelVersion, fails: Bool) {
        let load = loads.removeValue(forKey: version)
        if fails {
            load?.resume(throwing: CocoaError(.fileReadCorruptFile))
        } else {
            load?.resume(returning: AsrManager())
        }
    }
}

private actor ASRConfigurationProbe {
    private(set) var entries: [(version: ASRModelVersion, config: ASRConfig)] = []

    func record(version: ASRModelVersion, config: ASRConfig) {
        entries.append((version, config))
    }
}
