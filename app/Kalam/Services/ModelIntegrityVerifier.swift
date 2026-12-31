import CryptoKit
import Foundation
import OSLog

enum ModelTrustProvenance: String, Codable, Equatable, Sendable {
    /// Matches an embedded upstream pinned manifest shipped with Kalam.
    case upstreamPinned
    /// User-supplied or unpinned local model variant trusted via local manifest / TOFU.
    case customLocalVariant

    var displayLabel: String {
        switch self {
        case .upstreamPinned:
            return "Upstream manifest verified"
        case .customLocalVariant:
            return "Local fingerprint verified (custom/local)"
        }
    }
}

enum ModelIntegrityStatus: Equatable, Sendable {
    case unavailable
    case verified(
        provenance: ModelTrustProvenance,
        manifestDigest: String,
        fileCount: Int,
        fastCheckOnly: Bool
    )
    case needsVerification
    case unverifiedCustom(fileCount: Int, hasSidecarManifest: Bool)
    case tampered(reason: String, mismatchedPaths: [String])

    var isVerified: Bool {
        if case .verified = self { return true }
        return false
    }

    var isTampered: Bool {
        if case .tampered = self { return true }
        return false
    }

    var diagnosticsLabel: String {
        switch self {
        case .unavailable:
            return "unavailable"
        case .verified(let provenance, _, _, let fastCheckOnly):
            let kind = provenance == .upstreamPinned ? "upstream" : "local"
            return fastCheckOnly ? "verified-\(kind)-fast" : "verified-\(kind)-full"
        case .needsVerification:
            return "needs-verification"
        case .unverifiedCustom:
            return "unverified-custom"
        case .tampered:
            return "tampered"
        }
    }
}

struct ModelIntegrityManifest: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        let relativePath: String
        let sha256: String
        let byteCount: UInt64
        var modificationTimeIntervalSince1970: TimeInterval?
        var fileID: UInt64?
        var changeSeconds: Int64?
        var changeNanoseconds: Int?
    }

    var schemaVersion: Int = 1
    let modelVersion: String
    let entries: [Entry]
    let manifestDigest: String

    static func make(modelVersion: String, entries: [Entry]) -> ModelIntegrityManifest {
        let sorted = entries.sorted { $0.relativePath < $1.relativePath }
        let digest = computeManifestDigest(modelVersion: modelVersion, entries: sorted)
        return ModelIntegrityManifest(
            schemaVersion: 1,
            modelVersion: modelVersion,
            entries: sorted,
            manifestDigest: digest
        )
    }

    static func computeManifestDigest(modelVersion: String, entries: [Entry]) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("kalam-manifest-v1\n\(modelVersion)\n".utf8))
        for entry in entries.sorted(by: { $0.relativePath < $1.relativePath }) {
            let line = "\(entry.relativePath)\0\(entry.byteCount)\0\(entry.sha256)\n"
            hasher.update(data: Data(line.utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func matchesPin(_ pin: Self) -> Bool {
        modelVersion == pin.modelVersion && manifestDigest == pin.manifestDigest &&
            mismatchedPaths(against: pin).isEmpty
    }

    func mismatchedPaths(against actual: ModelIntegrityManifest) -> [String] {
        guard Set(entries.map(\.relativePath)).count == entries.count,
              Set(actual.entries.map(\.relativePath)).count == actual.entries.count else {
            return ["duplicate path"]
        }
        let expectedByPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.relativePath, $0) })
        let actualByPath = Dictionary(uniqueKeysWithValues: actual.entries.map { ($0.relativePath, $0) })
        let allPaths = Set(expectedByPath.keys).union(actualByPath.keys).sorted()
        var mismatches: [String] = []
        for path in allPaths {
            guard let expected = expectedByPath[path], let found = actualByPath[path] else {
                mismatches.append(path)
                continue
            }
            if expected.byteCount != found.byteCount || expected.sha256.lowercased() != found.sha256.lowercased() {
                mismatches.append(path)
            }
        }
        return mismatches
    }
}

struct ModelIntegrityRecord: Codable, Equatable, Sendable {
    let directoryPath: String
    let modelVersion: String
    let provenance: ModelTrustProvenance
    var manifest: ModelIntegrityManifest
    var trustedAt: Date
}

final class ModelIntegrityStore: @unchecked Sendable {
    static let shared = ModelIntegrityStore()
    static let userDefaultsKey = "models.integrityTrustStore.v1"

