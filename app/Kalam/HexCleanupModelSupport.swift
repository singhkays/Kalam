import Foundation

/// Upstream-pinned metadata, copy-paste-only install command, and offline verification
/// for Hex's optional CleanupTaggerV3 model (`anomalyco/hex` release `model-cleanup-tagger-3`).
///
/// Kalam has no network entitlement: users download and verify the archive themselves in Terminal,
/// and Kalam verifies every unpacked file offline via `ModelIntegrityVerifier` before loading Core ML.
enum HexCleanupModelSupport {
    static let folderName = "cleanup-v3"
    static let modelKey = "cleanup-v3"
    static let releaseURL = "https://github.com/anomalyco/hex/releases/download/model-cleanup-tagger-3/HexCleanupTagger-3-macos.zip"
    static let archiveSHA256 = "7fe0c6d2d0330ad0ed7ceaf82c518cef4c04b12b28dfd12490a7dca9cdc1f603"
    static let archiveByteCount: UInt64 = 30_444_561

    static let pinnedManifest = ModelIntegrityManifest.make(
        modelVersion: modelKey,
        entries: [
            .init(
                relativePath: "CleanupTaggerV3.mlpackage/Data/com.apple.CoreML/model.mlmodel",
                sha256: "5ef3cb44d2fa255e54448d52aa3592d284682381a573d55ac44cf37a247e3080",
                byteCount: 412_984
            ),
            .init(
                relativePath: "CleanupTaggerV3.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
                sha256: "6da0249a9b495091686f5276652b0dc691174e1017f5b2419bc3e761cd981beb",
                byteCount: 32_366_848
            ),
            .init(
                relativePath: "CleanupTaggerV3.mlpackage/Manifest.json",
                sha256: "d137bf614895cc2dc7f4301262bda4224e7d58fc2f3e01e2a40f2e2dd549d79f",
                byteCount: 617
            ),
            .init(
                relativePath: "runtime.json",
                sha256: "257880bae3920c19d96a77b5e81ed3024762b5f26c0d88775b7bc529e80b4d3c",
                byteCount: 57_391
            ),
            .init(
                relativePath: "tokenizer.json",
                sha256: "688b8465db1b50e35d32988347ece2923244b57f4f00db0dffde1b51940ffcbe",
                byteCount: 3_584_171
            ),
        ]
    )

    static let requiredRelativePaths: [String] = pinnedManifest.entries.map(\.relativePath)

    enum HexCleanupModelStatus: Equatable, Sendable {
        case modelLibraryNotConfigured
        case missing
        case incomplete
        case needsVerification
        case tampered(reason: String)
        case verified(manifestDigest: String)

        var isInstalled: Bool {
            if case .verified = self { return true }
            return false
        }

        var isVerified: Bool {
            isInstalled
        }

        var diagnosticsLabel: String {
            switch self {
            case .modelLibraryNotConfigured: "no-library"
            case .missing: "missing"
            case .needsVerification: "needs-verification"
            case .incomplete: "incomplete"
            case .tampered: "tampered"
            case .verified: "verified"
            }
        }

        var badgeTitle: String {
            switch self {
            case .modelLibraryNotConfigured: "No folder"
            case .missing: "Not installed"
            case .needsVerification: "Needs verification"
            case .incomplete: "Incomplete"
            case .tampered: "Mismatch"
            case .verified: "Verified"
            }
        }
    }

    static func directory(in libraryURL: URL) -> URL {
        libraryURL.appendingPathComponent(folderName, isDirectory: true)
    }

    /// Copy-paste-only Terminal command. Kalam never executes shell commands or downloads files.
    static func installCommand(libraryURL: URL?) -> String {
        let basePath = libraryURL?.standardizedFileURL.path ?? "<SELECTED_FOLDER>"
        let destination = ModelSetupSupport.shellQuote(basePath)
        let zipName = "HexCleanupTagger-3-macos.zip"
        return """
        (
          TMP_ZIP="$(mktemp -t \(zipName).XXXXXX)" && \\
          trap 'rm -f "$TMP_ZIP"' EXIT && \\
          curl -fL \(ModelSetupSupport.shellQuote(releaseURL)) -o "$TMP_ZIP" && \\
          echo "\(archiveSHA256)  $TMP_ZIP" | shasum -a 256 -c - && \\
          mkdir -p \(destination) && \\
          unzip -o "$TMP_ZIP" -d \(destination)
        )
        """
    }

    /// Fast UI-safe status check (no SHA-256 hashing when metadata matches cached trust record).
    static func fastStatus(
        libraryURL: URL?,
        verifier: ModelIntegrityVerifier = .shared
    ) -> HexCleanupModelStatus {
        guard let libraryURL else { return .modelLibraryNotConfigured }
        return ModelsConfiguration.withSecurityScopedAccess(to: libraryURL) {
            let modelDir = directory(in: libraryURL)
            if requiredRelativePaths.contains(where: {
                ModelIntegrityVerifier.hasUnsafePath(modelDir.appendingPathComponent($0), under: libraryURL)
            }) {
                return .tampered(reason: "Unsafe model path.")
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: modelDir.path, isDirectory: &isDir), isDir.boolValue else {
                return .missing
            }
            guard allRequiredFilesExist(in: modelDir) else {
                return .incomplete
            }
            let status = verifier.fastPinnedStatus(
                modelDirectory: modelDir,
                libraryURL: nil,
                modelKey: modelKey,
                pinnedManifest: pinnedManifest
            )
            return map(integrityStatus: status)
        }
    }

    /// Verification for model load and explicit user Verify actions.
    static func verify(
        libraryURL: URL?,
        forceFullHash: Bool,
        verifier: ModelIntegrityVerifier = .shared
    ) -> HexCleanupModelStatus {
        guard let libraryURL else { return .modelLibraryNotConfigured }
        return ModelsConfiguration.withSecurityScopedAccess(to: libraryURL) {
            let modelDir = directory(in: libraryURL)
            if requiredRelativePaths.contains(where: {
                ModelIntegrityVerifier.hasUnsafePath(modelDir.appendingPathComponent($0), under: libraryURL)
            }) {
                return .tampered(reason: "Unsafe model path.")
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: modelDir.path, isDirectory: &isDir), isDir.boolValue else {
                return .missing
            }
            guard allRequiredFilesExist(in: modelDir) else {
                return .incomplete
            }
            let status = verifier.verifyPinnedAuxiliary(
                modelDirectory: modelDir,
                libraryURL: nil,
                modelKey: modelKey,
                pinnedManifest: pinnedManifest,
                forceFullHash: forceFullHash
            )
            return map(integrityStatus: status)
        }
    }

    private static func allRequiredFilesExist(in directory: URL) -> Bool {
        let fm = FileManager.default
        return requiredRelativePaths.allSatisfy { relative in
            fm.fileExists(atPath: directory.appendingPathComponent(relative).path)
        }
    }

    private static func map(integrityStatus: ModelIntegrityStatus) -> HexCleanupModelStatus {
        switch integrityStatus {
        case .verified(.upstreamPinned, let digest, _, _):
            return .verified(manifestDigest: digest)
        case .verified:
            return .tampered(reason: "Model provenance does not match the upstream Hex manifest.")
        case .tampered(let reason, _):
            return .tampered(reason: reason)
        case .needsVerification:
            return .needsVerification
        case .unverifiedCustom:
            // First check before full hash has run — caller should run `verify(...)` before loading.
            return .incomplete
        case .unavailable:
            return .missing
        }
    }
}
