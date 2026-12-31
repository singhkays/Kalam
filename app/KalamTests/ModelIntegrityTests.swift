import CryptoKit
import Foundation
import os
import XCTest
@preconcurrency import FluidAudio
@testable import Kalam_test

@MainActor
final class ModelIntegrityTests: XCTestCase {
    func testHashingLargeWeightsReleasesReadBuffersBeforeCallerPoolDrains() throws {
        let file = try makeTempLibrary().appendingPathComponent("weights")
        let block = Data(repeating: 0x3A, count: 1 << 20)
        let tail = Data([1, 2, 3])
        try Data().write(to: file)
        let writer = try FileHandle(forWritingTo: file)
        var expected = SHA256()
        for _ in 0..<32 {
            try writer.write(contentsOf: block)
            expected.update(data: block)
        }
        try writer.write(contentsOf: tail)
        try writer.close()
        expected.update(data: tail)

        func liveBytes() -> Int {
            var stats = malloc_statistics_t()
            malloc_zone_statistics(nil, &stats)
            return Int(stats.size_in_use)
        }
        // Measure inside the caller's pool. After it drains the regression is invisible.
        let (digest, retained) = try autoreleasepool {
            let before = liveBytes()
            let result = try ModelIntegrityVerifier.streamingSHA256Hex(for: file)
            return (result, liveBytes() - before)
        }
        XCTAssertEqual(digest, expected.finalize().map { String(format: "%02x", $0) }.joined())
        XCTAssertLessThan(retained, 16 << 20, "The read buffers must not accumulate with the file size")
    }

    func testLegacyMigrationCannotReplaceInconsistentDigest() throws {
        let root = try makeTempLibrary()
        let file = root.appendingPathComponent("weights")
        try Data([1]).write(to: file)
        let store = ModelIntegrityStore(defaults: defaults)
        let verifier = ModelIntegrityVerifier(store: store)
        let key = ASRModelVersion.v2.rawValue
        let manifest = ModelIntegrityManifest(modelVersion: key, entries: [
            .init(relativePath: "weights", sha256: try ModelIntegrityVerifier.streamingSHA256Hex(for: file),
                  byteCount: 1, modificationTimeIntervalSince1970: nil)
        ], manifestDigest: "inconsistent")
        store.save(.init(directoryPath: root.path, modelVersion: key, provenance: .customLocalVariant,
                         manifest: manifest, trustedAt: Date()), forDirectory: root, version: .v2)
        XCTAssertTrue(verifier.verifyForLaunch(modelDirectory: root, libraryURL: root, version: .v2).isTampered)
        XCTAssertEqual(store.record(forDirectory: root, version: .v2)?.manifest, manifest)
    }

