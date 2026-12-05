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
        let second = Task { try await service.initialize(using: new) }
        try await loader.waitForStart(.ultra)
        await loader.finish(.ultra, fails: false)
        try await second.value
        await loader.finish(.v2, fails: fails)
        do {
            try await first.value
            XCTFail("Superseded loads must report cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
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
    private var loads: [ASRModelVersion: CheckedContinuation<AsrManager, Error>] = [:]

    func load(_ directory: URL, _ library: URL, _ version: ASRModelVersion, _: ASRConfig) async throws -> AsrManager {
        XCTAssertEqual(directory.deletingLastPathComponent().path, library.path)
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