    private let lock = NSLock()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private static func storageKey(directoryPath: String, modelKey: String) -> String {
        let canonical = URL(fileURLWithPath: directoryPath, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        return "\(canonical)#\(modelKey)"
    }

    func record(forDirectory directory: URL, version: ASRModelVersion) -> ModelIntegrityRecord? {
        record(forDirectory: directory, modelKey: version.rawValue)
    }

    func record(forDirectory directory: URL, modelKey: String) -> ModelIntegrityRecord? {
        let key = Self.storageKey(directoryPath: directory.path, modelKey: modelKey)
        return lock.withLock {
            loadAllLocked()[key]
        }
    }

    func save(_ record: ModelIntegrityRecord, forDirectory directory: URL, version: ASRModelVersion) {
        save(record, forDirectory: directory, modelKey: version.rawValue)
    }

    func save(_ record: ModelIntegrityRecord, forDirectory directory: URL, modelKey: String) {
        let key = Self.storageKey(directoryPath: directory.path, modelKey: modelKey)
        lock.withLock {
            var all = loadAllLocked()
            all[key] = record
            persistLocked(all)
        }
    }

    func removeRecord(forDirectory directory: URL, version: ASRModelVersion) {
        removeRecord(forDirectory: directory, modelKey: version.rawValue)
    }

    func removeRecord(forDirectory directory: URL, modelKey: String) {
        let key = Self.storageKey(directoryPath: directory.path, modelKey: modelKey)
        lock.withLock {
            var all = loadAllLocked()
            all.removeValue(forKey: key)
            persistLocked(all)
        }
    }

    func clearAll() {
        lock.withLock {
            defaults.removeObject(forKey: Self.userDefaultsKey)
        }
    }

    private func loadAllLocked() -> [String: ModelIntegrityRecord] {
        guard let data = defaults.data(forKey: Self.userDefaultsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: ModelIntegrityRecord].self, from: data)) ?? [:]
    }

    private func persistLocked(_ records: [String: ModelIntegrityRecord]) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: Self.userDefaultsKey)
    }
}

final class ModelIntegrityVerifier: @unchecked Sendable {
    static let shared = ModelIntegrityVerifier()
    static let sidecarManifestFilename = "kalam-manifest.json"

    private static let streamChunkSize = 1_048_576 // 1 MiB streaming buffer
    private static let ignoredFilenames: Set<String> = [
        ".DS_Store",
        ".pin",
        sidecarManifestFilename,
    ]
    private static let ignoredDirectoryNames: Set<String> = [
        ".cache",
    ]

    private struct FileMetadata: Equatable {
        let relativePath: String
        let byteCount: UInt64
        let modificationTimeIntervalSince1970: TimeInterval?
        let fileID: UInt64
        let changeSeconds: Int64
        let changeNanoseconds: Int
    }

    private enum EnumerationError: Error {
        case symlinkDetected(relativePath: String)
        case unreadableDirectory
    }

    private let logger = Logger(subsystem: "singhkays.Kalam", category: "ModelIntegrity")
    let store: ModelIntegrityStore
    private let pinnedManifestProvider: @Sendable (ASRModelVersion) -> ModelIntegrityManifest?
    private let hashFile: @Sendable (URL) throws -> String

    init(
        store: ModelIntegrityStore = .shared,
        pinnedManifestProvider: @escaping @Sendable (ASRModelVersion) -> ModelIntegrityManifest? = ModelIntegrityVerifier.defaultPinnedManifest,
        hashFile: @escaping @Sendable (URL) throws -> String = ModelIntegrityVerifier.streamingSHA256Hex
    ) {
        self.store = store
        self.pinnedManifestProvider = pinnedManifestProvider
        self.hashFile = hashFile
    }

    /// Upstream model manifests are NOT hardcoded with guessed digests.
    /// Returns nil unless an explicit verified upstream manifest is embedded.
    static func defaultPinnedManifest(for version: ASRModelVersion) -> ModelIntegrityManifest? {
        nil
    }

    /// Inspect lexical components before resolving any aliases. A missing
    /// component is handled by the caller's existence checks.
    static func hasUnsafePath(_ url: URL, under root: URL?) -> Bool {
        var path = url.standardizedFileURL
        let base = (root ?? url).standardizedFileURL
        guard path.pathComponents.starts(with: base.pathComponents) else { return true }
        while true {
            var info = stat()
            if lstat(path.path, &info) == 0 {
                if (info.st_mode & S_IFMT) == S_IFLNK { return true }
            } else if errno != ENOENT { return true }
            if path.pathComponents == base.pathComponents { return false }
            path.deleteLastPathComponent()
        }
    }

