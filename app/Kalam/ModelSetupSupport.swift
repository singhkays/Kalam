import AppKit
import Foundation
@preconcurrency import FluidAudio

enum SystemSettingsDestination {
    case accessibility
    case microphone

    var deepLinkURLs: [String] {
        switch self {
        case .accessibility:
            return [
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
                "x-apple.systempreferences:com.apple.Settings.PrivacySecurity.extension?Privacy_Accessibility",
            ]
        case .microphone:
            return [
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
                "x-apple.systempreferences:com.apple.Settings.PrivacySecurity.extension?Privacy_Microphone",
            ]
        }
    }
}

enum SystemSettingsNavigator {
    @MainActor
    static var openURL: (URL) -> Bool = { url in
        NSWorkspace.shared.open(url)
    }

    @MainActor
    @discardableResult
    static func open(_ destination: SystemSettingsDestination) -> Bool {
        for deepLinkURL in destination.deepLinkURLs {
            if let deepLink = URL(string: deepLinkURL), openURL(deepLink) {
                return true
            }
        }
        if let fallback = URL(string: "x-apple.systempreferences:") {
            return openURL(fallback)
        }
        return false
    }
}

enum ModelSetupSupport {
    static let huggingFaceInstallCommand = "brew install hf"

    @discardableResult
    @MainActor
    static func openModelLibraryFolder(_ url: URL) -> Bool {
        ModelsConfiguration.withSecurityScopedAccess(to: url) {
            NSWorkspace.shared.open(url)
        }
    }

    static func downloadCommand(for version: ASRModelVersion, config: ModelsConfiguration) -> String {
        downloadCommand(for: version, libraryURL: config.modelLibraryURL)
    }

    static func downloadCommand(for version: ASRModelVersion, libraryURL: URL?) -> String {
        let basePath = libraryURL?.standardizedFileURL.path ?? "<SELECTED_FOLDER>"
        let destination = shellQuote("\(basePath)/\(version.repositoryRootFolderName)")
        if let subPath = version.repository.subPath {
            let includes = requiredModelFiles(for: version)
                .map { name in
                    if name.hasSuffix(".mlmodelc") {
                        return "  --include \"\(subPath)/\(name)/*\" \\"
                    }
                    return "  --include \"\(subPath)/\(name)\" \\"
                }
                .joined(separator: "\n")
            return """
            hf download \(version.repository.remotePath) \\
            \(includes)
              --local-dir \(destination)
            """
        }
        let includes = version.requiredModelDirectoryNames
            .map { "  --include \"\($0)/*\" \\" }
            .joined(separator: "\n")
        return """
        hf download \(version.repository.remotePath) \\
        \(includes)
          --include "*vocab.json" \\
          --local-dir \(destination)
        """
    }

    static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    static func installedModelVersions(in config: ModelsConfiguration) -> [ASRModelVersion] {
        config.installedVersions
    }

    static func onboardingAvailability(
        for selection: ASRModelSelection,
        availability: (ASRModelVersion, URL?) -> ASRModelAvailability = ModelsConfiguration.availability(for:libraryURL:)
    ) -> (selected: ASRModelAvailability, installed: [ASRModelVersion]) {
        let selected = availability(selection.version, selection.library)
        let installed = ASRModelVersion.allCases.filter { version in
            (version == selection.version ? selected : availability(version, selection.library)).isInstalled
        }
        return (selected, installed)
    }

    // MARK: - Per-file manifest (v3 adoption, Task 6)

    /// The exact file set validated on disk, derived from FluidAudio's public
    /// `ModelNames` definitions so the UI can never drift from the validator.
    static func requiredModelFiles(for version: ASRModelVersion) -> [String] {
        switch version.engineFamily {
        case .parakeetTDT:
            guard let faVersion = version.fluidAudioVersion else { return [] }
            var files: Set<String>
            if faVersion == .ultra {
                files = ModelNames.ASR.requiredModelsV3()
            } else if faVersion.hasFusedEncoder {
                files = ModelNames.ASR.requiredModelsFused
            } else {
                files = ModelNames.ASR.requiredModels
            }
            files.insert(ModelNames.ASR.vocabularyFile)
            return files.sorted()
        case .cohereTranscribe:
            return ModelNames.CohereTranscribe.requiredModelsWithWordTimestamps.sorted()
        }
    }

