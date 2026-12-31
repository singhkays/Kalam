import Foundation
@preconcurrency import FluidAudio
import KalamTextEngine

// MARK: - ASR Engine Family

public enum ASREngineFamily: Equatable, Sendable {
    case parakeetTDT
    case cohereTranscribe
}

// MARK: - ASR Model Version

public enum ASRModelVersion: String, CaseIterable, Identifiable, Sendable {
    case v2 = "v2"
    case ultra
    case tdtCtc110m = "110m"
    case cohere2Nano = "cohere-2.0-nano"
    
    public var id: String { rawValue }
    
    public var displayName: String {
        switch self {
        case .v2:
            return "Parakeet TDT v2 (English-only)"
        case .ultra:
            return "Parakeet Ultra (Multilingual)"
        case .tdtCtc110m:
            return "Parakeet TDT-CTC 110M (Lightweight)"
        case .cohere2Nano:
            return "Cohere Transcribe 2.0 Nano (14 Languages)"
        }
    }

    public var description: String {
        switch self {
        case .v2:
            return "English only • Default model"
        case .ultra:
            return "25 European languages"
        case .tdtCtc110m:
            return "Fastest • Lower memory usage • 3.6% WER"
        case .cohere2Nano:
            return "14 languages incl. Arabic, Chinese, Japanese, Korean, Vietnamese • Auto-detect"
        }
    }

    public var engineFamily: ASREngineFamily {
        switch self {
        case .v2, .ultra, .tdtCtc110m:
            return .parakeetTDT
        case .cohere2Nano:
            return .cohereTranscribe
        }
    }
    
    public var fluidAudioVersion: AsrModelVersion? {
        switch self {
        case .v2:
            return .v2
        case .ultra:
            return .ultra
        case .tdtCtc110m:
            return .tdtCtc110m
        case .cohere2Nano:
            return nil
        }
    }
    
    public var modelSize: String {
        switch self {
        case .v2: return "~450 MB"
        case .ultra: return "~630 MB"
        case .tdtCtc110m: return "~220 MB"
        case .cohere2Nano: return "~560 MB"
        }
    }

    var repository: Repo {
        switch self {
        case .v2: return .parakeetV2
        case .ultra: return .parakeetUltra
        case .tdtCtc110m: return .parakeetTdtCtc110m
        case .cohere2Nano: return .cohereTranscribe2NanoCoreml
        }
    }

    var repositoryFolderName: String { repository.folderName }

    var repositoryRootFolderName: String {
        repositoryFolderName.split(separator: "/").first.map(String.init) ?? repositoryFolderName
    }

    func directory(in library: URL) -> URL {
        library.appendingPathComponent(repositoryFolderName, isDirectory: true)
    }

    public static let ultraSupportedLanguages = [
        "Bulgarian", "Croatian", "Czech", "Danish", "Dutch", "English",
        "Estonian", "Finnish", "French", "German", "Greek", "Hungarian",
        "Italian", "Latvian", "Lithuanian", "Maltese", "Polish", "Portuguese",
        "Romanian", "Slovak", "Slovenian", "Spanish", "Swedish", "Russian",
        "Ukrainian",
    ]

    public static let cohereSupportedLanguages = [
        "Arabic", "Chinese", "Dutch", "English", "French", "German",
        "Greek", "Italian", "Japanese", "Korean", "Polish", "Portuguese",
        "Spanish", "Vietnamese",
    ]

    public var supportedLanguages: [String]? {
        switch self {
        case .ultra: return Self.ultraSupportedLanguages
        case .cohere2Nano: return Self.cohereSupportedLanguages
        case .v2, .tdtCtc110m: return nil
        }
    }

    public var isMultilingual: Bool {
        supportedLanguages != nil
    }

    public var supportsBatchWindowReuse: Bool {
        engineFamily == .parakeetTDT
    }

    static let ultraLanguagesKey = "models.ultraLanguages"