    /// Fast metadata-only status for UI rendering (never hashes model weights).
    func fastStatus(
        modelDirectory: URL,
        libraryURL: URL?,
        version: ASRModelVersion
    ) -> ModelIntegrityStatus {
        withOptionalSecurityScopedAccess(libraryURL) {
            let standardizedDir = modelDirectory.standardizedFileURL
            if Self.hasUnsafePath(standardizedDir, under: libraryURL) {
                logger.warning("Auxiliary model verification blocked root symlink count=1")
                return .tampered(
                    reason: "Unexpected symbolic link at model directory root.",
                    mismatchedPaths: [standardizedDir.lastPathComponent]
                )
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: standardizedDir.path, isDirectory: &isDir), isDir.boolValue else {
                return .unavailable
            }

            let metadata: [FileMetadata]
            do {
                metadata = try collectFileMetadata(in: standardizedDir)
            } catch EnumerationError.symlinkDetected(let relativePath) {
                return .tampered(
                    reason: "Unexpected symbolic link inside model directory.",
                    mismatchedPaths: [relativePath]
                )
            } catch {
                return .unavailable
            }

            guard !metadata.isEmpty else { return .unavailable }
            let hasSidecar = FileManager.default.fileExists(
                atPath: standardizedDir.appendingPathComponent(Self.sidecarManifestFilename).path
            )

            guard let record = store.record(forDirectory: standardizedDir, version: version) else {
                return .unverifiedCustom(fileCount: metadata.count, hasSidecarManifest: hasSidecar)
            }

            if let pinned = pinnedManifestProvider(version),
               record.provenance == .upstreamPinned,
               !record.manifest.matchesPin(pinned) {
                let expectedPaths = Set(pinned.entries.map(\.relativePath))
                let actualPaths = Set(metadata.map(\.relativePath))
                let diff = Array(expectedPaths.symmetricDifference(actualPaths)).sorted()
                return .tampered(
                    reason: "Upstream pinned manifest changed; re-verification required.",
                    mismatchedPaths: diff
                )
            }

            switch compareMetadata(expected: record.manifest.entries, actual: metadata) {
            case .legacy:
                return .needsVerification
            case .changed(let paths):
                return .tampered(reason: "Model files changed on disk since last verification.", mismatchedPaths: paths)
            case .current:
                return .verified(
                    provenance: record.provenance,
                    manifestDigest: record.manifest.manifestDigest,
                    fileCount: record.manifest.entries.count,
                    fastCheckOnly: true
                )
            }
        }
    }

    /// Launch-time / model-load verification.
    /// - If a trust record exists and all file paths, sizes, and mtimes match, returns `.verified(..., fastCheckOnly: true)` with 0 ms of SHA-256 hashing.
    /// - If metadata changed (or no trust record exists yet), performs full SHA-256 verification.
    func verifyForLaunch(
        modelDirectory: URL,
        libraryURL: URL?,
        version: ASRModelVersion
    ) -> ModelIntegrityStatus {
        verify(modelDirectory: modelDirectory, libraryURL: libraryURL, version: version, forceFullHash: false)
    }

    /// User-triggered on-demand verification: always re-computes full SHA-256 digests of every file.
    func verifyOnDemand(
        modelDirectory: URL,
        libraryURL: URL?,
        version: ASRModelVersion
    ) -> ModelIntegrityStatus {
        verify(modelDirectory: modelDirectory, libraryURL: libraryURL, version: version, forceFullHash: true)
    }

    /// Explicitly trusts a local / custom model directory by computing and recording its SHA-256 manifest.
    @discardableResult
    func trustCustomModel(
        modelDirectory: URL,
        libraryURL: URL?,
        version: ASRModelVersion
    ) -> ModelIntegrityStatus {
        withOptionalSecurityScopedAccess(libraryURL) {
            let standardizedDir = modelDirectory.standardizedFileURL
            guard !Self.hasUnsafePath(standardizedDir, under: libraryURL) else {
                return .tampered(reason: "Unexpected symbolic link.", mismatchedPaths: [])
            }
            guard let computed = try? computeManifest(in: standardizedDir, version: version),
                  !computed.entries.isEmpty else {
                return .unavailable
            }
            let provenance: ModelTrustProvenance
            if let pinned = pinnedManifestProvider(version),
               pinned.mismatchedPaths(against: computed).isEmpty {
                provenance = .upstreamPinned
            } else {
                provenance = .customLocalVariant
            }
            let record = ModelIntegrityRecord(
                directoryPath: standardizedDir.path,
                modelVersion: version.rawValue,
                provenance: provenance,
                manifest: computed,
                trustedAt: Date()
            )
            store.save(record, forDirectory: standardizedDir, version: version)
            logger.info("Trusted local model version=\(version.rawValue, privacy: .public) provenance=\(provenance.rawValue, privacy: .public) files=\(computed.entries.count, privacy: .public) digestPrefix=\(String(computed.manifestDigest.prefix(12)))")
            return .verified(
                provenance: provenance,
                manifestDigest: computed.manifestDigest,
                fileCount: computed.entries.count,
                fastCheckOnly: false
            )
        }
    }