    func testImportRejectsSymlinkAboveNestedModelBeforeRecordingTrust() throws {
        let library = try makeTempLibrary()
        let real = try makeTempLibrary()
        let model = ASRModelVersion.cohere2Nano.directory(in: library)
        try FileManager.default.createSymbolicLink(at: model.deletingLastPathComponent(), withDestinationURL: real)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: .cohere2Nano), to: model)
        var config = ModelsConfiguration.defaults
        try config.setModelLibraryURL(library)
        let store = ModelIntegrityStore(defaults: defaults)
        let verifier = ModelIntegrityVerifier(store: store)
        let results = ModelSetupSupport.verifyInstalledModelsOnImport(in: config, verifier: verifier)
        XCTAssertEqual(results[.cohere2Nano]?.isTampered, true)
        XCTAssertNil(store.record(forDirectory: model, version: .cohere2Nano))
    }

    func testLegacyFreshnessRequiresVerificationAgainstOriginalTrust() throws {
        for pinned in [false, true] {
            for modified in [false, true] {
                let root = try makeTempLibrary()
                let file = root.appendingPathComponent("weights")
                try Data([1]).write(to: file)
                let store = ModelIntegrityStore(defaults: defaults)
                let verifier = ModelIntegrityVerifier(store: store)
                let key = pinned ? "aux" : ASRModelVersion.v2.rawValue
                let date = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                let manifest = ModelIntegrityManifest.make(modelVersion: key, entries: [
                    .init(relativePath: "weights", sha256: try ModelIntegrityVerifier.streamingSHA256Hex(for: file),
                          byteCount: 1, modificationTimeIntervalSince1970: modified ? nil : date?.timeIntervalSince1970)
                ])
                let record = ModelIntegrityRecord(directoryPath: root.path, modelVersion: key,
                    provenance: pinned ? .upstreamPinned : .customLocalVariant, manifest: manifest, trustedAt: Date())
                if pinned { store.save(record, forDirectory: root, modelKey: key) }
                else { store.save(record, forDirectory: root, version: .v2) }
                func status() -> ModelIntegrityStatus {
                    pinned ? verifier.fastPinnedStatus(modelDirectory: root, libraryURL: root, modelKey: key, pinnedManifest: manifest)
                           : verifier.fastStatus(modelDirectory: root, libraryURL: root, version: .v2)
                }
                XCTAssertEqual(status(), .needsVerification)
                if modified { try Data([2]).write(to: file) }
                let result = pinned
                    ? verifier.verifyPinnedAuxiliary(modelDirectory: root, libraryURL: root, modelKey: key,
                                                     pinnedManifest: manifest, forceFullHash: false)
                    : verifier.verifyForLaunch(modelDirectory: root, libraryURL: root, version: .v2)
                if modified {
                    XCTAssertTrue(result.isTampered)
                    XCTAssertFalse(status().isVerified)
                } else {
                    guard case .verified(_, _, _, false) = result else { return XCTFail("Expected full verification") }
                    XCTAssertTrue(status().isVerified)
                }
            }
        }
    }

    func testDuplicatePathsInSidecarAndStoredRecordFailClosed() throws {
        let root = try makeTempLibrary()
        try Data([1]).write(to: root.appendingPathComponent("weights"))
        let store = ModelIntegrityStore(defaults: defaults)
        let verifier = ModelIntegrityVerifier(store: store)
        let manifest = try verifier.computeAndWriteSidecarManifest(modelDirectory: root, libraryURL: root, version: .v2)
        let duplicate = ModelIntegrityManifest.make(modelVersion: "v2", entries: manifest.entries + manifest.entries)
        try JSONEncoder().encode(duplicate).write(to: root.appendingPathComponent(ModelIntegrityVerifier.sidecarManifestFilename))
        XCTAssertFalse(verifier.verifyForLaunch(modelDirectory: root, libraryURL: root, version: .v2).isVerified)
        store.save(.init(directoryPath: root.path, modelVersion: "v2", provenance: .customLocalVariant,
                         manifest: duplicate, trustedAt: Date()), forDirectory: root, version: .v2)
        XCTAssertFalse(verifier.fastStatus(modelDirectory: root, libraryURL: root, version: .v2).isVerified)
        XCTAssertFalse(verifier.verifyForLaunch(modelDirectory: root, libraryURL: root, version: .v2).isVerified)
    }

    func testNestedSymlinkCannotBecomeTrusted() throws {
        let library = try makeTempLibrary()
        let actual = try makeTempLibrary()
        let model = ASRModelVersion.cohere2Nano.directory(in: library)
        try FileManager.default.createSymbolicLink(at: model.deletingLastPathComponent(), withDestinationURL: actual)
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try Data([1]).write(to: model.appendingPathComponent("model.bin"))
        let verifier = ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults))
        XCTAssertFalse(verifier.verifyForLaunch(modelDirectory: model, libraryURL: library, version: .cohere2Nano).isVerified)
        XCTAssertFalse(verifier.trustCustomModel(modelDirectory: model, libraryURL: library, version: .cohere2Nano).isVerified)
        XCTAssertThrowsError(try verifier.computeAndWriteSidecarManifest(modelDirectory: model, libraryURL: library, version: .cohere2Nano))
    }

    func testAuxiliaryPinCoversStoredEntriesIndependentlyOfFreshness() throws {
        let root = try makeTempLibrary()
        let file = root.appendingPathComponent("model.bin")
        try Data([1]).write(to: file)
        let store = ModelIntegrityStore(defaults: defaults)
        let verifier = ModelIntegrityVerifier(store: store)
        let pin = ModelIntegrityManifest.make(modelVersion: "test", entries: [
            .init(relativePath: "model.bin", sha256: try ModelIntegrityVerifier.streamingSHA256Hex(for: file),
                  byteCount: 1, modificationTimeIntervalSince1970: nil)
        ])
        func verify() -> ModelIntegrityStatus {
            verifier.verifyPinnedAuxiliary(modelDirectory: root, libraryURL: nil, modelKey: "test",
                                           pinnedManifest: pin, forceFullHash: false)
        }
        XCTAssertTrue(verify().isVerified)
        guard case .verified(_, _, _, true) = verify() else { return XCTFail("Unchanged files should reuse verified metadata") }
        try Data([2, 3]).write(to: file)
        let changed = try verifier.computeAndWriteSidecarManifest(modelDirectory: root, libraryURL: nil, version: .v2)
        var record = try XCTUnwrap(store.record(forDirectory: root, modelKey: "test"))
        record.manifest = .init(modelVersion: "test", entries: changed.entries, manifestDigest: pin.manifestDigest)
        store.save(record, forDirectory: root, modelKey: "test")
        XCTAssertFalse(verifier.fastPinnedStatus(modelDirectory: root, libraryURL: nil, modelKey: "test", pinnedManifest: pin).isVerified)
        XCTAssertFalse(verify().isVerified)
    }

    private var defaults: UserDefaults!
    private var suiteName: String!
    private var tempDirs: [URL] = []

    override func setUp() {
        super.setUp()
        suiteName = "ModelIntegrityTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testValidTrustedLocalModelPassesAndSkipsHashingOnSubsequentLaunchChecks() throws {
        let library = try makeTempLibrary()
        let version: ASRModelVersion = .v2
        let modelDir = version.directory(in: library)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: version), to: modelDir)

        let hashCount = OSAllocatedUnfairLock(initialState: 0)
        let verifier = ModelIntegrityVerifier(
            store: ModelIntegrityStore(defaults: defaults),
            hashFile: { url in
                hashCount.withLock { $0 += 1 }
                return try ModelIntegrityVerifier.streamingSHA256Hex(for: url)
            }
        )

        let first = verifier.verifyForLaunch(modelDirectory: modelDir, libraryURL: library, version: version)
        guard case .verified(let provenance, let digest, let fileCount, let fastCheckOnly) = first else {
            return XCTFail("Expected verified status on first import, got \(first)")
        }
        XCTAssertEqual(provenance, .customLocalVariant)
        XCTAssertFalse(digest.isEmpty)
        XCTAssertFalse(fastCheckOnly)
        let initialHashes = hashCount.withLock { $0 }
        XCTAssertEqual(initialHashes, fileCount)
        XCTAssertGreaterThan(initialHashes, 0)

        // Subsequent normal launch check must NOT re-hash unchanged files.
        let second = verifier.verifyForLaunch(modelDirectory: modelDir, libraryURL: library, version: version)
        guard case .verified(let secondProvenance, let secondDigest, let secondCount, let secondFast) = second else {
            return XCTFail("Expected fast verified status on subsequent launch, got \(second)")
        }
        XCTAssertEqual(secondProvenance, .customLocalVariant)
        XCTAssertEqual(secondDigest, digest)
        XCTAssertEqual(secondCount, fileCount)
        XCTAssertTrue(secondFast, "Unchanged model files must use metadata fast-check with 0 SHA-256 reads")
        XCTAssertEqual(hashCount.withLock { $0 }, initialHashes, "Launch check must perform zero file hashes when metadata matches")
    }

    func testTamperingWithBundleFileIsDetectedAndBlocksASRLoad() async throws {
        let library = try makeTempLibrary()
        let version: ASRModelVersion = .v2
        let modelDir = version.directory(in: library)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: version), to: modelDir)

        var config = ModelsConfiguration.defaults
        config.asrVersion = version
        try config.setModelLibraryURL(library)

        let verifier = ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults))
        let initial = verifier.verifyForLaunch(modelDirectory: modelDir, libraryURL: library, version: version)
        XCTAssertTrue(initial.isVerified)

        // Tamper 1: modify Encoder.mlmodelc/model.mil (size & content change).
        let encoderMIL = modelDir.appendingPathComponent("Encoder.mlmodelc/model.mil")
        try Data("tampered program {}".utf8).write(to: encoderMIL)

        let afterTamper = verifier.verifyForLaunch(modelDirectory: modelDir, libraryURL: library, version: version)
        guard case .tampered(_, let mismatched) = afterTamper else {
            return XCTFail("Expected tampered status after modifying Encoder.mlmodelc/model.mil, got \(afterTamper)")
        }
        XCTAssertTrue(mismatched.contains("Encoder.mlmodelc/model.mil"))

        // ASRService must block loading the tampered model cleanly without invoking loadModel.
        let service = ASRService(
            loadModel: { _, _, _, _ in
                XCTFail("Tampered model must never reach CoreML loader")
                throw Kalam_test.ASRError.notInitialized
            },
            integrityVerifier: verifier
        )
        let checked = expectation(forNotification: .modelIntegrityDidCheck, object: nil)
        // Launch checks must not request a new prepare when the model remains invalid.
        let token = NotificationCenter.default.addObserver(
            forName: .modelIntegrityDidChange, object: nil, queue: .main
        ) { _ in XCTFail("ASR reported its own load attempt as a repair") }
        defer { NotificationCenter.default.removeObserver(token) }
        do {
            try await service.initialize(using: config)
            XCTFail("Expected modelIntegrityTampered error")
        } catch Kalam_test.ASRError.modelIntegrityTampered(let errVersion, _, _) {
            XCTAssertEqual(errVersion, version)
        }
        let status = await service.status
        XCTAssertFalse(status.isReady)
        XCTAssertTrue(status.isSetupIssue)
        XCTAssertEqual(status.recordingBlockMessage, "Model integrity check failed")
        await fulfillment(of: [checked], timeout: 1)
    }

    func testSameSizeAndSameMtimeTamperDetectedOnDemand() throws {
        let library = try makeTempLibrary()
        let version: ASRModelVersion = .v2
        let modelDir = version.directory(in: library)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: version), to: modelDir)

        let vocabURL = modelDir.appendingPathComponent(ModelNames.ASR.vocabularyFile)
        try Data("[\"a\",\"b\"]".utf8).write(to: vocabURL)
        let originalAttrs = try FileManager.default.attributesOfItem(atPath: vocabURL.path)
        let originalMtime = try XCTUnwrap(originalAttrs[.modificationDate] as? Date)

        let verifier = ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults))
        XCTAssertTrue(verifier.verifyForLaunch(modelDirectory: modelDir, libraryURL: library, version: version).isVerified)

        // Same byte length, same modification timestamp, different content.
        try Data("[\"x\",\"y\"]".utf8).write(to: vocabURL)
        try FileManager.default.setAttributes([.modificationDate: originalMtime], ofItemAtPath: vocabURL.path)

        let launch = verifier.verifyForLaunch(modelDirectory: modelDir, libraryURL: library, version: version)
        XCTAssertFalse(launch.isVerified)
        let onDemand = verifier.verifyOnDemand(modelDirectory: modelDir, libraryURL: library, version: version)
        guard case .tampered(_, let mismatched) = onDemand else {
            return XCTFail("On-demand SHA-256 verify must detect same-size/same-mtime tampering, got \(onDemand)")
        }
        XCTAssertEqual(mismatched, [ModelNames.ASR.vocabularyFile])
    }

    func testSidecarManifestVerificationSuccessAndTamper() throws {
        let library = try makeTempLibrary()
        let version: ASRModelVersion = .tdtCtc110m
        let modelDir = version.directory(in: library)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: version), to: modelDir)

        let writerVerifier = ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults))
        try writerVerifier.computeAndWriteSidecarManifest(modelDirectory: modelDir, libraryURL: library, version: version)

        // Verify with a fresh trust store that relies on the offline sidecar manifest.
        let freshSuiteName = "ModelIntegrityTests.sidecar.\(UUID().uuidString)"
        let freshDefaults = try XCTUnwrap(UserDefaults(suiteName: freshSuiteName))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: freshSuiteName) }
        let verifier = ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: freshDefaults))

        let first = verifier.verifyForLaunch(modelDirectory: modelDir, libraryURL: library, version: version)
        guard case .verified(let provenance, _, _, _) = first else {
            return XCTFail("Expected sidecar-verified local model, got \(first)")
        }
        XCTAssertEqual(provenance, .customLocalVariant)

        // Fresh store against a tampered file vs sidecar must fail immediately.
        freshDefaults.removePersistentDomain(forName: freshSuiteName)
        let decoderBin = modelDir.appendingPathComponent("Decoder.mlmodelc/coremldata.bin")
        try Data([0xDE, 0xAD, 0xBE, 0xEF]).write(to: decoderBin)
        let tampered = verifier.verifyForLaunch(modelDirectory: modelDir, libraryURL: library, version: version)
        guard case .tampered(_, let paths) = tampered else {
            return XCTFail("Expected sidecar mismatch to flag tampered, got \(tampered)")
        }
        XCTAssertTrue(paths.contains("Decoder.mlmodelc/coremldata.bin"))
    }

    func testUpstreamPinVsCustomLocalVariantDistinctionAndExplicitTrust() async throws {
        let library = try makeTempLibrary()
        let version: ASRModelVersion = .ultra

        // Build canonical manifest from an "upstream" fixture folder.
        let upstreamDir = try makeTempLibrary().appendingPathComponent("upstream", isDirectory: true)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: version), to: upstreamDir)
        let helperVerifier = ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults))
        let upstreamPin = try helperVerifier.computeAndWriteSidecarManifest(modelDirectory: upstreamDir, libraryURL: nil, version: version)
        helperVerifier.store.clearAll()

        let verifier = ModelIntegrityVerifier(
            store: ModelIntegrityStore(defaults: defaults),
            pinnedManifestProvider: { requested in
                requested == .ultra ? upstreamPin : nil
            }
        )

        // 1. Exact upstream-matching folder verifies as .upstreamPinned.
        let modelDir = version.directory(in: library)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: version), to: modelDir)
        let upstreamResult = verifier.verifyForLaunch(modelDirectory: modelDir, libraryURL: library, version: version)
        guard case .verified(let upstreamProvenance, _, _, _) = upstreamResult else {
            return XCTFail("Expected upstream-pinned verification, got \(upstreamResult)")
        }
        XCTAssertEqual(upstreamProvenance, .upstreamPinned)

        // 2. Custom local model variant in a separate library differs from upstream pin:
        //    surfaced as .unverifiedCustom (NOT .upstreamPinned, NOT .tampered).
        let customLibrary = try makeTempLibrary()
        let customDir = version.directory(in: customLibrary)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: version), to: customDir)
        try Data("{\"custom\":true}".utf8).write(to: customDir.appendingPathComponent(ModelNames.ASR.vocabularyFile))

        let customStatus = verifier.verifyForLaunch(modelDirectory: customDir, libraryURL: customLibrary, version: version)
        guard case .unverifiedCustom = customStatus else {
            return XCTFail("Custom unpinned variant must be distinguished cleanly as unverifiedCustom, got \(customStatus)")
        }

        // ASRService blocks unverified custom variant until user trusts it explicitly.
        var customConfig = ModelsConfiguration.defaults
        customConfig.asrVersion = version
        try customConfig.setModelLibraryURL(customLibrary)
        let service = ASRService(
            loadModel: { _, _, _, config in ParakeetASRBackend(manager: AsrManager(config: config)) },
            warmUpHook: { _ in },
            integrityVerifier: verifier
        )
        do {
            try await service.initialize(using: customConfig)
            XCTFail("Expected modelNeedsCustomTrust before user trusts custom variant")
        } catch Kalam_test.ASRError.modelNeedsCustomTrust(let errVersion, _) {
            XCTAssertEqual(errVersion, version)
        }

        // 3. Explicit trust records .customLocalVariant and allows subsequent fast-checks + load without false positives.
        let trusted = verifier.trustCustomModel(modelDirectory: customDir, libraryURL: customLibrary, version: version)
        guard case .verified(let customProvenance, _, _, _) = trusted else {
            return XCTFail("Expected customLocalVariant trust, got \(trusted)")
        }
        XCTAssertEqual(customProvenance, .customLocalVariant)

        let relaunch = verifier.verifyForLaunch(modelDirectory: customDir, libraryURL: customLibrary, version: version)
        guard case .verified(let relaunchProvenance, _, _, let fast) = relaunch else {
            return XCTFail("Trusted custom model should verify cleanly on launch, got \(relaunch)")
        }
        XCTAssertEqual(relaunchProvenance, .customLocalVariant)
        XCTAssertTrue(fast)

        try await service.initialize(using: customConfig)
        let ready = await service.isReady
        XCTAssertTrue(ready)

        // 4. Subsequent tampering of the trusted custom model is still caught!
        try Data("corrupted".utf8).write(to: customDir.appendingPathComponent("JointDecisionv3.mlmodelc/model.mil"))
        let postTamper = verifier.verifyForLaunch(modelDirectory: customDir, libraryURL: customLibrary, version: version)
        XCTAssertTrue(postTamper.isTampered)
    }

    func testSymlinkInsideModelBundleIsFlaggedAsTampered() throws {
        let library = try makeTempLibrary()
        let version: ASRModelVersion = .v2
        let modelDir = version.directory(in: library)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: version), to: modelDir)

        let symlinkURL = modelDir.appendingPathComponent("Encoder.mlmodelc/escape_link")
        try FileManager.default.createSymbolicLink(atPath: symlinkURL.path, withDestinationPath: "/etc/hosts")

        let verifier = ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults))
        let status = verifier.verifyForLaunch(modelDirectory: modelDir, libraryURL: library, version: version)
        guard case .tampered(_, let paths) = status else {
            return XCTFail("Expected symlink inside model bundle to be flagged as tampered, got \(status)")
        }
        XCTAssertTrue(paths.contains("Encoder.mlmodelc/escape_link"))
    }

    func testLiveSettingsBackingAndSettingsModelExposeIntegrityAndTrustActions() async throws {
        let library = try makeTempLibrary()
        let version: ASRModelVersion = .v2
        let modelDir = version.directory(in: library)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: version), to: modelDir)

        var config = ModelsConfiguration.defaults
        config.asrVersion = version
        try config.setModelLibraryURL(library)
        config.save(to: defaults)

        let dictURL = library.appendingPathComponent("dict.json")
        let manager = CustomDictionaryManager(storeURL: dictURL)
        let registrar = SyntheticHotkeyRegistrar()
        let registration = HotkeyRegistrationController(
            defaults: defaults,
            listener: HotkeyListener(registerChord: registrar.register(_:onChange:))
        )
        let backing = LiveSettingsBacking(
            manager: manager,
            defaults: defaults,
            hotkeyRegistration: registration
        )
        let model = SettingsModel(store: backing)

        // Before verification, fastStatus sees unverifiedCustom (no hashing during UI render).
        guard case .unverifiedCustom = model.activeModelIntegrity else {
            return XCTFail("Expected unverifiedCustom before import/on-demand verify, got \(model.activeModelIntegrity)")
        }

        let changed = expectation(forNotification: .modelIntegrityDidChange, object: nil)
        await model.verifyActiveModelIntegrity()
        await fulfillment(of: [changed], timeout: 1)
        guard case .verified(let provenance, _, _, let fast) = model.activeModelIntegrity else {
            return XCTFail("Expected verified after on-demand check, got \(model.activeModelIntegrity)")
        }
        XCTAssertEqual(provenance, ModelTrustProvenance.customLocalVariant)
        XCTAssertFalse(fast)

        // Tamper post-verification (preserving valid MIL closing brace so model remains structurally installed) -> fast status immediately surfaces tampered.
        try Data("tampered program {}".utf8).write(to: modelDir.appendingPathComponent("Preprocessor.mlmodelc/model.mil"))
        backing.rescanEngine()
        XCTAssertTrue(model.activeModelIntegrity.isTampered)

        // User can explicitly re-trust updated files.
        await model.trustCustomActiveModel()
        XCTAssertTrue(model.activeModelIntegrity.isVerified)
    }

    func testHuggingFaceCacheDirectoryIsIgnoredAcrossEditsWhileCacheSymlinkRemainsBlocked() throws {
        let library = try makeTempLibrary()
        let version: ASRModelVersion = .ultra
        let modelDir = version.directory(in: library)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: version), to: modelDir)

        let cacheDownloadDir = modelDir.appendingPathComponent(".cache/huggingface/download", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDownloadDir, withIntermediateDirectories: true)
        let metadataFile = cacheDownloadDir.appendingPathComponent("Encoder.mlmodelc.metadata")
        let lockFile = cacheDownloadDir.appendingPathComponent("weight.bin.lock")
        try Data("v1".utf8).write(to: metadataFile)
        try Data("lock".utf8).write(to: lockFile)

        let verifier = ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults))
        let initial = verifier.trustCustomModel(modelDirectory: modelDir, libraryURL: library, version: version)
        XCTAssertTrue(initial.isVerified)

        // Mutating or adding HuggingFace .cache files must not trigger a tamper alert.
        try Data("v2-updated-metadata".utf8).write(to: metadataFile)
        try Data("new".utf8).write(to: cacheDownloadDir.appendingPathComponent("extra.incomplete"))
        XCTAssertTrue(verifier.fastStatus(modelDirectory: modelDir, libraryURL: library, version: version).isVerified)
        XCTAssertTrue(verifier.verifyOnDemand(modelDirectory: modelDir, libraryURL: library, version: version).isVerified)

        // A symlink named .cache must still be rejected as tampered.
        try FileManager.default.removeItem(at: modelDir.appendingPathComponent(".cache"))
        try FileManager.default.createSymbolicLink(
            atPath: modelDir.appendingPathComponent(".cache").path,
            withDestinationPath: "/tmp"
        )
        guard case .tampered(_, let paths) = verifier.verifyForLaunch(
            modelDirectory: modelDir, libraryURL: library, version: version
        ) else {
            return XCTFail("Expected .cache symlink to be flagged as tampered")
        }
        XCTAssertTrue(paths.contains(".cache"))
    }

    func testCohereSubfolderTOFUVerificationAndTamperDetection() throws {
        let library = try makeTempLibrary()
        let version: ASRModelVersion = .cohere2Nano
        let modelDir = version.directory(in: library)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: version), to: modelDir)

        let verifier = ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults))
        let initial = verifier.verifyForLaunch(modelDirectory: modelDir, libraryURL: library, version: version)
        guard case .verified(let provenance, _, let fileCount, let fast) = initial else {
            return XCTFail("Expected Cohere TOFU verification to succeed, got \(initial)")
        }
        XCTAssertEqual(provenance, .customLocalVariant)
        XCTAssertFalse(fast)
        XCTAssertGreaterThan(fileCount, 0)

        let fastFollowUp = verifier.verifyForLaunch(modelDirectory: modelDir, libraryURL: library, version: version)
        guard case .verified(_, _, _, let isFast) = fastFollowUp else {
            return XCTFail("Expected fast verification on second check, got \(fastFollowUp)")
        }
        XCTAssertTrue(isFast)

        let decoderMIL = modelDir.appendingPathComponent("cohere_decoder_cache_external_v4.mlmodelc/model.mil")
        try Data("tampered cohere {}".utf8).write(to: decoderMIL)

        let tampered = verifier.verifyForLaunch(modelDirectory: modelDir, libraryURL: library, version: version)
        guard case .tampered(_, let mismatched) = tampered else {
            return XCTFail("Expected tampered status after modifying Cohere decoder, got \(tampered)")
        }
        XCTAssertTrue(mismatched.contains("cohere_decoder_cache_external_v4.mlmodelc/model.mil"))
    }

    private func makeTempLibrary() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamIntegrityTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }
}