    static func ultraLanguages(from defaults: UserDefaults) -> Set<String> {
        Set(defaults.stringArray(forKey: ultraLanguagesKey) ?? []).intersection(ultraSupportedLanguages)
    }

    /// True for ASR models whose raw transcripts already include sentence punctuation
    /// (Parakeet 0.6b v2/Ultra and Cohere 2.0 Nano); false for unpunctuated Parakeet 110M.
    public var emitsPunctuation: Bool {
        self != .tdtCtc110m
    }

    public var requiredModelDirectoryNames: [String] {
        switch self {
        case .v2:
            return [
                "Preprocessor.mlmodelc",
                "Encoder.mlmodelc",
                "Decoder.mlmodelc",
                "JointDecision.mlmodelc",
            ]
        case .ultra:
            return [
                "Preprocessor.mlmodelc",
                "Encoder.mlmodelc",
                "Decoder.mlmodelc",
                "JointDecisionv3.mlmodelc",
            ]
        case .tdtCtc110m:
            return [
                "Preprocessor.mlmodelc",
                "Decoder.mlmodelc",
                "JointDecision.mlmodelc",
            ]
        case .cohere2Nano:
            return [
                ModelNames.CohereTranscribe.encoderV3CompiledFile,
                ModelNames.CohereTranscribe.decoderCacheExternalV4CompiledFile,
                ModelNames.CohereTranscribe.alignmentHeadCompiledFile,
            ]
        }
    }
}

enum ASRModelAvailability: Equatable, Sendable {
    case modelLibraryNotConfigured
    case missingModelFolder(expectedPath: String)
    case invalidModelFolder(expectedPath: String)
    /// Folder exists and some required files arrived, but not all (v3 adoption
    /// Task 6). `missing` names the absent files; `total` is the full manifest size.
    case partial(expectedPath: String, missing: [String], total: Int)
    case installed(path: String)

    var isInstalled: Bool {
        if case .installed = self {
            return true
        }
        return false
    }

    var statusLabel: String {
        switch self {
        case .modelLibraryNotConfigured:
            return "No library"
        case .missingModelFolder:
            return "Missing"
        case .invalidModelFolder:
            return "Invalid"
        case .partial(_, let missing, let total):
            return "\(total - missing.count)/\(total)"
        case .installed:
            return "Installed"
        }
    }
}

/// One row of the per-file model manifest (v3 adoption Task 6).
struct ASRModelFileEntry: Equatable, Sendable, Identifiable {
    let name: String
    let isPresent: Bool
    var id: String { name }
}

struct ASRModelSelection: Equatable, Sendable {
    let version: ASRModelVersion
    let library: URL?
    let ultraAlternateChunking: Bool

    static func == (lhs: ASRModelSelection, rhs: ASRModelSelection) -> Bool {
        lhs.version == rhs.version
            && lhs.ultraAlternateChunking == rhs.ultraAlternateChunking
            && lhs.library?.standardizedFileURL == rhs.library?.standardizedFileURL
    }
}

// MARK: - Models Configuration

struct ModelsConfiguration: Equatable, Sendable {
    typealias BookmarkResolver = (Data) throws -> (url: URL, isStale: Bool)
    typealias BookmarkCreator = (URL) throws -> Data

    static let defaults = ModelsConfiguration(
        asrVersion: .v2,
        modelLibraryBookmarkData: nil,
        textCleanup: .defaults
    )
    
    var asrVersion: ASRModelVersion
    var modelLibraryBookmarkData: Data?
    var textCleanup: TextCleanupConfiguration
    var ultraAlternateChunking = false
    
    private static let userDefaultsASRVersionKey = "models.asrVersion"
    private static let userDefaultsUltraAlternateChunkingKey = "models.ultraAlternateChunking"
    // Serialize the compare-and-write with folder selection and clearing.
    // Never hold this lock during bookmark resolution or creation.
    private static let bookmarkLock = NSRecursiveLock()
    private static let userDefaultsModelLibraryBookmarkKey = "models.modelLibraryBookmark"
    
