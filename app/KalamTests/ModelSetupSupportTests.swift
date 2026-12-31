import XCTest
@testable import Kalam_test
import FluidAudio

@MainActor
final class ModelSetupSupportTests: XCTestCase {
    func testConcurrentFolderAndSelectionSurviveLateNormalization() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var newer = ModelsConfiguration.defaults
        try newer.setModelLibraryURL(folder)
        newer.asrVersion = .cohere2Nano
        newer.ultraAlternateChunking = true
        let selected = ModelSetupSupport.loadPersistedNormalizedSelectedModel(from: defaults) { original in
            newer.save(to: self.defaults)
            var stale = original
            stale.asrVersion = .ultra
            return stale
        }
        XCTAssertEqual(ModelsConfiguration.load(from: defaults), newer)
        XCTAssertEqual(selected, newer)
    }

    func testMissingVolumeKeepsBookmarkThroughSettingsSaveAndRemount() throws {
        let key = "models.modelLibraryBookmark"
        var base = ModelsConfiguration.defaults
        try base.setModelLibraryURL(FileManager.default.temporaryDirectory)
        let original = try XCTUnwrap(base.modelLibraryBookmarkData)
        defaults.set(original, forKey: key)
        let offline = ModelsConfiguration.loadASRSelection(from: defaults, resolveBookmark: { _ in
            throw CocoaError(.fileReadNoPermission)
        })
        XCTAssertNil(offline.library)
        XCTAssertEqual(defaults.data(forKey: key), original)
        var config = ModelsConfiguration.load(from: defaults, resolveBookmark: { _ in
            throw CocoaError(.fileNoSuchFile)
        }, makeBookmark: { _ in XCTFail("Cannot renew an absent folder"); return Data() })
        XCTAssertEqual(defaults.data(forKey: key), original)
        config.asrVersion = .ultra
        config.save(to: defaults)
        XCTAssertEqual(defaults.data(forKey: key), original)
        XCTAssertNotNil(ModelsConfiguration.load(from: defaults).modelLibraryURL)
        var cleared = config
        try cleared.setModelLibraryURL(nil)
        XCTAssertTrue(cleared.saveSelection(replacing: config, to: defaults))
        XCTAssertNil(defaults.data(forKey: key))
    }

    func testStaleFolderOnDifferentVolumeCannotReplaceModelBookmark() throws {
        let folder = FileManager.default.temporaryDirectory
        let current = try XCTUnwrap(folder.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        let original = Data([1])
        let renewed = Data([2])
        let otherVolume = UUID().uuidString
        for (saved, shouldRenew) in [(otherVolume, false), (current, true)] {
            var renewals = 0
            let resolved = try? ModelsConfiguration.resolveAndRenew(
                original,
                resolveBookmark: { _ in (folder, true) },
                makeBookmark: { _ in renewals += 1; return renewed },
                storedVolumeID: { _ in saved }
            )
            XCTAssertEqual(renewals, shouldRenew ? 1 : 0)
            XCTAssertEqual(resolved?.bookmarkData, shouldRenew ? renewed : nil)
        }
    }

    func testRenewalPreservesResolvedBookmarkAndConcurrentSelection() {
        let key = "models.modelLibraryBookmark"
        let folder = FileManager.default.temporaryDirectory
        let original = Data([1]), refreshed = Data([2]), newer = Data([3])
        for replace in [false, true] {
            for fail in [false, true] {
                defaults.set(original, forKey: key)
                let selection = ModelsConfiguration.loadASRSelection(from: defaults, resolveBookmark: { _ in
                    (folder, true)
                }, makeBookmark: { _ in
                    if replace { self.defaults.set(newer, forKey: key) }
                    if fail { throw CocoaError(.fileWriteUnknown) }
                    return refreshed
                })
                XCTAssertEqual(selection.library, folder)
                XCTAssertEqual(defaults.data(forKey: key), replace ? newer : (fail ? original : refreshed))
            }
        }
    }

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "ModelSetupSupportTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        SystemSettingsNavigator.openURL = { url in
            NSWorkspace.shared.open(url)
        }
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testDownloadCommandTargetsSelectedFolder() throws {
        let folderURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)

        var config = ModelsConfiguration.defaults
        try config.setModelLibraryURL(folderURL)

        let command = ModelSetupSupport.downloadCommand(for: .v2, config: config)

        XCTAssertTrue(command.contains("hf download FluidInference/parakeet-tdt-0.6b-v2-coreml"))
        XCTAssertTrue(command.contains("--local-dir '\(folderURL.path)/parakeet-tdt-0.6b-v2'"))
        XCTAssertTrue(command.contains("--include \"JointDecision.mlmodelc/*\""))
    }

    func testDownloadCommandShellQuotesSelectedFolderPath() throws {
        let folderURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Kalam model 'drop' \(UUID().uuidString) ; $HOME", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folderURL) }

        var config = ModelsConfiguration.defaults
        try config.setModelLibraryURL(folderURL)

        let command = ModelSetupSupport.downloadCommand(for: .v2, config: config)
        let expectedDestination = "'\(folderURL.path.replacingOccurrences(of: "'", with: "'\\''"))/parakeet-tdt-0.6b-v2'"

        XCTAssertTrue(command.contains("--local-dir \(expectedDestination)"))
        XCTAssertFalse(command.contains("--local-dir \(folderURL.path)/parakeet-tdt-0.6b-v2"))
    }

    func testDownloadCommandShellQuotesUnicodeAndLeadingHyphenPaths() throws {
        let folderURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("-模型 😀\nfolder", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folderURL) }

        var config = ModelsConfiguration.defaults
        try config.setModelLibraryURL(folderURL)

        let command = ModelSetupSupport.downloadCommand(for: .ultra, config: config)
        let expectedDestination = "'\(folderURL.path)/parakeet-ultra'"

        XCTAssertTrue(command.contains("--local-dir \(expectedDestination)"))
    }

    func testDownloadCommandUsesUltraRepositoryAndJointModel() throws {
        let folderURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)

        var config = ModelsConfiguration.defaults
        try config.setModelLibraryURL(folderURL)

        let command = ModelSetupSupport.downloadCommand(for: .ultra, config: config)

        XCTAssertTrue(command.contains("hf download FluidInference/parakeet-ultra-coreml"))
        XCTAssertTrue(command.contains("--include \"JointDecisionv3.mlmodelc/*\""))
        XCTAssertFalse(command.contains("--include \"JointDecision.mlmodelc/*\""))
    }

    func testSelectedModelRepoFolderVersionDetectsKnownRepoFolder() {
        let repoURL = URL(fileURLWithPath: "/tmp/parakeet-ultra", isDirectory: true)

        XCTAssertEqual(ModelSetupSupport.selectedModelRepoDisplayName(for: repoURL), ASRModelVersion.ultra.displayName)
        let legacyURL = URL(fileURLWithPath: "/tmp/parakeet-tdt-0.6b-v3", isDirectory: true)
        XCTAssertEqual(ModelSetupSupport.selectedModelRepoDisplayName(for: legacyURL), "Parakeet TDT v3")
    }

    func testLoadPersistedNormalizedSelectedModelPromotesInstalledVersion() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelSetupSupportTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        try ModelLayoutFixture.write(
            ModelSetupSupport.requiredModelFiles(for: .ultra),
            to: ASRModelVersion.ultra.directory(in: rootURL)
        )

        var config = ModelsConfiguration.defaults
        config.asrVersion = .v2
        try config.setModelLibraryURL(rootURL)
        config.save(to: defaults)

        let normalized = ModelSetupSupport.loadPersistedNormalizedSelectedModel(from: defaults)

        XCTAssertEqual(normalized.asrVersion, .ultra)
        XCTAssertEqual(ModelsConfiguration.load(from: defaults).asrVersion, .ultra)
    }

    func testLegacySelectionKeepsUltraSelectedWithOnlyOldModelFiles() throws {
        let (library, bookmark) = try makeLegacyModelLibrary()
        defer { try? FileManager.default.removeItem(at: library) }

        let config = ModelSetupSupport.loadPersistedNormalizedSelectedModel(from: defaults)
        let ultraFolder = library.appendingPathComponent("parakeet-ultra", isDirectory: true)

        XCTAssertEqual(config.asrVersion.rawValue, "ultra")
        XCTAssertEqual(defaults.string(forKey: "models.asrVersion"), "ultra")
        XCTAssertEqual(config.modelLibraryBookmarkData, bookmark)
        XCTAssertEqual(config.modelLibraryURL?.standardizedFileURL, library)
        XCTAssertEqual(config.installedVersions, [])
        XCTAssertEqual(config.availability(for: config.asrVersion), .missingModelFolder(expectedPath: ultraFolder.path))
        XCTAssertTrue(ModelSetupSupport.downloadCommand(for: config.asrVersion, config: config)
            .contains("hf download FluidInference/parakeet-ultra-coreml"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: library
            .appendingPathComponent("parakeet-tdt-0.6b-v3/parakeet_vocab.json").path))
    }

    func testLegacySelectionPrefersInstalledUltraWhenEnglishIsAlsoInstalled() throws {
        let (library, _) = try makeLegacyModelLibrary()
        defer { try? FileManager.default.removeItem(at: library) }

        try ModelLayoutFixture.write(
            ModelSetupSupport.requiredModelFiles(for: .v2),
            to: ASRModelVersion.v2.directory(in: library)
        )
        try ModelLayoutFixture.write(
            ModelNames.ASR.requiredModelsV3().sorted() + [ModelNames.ASR.vocabularyFile],
            to: library.appendingPathComponent("parakeet-ultra", isDirectory: true)
        )

        let config = ModelSetupSupport.loadPersistedNormalizedSelectedModel(from: defaults)
        XCTAssertEqual(config.asrVersion.rawValue, "ultra")
        XCTAssertTrue(config.availability(for: config.asrVersion).isInstalled)
        XCTAssertEqual(config.installedVersions.map(\.rawValue), ["v2", "ultra"])
        XCTAssertEqual(ModelsConfiguration.load(from: defaults).asrVersion.rawValue, "ultra")
    }

    func testSavedUltraStaysSelectedWhenOnlyEnglishIsInstalled() throws {
        let (library, _) = try makeLegacyModelLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        defaults.set("ultra", forKey: "models.asrVersion")
        try ModelLayoutFixture.write(
            ModelSetupSupport.requiredModelFiles(for: .v2),
            to: ASRModelVersion.v2.directory(in: library)
        )

        let config = ModelSetupSupport.loadPersistedNormalizedSelectedModel(from: defaults)
        XCTAssertEqual(config.asrVersion.rawValue, "ultra")
        XCTAssertEqual(config.installedVersions, [.v2])
    }

    private func makeLegacyModelLibrary() throws -> (URL, Data) {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelSetupSupportTests-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try ModelLayoutFixture.write(
            ModelNames.ASR.requiredModelsV3().sorted() + [ModelNames.ASR.vocabularyFile],
            to: library.appendingPathComponent("parakeet-tdt-0.6b-v3", isDirectory: true)
        )
        var config = ModelsConfiguration.defaults
        try config.setModelLibraryURL(library)
        let bookmark = try XCTUnwrap(config.modelLibraryBookmarkData)
        config.save(to: defaults)
        defaults.set("v3", forKey: "models.asrVersion")
        return (library, bookmark)
    }

    func testSelectionResolvesBookmarkOncePerReadAndObservesChangedPreferences() {
        let bookmark = Data([0x01])
        let rawLibrary = URL(fileURLWithPath: "/tmp/kalam-models/./sub/..", isDirectory: true)
        XCTAssertNotEqual(rawLibrary.path, rawLibrary.standardizedFileURL.path)
        defaults.set(bookmark, forKey: "models.modelLibraryBookmark")
        defaults.set("v3", forKey: "models.asrVersion")
        defaults.set(true, forKey: "models.ultraAlternateChunking")

        var resolvedData: [Data] = []
        func loadSelection() -> ASRModelSelection {
            ModelsConfiguration.loadASRSelection(from: defaults, resolveBookmark: { data in
                resolvedData.append(data)
                return (rawLibrary, false)
            })
        }

        let initial = loadSelection()
        XCTAssertEqual(resolvedData, [bookmark])
        XCTAssertEqual(initial.version, .ultra)
        XCTAssertTrue(initial.ultraAlternateChunking)
        XCTAssertEqual(initial.library?.path, rawLibrary.path)
        XCTAssertEqual(defaults.string(forKey: "models.asrVersion"), "ultra")

        let replacement = Data([0x02])
        defaults.set(replacement, forKey: "models.modelLibraryBookmark")
        defaults.set("v2", forKey: "models.asrVersion")
        let current = loadSelection()
        XCTAssertEqual(resolvedData, [bookmark, replacement])
        XCTAssertEqual(current.version, .v2)
        XCTAssertFalse(current.ultraAlternateChunking)
        XCTAssertNotEqual(initial, current)
    }

    func testSelectionRepairsStaleBookmarkAndReusesItsResolvedURL() {
        let stale = Data([0x01])
        let refreshed = Data([0x02])
        let rawLibrary = URL(fileURLWithPath: "/tmp/moved-models/./sub/..", isDirectory: true)
        defaults.set(stale, forKey: "models.modelLibraryBookmark")

        var resolvedData: [Data] = []
        var recreatedPaths: [String] = []
        func loadSelection() -> ASRModelSelection {
            ModelsConfiguration.loadASRSelection(from: defaults, resolveBookmark: { data in
                resolvedData.append(data)
                return (rawLibrary, data == stale)
            }, makeBookmark: { url in
                recreatedPaths.append(url.path)
                return refreshed
            })
        }

        XCTAssertEqual(loadSelection().library?.path, rawLibrary.path)
        XCTAssertEqual(resolvedData, [stale])
        XCTAssertEqual(recreatedPaths, [rawLibrary.path])
        XCTAssertEqual(defaults.data(forKey: "models.modelLibraryBookmark"), refreshed)

        XCTAssertEqual(loadSelection().library?.path, rawLibrary.path)
        XCTAssertEqual(resolvedData, [stale, refreshed])
        XCTAssertEqual(recreatedPaths, [rawLibrary.path])
    }

    func testOnboardingAvailabilityReusesSelectedCheckAfterLibraryMoves() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamMovedLibrary-\(UUID())", isDirectory: true)
        let original = root.appendingPathComponent("Original", isDirectory: true)
        let moved = root.appendingPathComponent("Moved", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for version: ASRModelVersion in [.v2, .ultra] {
            try ModelLayoutFixture.write(
                ModelSetupSupport.requiredModelFiles(for: version),
                to: version.directory(in: original)
            )
        }
        var config = ModelsConfiguration.defaults
        config.asrVersion = .ultra
        try config.setModelLibraryURL(original)
        config.save(to: defaults)

        let before = ModelsConfiguration.loadASRSelection(from: defaults)
        XCTAssertEqual(before.library?.standardizedFileURL.path, original.standardizedFileURL.path)
        try FileManager.default.moveItem(at: original, to: moved)

        let selection = ModelsConfiguration.loadASRSelection(from: defaults)
        let resolved = try XCTUnwrap(selection.library)
        XCTAssertEqual(resolved.standardizedFileURL.path, moved.standardizedFileURL.path)
        XCTAssertNotEqual(before, selection)

        var checkedVersions: [ASRModelVersion] = []
        let status = ModelSetupSupport.onboardingAvailability(for: selection) { version, libraryURL in
            checkedVersions.append(version)
            XCTAssertEqual(libraryURL?.path, resolved.path)
            return ModelsConfiguration.availability(for: version, libraryURL: libraryURL)
        }
        XCTAssertEqual(checkedVersions.count, ASRModelVersion.allCases.count)
        XCTAssertEqual(Set(checkedVersions), Set(ASRModelVersion.allCases))
        XCTAssertEqual(status.selected, .installed(path: ASRModelVersion.ultra.directory(in: resolved.standardizedFileURL).path))
        XCTAssertEqual(status.installed, [.v2, .ultra])
    }

    func testLoadRefreshesStaleModelLibraryBookmark() throws {
        let staleBookmark = Data([0x01, 0x02, 0x03])
        let refreshedBookmark = Data([0x04, 0x05, 0x06])
        let resolvedURL = URL(fileURLWithPath: "/tmp/kalam-models", isDirectory: true)
        let config = ModelsConfiguration(
            asrVersion: .v2,
            modelLibraryBookmarkData: staleBookmark,
            textCleanup: .defaults
        )
        config.save(to: defaults)

        let loaded = ModelsConfiguration.load(
            from: defaults,
            resolveBookmark: { data in
                XCTAssertEqual(data, staleBookmark)
                return (resolvedURL, true)
            },
            makeBookmark: { url in
                XCTAssertEqual(url, resolvedURL.standardizedFileURL)
                return refreshedBookmark
            }
        )

        XCTAssertEqual(loaded.modelLibraryBookmarkData, refreshedBookmark)
        XCTAssertEqual(defaults.data(forKey: "models.modelLibraryBookmark"), refreshedBookmark)
    }

    func testLoadClearsCorruptModelLibraryBookmark() throws {
        let invalidBookmark = Data([0x09, 0x08, 0x07])
        let config = ModelsConfiguration(
            asrVersion: .v2,
            modelLibraryBookmarkData: invalidBookmark,
            textCleanup: .defaults
        )
        config.save(to: defaults)

        let loaded = ModelsConfiguration.load(
            from: defaults,
            resolveBookmark: { _ in
                throw CocoaError(.fileReadCorruptFile)
            },
            makeBookmark: { _ in
                XCTFail("Corrupt bookmarks should not be refreshed")
                return Data()
            }
        )

        XCTAssertNil(loaded.modelLibraryBookmarkData)
        XCTAssertNil(defaults.data(forKey: "models.modelLibraryBookmark"))
    }

    func testResolvedModelLibraryBookmarkPreservesRawResolvedURLWithoutStandardization() throws {
        let initialBookmark = Data([0x10, 0x20, 0x30])
        let refreshedBookmark = Data([0x40, 0x50, 0x60])
        let rawResolvedURL = URL(fileURLWithPath: "/tmp/kalam-models/./sub/..", isDirectory: true)
        XCTAssertNotEqual(rawResolvedURL.path, rawResolvedURL.standardizedFileURL.path)

        let nonStale = try XCTUnwrap(ModelsConfiguration.resolvedModelLibraryBookmark(
            from: initialBookmark,
            resolveBookmark: { _ in (rawResolvedURL, false) },
            makeBookmark: { _ in
                XCTFail("Non-stale bookmark should not be recreated")
                return Data()
            }
        ))
        XCTAssertEqual(nonStale.url.path, rawResolvedURL.path)
        XCTAssertEqual(nonStale.bookmarkData, initialBookmark)

        var refreshedInputURL: URL?
        let stale = try XCTUnwrap(ModelsConfiguration.resolvedModelLibraryBookmark(
            from: initialBookmark,
            resolveBookmark: { _ in (rawResolvedURL, true) },
            makeBookmark: { url in
                refreshedInputURL = url
                return refreshedBookmark
            }
        ))
        XCTAssertEqual(stale.url.path, rawResolvedURL.path)
        XCTAssertEqual(refreshedInputURL?.path, rawResolvedURL.path)
        XCTAssertEqual(stale.bookmarkData, refreshedBookmark)
    }

    func testASRModelSelectionEqualityNormalizesEquivalentLibraryPaths() {
        let canonical = URL(fileURLWithPath: "/tmp/kalam-models", isDirectory: true)
        let nonStandardized = URL(fileURLWithPath: "/tmp/kalam-models/./sub/..", isDirectory: true)
        let lhs = ASRModelSelection(version: .v2, library: canonical, ultraAlternateChunking: false)
        let rhs = ASRModelSelection(version: .v2, library: nonStandardized, ultraAlternateChunking: false)

        XCTAssertEqual(lhs, rhs)
        XCTAssertEqual(rhs.library?.path, nonStandardized.path)
    }

    func testAvailabilityReturnsNotConfiguredWhenModelDirectoryReadIsDenied() throws {
        try XCTSkipIf(geteuid() == 0, "POSIX chmod 000 does not block root reads")

        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelSetupSupportTests-Denied-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        let v2Dir = ASRModelVersion.v2.directory(in: library)
        try ModelLayoutFixture.write(
            ModelSetupSupport.requiredModelFiles(for: .v2),
            to: v2Dir
        )
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: v2Dir.path)
            try? FileManager.default.removeItem(at: library)
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: v2Dir.path)

        var config = ModelsConfiguration.defaults
        try config.setModelLibraryURL(library)

        XCTAssertEqual(config.availability(for: .v2), .modelLibraryNotConfigured)
    }

    func testCreateAndResolveReadOnlySecurityScopedBookmarkRoundTrip() throws {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelSetupSupportTests-Bookmark-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: library) }

        var config = ModelsConfiguration.defaults
        try config.setModelLibraryURL(library)

        XCTAssertNotNil(config.modelLibraryBookmarkData)
        XCTAssertEqual(config.modelLibraryURL?.standardizedFileURL, library.standardizedFileURL)
        XCTAssertEqual(config.asrSelection.library?.standardizedFileURL, library.standardizedFileURL)
    }

    func testSystemSettingsNavigatorPrefersLegacyAccessibilityDeepLink() {
        var openedURLs: [URL] = []
        SystemSettingsNavigator.openURL = { url in
            openedURLs.append(url)
            return true
        }

        XCTAssertTrue(SystemSettingsNavigator.open(.accessibility))
        XCTAssertEqual(
            openedURLs.map(\.absoluteString),
            ["x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]
        )
    }

    func testSystemSettingsNavigatorFallsBackToExtensionDeepLinkWhenNeeded() {
        var openedURLs: [URL] = []
        SystemSettingsNavigator.openURL = { url in
            openedURLs.append(url)
            return openedURLs.count > 1
        }

        XCTAssertTrue(SystemSettingsNavigator.open(.microphone))
        XCTAssertEqual(
            openedURLs.map(\.absoluteString),
            [
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
                "x-apple.systempreferences:com.apple.Settings.PrivacySecurity.extension?Privacy_Microphone",
            ]
        )
    }

    func testSystemSettingsNavigatorFallsBackToRootSettingsWhenAllDeepLinksFail() {
        var openedURLs: [URL] = []
        SystemSettingsNavigator.openURL = { url in
            openedURLs.append(url)
            return url.absoluteString == "x-apple.systempreferences:"
        }

        XCTAssertTrue(SystemSettingsNavigator.open(.accessibility))
        XCTAssertEqual(
            openedURLs.map(\.absoluteString),
            [
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
                "x-apple.systempreferences:com.apple.Settings.PrivacySecurity.extension?Privacy_Accessibility",
                "x-apple.systempreferences:",
            ]
        )
    }

    // MARK: - Per-file manifest (v3 adoption Task 6)

    func testRequiredModelFilesMatchFluidAudioValidatorSource() throws {
        // The manifest must be derived from the same ModelNames.ASR source the
        // FluidAudio validator uses — assert against the source itself, not
        // literals, so a FluidAudio upgrade that changes the required set fails
        // loudly here instead of silently lying in the UI.
        for version in ASRModelVersion.allCases {
            let files = ModelSetupSupport.requiredModelFiles(for: version)
            switch version.engineFamily {
            case .parakeetTDT:
                let faVersion = try XCTUnwrap(version.fluidAudioVersion)
                var expected: Set<String>
                if faVersion == .ultra {
                    expected = ModelNames.ASR.requiredModelsV3(precision: .int8)
                } else if faVersion.hasFusedEncoder {
                    expected = ModelNames.ASR.requiredModelsFused
                } else {
                    expected = ModelNames.ASR.requiredModels
                }
                expected.insert(ModelNames.ASR.vocabularyFile)

                XCTAssertEqual(Set(files), expected, "\(version) manifest drifted from FluidAudio's required set")
                XCTAssertTrue(files.contains(ModelNames.ASR.vocabularyFile), "\(version) manifest must include the vocab file")
            case .cohereTranscribe:
                XCTAssertNil(version.fluidAudioVersion)
                XCTAssertEqual(
                    Set(files),
                    ModelNames.CohereTranscribe.requiredModelsWithWordTimestamps,
                    "\(version) manifest drifted from FluidAudio's Cohere required set"
                )
            }
            XCTAssertFalse(files.isEmpty)
        }
    }

    func testManifestMapsPresencePerFile() {
        let library = URL(fileURLWithPath: "/tmp/KalamLib", isDirectory: true)
        let repoPath = library.appendingPathComponent("parakeet-tdt-0.6b-v2")
        let files = ModelSetupSupport.requiredModelFiles(for: .v2)
        precondition(files.count >= 2)

        // First file present, everything else missing.
        let present = Set([repoPath.appendingPathComponent(files[0]).path])
        let manifest = ModelSetupSupport.modelFileManifest(
            for: .v2,
            libraryURL: library,
            fileExists: { present.contains($0) }
        )

        XCTAssertEqual(manifest.count, files.count)
        XCTAssertTrue(manifest[0].isPresent)
        XCTAssertTrue(manifest.dropFirst().allSatisfy { !$0.isPresent })
        XCTAssertEqual(manifest[0].name, files[0])
    }

    func testManifestEmptyWhenLibraryNotConfigured() {
        let manifest = ModelSetupSupport.modelFileManifest(
            for: .v2,
            libraryURL: nil,
            fileExists: { _ in true }
        )
        XCTAssertTrue(manifest.isEmpty)
    }

    func testRefinedAvailabilityPromotesPartialWhenSomeFilesArrived() {
        let manifest = [
            ASRModelFileEntry(name: "a.mlmodelc", isPresent: true),
            ASRModelFileEntry(name: "b.mlmodelc", isPresent: true),
            ASRModelFileEntry(name: "c.mlmodelc", isPresent: false),
        ]
        let refined = ModelSetupSupport.refinedAvailability(
            base: .invalidModelFolder(expectedPath: "/tmp/lib/parakeet-tdt-0.6b-v2"),
            manifest: manifest
        )
        XCTAssertEqual(
            refined,
            .partial(expectedPath: "/tmp/lib/parakeet-tdt-0.6b-v2", missing: ["c.mlmodelc"], total: 3)
        )
    }

    func testRefinedAvailabilityKeepsInvalidWhenNothingArrived() {
        let manifest = [
            ASRModelFileEntry(name: "a.mlmodelc", isPresent: false),
            ASRModelFileEntry(name: "b.mlmodelc", isPresent: false),
        ]
        let refined = ModelSetupSupport.refinedAvailability(
            base: .invalidModelFolder(expectedPath: "/tmp/lib/parakeet-tdt-0.6b-v2"),
            manifest: manifest
        )
        XCTAssertEqual(refined, .invalidModelFolder(expectedPath: "/tmp/lib/parakeet-tdt-0.6b-v2"))
    }

    func testRefinedAvailabilityLeavesOtherCasesUntouched() {
        let manifest = [ASRModelFileEntry(name: "a.mlmodelc", isPresent: true)]
        XCTAssertEqual(
            ModelSetupSupport.refinedAvailability(base: .installed(path: "/x"), manifest: manifest),
            .installed(path: "/x")
        )
        XCTAssertEqual(
            ModelSetupSupport.refinedAvailability(base: .modelLibraryNotConfigured, manifest: []),
            .modelLibraryNotConfigured
        )
    }

    func testPartialStatusLabelShowsArrivalCount() {
        let availability = ASRModelAvailability.partial(
            expectedPath: "/tmp/lib/parakeet-tdt-0.6b-v2",
            missing: ["JointDecision.mlmodelc"],
            total: 5
        )
        XCTAssertEqual(availability.statusLabel, "4/5")
        XCTAssertFalse(availability.isInstalled)
    }

    func testDownloadCommandForVersionWithLibraryURLOverloadMatchesConfigVariant() throws {
        let folderURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelSetupOverload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folderURL) }

        var config = ModelsConfiguration.defaults
        try config.setModelLibraryURL(folderURL)

        XCTAssertEqual(
            ModelSetupSupport.downloadCommand(for: .ultra, libraryURL: config.modelLibraryURL),
            ModelSetupSupport.downloadCommand(for: .ultra, config: config)
        )
        XCTAssertTrue(
            ModelSetupSupport.downloadCommand(for: .ultra, libraryURL: nil)
                .contains("<SELECTED_FOLDER>/parakeet-ultra")
        )
    }

    func testCohereDownloadCommandUsesSubfolderIncludesAndRootLocalDir() throws {
        let folderURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("CohereCommand-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folderURL) }

        var config = ModelsConfiguration.defaults
        try config.setModelLibraryURL(folderURL)

        let command = ModelSetupSupport.downloadCommand(for: .cohere2Nano, config: config)

        XCTAssertTrue(command.contains("hf download FluidInference/cohere-transcribe-2.0-nano-coreml"))
        XCTAssertFalse(command.contains("cohere-transcribe-2.0-nano-coreml/q8"))
        XCTAssertFalse(command.contains("cohere-transcribe-2.0-nano/q8"))
        XCTAssertTrue(command.contains("--include \"q8/cohere_encoder_v3.mlmodelc/*\""))
        XCTAssertTrue(command.contains("--include \"q8/cohere_decoder_cache_external_v4.mlmodelc/*\""))
        XCTAssertTrue(command.contains("--include \"q8/cohere_alignment_head.mlmodelc/*\""))
        XCTAssertTrue(command.contains("--include \"q8/vocab.json\""))
        XCTAssertTrue(command.contains("--include \"q8/alignment_tokenizer.json\""))
        XCTAssertTrue(command.contains("--local-dir '\(folderURL.path)/cohere-transcribe-2.0-nano'"))
    }

    func testCohereAvailabilityHandlesMissingPartialAndInstalledStates() throws {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("CohereAvailability-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: library) }

        var config = ModelsConfiguration.defaults
        config.asrVersion = .cohere2Nano
        try config.setModelLibraryURL(library)

        let expectedDir = ASRModelVersion.cohere2Nano.directory(in: library)
        XCTAssertEqual(config.availability(for: .cohere2Nano), .missingModelFolder(expectedPath: expectedDir.path))

        let required = ModelSetupSupport.requiredModelFiles(for: .cohere2Nano)
        XCTAssertEqual(required.count, 5)
        try ModelLayoutFixture.write(Array(required.prefix(2)), to: expectedDir)

        XCTAssertEqual(
            config.availability(for: .cohere2Nano),
            .partial(expectedPath: expectedDir.path, missing: Array(required.dropFirst(2)), total: 5)
        )

        try ModelLayoutFixture.write(required, to: expectedDir)
        XCTAssertEqual(config.availability(for: .cohere2Nano), .installed(path: expectedDir.path))
    }

    func testCohereRepoGuardDetectsBothRootAndSubfolderPaths() {
        let library = URL(fileURLWithPath: "/tmp/KalamModels", isDirectory: true)
        let rootRepo = library.appendingPathComponent("cohere-transcribe-2.0-nano", isDirectory: true)
        let subRepo = rootRepo.appendingPathComponent("q8", isDirectory: true)

        XCTAssertEqual(
            ModelSetupSupport.selectedModelRepoDisplayName(for: rootRepo),
            ASRModelVersion.cohere2Nano.displayName
        )
        XCTAssertEqual(
            ModelSetupSupport.suggestedLibraryFolder(forRepoFolder: rootRepo),
            library
        )

        XCTAssertEqual(
            ModelSetupSupport.selectedModelRepoDisplayName(for: subRepo),
            ASRModelVersion.cohere2Nano.displayName
        )
        XCTAssertEqual(
            ModelSetupSupport.suggestedLibraryFolder(forRepoFolder: subRepo),
            library
        )
    }

    func testNormalizedSelectedModelPreservesCohereWhenOnlyV2IsInstalled() throws {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("CohereNormalize-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: library) }

        try ModelLayoutFixture.write(
            ModelSetupSupport.requiredModelFiles(for: .v2),
            to: ASRModelVersion.v2.directory(in: library)
        )

        var config = ModelsConfiguration.defaults
        config.asrVersion = .cohere2Nano
        try config.setModelLibraryURL(library)

        let normalized = ModelSetupSupport.normalizedSelectedModel(in: config)
        XCTAssertEqual(normalized.asrVersion, .cohere2Nano)
    }
}
