import SwiftUI
import AppKit
@preconcurrency import AVFoundation
import Foundation
import ApplicationServices
import ServiceManagement
import OSLog
import FluidAudio
import KalamTextEngine


// MARK: - App
struct ModelRefreshBatch {
    private var pendingModelConfigReload = false

    mutating func enqueue(_ name: Notification.Name) {
        if name == .modelsConfigurationDidChange { pendingModelConfigReload = true }
    }

    mutating func takeReload() -> Bool {
        defer { pendingModelConfigReload = false }
        return pendingModelConfigReload
    }
}

@main
struct KalamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    var body: some Scene {
        // Settings redesign: the settings window is the AppDelegate-hosted custom NSWindow
        // (menu-bar "Settings…" → openSettings). The scene shell is inert: an empty
        // Settings scene never auto-opens a window, and replacing the appSettings
        // command group removes the system "Settings…" menu item that would otherwise
        // open the blank scene window (observed live 2026-08-13). Only the custom
        // menu item (Cmd+, → openSettings) remains.
        Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) { }
        }
    }
}

// MARK: - App Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, DictationRuntimeUI {
    private let dictation = DictationRuntime()
    private let hotkeyRegistration = HotkeyRegistrationController()
    private var overlay: DictationOverlayController { dictation.overlay }

    private var onboardingSnapshotCache = OnboardingSnapshotCache()
    private var onboardingBackgroundRefreshTask: Task<Void, Never>?
    private var statusItem: NSStatusItem!
    #if DEBUG
    private(set) static weak var launchedStatusItemForTesting: NSStatusItem?
    #endif
    private var heldTranscriptMenuSection: HeldTranscriptMenuSection!
    private var setupMenuItem: NSMenuItem!
    private let logger = Logger(subsystem: "singhkays.Kalam", category: "DictationRuntime")

    private var settingsWC: NSWindowController?
    private var onboardingWC: NSWindowController?
    private var onboardingController: OnboardingFlowController?
    private var notificationObservers: [NSObjectProtocol] = []
    private var refreshBatch = ModelRefreshBatch()
    private var modelsConfigCoalesceTask: Task<Void, Never>?
    private var localKeyDownMonitor: Any?
    private var globalKeyDownMonitor: Any?
    /// One-time sweep of defaults keys left by removed features (K-55
    /// auto-degrade, K-57 retention, K-58 fn advisor — all cut 2026-10-02).
    /// Inert since nothing reads them; removed so a future feature can't
    /// misread stale state. Idempotent — safe to run every launch.
    /// Nonisolated: touches only UserDefaults (thread-safe), no actor state.
    nonisolated static func removeLegacyDefaults(_ defaults: UserDefaults = .standard) {
        for key in [
            "retention.enabled",
            "validationGate.isDegraded",
            "validationGate.trips",
            "validationGate.successStreak",
            "fnAdvisor.lastNotifiedReason",
            "fnAdvisor.lastShouldAdvise",
        ] {
            defaults.removeObject(forKey: key)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // FluidAudio can include transcript text in debug logs.
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false

        // No-network invariant: set before any FluidAudio loader can run
        // (see ASRService.enforceOfflineMode and the adoption dev-design doc).
        ASRService.enforceOfflineMode()
        #if DEBUG
        // XCTest owns the main actor and its recording fixtures. Only the
        // dedicated launch smoke test opts into the menu and device monitors.
        if NSClassFromString("XCTestCase") != nil,
           ProcessInfo.processInfo.environment["KALAM_LIVE_APP"] != "1" {
            dictation.registerRuntimeDefaults()
            NSApp.setActivationPolicy(.prohibited)
            return
        }
        #endif
        let generalSettings = GeneralSettingsConfiguration.load()
        NSApp.setActivationPolicy(generalSettings.showInDock ? .regular : .accessory)
        dictation.ui = self
        dictation.prepareForLaunch()

        UserDefaults.standard.register(defaults: [
            GeneralSettingsKeys.launchAtLogin: GeneralSettingsConfiguration.defaults.launchAtLogin,
            GeneralSettingsKeys.showInDock: GeneralSettingsConfiguration.defaults.showInDock,
            GeneralSettingsKeys.escapeCancelsRecording: GeneralSettingsConfiguration.defaults.escapeCancelsRecording,
            GeneralSettingsKeys.indicatorPlacementPreset: GeneralSettingsConfiguration.defaults.indicatorPlacement.rawValue,
            GeneralSettingsKeys.muteWhileRecording: GeneralSettingsConfiguration.defaults.muteWhileRecording,
            // Diagnostic console gating (default OFF): high-frequency audio /
            // enumeration telemetry. Enable with:
            // defaults write singhkays.Kalam internal.logging.verboseAudio -bool YES
            KalamDiagnosticFlags.verboseAudioKey: false
        ])
        // Dead keys from removed features must not linger (see above).
        Self.removeLegacyDefaults()

        overlay.setWaveformProvider { [weak self] in
            self?.dictation.recentWaveform() ?? []
        }
        overlay.setPasteHeldTranscriptAction { [weak self] in
            self?.dictation.pasteHeldTranscript()
        }
        // K-52 discard: clear the held-transcript slot without delivering.
        overlay.setDestroyHeldTranscriptAction { [weak self] in
            self?.dictation.discardHeldTranscript()
        }
        overlay.prewarm()

        // Status bar icon/menu
        let buildIdentity = KalamBuildIdentity.current
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            // 1. Load the image by its name from your Assets.xcassets file.
            if let image = NSImage(named: "MenuBarIcon") {
                
                button.image = image
            }
            button.toolTip = buildIdentity.menuHeaderTitle
        }
        let menu = NSMenu()
        menu.delegate = self
        let versionHeader = NSMenuItem(title: buildIdentity.menuHeaderTitle, action: nil, keyEquivalent: "")
        versionHeader.isEnabled = false
        versionHeader.toolTip = buildIdentity.detailTooltip
        menu.addItem(versionHeader)
        menu.addItem(.separator())
        heldTranscriptMenuSection = HeldTranscriptMenuSection(
            onPaste: { [weak self] in self?.dictation.pasteHeldTranscript() },
            onDiscard: { [weak self] in self?.dictation.discardHeldTranscript() }
        )
        heldTranscriptMenuSection.insert(into: menu, at: menu.items.count)
        setupMenuItem = NSMenuItem(title: "Complete Setup…", action: #selector(openSetup), keyEquivalent: "")
        setupMenuItem.target = self
        menu.addItem(setupMenuItem)
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        let latestReleaseItem = NSMenuItem(title: "View Latest Release…", action: #selector(openLatestRelease), keyEquivalent: "")
        latestReleaseItem.target = self
        menu.addItem(latestReleaseItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: buildIdentity.quitMenuTitle, action: #selector(quit), keyEquivalent: "q"))
        statusItem.menu = menu
        
        // Load custom dictionary at startup
        CustomDictionaryManager.shared.bootstrap()
        logITNStatusOnStartup()
        warmupPostProcessing()

        hotkeyRegistration.onPTTChanged = { [weak self] isDown in
            guard let self, let mode = self.hotkeyRegistration.activeConfiguration?.activationMode else { return }
            let receivedAt = ContinuousClock.now
            if isDown { self.onboardingController?.microphoneCheck.stop() }
            self.dictation.handleHotkeyEvent(isDown: isDown, configuredMode: mode, receivedAt: receivedAt)
        }
        hotkeyRegistration.start()
        hotkeyRegistration.onChange = { [weak self] configurationChanged in
            guard let self else { return }
            if configurationChanged { self.dictation.hotkeyConfigurationDidChange() }
            self.refreshOnboardingState(reopenIfNeeded: false)
        }

        for name in [Notification.Name.modelsConfigurationDidChange, .modelIntegrityDidChange] {
            notificationObservers.append(NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self = self else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // Coalesce rapid posts (e.g. browsing the Step-3 picker fires
                    // one per tap): cancel the pending run so snapshot refresh +
                    // ASR prep execute once for the settled selection instead of
                    // once per tap (~520ms of MainActor work each). Settings UI
                    // itself updates synchronously via store ping and never waits
                    // on this path.
                    self.invalidateOnboardingSnapshot()
                    if name == .modelsConfigurationDidChange { self.dictation.modelConfigurationDidChange() }
                    self.refreshBatch.enqueue(name)
                    self.modelsConfigCoalesceTask?.cancel()
                    let run = Task { @MainActor [weak self] in
                        guard let self else { return }
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        guard !Task.isCancelled else { return }
                        // Refresh first so the UI reflects the new config immediately
                        // (availability is a fast disk check); ASR prep runs in the
                        // background, then a final refresh flips isASRReady.
                        self.refreshOnboardingState(reopenIfNeeded: false)
                        if self.refreshBatch.takeReload() || !self.dictation.isASRReady {
                            await self.dictation.prepareRuntimeIfPossible()
                        }
                        guard !Task.isCancelled else { return }
                        let cleanupConfig = TextCleanupConfiguration.load()
                        if cleanupConfig.enabled && cleanupConfig.hexCleanupEnabled, let library = ModelsConfiguration.loadASRSelection().library {
                            await HexCleanupService.shared.warmUpIfEnabled(
                                cleanupConfig: cleanupConfig,
                                libraryURL: library
                            )
                        } else {
                            await HexCleanupService.shared.unload()
                        }
                        guard !Task.isCancelled else { return }
                        self.refreshOnboardingState(reopenIfNeeded: false)
                    }
                    self.modelsConfigCoalesceTask = run
                    await run.value
                }
            })
        }

        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: .generalSettingsConfigurationDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.invalidateOnboardingSnapshot()
                self?.applyGeneralSettings()
            }
        })

        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: .microphonePriorityDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let priority = MicrophonePriorityConfiguration.load()
            let normalized = MicrophoneDeviceService.normalize(config: priority)
            normalized.save()
            Task { @MainActor [weak self] in
                self?.dictation.microphonePriorityDidChange()
                self?.invalidateOnboardingSnapshot()
            }
        })

        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.invalidateOnboardingSnapshot()
                // Refresh before the slow ASR prep so the onboarding window
                // (if needed) appears immediately, then again after prep.
                self.refreshOnboardingState(reopenIfNeeded: true)
                await self.dictation.prepareRuntimeIfPossible()
                self.refreshOnboardingState(reopenIfNeeded: true)
            }
        })

        // microphone recovery after sleep or device change: react to audio-topology changes (dock reconnects, device
        // death) and system wake — the audio graph must be re-prepared
        // against the fresh device list instead of staying bound to a
        // stale CoreAudio device.
        let monitor = AudioDeviceMonitor()
        monitor.start(
            onDeviceChange: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.handleAudioDeviceChange(wake: false)
                }
            },
            onWake: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.handleAudioDeviceChange(wake: true)
                }
            }
        )
        dictation.attachAudioMonitor(monitor)

        // Task 7 (K-58) FnUsageAdvisor removed 2026-10-02 with the Fn hotkey
        // option (owner: unreliable trigger) — the advisor only protected Fn
        // users, so it goes with the option. Karabiner launch/terminate
        // observers below were advisor-only and go too.
        applyGeneralSettings()
        installEscapeMonitor()
        refreshOnboardingState(reopenIfNeeded: hotkeyRegistration.registrationError != nil)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.dictation.prepareRuntimeIfPossible()
            let cleanupConfig = TextCleanupConfiguration.load()
            if cleanupConfig.enabled && cleanupConfig.hexCleanupEnabled {
                await HexCleanupService.shared.warmUpIfEnabled(
                    cleanupConfig: cleanupConfig,
                    libraryURL: ModelsConfiguration.loadASRSelection().library
                )
            }
            self.refreshOnboardingState(reopenIfNeeded: true)
        }
        #if DEBUG
        Self.launchedStatusItemForTesting = statusItem
        #endif
    }

    @objc private func quit() {
        // Termination must never synchronously wait on audio. A stalled engine
        // start cannot block quit anymore. The pending attempt (if any) is
        // abandoned — it self-cleans or dies with the process.
        dictation.cancelPendingStartIfActive(reason: "quit")
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let pending = SystemAudioDucker.shared.deferTermination {
            sender.reply(toApplicationShouldTerminate: true)
        }
        return pending ? .terminateLater : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        CustomDictionaryManager.shared.flushPendingSave()

        dictation.terminate()
        notificationObservers.forEach(NotificationCenter.default.removeObserver)
        notificationObservers.removeAll()
        modelsConfigCoalesceTask?.cancel()
        modelsConfigCoalesceTask = nil
        if let localKeyDownMonitor {
            NSEvent.removeMonitor(localKeyDownMonitor)
            self.localKeyDownMonitor = nil
        }
        if let globalKeyDownMonitor {
            NSEvent.removeMonitor(globalKeyDownMonitor)
            self.globalKeyDownMonitor = nil
        }
    }
    
    @objc private func openSettings() {
        openSettingsWindow()
    }

    @objc private func openLatestRelease() {
        KalamExternalLinks.openLatestRelease()
    }

    @objc private func openSetup() {
        showOnboardingWindow(mode: currentOnboardingSnapshot().mode)
    }

    private func openSettingsWindow() {
        if let wc = settingsWC {
            presentWindowController(wc, centerIfNeeded: wc.window?.isVisible != true)
            return
        }
        // Settings redesign: the settings window is a fixed 980×660 borderless custom NSWindow
        // hosted in an AppDelegate NSWindow (no WindowGroup scene — user decision 2026-08-13).
        let root = SettingsRoot(store: LiveSettingsBacking(hotkeyRegistration: hotkeyRegistration)) { [weak self] in
            self?.settingsWC?.window?.close()
        }
        let vc = NSHostingController(rootView: root)
        let w = SettingsWindow(contentViewController: vc)
        w.identifier = NSUserInterfaceItemIdentifier("KalamSettingsWindow")
        w.styleMask = [.borderless]
        w.isMovableByWindowBackground = true
        // settings redesign follow-up (2026-08-13): rounded 12 pt card corners per mockup `.frame` rule
        // (was isOpaque=true + kPaper background → square rect).
        w.applyRoundedCorners()
        w.isReleasedWhenClosed = false
        let size = NSSize(width: 980, height: 660)
        w.setContentSize(size)
        w.minSize = size
        w.maxSize = size
        let wc = NSWindowController(window: w)
        self.settingsWC = wc
        presentWindowController(wc, centerIfNeeded: true)
    }

    private func currentOnboardingSnapshot() -> OnboardingStatusSnapshot {
        onboardingSnapshotCache.snapshot(
            now: ContinuousClock.now,
            permissionsAreValid: {
                AVCaptureDevice.authorizationStatus(for: .audio) == .authorized &&
                AccessibilityHelper.isTrusted
            },
            rebuild: buildOnboardingSnapshot
        )
    }

    private func invalidateOnboardingSnapshot() {
        onboardingBackgroundRefreshTask?.cancel()
        onboardingBackgroundRefreshTask = nil
        onboardingSnapshotCache = OnboardingSnapshotCache()
    }

    private func buildOnboardingSnapshot() -> OnboardingStatusSnapshot {
        let selection = ModelsConfiguration.loadASRSelection()
        let onboardingConfig = OnboardingConfiguration.load()
        let hotkeyConfig = hotkeyRegistration.configuration
        let (selectedAvailability, installedModels) = ModelSetupSupport.onboardingAvailability(for: selection)
        
        let priority = MicrophonePriorityConfiguration.load()
        let selected = priority.priorityUIDs.isEmpty ? nil :
            MicrophoneDeviceService.mergedPriorityList(config: priority).first(where: \.isAvailable)

        return OnboardingStatusSnapshot.evaluate(
            microphoneAuthorization: AVCaptureDevice.authorizationStatus(for: .audio),
            selectedMicrophoneUID: selected?.uid,
            selectedMicrophoneName: selected?.name,
            accessibilityTrusted: AccessibilityHelper.isTrusted,
            hasAttemptedAccessibilitySetup: onboardingConfig.hasAttemptedAccessibilitySetup,
            hotkeyConfig: hotkeyConfig,
            hasPickedHotkey: onboardingConfig.hasPickedHotkey,
            hasRegisteredHotkey: hotkeyRegistration.activeConfiguration != nil,
            hotkeyRegistrationError: hotkeyRegistration.registrationError,
            selectedModelVersion: selection.version,
            modelLibraryURL: selection.library,
            selectedModelAvailability: selectedAvailability,
            installedModelVersions: installedModels,
            hasCompletedRequiredSetup: onboardingConfig.hasCompletedRequiredSetup,
            hasConfirmedModelLocation: onboardingConfig.hasConfirmedModelLocation,
            isAudioReady: dictation.isAudioReady,
            isASRReady: dictation.isASRReady,
            preparationFailure: dictation.preparationFailure
        )
    }

    private func refreshOnboardingState(reopenIfNeeded: Bool) {
        invalidateOnboardingSnapshot()
        let snapshot = currentOnboardingSnapshot()
        if snapshot.canStartDictating {
            var onboardingConfig = OnboardingConfiguration.load()
            if !onboardingConfig.hasCompletedRequiredSetup {
                onboardingConfig.hasCompletedRequiredSetup = true
                onboardingConfig.save()
            }
        }

        setupMenuItem?.title = snapshot.hasIncompleteRequirements ? "Complete Setup…" : "Run Setup Again…"
        onboardingController?.apply(snapshot: snapshot)
        // accessibility relaunch escape hatch: after the user attempted Accessibility setup, every refresh transitions the
        // setup state to .enabledPendingRelaunch while the process isn't trusted — this makes
        // the "Quit & Reopen Kalam" relaunch path reachable (it was dead code before).
        onboardingController?.confirmAccessibilityEnabledIfAttempted()
        if reopenIfNeeded, snapshot.hasIncompleteRequirements {
            reopenOnboardingIfNeeded(with: snapshot.mode)
        }
    }

    private func reopenOnboardingIfNeeded(with mode: OnboardingMode) {
        if onboardingWC?.window?.isVisible == true {
            return
        }
        showOnboardingWindow(mode: mode)
    }

    private func showOnboardingWindow(mode: OnboardingMode) {
        let snapshot = currentOnboardingSnapshot()
        if let controller = onboardingController {
            controller.apply(snapshot: snapshot)
        }

        if let wc = onboardingWC, let window = wc.window {
            configureOnboardingWindow(window, mode: mode)
            presentWindowController(wc, centerIfNeeded: window.isVisible != true)
            return
        }

        let controller = onboardingController ?? OnboardingFlowController(
            snapshot: snapshot,
            requestMicrophoneAccessAction: { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    await self.requestMicrophoneAccessFromOnboarding()
                }
            },
            refreshAction: { [weak self] in
                guard let self else { return }
                self.refreshOnboardingState(reopenIfNeeded: false)
                Task { @MainActor in
                    await self.dictation.prepareRuntimeIfPossible()
                    self.refreshOnboardingState(reopenIfNeeded: false)
                }
            },
            relaunchAppAction: { [hotkeyRegistration] in
                guard hotkeyRegistration.prepareForRelaunch() else { return }
                AppRelauncher.relaunch {
                    hotkeyRegistration.restoreAfterFailedRelaunch()
                }
            },
            saveOnboardingConfiguration: { config in
                config.save()
            },
            canStartMicrophoneCheck: { [weak self] in
                guard let self, self.onboardingWC?.window?.isKeyWindow == true else { return false }
                return self.dictation.canStartMicrophoneCheck
            },
            loadHotkeyConfiguration: { [hotkeyRegistration] in
                hotkeyRegistration.configuration
            },
            saveHotkeyConfiguration: { [hotkeyRegistration] in
                hotkeyRegistration.update(configuration: $0)
            },
            finishOnboardingAction: { [weak self] in
                self?.completeOnboarding()
            }
        )
        controller.apply(snapshot: snapshot)
        onboardingController = controller

        let root = OnboardingDeckView(controller: controller) { [weak self] in
            self?.onboardingWC?.window?.close()
        }
        let hostingController = NSHostingController(rootView: root)
        hostingController.sizingOptions = []
        let window = NSWindow(contentViewController: hostingController)
        window.styleMask = [.titled, .closable]
        configureOnboardingWindow(window, mode: mode)

        let wc = NSWindowController(window: window)
        onboardingWC = wc
        presentWindowController(wc, centerIfNeeded: true)
    }

    private func configureOnboardingWindow(_ window: NSWindow, mode: OnboardingMode) {
        let onboardingFrameSize = onboardingWindowFrameSize(for: window.screen ?? NSScreen.main, window: window)
        window.identifier = NSUserInterfaceItemIdentifier("KalamOnboardingWindow")
        window.title = mode.windowTitle
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        // Must stay false: with it true, the window background swallows the
        // mouse-down and the Task 7 drag tile drags the WHOLE WINDOW instead
        // of originating an .onDrag. Window positioning happens via the
        // (transparent) titlebar region, which still drags.
        window.isMovableByWindowBackground = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .normal
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarSeparatorStyle = .none
        
        // Hide traffic lights for a dedicated setup experience
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true

        window.minSize = onboardingFrameSize
        window.maxSize = onboardingFrameSize
    }

    private func presentWindowController(_ controller: NSWindowController, centerIfNeeded: Bool) {
        guard let window = controller.window else { return }
        controller.showWindow(nil)
        applyOnboardingWindowFrame(window, centerIfNeeded: centerIfNeeded)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func onboardingWindowFrameSize(for screen: NSScreen?, window: NSWindow) -> NSSize {
        let preferredContentSize = NSSize(width: 700, height: 600)
        let preferredFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: preferredContentSize)).size
        guard let visibleFrame = screen?.visibleFrame else {
            return preferredFrameSize
        }

        let horizontalMargin: CGFloat = 32
        let verticalMargin: CGFloat = 32
        return NSSize(
            width: min(preferredFrameSize.width, max(420, visibleFrame.width - horizontalMargin)),
            height: min(preferredFrameSize.height, max(520, visibleFrame.height - verticalMargin))
        )
    }

    private func applyOnboardingWindowFrame(_ window: NSWindow, centerIfNeeded: Bool) {
        guard window.identifier == NSUserInterfaceItemIdentifier("KalamOnboardingWindow") else {
            if centerIfNeeded {
                window.center()
            }
            return
        }

        let targetScreen = window.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let visibleFrame = targetScreen?.visibleFrame else {
            if centerIfNeeded {
                window.center()
            }
            return
        }

        let targetFrameSize = onboardingWindowFrameSize(for: targetScreen, window: window)
        window.minSize = targetFrameSize
        window.maxSize = targetFrameSize
        var frame = window.frame
        frame.size = targetFrameSize

        if centerIfNeeded {
            frame.origin.x = visibleFrame.midX - (frame.width * 0.5)
            frame.origin.y = visibleFrame.midY - (frame.height * 0.5)
        }

        frame.origin.x = min(max(frame.origin.x, visibleFrame.minX), visibleFrame.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visibleFrame.minY), visibleFrame.maxY - frame.height)
        window.setFrame(frame, display: false)
    }

    private func completeOnboarding() {
        onboardingWC?.window?.close()
        let snapshot = currentOnboardingSnapshot()
        if snapshot.canStartDictating {
            let hotkeyLabel = snapshot.selectedHotkeyDisplay
            overlay.showInfoAndAutoHide(hotkeyRegistration.configuration.activationMode.startInstruction(key: hotkeyLabel))
        }
    }

    private func applyGeneralSettings() {
        let settings = GeneralSettingsConfiguration.load()

        let targetActivation: NSApplication.ActivationPolicy = settings.showInDock ? .regular : .accessory
        let currentActivation = NSApp.activationPolicy()
        if currentActivation != targetActivation {
            let activationApplied = NSApp.setActivationPolicy(targetActivation)
            if !activationApplied {
                logger.warning("Failed to apply activation policy showInDock=\(settings.showInDock, privacy: .public) current=\(currentActivation.rawValue, privacy: .public) target=\(targetActivation.rawValue, privacy: .public)")
            }
        }

        do {
            if settings.launchAtLogin {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            logger.warning("Failed to update launch-at-login errorSummary=\(privacySafeErrorSummary(error), privacy: .public)")
        }
    }

    private func installEscapeMonitor() {
        localKeyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.dictation.handleEscapeEvent(event)
            return event
        }

        globalKeyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.dictation.handleEscapeEvent(event)
        }
    }

    private func logITNStatusOnStartup() {
        // off-main post-processing: enable/span moved into TranscriptPostProcessor (read at
        // process time); launch logs availability + version only.
        if NemoTextProcessing.isAvailable {
            let version = NemoTextProcessing.version ?? "unknown"
            logger.info("ITN ready version=\(version, privacy: .public)")
        } else {
            logger.warning("ITN unavailable")
        }
    }

    /// First-use warmup for post-processing subsystems whose lazy init would
    /// otherwise land inside the FIRST dictation after every launch.
    /// Utility QoS, off the critical path; results discarded.
    private func warmupPostProcessing() {
        Task(priority: .utility) {
            _ = NemoTextProcessing.normalizeSentence("warmup one two three")
            await MainActor.run { [weak self] in
                self?.logger.info("Post-processing warmup complete")
            }
        }
    }

    private func requestMicrophoneAccessFromOnboarding() async {
        _ = await AudioRecorder.requestMicrophoneAccessIfNeeded()
        await dictation.prepareRuntimeIfPossible()
        refreshOnboardingState(reopenIfNeeded: false)
    }

    private func handleAudioDeviceChange(wake: Bool) {
        onboardingController?.microphoneCheck.stop()
        NotificationCenter.default.post(name: .audioDevicesDidChange, object: nil)
        if wake {
            dictation.handleSystemWake()
        } else {
            dictation.refreshAudioInputAfterDeviceChange()
        }
        refreshOnboardingState(reopenIfNeeded: false)
    }

    var hasActiveMicrophoneCheck: Bool { onboardingController != nil }

    func stopMicrophoneCheckForDictation() async {
        await onboardingController?.microphoneCheck.stopAndWait()
    }

    func dictationRequirementsAreMet() -> Bool {
        if let fast = onboardingSnapshotCache.fastReadyCheck(
            now: ContinuousClock.now,
            permissionsAreValid: {
                AVCaptureDevice.authorizationStatus(for: .audio) == .authorized &&
                AccessibilityHelper.isTrusted
            }
        ) {
            if fast.needsBackgroundRefresh {
                scheduleBackgroundOnboardingRefresh()
            }
            return true
        }
        return !currentOnboardingSnapshot().hasIncompleteRequirements
    }

    private func scheduleBackgroundOnboardingRefresh() {
        guard onboardingBackgroundRefreshTask == nil else { return }
        onboardingBackgroundRefreshTask = Task { @MainActor [weak self] in
            defer { self?.onboardingBackgroundRefreshTask = nil }
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            _ = self.currentOnboardingSnapshot()
        }
    }

    func showDictationSetupRepair() {
        showOnboardingWindow(mode: .repair)
    }

    func dictationReadinessChanged() {
        invalidateOnboardingSnapshot()
        guard onboardingWC?.window?.isVisible == true, let controller = onboardingController else { return }
        let snapshot = controller.snapshot
        if snapshot.isAudioReady != dictation.isAudioReady ||
            snapshot.isASRReady != dictation.isASRReady ||
            snapshot.preparationFailure != dictation.preparationFailure {
            controller.apply(snapshot: currentOnboardingSnapshot())
        }
    }

    func heldTranscriptStateChanged() {
        syncHeldTranscriptMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === statusItem?.menu {
            syncHeldTranscriptMenu()
        }
    }

    private func syncHeldTranscriptMenu() {
        heldTranscriptMenuSection?.update(
            hasHeldTranscript: dictation.hasHeldTranscript,
            destinationName: dictation.heldTranscriptDestinationName
        )
    }
}