    static func load(
        from defaults: UserDefaults = .standard,
        resolveBookmark: BookmarkResolver = Self.resolveSecurityScopedBookmark,
        makeBookmark: BookmarkCreator = Self.makeSecurityScopedBookmark
    ) -> ModelsConfiguration {
        loadWithResolvedModelLibrary(
            from: defaults, resolveBookmark: resolveBookmark, makeBookmark: makeBookmark
        ).configuration
    }

    static func loadASRSelection(
        from defaults: UserDefaults = .standard,
        resolveBookmark: BookmarkResolver = Self.resolveSecurityScopedBookmark,
        makeBookmark: BookmarkCreator = Self.makeSecurityScopedBookmark
    ) -> ASRModelSelection {
        let (configuration, libraryURL) = loadWithResolvedModelLibrary(
            from: defaults, resolveBookmark: resolveBookmark, makeBookmark: makeBookmark
        )
        return configuration.asrSelection(libraryURL: libraryURL)
    }

    private static func loadWithResolvedModelLibrary(
        from defaults: UserDefaults,
        resolveBookmark: BookmarkResolver,
        makeBookmark: BookmarkCreator
    ) -> (configuration: ModelsConfiguration, libraryURL: URL?) {
        let (version, storedBookmarkData) = bookmarkLock.withLock {
            (storedVersion(in: defaults), defaults.data(forKey: userDefaultsModelLibraryBookmarkKey))
        }
        let resolvedBookmark: ResolvedModelLibraryBookmark?
        let bookmarkData: Data?
        do {
            resolvedBookmark = try storedBookmarkData.map {
                try resolveAndRenew($0, resolveBookmark: resolveBookmark, makeBookmark: makeBookmark)
            }
            bookmarkData = resolvedBookmark?.bookmarkData
        } catch {
            // An unplugged drive or temporary denial cannot establish corruption.
            // Keep the bytes for a later retry, but supply no URL to this selection.
            resolvedBookmark = nil
            bookmarkData = (error as? CocoaError)?.code == .fileReadCorruptFile ? nil : storedBookmarkData
        }
        if bookmarkData != storedBookmarkData {
            bookmarkLock.withLock {
                if defaults.data(forKey: userDefaultsModelLibraryBookmarkKey) == storedBookmarkData {
                    defaults.set(bookmarkData, forKey: userDefaultsModelLibraryBookmarkKey)
                }
            }
        }

        let configuration = ModelsConfiguration(
            asrVersion: version,
            modelLibraryBookmarkData: bookmarkData,
            textCleanup: TextCleanupConfiguration.load(from: defaults),
            ultraAlternateChunking: defaults.bool(forKey: userDefaultsUltraAlternateChunkingKey)
        )
        return (configuration, resolvedBookmark?.url)
    }

    private static func storedVersion(in defaults: UserDefaults) -> ASRModelVersion {
        let raw = defaults.string(forKey: userDefaultsASRVersionKey)
        if raw == "v3" {
            defaults.set(ASRModelVersion.ultra.rawValue, forKey: userDefaultsASRVersionKey)
            return .ultra
        }
        return raw.flatMap(ASRModelVersion.init(rawValue:)) ?? Self.defaults.asrVersion
    }

    static func select(_ version: ASRModelVersion, in defaults: UserDefaults = .standard) {
        bookmarkLock.withLock { defaults.set(version.rawValue, forKey: userDefaultsASRVersionKey) }
    }

    static func setAlternateChunking(_ enabled: Bool, in defaults: UserDefaults) {
        defaults.set(enabled, forKey: userDefaultsUltraAlternateChunkingKey)
    }