    /// Scans installed versions in a newly chosen library folder and establishes/verifies trust offline.
    func verifyLibraryOnImport(libraryURL: URL) -> [ASRModelVersion: ModelIntegrityStatus] {
        withOptionalSecurityScopedAccess(libraryURL) {
            var results: [ASRModelVersion: ModelIntegrityStatus] = [:]
            for version in ASRModelVersion.allCases {
                let dir = version.directory(in: libraryURL)
                // Reject a linked parent before even probing the nested model layout.
                if Self.hasUnsafePath(dir, under: libraryURL) {
                    results[version] = .tampered(reason: "Unsafe model path.", mismatchedPaths: [])
                } else if ModelsConfiguration.availability(for: version, libraryURL: libraryURL).isInstalled {
                    results[version] = verifyForLaunch(modelDirectory: dir, libraryURL: libraryURL, version: version)
                }
            }
            return results
        }
    }

    /// Writes a deterministic offline `kalam-manifest.json` sidecar for testing or user export.
    @discardableResult
    func computeAndWriteSidecarManifest(
        modelDirectory: URL,
        libraryURL: URL?,
        version: ASRModelVersion
    ) throws -> ModelIntegrityManifest {
        try withOptionalSecurityScopedAccess(libraryURL) {
            let standardizedDir = modelDirectory.standardizedFileURL
            guard !Self.hasUnsafePath(standardizedDir, under: libraryURL) else {
                throw EnumerationError.symlinkDetected(relativePath: standardizedDir.lastPathComponent)
            }
            let manifest = try computeManifest(in: standardizedDir, version: version)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(manifest)
            try data.write(to: standardizedDir.appendingPathComponent(Self.sidecarManifestFilename), options: .atomic)
            return manifest
        }
    }

