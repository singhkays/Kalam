import AppKit
import AVFoundation
import Combine
import Foundation
import KalamTextEngine

// MARK: - Settings UI → live app adapter (settings redesign)
//
// The ONLY live-store access for the settings UI. Persistence goes through the existing
// config structs and their existing notification posts — no new UserDefaults schema.
// `onChange` yields on every change source so SettingsModel's revision mechanism refreshes
// SwiftUI views (plan §4.1).

@MainActor
final class LiveSettingsBacking: SettingsBacking {
    private let manager: CustomDictionaryManager
    private let defaults: UserDefaults
    private let hotkeyRegistration: HotkeyRegistrationController
    private let integrityVerifier: ModelIntegrityVerifier
    private var continuations: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var notificationObservers: [NSObjectProtocol] = []
    private var dictionarySink: AnyCancellable?
    private var cachedMics: [Microphone] = []
    private let wakeExecutor: @Sendable (_ uid: String) async -> Bool
    private var wakingUIDs: Set<String> = []
    private var audioRefreshTask: Task<Void, Never>?

    /// `wakeExecutor` injection seam: unit tests stub the HFP-forcing capture so
    /// no CoreAudio work happens off-main during test runs.
    init(
        manager: CustomDictionaryManager = .shared,
        defaults: UserDefaults = .standard,
        hotkeyRegistration: HotkeyRegistrationController,
        integrityVerifier: ModelIntegrityVerifier? = nil,
        wakeExecutor: @escaping @Sendable (_ uid: String) async -> Bool = {
            await BluetoothMicWaker.openMicStream(forUID: $0)
        }
    ) {
        self.wakeExecutor = wakeExecutor
        self.manager = manager
        self.defaults = defaults
        self.hotkeyRegistration = hotkeyRegistration
        self.integrityVerifier = integrityVerifier ?? (defaults === UserDefaults.standard ? .shared : ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults)))
        DictionaryRuleMigration.runIfNeeded(manager: manager, defaults: defaults)
        refreshMicrophones()
        dictionarySink = manager.$entries.combineLatest(manager.$loadFailureNotice.removeDuplicates())
            .sink { [weak self] _ in
                self?.ping()
            }
        let center = NotificationCenter.default
        for name in [
            Notification.Name.generalSettingsConfigurationDidChange,
            Notification.Name.modelsConfigurationDidChange,
            Notification.Name.microphonePriorityDidChange,
            Notification.Name.modelIntegrityDidCheck,
            Notification.Name.modelIntegrityDidChange,
        ] {
            notificationObservers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.clearDerivedCaches()
                        if name == .microphonePriorityDidChange {
                            self?.refreshMicrophones()
                        } else {
                            self?.ping()
                        }
                    }
                }
            )
        }
        notificationObservers.append(
            center.addObserver(forName: .pttHotkeyConfigurationDidChange, object: hotkeyRegistration, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.ping() }
            }
        )
        // Audio topology changes must RE-ENUMERATE, not just ping: `microphones`
        // serves a cached one-shot CoreAudio enumeration, so a device connecting
        // while settings is open would otherwise show OFFLINE until the window
        // was closed and reopened. Posted by KalamApp's AudioDeviceMonitor path.
        notificationObservers.append(
            center.addObserver(forName: Notification.Name.audioDevicesDidChange, object: nil, queue: .main) { [weak self] _ in
                // Topology storms (diagnostic log showed ~10 rapid re-enumeration
                // events per device swap): coalesce into one trailing refresh.
                MainActor.assumeIsolated { self?.scheduleAudioRefresh() }
            }
        )
    }

    isolated deinit {
        audioRefreshTask?.cancel()
        for token in notificationObservers { NotificationCenter.default.removeObserver(token) }
    }

    // MARK: - onChange

    var onChange: AsyncStream<Void> {
        AsyncStream { continuation in
            let id = UUID()
            continuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.continuations[id] = nil }
            }
        }
    }

    private func ping() {
        for c in continuations.values { c.yield(()) }
    }

    // MARK: - Behavior

    var launchAtLogin: Bool {
        get { GeneralSettingsConfiguration.load(from: defaults).launchAtLogin }
        set { saveGeneral { $0.launchAtLogin = newValue } }
    }

    var showInDock: Bool {
        get { GeneralSettingsConfiguration.load(from: defaults).showInDock }
        set { saveGeneral { $0.showInDock = newValue } }
    }

    var escapeCancels: Bool {
        get { GeneralSettingsConfiguration.load(from: defaults).escapeCancelsRecording }
        set { saveGeneral { $0.escapeCancelsRecording = newValue } }
    }

    var backupMicrophone: Bool {
        get { defaults.bool(forKey: GeneralSettingsKeys.backupMicrophone) }
        set {
            defaults.set(newValue, forKey: GeneralSettingsKeys.backupMicrophone)
            ping()
        }
    }

    var muteOtherAudio: Bool {
        get { GeneralSettingsConfiguration.load(from: defaults).muteWhileRecording }
        set { saveGeneral { $0.muteWhileRecording = newValue } }
    }

    var indicator: IndicatorPlacement {
        get { GeneralSettingsConfiguration.load(from: defaults).indicatorPlacement }
        set { saveGeneral { $0.indicatorPlacement = newValue } }
    }

    var indicatorStyle: IndicatorStyle {
        get { GeneralSettingsConfiguration.load(from: defaults).indicatorStyle }
        set { saveGeneral { $0.indicatorStyle = newValue } }
    }

    var appearance: AppearancePreference {
        get { GeneralSettingsConfiguration.load(from: defaults).appearanceMode }
        set { saveGeneral { $0.appearanceMode = newValue } }
    }

    private func saveGeneral(_ mutate: (inout GeneralSettingsConfiguration) -> Void) {
        var config = GeneralSettingsConfiguration.load(from: defaults)
        mutate(&config)
        config.save(to: defaults)
        NotificationCenter.default.post(name: .generalSettingsConfigurationDidChange, object: nil)
        ping()
    }

    // MARK: - Microphones

    var microphones: [Microphone] { cachedMics }

    var lastUsedID: String? {
        get { defaults.string(forKey: GeneralSettingsKeys.selectedInputUID) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: GeneralSettingsKeys.selectedInputUID)
            } else {
                defaults.removeObject(forKey: GeneralSettingsKeys.selectedInputUID)
            }
            ping()
        }
    }

    var microphonePermission: MicrophonePermission {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }

    func moveMicrophone(from source: IndexSet, to destination: Int) {
        var mics = cachedMics
        mics.move(fromOffsets: source, toOffset: destination)
        let config = MicrophonePriorityConfiguration.load(from: defaults)
        var names = config.knownDeviceNames
        for mic in mics {
            names[mic.id] = mic.name
        }
        let updated = MicrophonePriorityConfiguration(priorityUIDs: mics.map(\.id), knownDeviceNames: names)
        updated.save(to: defaults)
        NotificationCenter.default.post(name: .microphonePriorityDidChange, object: nil)
    }

    func refreshMicrophones() {
        let config = MicrophonePriorityConfiguration.load(from: defaults)
        let merged = MicrophoneDeviceService.mergedPriorityList(config: config)
        cachedMics = merged.map {
            Microphone(
                id: $0.uid,
                name: $0.name,
                isConnected: $0.isAvailable,
                isWakeable: $0.isWakeable,
                transportTag: $0.transportTag,
                inputChannels: $0.channelCount
            )
        }
        ping()
    }

    /// Trailing-edge coalescing for `.audioDevicesDidChange`: each event alone
    /// triggers a full CoreAudio enumeration, and swap storms fire several in a
    /// row — waiting a beat merges them into one refresh (250 ms imperceptible).
    private func scheduleAudioRefresh() {
        audioRefreshTask?.cancel()
        audioRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            self?.refreshMicrophones()
        }
    }

    /// TAP TO WAKE (follow-up to the A2DP-idle diagnosis): opening a brief
    /// capture stream bound to the headset engages HFP; CoreAudio then posts
    /// device-change(s) which coalesce into a re-enumeration flipping the row
    /// to READY. The explicit trailing refresh covers HAL-listener lag.
    func wakeMicrophone(uid: String) {
        guard !wakingUIDs.contains(uid) else { return } // swallow rapid double taps
        wakingUIDs.insert(uid)
        Task { @MainActor [weak self] in
            _ = await self?.wakeExecutor(uid)
            self?.wakingUIDs.remove(uid)
            self?.refreshMicrophones()
        }
    }

    // MARK: - Trigger

    var activation: ActivationMode {
        get {
            switch hotkeyRegistration.configuration.activationMode {
            case .holdOrToggle: return .holdOrToggle
            case .toggle: return .toggle
            case .hold: return .hold
            case .doubleTap: return .doubleTap
            }
        }
        set {
            var config = hotkeyRegistration.configuration
            let mode: PTTActivationMode
            switch newValue {
            case .holdOrToggle: mode = .holdOrToggle
            case .toggle: mode = .toggle
            case .hold: mode = .hold
            case .doubleTap: mode = .doubleTap
            }
            config.activationMode = mode
            hotkeyRegistration.update(configuration: config)
        }
    }

    var hotkey: KeyChord? {
        get {
            hotkeyRegistration.configuration.resolvedChord
        }
        set {
            var config = hotkeyRegistration.configuration
            config.selectShortcut(newValue)
            hotkeyRegistration.update(configuration: config)
        }
    }

    var hotkeyRegistrationError: String? { hotkeyRegistration.registrationError }

    // MARK: - Cleanup (maps onto ModelsConfiguration.textCleanup)

    private var cleanup: TextCleanupConfiguration {
        TextCleanupConfiguration.load(from: defaults)
    }

    var cleanupEnabled: Bool {
        get { cleanup.enabled }
        set { saveCleanup { $0.enabled = newValue } }
    }

    var hexCleanupEnabled: Bool {
        get { cleanup.hexCleanupEnabled }
        set { saveCleanup { $0.hexCleanupEnabled = newValue } }
    }

    var hexCleanupModelStatus: HexCleanupModelSupport.HexCleanupModelStatus {
        let libraryURL = loadedConfig().modelLibraryURL
        let path = libraryURL?.path
        if let hit = hexStatusCache, hit.path == path {
            return hit.value
        }
        let status = HexCleanupModelSupport.fastStatus(libraryURL: libraryURL, verifier: integrityVerifier)
        hexStatusCache = (path, status)
        return status
    }

    var hexCleanupInstallCommand: String {
        HexCleanupModelSupport.installCommand(libraryURL: loadedConfig().modelLibraryURL)
    }

    func verifyHexCleanupModel() async {
        let libraryURL = loadedConfig().modelLibraryURL
        let verifier = integrityVerifier
        _ = await Task.detached(priority: .userInitiated) {
            HexCleanupModelSupport.verify(libraryURL: libraryURL, forceFullHash: true, verifier: verifier)
        }.value
        // Observer for `.modelIntegrityDidChange` clears all derived caches and pings UI.
        NotificationCenter.default.post(name: .modelIntegrityDidChange, object: nil)
    }

    var removeFillers: Bool {
        get { cleanup.removeFillers }
        set { saveCleanup { $0.removeFillers = newValue } }
    }

    var handleBacktracks: Bool {
        get { cleanup.backtrack }
        set { saveCleanup { $0.backtrack = newValue } }
    }

    var formatLists: Bool {
        get { cleanup.listFormatting }
        set { saveCleanup { $0.listFormatting = newValue } }
    }

    var normalizePunctuation: Bool {
        get { cleanup.punctuation }
        set { saveCleanup { $0.punctuation = newValue } }
    }

    private func saveCleanup(_ mutate: (inout TextCleanupConfiguration) -> Void) {
        var config = TextCleanupConfiguration.load(from: defaults)
        mutate(&config)
        config.save(to: defaults)
        NotificationCenter.default.post(name: .modelsConfigurationDidChange, object: nil)
        ping()
    }

    // MARK: - Dictionary

    var enabledRuleCount: Int { manager.entries.filter(\.isEnabled).count }
    var rules: [ReplacementRule] {
        manager.entries.map { entry in
            ReplacementRule(
                id: entry.id,
                spoken: entry.trigger,
                typed: entry.replacement,
                mode: Self.matchMode(for: entry)
            )
        }
    }

    func addRule(_ rule: ReplacementRule) {
        manager.addEntry(DictionaryEntry(
            id: rule.id,
            trigger: Self.normalizedRuleText(rule.spoken),
            replacement: Self.normalizedRuleText(rule.typed),
            caseInsensitive: rule.mode == .smart,
            preserveCase: rule.mode == .smart
        ))
    }

    func updateRule(_ rule: ReplacementRule) {
        manager.updateEntry(id: rule.id) { entry in
            entry.trigger = Self.normalizedRuleText(rule.spoken)
            entry.replacement = Self.normalizedRuleText(rule.typed)
            if rule.mode != Self.matchMode(for: entry) {
                entry.caseInsensitive = rule.mode == .smart
                entry.preserveCase = rule.mode == .smart
            }
        }
    }

    func removeRule(id: UUID) { manager.removeEntry(id: id) }

    private static func matchMode(for entry: DictionaryEntry) -> MatchMode {
        entry.caseInsensitive || entry.preserveCase ? .smart : .literal
    }

    var dictionaryLoadFailureNotice: String? { manager.loadFailureNotice }

    /// Trim on save; max 128 scalars/side; strip newlines (impl contract).
    private static func normalizedRuleText(_ text: String) -> String {
        String(
            text.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(128)
        )
        .replacingOccurrences(of: "\n", with: " ")
    }

    // MARK: - Engine disk-scan memo (tap-lag fix, 2026-09-03)
    //
    // One availability scan costs ~1-2ms but runs dozens of times per render
    // pass (every `engine` / `installedModelVersions` / manifest read re-scans
    // disk with security-scoped access), totaling ~200ms of MainActor work per
    // picker tap. Memoize per (library path, version); disk truth re-enters
    // only via rescanEngine() (the Check-again affordance), folder change, or
    // a config-change notification — never implicitly. External changes (e.g.
    // a download finishing mid-session) surface on the next explicit rescan,
    // which is exactly what the UI promises ("Check again").

    private var enginePresenceCache: (path: String?, version: ASRModelVersion, value: EnginePresence)?
    private var installedVersionsCache: (path: String?, value: [ASRModelVersion])?
    private var manifestCache: [String: [ASRModelFileEntry]] = [:]
    private var integrityCache: (path: String?, version: ASRModelVersion, value: ModelIntegrityStatus)?
    private var hexStatusCache: (path: String?, value: HexCleanupModelSupport.HexCleanupModelStatus)?
    // The loaded config itself: resolving the security-scoped bookmark on
    // every getter cost ~1ms × dozens of reads per render. Cached alongside
    // the scan memos; every mutation path below clears it after saving.
    private var cachedConfig: ModelsConfiguration?

    private func loadedConfig() -> ModelsConfiguration {
        if let c = cachedConfig { return c }
        let c = ModelsConfiguration.load(from: defaults)
        cachedConfig = c
        return c
    }

    private func clearDerivedCaches() {
        cachedConfig = nil
        enginePresenceCache = nil
        installedVersionsCache = nil
        manifestCache = [:]
        integrityCache = nil
        hexStatusCache = nil
    }

    // MARK: - Engine

    var modelFolder: URL {
        loadedConfig().modelLibraryURL
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Kalam/models")
    }

    var engine: EnginePresence {
        let config = loadedConfig()
        let path = config.modelLibraryURL?.path
        if let c = enginePresenceCache, c.path == path, c.version == config.asrVersion {
            return c.value
        }
        let value: EnginePresence
        switch config.availability(for: config.asrVersion) {
        case .installed:
            value = .verified(ModelInfo(name: config.asrVersion.mapShortName, detail: config.asrVersion.description))
        case .modelLibraryNotConfigured, .missingModelFolder:
            value = .missing
        case .invalidModelFolder, .partial:
            value = .incomplete
        }
        enginePresenceCache = (path, config.asrVersion, value)
        return value
    }

    func chooseModelFolder() async -> URL? {
        await chooseModelFolder { currentURL in
            await withCheckedContinuation { continuation in
                ModelSetupSupport.chooseModelLibraryFolder(currentURL: currentURL) { picked in
                    continuation.resume(returning: picked)
                }
            }
        }
    }

    func chooseModelFolder(using picker: @MainActor (URL?) async -> URL?) async -> URL? {
        let initialURL = ModelsConfiguration.load(from: defaults).modelLibraryURL
        guard let url = await picker(initialURL) else { return nil }
        // A model change or bookmark renewal can occur while the panel is open.
        let config = ModelsConfiguration.load(from: defaults)
        do {
            let updated = try ModelSetupSupport.applyingModelLibraryFolder(url, to: config)
            guard updated.saveSelection(replacing: config, to: defaults) else { return nil }
            clearDerivedCaches()
            NotificationCenter.default.post(name: .modelsConfigurationDidChange, object: nil)
            ping()
            let verifier = integrityVerifier
            Task.detached(priority: .userInitiated) {
                _ = ModelSetupSupport.verifyInstalledModelsOnImport(in: updated, verifier: verifier)
                await MainActor.run {
                    NotificationCenter.default.post(name: .modelIntegrityDidChange, object: nil)
                }
            }
        } catch {
            return nil
        }
        return url
    }

    func useParentModelFolder() async -> Bool {
        let parent = ModelSetupSupport.suggestedLibraryFolder(forRepoFolder: modelFolder)
        let config = ModelsConfiguration.load(from: defaults)
        do {
            let updated = try ModelSetupSupport.applyingModelLibraryFolder(parent, to: config)
            guard updated.saveSelection(replacing: config, to: defaults) else { return false }
            clearDerivedCaches()
            NotificationCenter.default.post(name: .modelsConfigurationDidChange, object: nil)
            ping()
            let verifier = integrityVerifier
            Task.detached(priority: .userInitiated) {
                _ = ModelSetupSupport.verifyInstalledModelsOnImport(in: updated, verifier: verifier)
                await MainActor.run {
                    NotificationCenter.default.post(name: .modelIntegrityDidChange, object: nil)
                }
            }
            return true
        } catch {
            _ = await chooseModelFolder()
            return false
        }
    }

    func rescanEngine() {
        clearDerivedCaches()
        ping()
    }

    var installCommand: String {
        // Design override (2026-08-28): Engine pane rebuilt to match onboarding
        // 3-step wizard; `cp` replaced with full `hf download` command per user
        // directive, overriding K-30 spec line 27 (`cp`-only lock). See
        // 2026-08-28-engine-pane-redesign-override.md.
        ModelSetupSupport.huggingFaceInstallCommand
    }

    /// Design override (2026-08-28): full `hf download` command (replaces `cp`).
    /// Bound through `ModelsConfiguration.asrVersion` and `modelLibraryURL`.
    var downloadCommand: String {
        let config = loadedConfig()
        return ModelSetupSupport.downloadCommand(for: config.asrVersion, config: config)
    }

    func downloadCommand(for version: ASRModelVersion) -> String {
        ModelSetupSupport.downloadCommand(for: version, config: loadedConfig())
    }

    /// Step 3 model picker source — all `ASRModelVersion` cases.
    var availableModelVersions: [ASRModelVersion] {
        ASRModelVersion.allCases
    }

    var installedModelVersions: [ASRModelVersion] {
        let config = loadedConfig()
        let path = config.modelLibraryURL?.path
        if let c = installedVersionsCache, c.path == path {
            return c.value
        }
        let value = config.installedVersions
        installedVersionsCache = (path, value)
        return value
    }

    var activeModelVersion: ASRModelVersion {
        get { loadedConfig().asrVersion }
        set {
            ModelsConfiguration.select(newValue, in: defaults)
            clearDerivedCaches()
            NotificationCenter.default.post(name: .modelsConfigurationDidChange, object: nil)
        }
    }

    var ultraLanguages: Set<String> {
        get { ASRModelVersion.ultraLanguages(from: defaults) }
        set {
            defaults.set(newValue.intersection(ASRModelVersion.ultraSupportedLanguages).sorted(),
                         forKey: ASRModelVersion.ultraLanguagesKey)
            ping()
        }
    }

    var ultraAlternateChunking: Bool {
        get { loadedConfig().ultraAlternateChunking }
        set {
            guard ultraAlternateChunking != newValue else { return }
            ModelsConfiguration.setAlternateChunking(newValue, in: defaults)
            clearDerivedCaches()
            NotificationCenter.default.post(name: .modelsConfigurationDidChange, object: nil)
        }
    }

    var activeModelIntegrity: ModelIntegrityStatus {
        let config = loadedConfig()
        guard let libraryURL = config.modelLibraryURL else { return .unavailable }
        let path = libraryURL.path
        if let hit = integrityCache, hit.path == path, hit.version == config.asrVersion {
            return hit.value
        }
        let directory = config.asrVersion.directory(in: libraryURL)
        let hasTrustRecord = integrityVerifier.store.record(forDirectory: directory, version: config.asrVersion) != nil
        if case .verified = engine {
            // Proceed to fast metadata check.
        } else if !hasTrustRecord {
            integrityCache = (path, config.asrVersion, .unavailable)
            return .unavailable
        }
        let status = integrityVerifier.fastStatus(
            modelDirectory: directory,
            libraryURL: libraryURL,
            version: config.asrVersion
        )
        integrityCache = (path, config.asrVersion, status)
        return status
    }

    func verifyActiveModelIntegrity() async {
        let config = loadedConfig()
        guard let libraryURL = config.modelLibraryURL else {
            integrityCache = nil
            ping()
            return
        }
        let version = config.asrVersion
        let directory = version.directory(in: libraryURL)
        let verifier = integrityVerifier
        let status = await Task.detached(priority: .userInitiated) {
            verifier.verifyOnDemand(
                modelDirectory: directory,
                libraryURL: libraryURL,
                version: version
            )
        }.value
        // Invalidate all observers before retaining the full verification result locally.
        NotificationCenter.default.post(name: .modelIntegrityDidChange, object: nil)
        integrityCache = (libraryURL.path, version, status)
        ping()
    }

    func trustCustomActiveModel() async {
        let config = loadedConfig()
        guard let libraryURL = config.modelLibraryURL else { return }
        let version = config.asrVersion
        let directory = version.directory(in: libraryURL)
        let verifier = integrityVerifier
        let status = await Task.detached(priority: .userInitiated) {
            verifier.trustCustomModel(
                modelDirectory: directory,
                libraryURL: libraryURL,
                version: version
            )
        }.value
        integrityCache = (libraryURL.path, version, status)
        ping()
        NotificationCenter.default.post(name: .modelsConfigurationDidChange, object: nil)
    }

    /// The selected/download version — mapped from settings backing.
    /// In full build this would use a `@Binding` through the wizard; for the
    /// rebuilt EnginePane, this returns the current configured `asrVersion`.
    var selectedDownloadVersion: ASRModelVersion {
        get { loadedConfig().asrVersion }
        set {
            ModelsConfiguration.select(newValue, in: defaults)
            clearDerivedCaches()
            // No explicit ping: the post below reaches this store's own
            // observer synchronously on the same thread, which pings once —
            // one revision (one render) per tap instead of two.
            NotificationCenter.default.post(name: .modelsConfigurationDidChange, object: nil)
        }
    }

    // MARK: - Engine wizard (Option D Setup)

    /// Step-2 tool-install attestation. Same load/save/notify pattern as the
    /// other Engine-wizard keys. Machine-wide on purpose: `chooseModelFolder`
    /// never touches this key, so Change-folder re-activates Step 3 directly.
    var hasConfirmedHFCLIInstall: Bool {
        get { OnboardingConfiguration.load(from: defaults).hasConfirmedHFCLIInstall }
        set {
            var config = OnboardingConfiguration.load(from: defaults)
            config.hasConfirmedHFCLIInstall = newValue
            config.save(to: defaults)
            ping()
        }
    }

    var isModelLibraryConfigured: Bool {
        loadedConfig().modelLibraryURL != nil
    }

    var modelFolderExistsOnDisk: Bool {
        FileManager.default.fileExists(atPath: modelFolder.path)
    }

    /// Sourced ONLY from `ModelSetupSupport.modelFileManifest` (same file
    /// source as `AsrModels.modelsExist`) — never `requiredModelDirectoryNames`.
    func modelFileManifest(for version: ASRModelVersion) -> [ASRModelFileEntry] {
        let config = loadedConfig()
        let key = "\(config.modelLibraryURL?.path ?? "-")#\(version.rawValue)"
        if let hit = manifestCache[key] {
            return hit
        }
        let out = ModelSetupSupport.modelFileManifest(for: version, libraryURL: config.modelLibraryURL)
        manifestCache[key] = out
        return out
    }

    var engineFolderFreeBytes: Int64? {
        guard let values = try? modelFolder.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        ) else { return nil }
        if let important = values.volumeAvailableCapacityForImportantUsage { return important }
        if let available = values.volumeAvailableCapacity { return Int64(available) }
        return nil
    }

    // MARK: - Meta

    var releaseURL: URL { KalamExternalLinks.latestReleaseURL }
}

// MARK: - One-time dictionary migration (user decision 2026-08-13)

enum DictionaryRuleMigration {
    // Key name is historical (pre-rename codename). Do NOT rename: it is persisted
    // in user defaults and renaming would re-run the one-time dictionary migration.
    static let flagKey = "dictionary.migratedToCompassRules"

    /// The settings UI has no per-rule enable toggle; existing disabled rules are re-enabled once,
    /// gated by a persisted flag (set even when nothing was disabled).
    @MainActor
    static func runIfNeeded(manager: CustomDictionaryManager, defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: flagKey), manager.migrateDisabledEntries() else { return }
        defaults.set(true, forKey: flagKey)
    }
}