    /// Folder scans and pickers can outlive the selection that initiated them.
    /// Commit only the fields they own, never a snapshot of cleanup preferences.
    func saveSelection(replacing original: Self, to defaults: UserDefaults = .standard) -> Bool {
        Self.bookmarkLock.withLock {
            guard defaults.data(forKey: Self.userDefaultsModelLibraryBookmarkKey) == original.modelLibraryBookmarkData,
                  Self.storedVersion(in: defaults) == original.asrVersion else { return false }
            if modelLibraryBookmarkData != original.modelLibraryBookmarkData {
                defaults.set(modelLibraryBookmarkData, forKey: Self.userDefaultsModelLibraryBookmarkKey)
            }
            if asrVersion != original.asrVersion {
                defaults.set(asrVersion.rawValue, forKey: Self.userDefaultsASRVersionKey)
            }
            return true
        }
    }

    func save(to defaults: UserDefaults = .standard) {
        Self.bookmarkLock.withLock {
            defaults.set(asrVersion.rawValue, forKey: Self.userDefaultsASRVersionKey)
            defaults.set(modelLibraryBookmarkData, forKey: Self.userDefaultsModelLibraryBookmarkKey)
        }
        defaults.set(ultraAlternateChunking, forKey: Self.userDefaultsUltraAlternateChunkingKey)
        textCleanup.save(to: defaults)
    }

    var modelLibraryURL: URL? {
        Self.resolveModelLibraryURL(from: modelLibraryBookmarkData)
    }

    var asrSelection: ASRModelSelection {
        asrSelection(libraryURL: modelLibraryURL)
    }

    private func asrSelection(libraryURL: URL?) -> ASRModelSelection {
        ASRModelSelection(
            version: asrVersion,
            library: libraryURL,
            ultraAlternateChunking: asrVersion == .ultra && ultraAlternateChunking
        )
    }

    /// Drops the stored security-scoped bookmark — the POINTER to the model
    /// library, never the files themselves (2026-08-22). Used by the DEBUG
    /// onboarding reset so a rehearsal replays the model step from scratch;
    /// re-picking the folder restores everything. Not part of any production
    /// reset path.
    static func clearStoredModelLibraryBookmark(_ defaults: UserDefaults = .standard) {
        bookmarkLock.withLock { defaults.removeObject(forKey: userDefaultsModelLibraryBookmarkKey) }
    }

    mutating func setModelLibraryURL(_ url: URL?) throws {
        guard let url else {
            modelLibraryBookmarkData = nil
            return
        }
        modelLibraryBookmarkData = try Self.makeSecurityScopedBookmark(for: url)
    }

    func availability(for version: ASRModelVersion) -> ASRModelAvailability {
        Self.availability(for: version, libraryURL: modelLibraryURL)
    }

    static func availability(for version: ASRModelVersion, libraryURL: URL?) -> ASRModelAvailability {
        guard let modelLibraryURL = libraryURL else {
            return .modelLibraryNotConfigured
        }

        return Self.withSecurityScopedAccess(to: modelLibraryURL) {
            if Self.isPermissionDeniedReadingDirectory(modelLibraryURL) {
                return .modelLibraryNotConfigured
            }

            let expectedDirectory = version.directory(in: modelLibraryURL)
            let expectedPath = version.directory(in: modelLibraryURL.standardizedFileURL).path
            var isDirectory: ObjCBool = false
            let fileExists = FileManager.default.fileExists(atPath: expectedDirectory.path, isDirectory: &isDirectory)
            if !fileExists || !isDirectory.boolValue {
                return .missingModelFolder(expectedPath: expectedPath)
            }
            if Self.isPermissionDeniedReadingDirectory(expectedDirectory) {
                return .modelLibraryNotConfigured
            }

            let exists: Bool
            if let fluidVersion = version.fluidAudioVersion {
                exists = AsrModels.modelsExist(at: expectedDirectory, version: fluidVersion)
            } else {
                exists = Self.cohereModelsExist(at: expectedDirectory, version: version)
            }
            if !exists {
                // v3 adoption Task 6: refine with per-file knowledge so a half-
                // finished download reports which files are missing instead of a
                // blanket "invalid folder".
                let manifest = ModelSetupSupport.modelFileManifest(for: version, libraryURL: modelLibraryURL)
                return ModelSetupSupport.refinedAvailability(
                    base: .invalidModelFolder(expectedPath: expectedPath),
                    manifest: manifest
                )
            }

            return .installed(path: expectedPath)
        }
    }