    private func verify(
        modelDirectory: URL,
        libraryURL: URL?,
        version: ASRModelVersion,
        forceFullHash: Bool
    ) -> ModelIntegrityStatus {
        let started = ContinuousClock.now
        return withOptionalSecurityScopedAccess(libraryURL) {
            let standardizedDir = modelDirectory.standardizedFileURL
            if Self.hasUnsafePath(standardizedDir, under: libraryURL) {
                logger.warning("Auxiliary model verification blocked root symlink count=1")
                return .tampered(
                    reason: "Unexpected symbolic link at model directory root.",
                    mismatchedPaths: [standardizedDir.lastPathComponent]
                )
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: standardizedDir.path, isDirectory: &isDir), isDir.boolValue else {
                return .unavailable
            }

            let metadata: [FileMetadata]
            do {
                metadata = try collectFileMetadata(in: standardizedDir)
            } catch EnumerationError.symlinkDetected(let relativePath) {
                logger.warning("Model verification blocked symlink version=\(version.rawValue, privacy: .public)")
                return .tampered(
                    reason: "Unexpected symbolic link inside model directory.",
                    mismatchedPaths: [relativePath]
                )
            } catch {
                return .unavailable
            }
            guard !metadata.isEmpty else { return .unavailable }

            let existingRecord = store.record(forDirectory: standardizedDir, version: version)
            let pinnedManifest = pinnedManifestProvider(version)

            if !forceFullHash, let record = existingRecord {
                let pinStillValid: Bool
                if let pinnedManifest, record.provenance == .upstreamPinned {
                    pinStillValid = record.manifest.matchesPin(pinnedManifest)
                } else {
                    pinStillValid = true
                }
                if pinStillValid, compareMetadata(expected: record.manifest.entries, actual: metadata) == .current {
                    let elapsedMs = Int(started.duration(to: .now).millisecondsDouble)
                    logger.debug("Model fast-check passed version=\(version.rawValue, privacy: .public) files=\(record.manifest.entries.count, privacy: .public) ms=\(elapsedMs, privacy: .public)")
                    return .verified(
                        provenance: record.provenance,
                        manifestDigest: record.manifest.manifestDigest,
                        fileCount: record.manifest.entries.count,
                        fastCheckOnly: true
                    )
                }
            }

            // Full SHA-256 verification path (first import, metadata mismatch, or on-demand verify).
            let computed: ModelIntegrityManifest
            do {
                computed = try computeManifest(from: metadata, in: standardizedDir, version: version)
            } catch {
                logger.warning("Model SHA-256 computation failed version=\(version.rawValue, privacy: .public)")
                return .tampered(
                    reason: "Failed to read model files for SHA-256 verification.",
                    mismatchedPaths: []
                )
            }

            let elapsedMs = Int(started.duration(to: .now).millisecondsDouble)

            // 1. Existing trust record: detect any post-trust tampering.
            if let record = existingRecord {
                if record.provenance == .upstreamPinned, let pinnedManifest {
                    let mismatches = pinnedManifest.mismatchedPaths(against: computed)
                    if !mismatches.isEmpty {
                        logger.warning("Model integrity mismatch against upstream pin version=\(version.rawValue, privacy: .public) count=\(mismatches.count, privacy: .public) ms=\(elapsedMs, privacy: .public)")
                        return .tampered(
                            reason: "Model files differ from the verified upstream manifest.",
                            mismatchedPaths: mismatches
                        )
                    }
                }
                let mismatches = record.manifest.mismatchedPaths(against: computed)
                if !mismatches.isEmpty || record.manifest.manifestDigest != computed.manifestDigest {
                    logger.warning("Model integrity tamper detected version=\(version.rawValue, privacy: .public) mismatches=\(mismatches.count, privacy: .public) ms=\(elapsedMs, privacy: .public)")
                    return .tampered(
                        reason: "Model files were modified after verification.",
                        mismatchedPaths: mismatches
                    )
                }
                // Upgrade legacy identity fields only after comparing the original digests.
                if compareMetadata(expected: record.manifest.entries, actual: metadata) != .current {
                    var updated = record
                    updated.manifest = computed
                    store.save(updated, forDirectory: standardizedDir, version: version)
                }
                logger.info("Model SHA-256 verified version=\(version.rawValue, privacy: .public) provenance=\(record.provenance.rawValue, privacy: .public) files=\(computed.entries.count, privacy: .public) ms=\(elapsedMs, privacy: .public)")
                return .verified(
                    provenance: record.provenance,
                    manifestDigest: computed.manifestDigest,
                    fileCount: computed.entries.count,
                    fastCheckOnly: false
                )
            }

            // 2. First import with an embedded upstream pin.
            if let pinnedManifest {
                let mismatches = pinnedManifest.mismatchedPaths(against: computed)
                if mismatches.isEmpty {
                    let record = ModelIntegrityRecord(
                        directoryPath: standardizedDir.path,
                        modelVersion: version.rawValue,
                        provenance: .upstreamPinned,
                        manifest: computed,
                        trustedAt: Date()
                    )
                    store.save(record, forDirectory: standardizedDir, version: version)
                    logger.info("Model upstream pin verified version=\(version.rawValue, privacy: .public) files=\(computed.entries.count, privacy: .public) ms=\(elapsedMs, privacy: .public)")
                    return .verified(
                        provenance: .upstreamPinned,
                        manifestDigest: computed.manifestDigest,
                        fileCount: computed.entries.count,
                        fastCheckOnly: false
                    )
                } else {
                    let hasSidecar = FileManager.default.fileExists(
                        atPath: standardizedDir.appendingPathComponent(Self.sidecarManifestFilename).path
                    )
                    logger.info("Model differs from upstream pin; surfacing as unverified custom variant version=\(version.rawValue, privacy: .public) files=\(computed.entries.count, privacy: .public) ms=\(elapsedMs, privacy: .public)")
                    return .unverifiedCustom(fileCount: computed.entries.count, hasSidecarManifest: hasSidecar)
                }
            }

            // 3. First import with an offline sidecar manifest (`kalam-manifest.json`).
            let sidecarURL = standardizedDir.appendingPathComponent(Self.sidecarManifestFilename)
            if FileManager.default.fileExists(atPath: sidecarURL.path) {
                guard let sidecarData = try? Data(contentsOf: sidecarURL),
                      let sidecar = try? JSONDecoder().decode(ModelIntegrityManifest.self, from: sidecarData) else {
                    return .tampered(
                        reason: "Local manifest kalam-manifest.json is invalid or unreadable.",
                        mismatchedPaths: [Self.sidecarManifestFilename]
                    )
                }
                let mismatches = sidecar.mismatchedPaths(against: computed)
                if !mismatches.isEmpty {
                    logger.warning("Model sidecar manifest mismatch version=\(version.rawValue, privacy: .public) mismatches=\(mismatches.count, privacy: .public) ms=\(elapsedMs, privacy: .public)")
                    return .tampered(
                        reason: "Model files do not match kalam-manifest.json.",
                        mismatchedPaths: mismatches
                    )
                }
                let record = ModelIntegrityRecord(
                    directoryPath: standardizedDir.path,
                    modelVersion: version.rawValue,
                    provenance: .customLocalVariant,
                    manifest: computed,
                    trustedAt: Date()
                )
                store.save(record, forDirectory: standardizedDir, version: version)
                logger.info("Model sidecar manifest verified version=\(version.rawValue, privacy: .public) files=\(computed.entries.count, privacy: .public) ms=\(elapsedMs, privacy: .public)")
                return .verified(
                    provenance: .customLocalVariant,
                    manifestDigest: computed.manifestDigest,
                    fileCount: computed.entries.count,
                    fastCheckOnly: false
                )
            }

            // 4. First import without upstream pin or sidecar: Trust-On-First-Import (TOFU).
            let record = ModelIntegrityRecord(
                directoryPath: standardizedDir.path,
                modelVersion: version.rawValue,
                provenance: .customLocalVariant,
                manifest: computed,
                trustedAt: Date()
            )
            store.save(record, forDirectory: standardizedDir, version: version)
            logger.info("Model TOFU fingerprint recorded version=\(version.rawValue, privacy: .public) files=\(computed.entries.count, privacy: .public) ms=\(elapsedMs, privacy: .public)")
            return .verified(
                provenance: .customLocalVariant,
                manifestDigest: computed.manifestDigest,
                fileCount: computed.entries.count,
                fastCheckOnly: false
            )
        }
    }