    /// Inspect the same model directory the loader uses, inside the selected
    /// library's security scope.
    static func modelFileManifest(
        for version: ASRModelVersion,
        libraryURL: URL?,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> [ASRModelFileEntry] {
        guard let libraryURL else { return [] }
        let directory = version.directory(in: libraryURL)
        return ModelsConfiguration.withSecurityScopedAccess(to: libraryURL) {
            requiredModelFiles(for: version).map { name in
                ASRModelFileEntry(
                    name: name,
                    isPresent: fileExists(directory.appendingPathComponent(name).path)
                )
            }
        }
    }

    /// Availability refined with per-file knowledge: distinguishes a partial
    /// download (some files arrived) from an invalid folder (none did).
    static func refinedAvailability(
        base: ASRModelAvailability,
        manifest: [ASRModelFileEntry]
    ) -> ASRModelAvailability {
        switch base {
        case .invalidModelFolder(let expectedPath):
            let missing = manifest.filter { !$0.isPresent }.map(\.name)
            guard manifest.count > missing.count else { return base }
            return .partial(
                expectedPath: expectedPath,
                missing: missing,
                total: manifest.count
            )
        default:
            return base
        }
    }

    static func normalizedSelectedModel(in config: ModelsConfiguration) -> ModelsConfiguration {
        // Keep multilingual choices selected so setup can show their download command.
        guard !config.asrVersion.isMultilingual else { return config }
        let installed = installedModelVersions(in: config)
        guard !installed.isEmpty else { return config }
        guard !config.availability(for: config.asrVersion).isInstalled, let firstInstalled = installed.first else {
            return config
        }

        var updated = config
        updated.asrVersion = firstInstalled
        return updated
    }

    static func loadPersistedNormalizedSelectedModel(from defaults: UserDefaults = .standard) -> ModelsConfiguration {
        let loaded = ModelsConfiguration.load(from: defaults)
        let normalized = normalizedSelectedModel(in: loaded)
        if normalized != loaded {
            // Persist the promotion (e.g. v2 -> Ultra when only Ultra is installed) so every
            // subsequent plain load sees the same selection. Mirrors the existing
            // load-side-effect pattern for stale bookmark refresh.
            normalized.save(to: defaults)
        }
        return normalized
    }

    static func selectedModelRepoDisplayName(for currentURL: URL?) -> String? {
        matchedRepoInfo(for: currentURL)?.displayName
    }

    static func suggestedLibraryFolder(forRepoFolder url: URL) -> URL {
        let standardized = url.standardizedFileURL
        let levels = matchedRepoInfo(for: standardized)?.levelsUp ?? 1
        var result = standardized
        for _ in 0..<levels {
            result = result.deletingLastPathComponent()
        }
        return result
    }

    private static func matchedRepoInfo(for currentURL: URL?) -> (displayName: String, levelsUp: Int)? {
        guard let standardized = currentURL?.standardizedFileURL else { return nil }
        let last = standardized.lastPathComponent
        let parent = standardized.deletingLastPathComponent().lastPathComponent
        let twoComponents = parent.isEmpty ? last : "\(parent)/\(last)"

        for version in ASRModelVersion.allCases where version.repository.subPath != nil {
            if version.repositoryFolderName == twoComponents {
                return (version.displayName, 2)
            }
        }
        if last == Repo.parakeetV3.folderName {
            return ("Parakeet TDT v3", 1)
        }
        if let version = ASRModelVersion.allCases.first(where: { $0.repositoryRootFolderName == last }) {
            return (version.displayName, 1)
        }
        return nil
    }

    @MainActor
    static func chooseModelLibraryFolder(currentURL: URL?, completion: @escaping (URL?) -> Void) {
        let panel = NSOpenPanel()
        panel.prompt = "Choose Folder"
        panel.message = "Select the folder that will contain your local speech model directories."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let currentURL {
            panel.directoryURL = currentURL
        }

        panel.begin { response in
            completion(response == .OK ? panel.url : nil)
        }
    }

    static func applyingModelLibraryFolder(_ folderURL: URL?, to config: ModelsConfiguration) throws -> ModelsConfiguration {
        var updated = config
        try updated.setModelLibraryURL(folderURL)
        return normalizedSelectedModel(in: updated)
    }

    @discardableResult
    static func verifyInstalledModelsOnImport(
        in config: ModelsConfiguration,
        verifier: ModelIntegrityVerifier = .shared
    ) -> [ASRModelVersion: ModelIntegrityStatus] {
        guard let libraryURL = config.modelLibraryURL else { return [:] }
        return verifier.verifyLibraryOnImport(libraryURL: libraryURL, config: config)
    }
}

extension Notification.Name {
    // A launch result refreshes status only. A user repair can also request a retry.
    static let modelIntegrityDidCheck = Notification.Name("modelIntegrityDidCheck")
    static let modelIntegrityDidChange = Notification.Name("modelIntegrityDidChange")
}