    private static func cohereModelsExist(at directory: URL, version: ASRModelVersion) -> Bool {
        let fm = FileManager.default
        return ModelSetupSupport.requiredModelFiles(for: version).allSatisfy { name in
            let itemURL = directory.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: itemURL.path, isDirectory: &isDir) else {
                return false
            }
            if itemURL.pathExtension == "mlmodelc" {
                return isDir.boolValue
            }
            return !isDir.boolValue
        }
    }

    static func resolveModelLibraryURL(from bookmarkData: Data?) -> URL? {
        resolvedModelLibraryBookmark(from: bookmarkData)?.url
    }

    struct ResolvedModelLibraryBookmark: Equatable {
        let url: URL
        let bookmarkData: Data
    }

    static func resolvedModelLibraryBookmark(
        from bookmarkData: Data?,
        resolveBookmark: BookmarkResolver = Self.resolveSecurityScopedBookmark,
        makeBookmark: BookmarkCreator = Self.makeSecurityScopedBookmark
    ) -> ResolvedModelLibraryBookmark? {
        guard let bookmarkData else { return nil }

        return try? resolveAndRenew(bookmarkData, resolveBookmark: resolveBookmark, makeBookmark: makeBookmark)
    }

    static func resolveAndRenew(
        _ data: Data, resolveBookmark: BookmarkResolver, makeBookmark: BookmarkCreator,
        storedVolumeID: (Data) -> String? = {
            URL.resourceValues(forKeys: [.volumeUUIDStringKey], fromBookmarkData: $0)?.volumeUUIDString
        }
    ) throws -> ResolvedModelLibraryBookmark {
        let resolved = try resolveBookmark(data)
        var updated = data
        if resolved.isStale {
            updated = try withSecurityScopedAccess(to: resolved.url) {
                // An ejected volume's mount point can be recreated on the host disk.
                // A stale path alone must not transfer the user's folder selection.
                if let expected = storedVolumeID(data) {
                    let actual = try? resolved.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
                    guard actual == expected else { throw CocoaError(.fileNoSuchFile) }
                }
                return (try? makeBookmark(resolved.url)) ?? data
            }
        }
        return ResolvedModelLibraryBookmark(url: resolved.url, bookmarkData: updated)
    }

    private static func isPermissionDeniedReadingDirectory(_ url: URL) -> Bool {
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: url.path)
            return false
        } catch let error as NSError {
            return isPermissionDeniedError(error)
        }
    }

    private static func isPermissionDeniedError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoPermissionError {
            return true
        }
        if error.domain == NSPOSIXErrorDomain && (error.code == Int(EPERM) || error.code == Int(EACCES)) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isPermissionDeniedError(underlying)
        }
        return false
    }

    private static func resolveSecurityScopedBookmark(_ bookmarkData: Data) throws -> (url: URL, isStale: Bool) {
        var stale = false
        let url = try URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )
        return (url, stale)
    }

    private static func makeSecurityScopedBookmark(for url: URL) throws -> Data {
        try url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    static func withSecurityScopedAccess<T>(to url: URL, _ operation: () throws -> T) rethrows -> T {
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try operation()
    }

    static func withSecurityScopedAccess<T>(to url: URL, _ operation: () async throws -> T) async rethrows -> T {
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try await operation()
    }
}

extension ModelsConfiguration {
    var installedVersions: [ASRModelVersion] {
        ASRModelVersion.allCases.filter { availability(for: $0).isInstalled }
    }
}

// MARK: - Notification

extension Notification.Name {
    static let modelsConfigurationDidChange = Notification.Name("modelsConfigurationDidChange")
}