    private func computeManifest(in directory: URL, version: ASRModelVersion) throws -> ModelIntegrityManifest {
        try computeManifest(in: directory, modelKey: version.rawValue)
    }

    private func computeManifest(in directory: URL, modelKey: String) throws -> ModelIntegrityManifest {
        let metadata = try collectFileMetadata(in: directory)
        return try computeManifest(from: metadata, in: directory, modelKey: modelKey)
    }

    private func computeManifest(
        from metadata: [FileMetadata],
        in directory: URL,
        version: ASRModelVersion
    ) throws -> ModelIntegrityManifest {
        try computeManifest(from: metadata, in: directory, modelKey: version.rawValue)
    }

    private func computeManifest(
        from metadata: [FileMetadata],
        in directory: URL,
        modelKey: String
    ) throws -> ModelIntegrityManifest {
        let entries = try metadata.map { item in
            let fileURL = directory.appendingPathComponent(item.relativePath)
            let digest = try hashFile(fileURL)
            return ModelIntegrityManifest.Entry(
                relativePath: item.relativePath,
                sha256: digest,
                byteCount: item.byteCount,
                modificationTimeIntervalSince1970: item.modificationTimeIntervalSince1970,
                fileID: item.fileID, changeSeconds: item.changeSeconds, changeNanoseconds: item.changeNanoseconds
            )
        }
        return ModelIntegrityManifest.make(modelVersion: modelKey, entries: entries)
    }

    /// Fast metadata-only status check for an auxiliary model requiring an exact upstream pin.
    func fastPinnedStatus(
        modelDirectory: URL,
        libraryURL: URL?,
        modelKey: String,
        pinnedManifest: ModelIntegrityManifest
    ) -> ModelIntegrityStatus {
        withOptionalSecurityScopedAccess(libraryURL) {
            let standardizedDir = modelDirectory.standardizedFileURL
            if Self.hasUnsafePath(standardizedDir, under: libraryURL) {
                logger.warning("Auxiliary model verification blocked root symlink count=1")
                return .tampered(
                    reason: "Unexpected symbolic link at model directory root.",
                    mismatchedPaths: [standardizedDir.lastPathComponent]
                )
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: standardizedDir.path, isDirectory: &isDir), isDir.boolValue else {
                return .unavailable
            }
            let metadata: [FileMetadata]
            do {
                metadata = try collectFileMetadata(in: standardizedDir)
            } catch EnumerationError.symlinkDetected(let relativePath) {
                return .tampered(
                    reason: "Unexpected symbolic link inside model directory.",
                    mismatchedPaths: [relativePath]
                )
            } catch {
                return .unavailable
            }
            guard !metadata.isEmpty else { return .unavailable }

            guard let record = store.record(forDirectory: standardizedDir, modelKey: modelKey),
                  record.provenance == .upstreamPinned,
                  record.manifest.matchesPin(pinnedManifest) else {
                return .unverifiedCustom(fileCount: metadata.count, hasSidecarManifest: false)
            }

            switch compareMetadata(expected: record.manifest.entries, actual: metadata) {
            case .legacy:
                return .needsVerification
            case .changed(let paths):
                return .tampered(reason: "Model files changed on disk since last verification.", mismatchedPaths: paths)
            case .current:
                return .verified(
                    provenance: .upstreamPinned,
                    manifestDigest: record.manifest.manifestDigest,
                    fileCount: record.manifest.entries.count,
                    fastCheckOnly: true
                )
            }
        }
    }

