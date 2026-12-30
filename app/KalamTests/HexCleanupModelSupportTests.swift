import Foundation
import XCTest
@testable import Kalam_test

final class HexCleanupModelSupportTests: XCTestCase {
    func testProfileVerifiedHexWhenLocalLibraryProvided() throws {
        guard let path = ProcessInfo.processInfo.environment["KALAM_HEX_PROFILE_LIBRARY"] else {
            throw XCTSkip("Optional timing probe requires a pinned local cleanup-v3 model")
        }
        let (verifier, suite) = try makeVerifier()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let library = URL(fileURLWithPath: path)
        func measure(full: Bool) throws -> Int {
            let start = ContinuousClock.now
            let status = HexCleanupModelSupport.verify(libraryURL: library, forceFullHash: full, verifier: verifier)
            let us = Int(start.duration(to: .now).millisecondsDouble * 1_000)
            guard status.isVerified else { throw CocoaError(.fileReadCorruptFile) }
            return us
        }
        let initial = try measure(full: true)
        let samples = try (0..<100).map { _ in try measure(full: false) }.sorted()
        print("Hex verification fullUs=\(initial) count=100 medianUs=\(samples[49]) p95Us=\(samples[94]) maxUs=\(samples[99])")
    }

    func testCompiledCacheChecksEveryFileAndJSONMustMatchPin() throws {
        let (verifier, suite) = try makeVerifier()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("weights.bin")
        try Data([1]).write(to: file)
        try verifier.recordCompiledBundle(root, sourceDigest: "fixture")
        XCTAssertTrue(verifier.matchesCompiledBundle(root, sourceDigest: "fixture"))
        XCTAssertFalse(verifier.matchesCompiledBundle(root, sourceDigest: "other"))
        try Data([2]).write(to: file)
        XCTAssertFalse(verifier.matchesCompiledBundle(root, sourceDigest: "fixture"))
        for name in ["runtime.json", "tokenizer.json"] {
            try Data("{}".utf8).write(to: root.appendingPathComponent(name))
            XCTAssertThrowsError(try HexCleanupService.verifiedJSON(name, in: root))
        }
    }

    func testOrphanCompiledBundleRequiresVerifiedSourceBeforeReuseOrRebuild() async throws {
        let (verifier, suite) = try makeVerifier()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("cache")
        let digest = HexCleanupModelSupport.pinnedManifest.manifestDigest
        let compiled = cache.appendingPathComponent(digest).appendingPathComponent("CleanupTaggerV3.mlmodelc")
        try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
        let service = HexCleanupService(cacheRoot: cache, verifier: verifier)
        let package = try writeFakeHexFolder(in: root).appendingPathComponent("CleanupTaggerV3.mlpackage")
        do {
            _ = try await service.cachedOrCompiledModelURL(mlpackageURL: package, manifestDigest: digest)
            XCTFail("The cache path alone does not establish provenance")
        } catch {
            XCTAssertTrue(FileManager.default.fileExists(atPath: compiled.path))
        }
    }

    func testBrokenHexSymlinkIsTamperedBeforeCompletenessCheck() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = HexCleanupModelSupport.directory(in: root)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: root.appendingPathComponent("missing"))
        guard case .tampered = HexCleanupModelSupport.fastStatus(libraryURL: root) else {
            return XCTFail("A broken link is not a missing model")
        }
        guard case .tampered = HexCleanupModelSupport.verify(libraryURL: root, forceFullHash: false) else {
            return XCTFail("The loader must reject a linked model")
        }
    }

    private func makeVerifier() throws -> (ModelIntegrityVerifier, String) {
        let suite = "HexCleanupModelSupportTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults)), suite)
    }

    private func writeFakeHexFolder(in libraryURL: URL, contentByte: String = "a") throws -> URL {
        let dir = HexCleanupModelSupport.directory(in: libraryURL)
        for path in HexCleanupModelSupport.requiredRelativePaths {
            let fileURL = dir.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contentByte.utf8).write(to: fileURL)
        }
        return dir
    }

    func testMissingAndIncompleteStatuses() throws {
        let (verifier, suite) = try makeVerifier()
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        XCTAssertEqual(HexCleanupModelSupport.fastStatus(libraryURL: nil, verifier: verifier), .modelLibraryNotConfigured)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hex-model-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        XCTAssertEqual(HexCleanupModelSupport.fastStatus(libraryURL: tmp, verifier: verifier), .missing)

        let dir = HexCleanupModelSupport.directory(in: tmp)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: dir.appendingPathComponent("runtime.json"))
        XCTAssertEqual(HexCleanupModelSupport.fastStatus(libraryURL: tmp, verifier: verifier), .incomplete)
    }

    func testTamperedFilesAndSymlinksAreBlockedWithoutTOFU() throws {
        let (verifier, suite) = try makeVerifier()
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hex-tamper-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        _ = try writeFakeHexFolder(in: tmp)
        let status = HexCleanupModelSupport.verify(libraryURL: tmp, forceFullHash: true, verifier: verifier)
        guard case .tampered = status else {
            return XCTFail("Expected .tampered for non-matching manifest, got \(status)")
        }

        // Symlink inside cleanup-v3 must also be rejected as tampered.
        let dir = HexCleanupModelSupport.directory(in: tmp)
        let targetFile = tmp.appendingPathComponent("outside.txt")
        try Data("evil".utf8).write(to: targetFile)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link.txt"), withDestinationURL: targetFile)
        let symlinkStatus = HexCleanupModelSupport.verify(libraryURL: tmp, forceFullHash: true, verifier: verifier)
        guard case .tampered = symlinkStatus else {
            return XCTFail("Expected .tampered for symlink, got \(symlinkStatus)")
        }
    }

    func testInstallCommandUsesExactPinnedReleaseAndSHA256() {
        let library = URL(fileURLWithPath: "/Users/test/My Models", isDirectory: true)
        let cmd = HexCleanupModelSupport.installCommand(libraryURL: library)
        XCTAssertTrue(cmd.contains(HexCleanupModelSupport.releaseURL))
        XCTAssertTrue(cmd.contains(HexCleanupModelSupport.archiveSHA256))
        XCTAssertTrue(cmd.contains("shasum -a 256 -c -"))
        XCTAssertTrue(cmd.contains("'/Users/test/My Models'"))
        XCTAssertTrue(cmd.contains("unzip -o"))
    }
}
