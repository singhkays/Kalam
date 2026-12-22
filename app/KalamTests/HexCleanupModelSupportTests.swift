import Foundation
import XCTest
@testable import Kalam_test

final class HexCleanupModelSupportTests: XCTestCase {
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