    /// Strict verification for an auxiliary model that must match an upstream-pinned SHA-256 manifest.
    /// Never falls back to TOFU: any mismatch or symlink returns `.tampered`.
    func verifyPinnedAuxiliary(
        modelDirectory: URL,
        libraryURL: URL?,
        modelKey: String,
        pinnedManifest: ModelIntegrityManifest,
        forceFullHash: Bool
    ) -> ModelIntegrityStatus {
        let started = ContinuousClock.now
        return withOptionalSecurityScopedAccess(libraryURL) {
            let standardizedDir = modelDirectory.standardizedFileURL
            if Self.hasUnsafePath(standardizedDir, under: libraryURL) {
                logger.warning("Auxiliary model verification blocked root symlink count=1")
                return .tampered(
                    reason: "Unexpected symbolic link at model directory root.",
                    mismatchedPaths: [standardizedDir.lastPathComponent]
                )
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: standardizedDir.path, isDirectory: &isDir), isDir.boolValue else {
                return .unavailable
            }
            let metadata: [FileMetadata]
            do {
                metadata = try collectFileMetadata(in: standardizedDir)
            } catch EnumerationError.symlinkDetected(let relativePath) {
                logger.warning("Auxiliary model verification blocked symlink count=1")
                return .tampered(
                    reason: "Unexpected symbolic link inside model directory.",
                    mismatchedPaths: [relativePath]
                )
            } catch {
                return .unavailable
            }
            guard !metadata.isEmpty else { return .unavailable }

            let existingRecord = store.record(forDirectory: standardizedDir, modelKey: modelKey)
            if !forceFullHash,
               let record = existingRecord,
               record.provenance == .upstreamPinned,
               record.manifest.matchesPin(pinnedManifest),
               compareMetadata(expected: record.manifest.entries, actual: metadata) == .current {
                return .verified(
                    provenance: .upstreamPinned,
                    manifestDigest: record.manifest.manifestDigest,
                    fileCount: record.manifest.entries.count,
                    fastCheckOnly: true
                )
            }

            let computed: ModelIntegrityManifest
            do {
                computed = try computeManifest(from: metadata, in: standardizedDir, modelKey: modelKey)
            } catch {
                return .tampered(
                    reason: "Failed to read model files for SHA-256 verification.",
                    mismatchedPaths: []
                )
            }

            let elapsedMs = Int(started.duration(to: .now).millisecondsDouble)
            let mismatches = pinnedManifest.mismatchedPaths(against: computed)
            guard mismatches.isEmpty else {
                logger.warning("Auxiliary model integrity mismatch count=\(mismatches.count, privacy: .public) ms=\(elapsedMs, privacy: .public)")
                return .tampered(
                    reason: "Model files differ from the verified upstream Hex manifest.",
                    mismatchedPaths: mismatches
                )
            }

            let record = ModelIntegrityRecord(
                directoryPath: standardizedDir.path,
                modelVersion: modelKey,
                provenance: .upstreamPinned,
                manifest: computed,
                trustedAt: Date()
            )
            store.save(record, forDirectory: standardizedDir, modelKey: modelKey)
            logger.info("Auxiliary model SHA-256 verified files=\(computed.entries.count, privacy: .public) ms=\(elapsedMs, privacy: .public)")
            return .verified(
                provenance: .upstreamPinned,
                manifestDigest: computed.manifestDigest,
                fileCount: computed.entries.count,
                fastCheckOnly: false
            )
        }
    }

    // The locally compiled output is device-specific. Only record a baseline
    // immediately after compiling a verified source. Never adopt an orphan.
    func recordCompiledBundle(_ url: URL, sourceDigest: String) throws {
        let key = "compiled-" + sourceDigest
        let manifest = try compiledManifest(url, key: key)
        store.save(.init(directoryPath: url.path, modelVersion: key, provenance: .customLocalVariant,
                         manifest: manifest, trustedAt: Date()), forDirectory: url, modelKey: key)
    }

    func matchesCompiledBundle(_ url: URL, sourceDigest: String) -> Bool {
        let key = "compiled-" + sourceDigest
        guard let record = store.record(forDirectory: url, modelKey: key),
              let current = try? compiledManifest(url, key: key) else { return false }
        return current.matchesPin(record.manifest)
    }

    private func compiledManifest(_ url: URL, key: String) throws -> ModelIntegrityManifest {
        guard !Self.hasUnsafePath(url, under: nil) else { throw CocoaError(.fileReadCorruptFile) }
        let metadata = try collectFileMetadata(in: url, ignoreDownloadFiles: false)
        guard !metadata.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return try computeManifest(from: metadata, in: url, modelKey: key)
    }

    private func collectFileMetadata(in directory: URL, ignoreDownloadFiles: Bool = true) throws -> [FileMetadata] {
        let fm = FileManager.default
        let standardizedRoot = directory.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = standardizedRoot.path.hasSuffix("/") ? standardizedRoot.path : standardizedRoot.path + "/"
        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .contentModificationDateKey,
        ]
        var enumerationFailed = false
        guard let enumerator = fm.enumerator(
            at: standardizedRoot,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, _ in enumerationFailed = true; return false }
        ) else {
            throw EnumerationError.unreadableDirectory
        }

        var items: [FileMetadata] = []
        for case let fileURL as URL in enumerator {
            let filename = fileURL.lastPathComponent
            let values = try fileURL.resourceValues(forKeys: Set(keys))
            let fullPath = fileURL.standardizedFileURL.path
            let relPath = fullPath.hasPrefix(rootPrefix)
                ? String(fullPath.dropFirst(rootPrefix.count))
                : filename
            if values.isSymbolicLink == true {
                throw EnumerationError.symlinkDetected(relativePath: relPath.isEmpty ? filename : relPath)
            }
            if ignoreDownloadFiles, Self.ignoredFilenames.contains(filename) {
                if values.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            if ignoreDownloadFiles, values.isDirectory == true, Self.ignoredDirectoryNames.contains(filename) {
                enumerator.skipDescendants()
                continue
            }
            guard values.isRegularFile == true else { continue }
            var info = stat()
            guard lstat(fileURL.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
                throw EnumerationError.unreadableDirectory
            }
            let byteCount = UInt64(info.st_size)
            let mtime = values.contentModificationDate?.timeIntervalSince1970
            items.append(FileMetadata(
                relativePath: relPath,
                byteCount: byteCount,
                modificationTimeIntervalSince1970: mtime,
                fileID: info.st_ino, changeSeconds: Int64(info.st_ctimespec.tv_sec),
                changeNanoseconds: info.st_ctimespec.tv_nsec
            ))
        }
        guard !enumerationFailed else { throw EnumerationError.unreadableDirectory }
        return items.sorted { $0.relativePath < $1.relativePath }
    }

    private enum Freshness: Equatable {
        case current, legacy, changed([String])
    }

    private func compareMetadata(
        expected: [ModelIntegrityManifest.Entry],
        actual: [FileMetadata]
    ) -> Freshness {
        guard Set(expected.map(\.relativePath)).count == expected.count,
              Set(actual.map(\.relativePath)).count == actual.count else {
            return .changed(["duplicate path"])
        }
        var missingMetadata = false
        let expectedByPath = Dictionary(uniqueKeysWithValues: expected.map { ($0.relativePath, $0) })
        let actualByPath = Dictionary(uniqueKeysWithValues: actual.map { ($0.relativePath, $0) })
        let allPaths = Set(expectedByPath.keys).union(actualByPath.keys).sorted()
        var mismatches: [String] = []
        for path in allPaths {
            guard let e = expectedByPath[path], let a = actualByPath[path] else {
                mismatches.append(path)
                continue
            }
            if e.fileID == nil || e.changeSeconds == nil || e.changeNanoseconds == nil {
                missingMetadata = true
            }
            if e.byteCount != a.byteCount || (e.fileID != nil && e.fileID != a.fileID) ||
                (e.changeSeconds != nil && e.changeSeconds != a.changeSeconds) ||
                (e.changeNanoseconds != nil && e.changeNanoseconds != a.changeNanoseconds) {
                mismatches.append(path)
                continue
            }
            if let expectedTime = e.modificationTimeIntervalSince1970,
               let actualTime = a.modificationTimeIntervalSince1970 {
                if abs(expectedTime - actualTime) > 0.001 {
                    mismatches.append(path)
                }
            } else if e.modificationTimeIntervalSince1970 != nil {
                mismatches.append(path)
            } else if a.modificationTimeIntervalSince1970 != nil {
                missingMetadata = true
            }
        }
        if !mismatches.isEmpty { return .changed(mismatches) }
        return missingMetadata ? .legacy : .current
    }

    private func withOptionalSecurityScopedAccess<T>(_ libraryURL: URL?, _ work: () throws -> T) rethrows -> T {
        if let libraryURL {
            return try ModelsConfiguration.withSecurityScopedAccess(to: libraryURL, work)
        }
        return try work()
    }

    static func streamingSHA256Hex(for fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            // FileHandle can leave each read buffer in the caller's autorelease
            // pool until the whole model has been checked. Drain it per read.
            let chunk = try autoreleasepool { try handle.read(upToCount: streamChunkSize) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
