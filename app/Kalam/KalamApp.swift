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
final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum LatencyTuningOptions {
        static let postRollMinMsKey = "internal.latency.postRollMinMs"
        static let postRollMaxMsKey = "internal.latency.postRollMaxMs"
        static let pasteDelayShortMsKey = "internal.latency.pasteDelayShortMs"
        static let pasteDelayLongMsKey = "internal.latency.pasteDelayLongMs"
        /// K-50 experiment kill switch (default OFF — ships dark).
        static let pidPasteEnabledKey = "internal.latency.pidPasteEnabled"
        static let enableStageTimingKey = "internal.latency.enableStageTiming"
        static let startStageTimingKey = "internal.latency.startStageTiming"
        // Task 5 (K-56): Tier-1 SET+verify per-reference timeout override (default OFF, 0 = unset).
        // Legal per AX law: non-system-wide set does NOT propagate.
        static let pasteSetVerifyTimeoutOverrideMsKey = "internal.paste.setVerifyTimeoutOverrideMs"
        // Task 3 (K-54): SNR-aware extension kill switches + retune path.
        static let snrAwareEnabledKey = "internal.latency.snrAwareEnabled"
        static let snrTrustDbKey = "internal.latency.snrTrustDb"
        static let snrAbsoluteCapMsKey = "internal.latency.snrAbsoluteCapMs"
        static let snrQuietToStopMsKey = "internal.latency.snrQuietToStopMs"
        static let snrHighDbKey = "internal.latency.snrHighDb"
        static let snrHighQuietToStopMsKey = "internal.latency.snrHighQuietToStopMs"
        static let snrRelativeCapKey = "internal.latency.snrRelativeCap"
        static let snrFloorMarginDbKey = "internal.latency.snrFloorMarginDb"
        static let speculativeAsrEnabledKey = "internal.latency.speculativeAsrEnabled"

        static let defaultPostRollMinMs = 100
        static let defaultPostRollMaxMs = 150
        static let defaultPasteDelayShortMs = 50
        static let defaultPasteDelayLongMs = 80
        static let defaultEnableStageTiming = true
        static let defaultSnrAwareEnabled = true
        static let defaultSnrTrustDb: Float = 12
        static let defaultSnrAbsoluteCapMs = 1500
        static let defaultSnrQuietToStopMs = 100
        static let defaultSnrRelativeCap: Float = 0.30
        static let defaultSnrFloorMarginDb: Float = 3
        static let defaultSpeculativeAsrEnabled = true

        /// Build the Task-3 config from defaults. When the kill switch is OFF,
        /// returns a `.fixed` config identical to the K-49 behavior. When ON,
        /// returns `.snrAware` with per-key overrides (missing keys fall back
        /// to the Jot-derived constants). Documented retune path: write the
        /// `internal.latency.snr*` keys and restart; no code change required.
        nonisolated static func snrConstants(from defaults: UserDefaults) -> PostRollDecision.ExtensionConstants {
            var c = PostRollDecision.ExtensionConstants()
            // Each key may be absent (0 sentinel) — only override when
            // explicitly set. Float keys require object check to disambiguate
            // "not set" (0.0) from intentional 0; use object(forKey:) presence.
            if defaults.object(forKey: snrTrustDbKey) != nil {
                c.trustSnrDb = defaults.float(forKey: snrTrustDbKey)
            }
            if defaults.object(forKey: snrAbsoluteCapMsKey) != nil {
                let v = defaults.integer(forKey: snrAbsoluteCapMsKey)
                if v > 0 { c.absoluteCapMs = v }
            }
            if defaults.object(forKey: snrQuietToStopMsKey) != nil {
                let v = defaults.integer(forKey: snrQuietToStopMsKey)
                if v > 0 { c.quietToStopMs = v }
            }
            if defaults.object(forKey: snrHighDbKey) != nil {
                c.highSnrDb = defaults.float(forKey: snrHighDbKey)
            }
            if defaults.object(forKey: snrHighQuietToStopMsKey) != nil {
                let v = defaults.integer(forKey: snrHighQuietToStopMsKey)
                if v > 0 { c.highSnrQuietToStopMs = v }
            }
            if defaults.object(forKey: snrRelativeCapKey) != nil {
                c.relativeCap = defaults.float(forKey: snrRelativeCapKey)
            }
            if defaults.object(forKey: snrFloorMarginDbKey) != nil {
                c.floorMarginDb = defaults.float(forKey: snrFloorMarginDbKey)
            }
            return c
        }

        nonisolated static func isSnrAwareEnabled(defaults: UserDefaults) -> Bool {
            guard defaults.object(forKey: snrAwareEnabledKey) != nil else {
                return defaultSnrAwareEnabled
            }
            return defaults.bool(forKey: snrAwareEnabledKey)
        }

        nonisolated static func isSpeculativeAsrEnabled(defaults: UserDefaults) -> Bool {
            guard defaults.object(forKey: speculativeAsrEnabledKey) != nil else {
                return defaultSpeculativeAsrEnabled
            }
            return defaults.bool(forKey: speculativeAsrEnabledKey)
        }

        nonisolated static func postRollConfig(postRollMs: Int, defaults: UserDefaults) -> PostRollDecision.Config {
            guard isSnrAwareEnabled(defaults: defaults) else {
                return PostRollDecision.Config(minMs: AppDelegate.postRollEarlyExitMinMs, maxMs: postRollMs)
            }
            // Enabled (default ON after Task 3)
            let constants = snrConstants(from: defaults)
            return PostRollDecision.Config(
                minMs: AppDelegate.postRollEarlyExitMinMs,
                maxMs: postRollMs,
                extensionPolicy: .snrAware(constants)
            )
        }
    }

    /// K-49: small safety floor for the early-exit stop. The trailing-phoneme
    /// protection comes from the 3-consecutive-silent-polls rule; this floor
    /// just avoids finishing on the very first polls after key-up.
    nonisolated static let postRollEarlyExitMinMs = 60

    /// Adaptive post-roll for the audio stop pipeline: estimate segment duration
    /// from PTT hold time, clamp to the configured 100–150 ms range (50–400/500
    /// hard bounds), floors at the min for short bursts to avoid over-trimming.
    static func postRollForSegment(
        pttDown: CFAbsoluteTime,
        pttUp: CFAbsoluteTime,
        defaults: UserDefaults,
        logger: Logger
    ) -> Int {
        let segmentEstimateMs = Int((pttUp - pttDown) * 1000)
        let configuredPostRollMin = max(50, min(400, defaults.integer(forKey: LatencyTuningOptions.postRollMinMsKey)))
        let configuredPostRollMax = max(configuredPostRollMin, min(500, defaults.integer(forKey: LatencyTuningOptions.postRollMaxMsKey)))
        let postRollMs = min(configuredPostRollMax, max(configuredPostRollMin, segmentEstimateMs))
        if KalamDiagnosticFlags.verboseAudio {
            logger.debug("Post-roll computed segmentEstimateMs=\(segmentEstimateMs, privacy: .public) postRollMs=\(postRollMs, privacy: .public)")
        }
        return postRollMs
    }

    private var statusItem: NSStatusItem!
    private var setupMenuItem: NSMenuItem!
    private let asr = ASRService()
    private let audio = AudioRecorder()
    private let audioPreparation = AudioPreparation()
    private let warmPool = WarmEnginePool()
    private let overlay = DictationOverlayController()
    private let hotkeyRegistration = HotkeyRegistrationController()
    private let paster = PasteService()
    private let logger = Logger(subsystem: "singhkays.Kalam", category: "DictationRuntime")

    private var dictationDestination: PasteService.Destination?
    private var dictationTargetElement: AXUIElement?
    private var heldTranscript: PasteService.HeldTranscript?
    private var heldDeliveryTask: Task<Void, Never>?
    private var speculativeWatcherTask: Task<Void, Never>?
    private var pendingSpeculativeASR: PendingSpeculativeASR?
    private var sealedSpeculativeChunks: [SealedChunkASR] = []
    private var sealedCommittedOffset = 0

    // K-52: pure lifecycle decision state (DictationStateMachine). Mutated
    // only through dispatchLifecycle, which realizes the machine's ordered
    // effects against app state.
    private var lifecycle: DictationState = .idle
    /// App-side record of the committed text for the most recent session (the
    /// machine deliberately carries no payload). Preserve effects copy this
    /// into the hold chip; a newer session's commit overwrites it. The target
    /// PID is snapshotted at stop time — by the time the text lands, a newer
    /// session may have re-captured the target.
    private struct CommittedTranscript {
        let session: SessionID
        let text: String
        let destination: PasteService.Destination?
    }
    private var committedTranscript: CommittedTranscript?
    /// A preserved transcript's hold chip is deferred while a newer session
    /// owns the capsule; surfaced the moment the machine rests.
    private var pendingHeldNotice = false
    /// Preserve effect fired BEFORE the text existed (interrupt during the
    /// ASR await): remember whose transcript to materialize when the task
    /// returns with text after the superseding recording starts.
    private var pendingPreserveSession: SessionID?

    private var isRecording: Bool { pttState.isRecording }
    private var isASRReady = false
    private var isASRSetupIssue = false
    private var asrRecordingBlockMessage = "Model loading..."
    private var isAudioReady = false
    private var pttDownTime: CFAbsoluteTime = 0
    private var startLatencyProbe: RecordingStartLatencyProbe?
    private var napActivity: NSObjectProtocol?
    private var cachedOnboardingSnapshot: OnboardingStatusSnapshot?
    private var cachedOnboardingSnapshotAt: ContinuousClock.Instant?
    /// Freshness backstop; event-driven invalidation below is the primary mechanism.
    private static let onboardingSnapshotMaxAge: Duration = .seconds(2)
    /// Ready-state TTL: steady-state presses reuse cached model/mic enumeration for 30 s
    /// while live TCC checks run cheaply per press and config listeners invalidate immediately.
    private static let onboardingSnapshotReadyMaxAge: Duration = .seconds(30)
    private var pttUpTime: CFAbsoluteTime = 0
    private var pressedHotkeyActivationMode: PTTActivationMode?
    private var transcriptionWork: (session: SessionID, task: Task<Void, Never>)?
    /// Mid-hold stall watchdog (Bluetooth-dropout hardening): warns live when
    /// tap callbacks stop arriving mid-recording. Cancelled on every stop,
    /// cancel, wake-teardown, and terminate path alongside transcription work.
    private var micStallWatchdogTask: Task<Void, Never>?
    /// Overlay watchdog (stranded-capsule backstop): armed on every lifecycle
    /// transition, cancelled on terminal states. If the overlay shows a
    /// non-idle state with no lifecycle event for the full timeout, the
    /// capsule is stranded (every live session died without a terminal
    /// presentation) and gets reset. See SessionRecoveryPolicy.OverlayWatchdog.
    private var overlayWatchdogTask: Task<Void, Never>?
    private var overlayWatchdogGeneration = 0
    private var lastLifecycleEventAt: CFAbsoluteTime?
    /// Audio teardown for the current stop/cancel (post-roll + drain + engine stop).
    /// New recordings await its completion before collecting, so sessions never
    /// overlap in the audio layer even when the transcription task is cancelled.
    private var recordingStopTask: Task<CapturedPCM, Never>?
    private var runtimePrepGeneration = 0
    private var requestedASRSelection: ASRModelSelection?
    /// Bounded-start pending state (engine-start freeze hardening): a press
    /// whose engine start is still in flight off-main. Between key-down and
    /// commit the PTT machine stays idle — key-up, Esc, a superseding press,
    /// quit, wake, or a device change during the window abandons the attempt
    /// instead of freezing or half-committing a session.
    private var pendingStartTask: Task<Void, Never>?
    private var pendingStartGeneration = 0
    private var recordingSessions = RecordingSessionTracker()
    private let ptt = PTTStateMachine()
    private var pttState = PTTStateMachine.State()
    
    private var settingsWC: NSWindowController?
    private var onboardingWC: NSWindowController?
    private var onboardingController: OnboardingFlowController?
    private var notificationObservers: [NSObjectProtocol] = []
    private var modelsConfigCoalesceTask: Task<Void, Never>?
    private var localKeyDownMonitor: Any?
    private var globalKeyDownMonitor: Any?
    private var audioMonitor: AudioDeviceMonitor?
    private var inputRefreshPending = false
    private var interruptedDrainGeneration: Int?
    private var duckingStartWorkItem: DispatchWorkItem?
    private let recordingChime = NSSound(named: NSSound.Name("Breeze"))
    private var recordingChimePlayer: AVAudioPlayer?
    private let recordingChimeVolume: Float = 0.15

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
        let generalSettings = GeneralSettingsConfiguration.load()
        NSApp.setActivationPolicy(generalSettings.showInDock ? .regular : .accessory)
        prepareRecordingChime()
        
        // Register user defaults for ducking + Task-3 SNR tuning (retune path:
        // `defaults write singhkays.Kalam internal.latency.snr* …` then restart)
        UserDefaults.standard.register(defaults: [
            "duckEnabled": true,
            GeneralSettingsKeys.launchAtLogin: GeneralSettingsConfiguration.defaults.launchAtLogin,
            GeneralSettingsKeys.showInDock: GeneralSettingsConfiguration.defaults.showInDock,
            GeneralSettingsKeys.escapeCancelsRecording: GeneralSettingsConfiguration.defaults.escapeCancelsRecording,
            GeneralSettingsKeys.indicatorPlacementPreset: GeneralSettingsConfiguration.defaults.indicatorPlacement.rawValue,
            GeneralSettingsKeys.muteWhileRecording: GeneralSettingsConfiguration.defaults.muteWhileRecording,
            LatencyTuningOptions.postRollMinMsKey: LatencyTuningOptions.defaultPostRollMinMs,
            LatencyTuningOptions.postRollMaxMsKey: LatencyTuningOptions.defaultPostRollMaxMs,
            LatencyTuningOptions.pasteDelayShortMsKey: LatencyTuningOptions.defaultPasteDelayShortMs,
            LatencyTuningOptions.pasteDelayLongMsKey: LatencyTuningOptions.defaultPasteDelayLongMs,
            LatencyTuningOptions.enableStageTimingKey: LatencyTuningOptions.defaultEnableStageTiming,
            LatencyTuningOptions.startStageTimingKey: true,
            LatencyTuningOptions.pasteSetVerifyTimeoutOverrideMsKey: 0,
            LatencyTuningOptions.snrAwareEnabledKey: LatencyTuningOptions.defaultSnrAwareEnabled,
            LatencyTuningOptions.snrTrustDbKey: LatencyTuningOptions.defaultSnrTrustDb,
            LatencyTuningOptions.snrAbsoluteCapMsKey: LatencyTuningOptions.defaultSnrAbsoluteCapMs,
            LatencyTuningOptions.snrQuietToStopMsKey: LatencyTuningOptions.defaultSnrQuietToStopMs,
            LatencyTuningOptions.snrRelativeCapKey: LatencyTuningOptions.defaultSnrRelativeCap,
            LatencyTuningOptions.snrFloorMarginDbKey: LatencyTuningOptions.defaultSnrFloorMarginDb,
            LatencyTuningOptions.speculativeAsrEnabledKey: LatencyTuningOptions.defaultSpeculativeAsrEnabled,
            // Diagnostic console gating (default OFF): high-frequency audio /
            // enumeration telemetry. Enable with:
            // defaults write singhkays.Kalam internal.logging.verboseAudio -bool YES
            KalamDiagnosticFlags.verboseAudioKey: false
        ])
        // Dead keys from removed features must not linger (see above).
        Self.removeLegacyDefaults()

        // App Nap guard: defeats timer coalescing while allowing idle system sleep
        // (plain .userInitiated disables idle system sleep).
        napActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Dictation hotkey responsiveness"
        )

        SystemAudioDucker.shared.initialize()
        overlay.setWaveformProvider { [weak self] in
            self?.audio.recentWaveform(sampleCount: 512) ?? []
        }
        overlay.setPasteHeldTranscriptAction { [weak self] in
            self?.pasteHeldTranscript()
        }
        // K-52 discard: clear the held-transcript slot without delivering.
        overlay.setDestroyHeldTranscriptAction { [weak self] in
            self?.discardHeldTranscript()
        }
        overlay.prewarm()

        // Status bar icon/menu
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            // 1. Load the image by its name from your Assets.xcassets file.
            if let image = NSImage(named: "MenuBarIcon") {
                
                button.image = image
            }
        }
        let menu = NSMenu()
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
        menu.addItem(NSMenuItem(title: "Quit Kalam", action: #selector(quit), keyEquivalent: "q"))
        statusItem.menu = menu
        
        // Load custom dictionary at startup
        CustomDictionaryManager.shared.bootstrap()
        logITNStatusOnStartup()
        warmupPostProcessing()

        hotkeyRegistration.onPTTChanged = { [weak self] isDown in
            self?.handleHotkeyEvent(isDown: isDown)
        }
        hotkeyRegistration.start()
        hotkeyRegistration.onChange = { [weak self] configurationChanged in
            guard let self else { return }
            if configurationChanged, self.pressedHotkeyActivationMode == nil {
                self.pttState.resetForConfigurationChange()
            }
            self.refreshOnboardingState(reopenIfNeeded: false)
        }

        notificationObservers.append(NotificationCenter.default.addObserver(
            forName: .modelsConfigurationDidChange,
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
                if self.requestedASRSelection != ModelsConfiguration.load().asrSelection {
                    self.isASRReady = false
                }
                self.modelsConfigCoalesceTask?.cancel()
                let run = Task { @MainActor [weak self] in
                    guard let self else { return }
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    guard !Task.isCancelled else { return }
                    // Refresh first so the UI reflects the new config immediately
                    // (availability is a fast disk check); ASR prep runs in the
                    // background, then a final refresh flips isASRReady.
                    self.refreshOnboardingState(reopenIfNeeded: false)
                    await self.prepareRuntimeIfPossible()
                    guard !Task.isCancelled else { return }
                    self.refreshOnboardingState(reopenIfNeeded: false)
                }
                self.modelsConfigCoalesceTask = run
                await run.value
            }
        })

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
                await self.prepareRuntimeIfPossible()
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
                    self.refreshAudioInputAfterDeviceChange()
                }
            },
            onWake: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.handleSystemWake()
                }
            }
        )
        audioMonitor = monitor

        // Task 7 (K-58) FnUsageAdvisor removed 2026-10-02 with the Fn hotkey
        // option (owner: unreliable trigger) — the advisor only protected Fn
        // users, so it goes with the option. Karabiner launch/terminate
        // observers below were advisor-only and go too.
        applyGeneralSettings()
        installEscapeMonitor()
        refreshOnboardingState(reopenIfNeeded: hotkeyRegistration.registrationError != nil)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.prepareRuntimeIfPossible()
            self.refreshOnboardingState(reopenIfNeeded: true)
        }

    }

    @objc private func quit() {
        // Termination must never wait on the audio stack: a HAL-wedged engine
        // start cannot block quit anymore. The pending attempt (if any) is
        // abandoned — it self-cleans or dies with the process.
        cancelPendingStartIfActive(reason: "quit")
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        CustomDictionaryManager.shared.flushPendingSave()

        // Abandon any pending bounded start FIRST so an in-flight (possibly
        // HAL-wedged) attempt can never commit or surface UI during teardown.
        // Deliberately no engine.stop() here: the audio stack is the one thing
        // that can hang, and process death reclaims the mic indicator anyway.
        cancelPendingStartIfActive(reason: "terminate")
        stopRecordingDucking()
        transcriptionWork?.task.cancel()
        cancelMicStallWatchdog()
        notificationObservers.forEach(NotificationCenter.default.removeObserver)
        notificationObservers.removeAll()
        modelsConfigCoalesceTask?.cancel()
        modelsConfigCoalesceTask = nil
        audioMonitor?.stop()
        audioMonitor = nil
        if let localKeyDownMonitor {
            NSEvent.removeMonitor(localKeyDownMonitor)
            self.localKeyDownMonitor = nil
        }
        if let globalKeyDownMonitor {
            NSEvent.removeMonitor(globalKeyDownMonitor)
            self.globalKeyDownMonitor = nil
        }
        if let napActivity {
            ProcessInfo.processInfo.endActivity(napActivity)
            self.napActivity = nil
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
        let now = ContinuousClock().now
        if let cached = cachedOnboardingSnapshot {
            let maxAge = OnboardingSnapshotCacheDecision.effectiveMaxAge(
                isReady: cached.canStartDictating,
                readyMaxAge: Self.onboardingSnapshotReadyMaxAge,
                incompleteMaxAge: Self.onboardingSnapshotMaxAge
            )
            let fastPermissionsValid = !cached.canStartDictating || (
                AVCaptureDevice.authorizationStatus(for: .audio) == .authorized &&
                AccessibilityHelper.isTrusted
            )
            if fastPermissionsValid,
               OnboardingSnapshotCacheDecision.shouldReuse(
                cachedAt: cachedOnboardingSnapshotAt,
                now: now,
                maxAge: maxAge) {
                return cached
            }
        }
        let snapshot = buildOnboardingSnapshot()
        cachedOnboardingSnapshot = snapshot
        cachedOnboardingSnapshotAt = now
        return snapshot
    }

    private func invalidateOnboardingSnapshot() {
        cachedOnboardingSnapshot = nil
        cachedOnboardingSnapshotAt = nil
    }

    private func buildOnboardingSnapshot() -> OnboardingStatusSnapshot {
        let config = ModelsConfiguration.load()
        let onboardingConfig = OnboardingConfiguration.load()
        let hotkeyConfig = hotkeyRegistration.configuration
        let installedModels = ModelSetupSupport.installedModelVersions(in: config)
        let selectedAvailability = config.availability(for: config.asrVersion)
        
        let selectedInputUID = UserDefaults.standard.string(forKey: GeneralSettingsKeys.selectedInputUID)
        let selectedMicName = MicrophoneDeviceService.availableInputDevices().first(where: { $0.uid == selectedInputUID })?.name
        
        return OnboardingStatusSnapshot.evaluate(
            microphoneAuthorization: AVCaptureDevice.authorizationStatus(for: .audio),
            selectedMicrophoneUID: selectedInputUID,
            selectedMicrophoneName: selectedMicName,
            accessibilityTrusted: AccessibilityHelper.isTrusted,
            hasAttemptedAccessibilitySetup: onboardingConfig.hasAttemptedAccessibilitySetup,
            hotkeyConfig: hotkeyConfig,
            hasPickedHotkey: onboardingConfig.hasPickedHotkey,
            hasRegisteredHotkey: hotkeyRegistration.activeConfiguration != nil,
            hotkeyRegistrationError: hotkeyRegistration.registrationError,
            selectedModelVersion: config.asrVersion,
            modelLibraryURL: config.modelLibraryURL,
            selectedModelAvailability: selectedAvailability,
            installedModelVersions: installedModels,
            hasCompletedRequiredSetup: onboardingConfig.hasCompletedRequiredSetup,
            hasConfirmedModelLocation: onboardingConfig.hasConfirmedModelLocation,
            isAudioReady: isAudioReady,
            isASRReady: isASRReady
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
                    await self.prepareRuntimeIfPossible()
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
                return !self.isRecording && !self.pttState.isPending
                    && !self.audio.isStartInFlight && self.recordingStopTask == nil
            },
            loadHotkeyConfiguration: { [hotkeyRegistration] in
                hotkeyRegistration.configuration
            },
            saveHotkeyConfiguration: { [hotkeyRegistration] in
                hotkeyRegistration.update(configuration: $0)
            },
            startDictationAction: { [weak self] in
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
            overlay.showInfoAndAutoHide("Kalam is ready. Press \(hotkeyLabel) to speak.")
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
            self?.handleEscapeEvent(event)
            return event
        }

        globalKeyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleEscapeEvent(event)
        }
    }

    func handleEscapeEvent(_ event: NSEvent, defaults: UserDefaults = .standard) {
        guard event.keyCode == 53 else { return } // Escape
        // Abandon a bounded start even when cancellation of committed sessions is disabled.
        if cancelPendingStartIfActive(reason: "escDuringPending") { return }
        guard let phase = lifecycle.phase,
              GeneralSettingsConfiguration.load(from: defaults).escapeCancelsRecording else { return }

        let willShowDeferredHold = pendingHeldNotice && heldTranscript != nil
        guard dispatchLifecycle(.escPressed, context: "esc") else { return }
        dictationDestination = nil
        dictationTargetElement = nil

        switch phase {
        case .recording:
            pttState.recordingDidStop()
            cancelSpeculativeASR()
            cancelMicStallWatchdog()
            stopRecordingDucking()
            playRecordingChime()
            discardRecordingAudio()
        case .finalizing:
            // Interrupt post-roll. The existing stop task still owns the drain and teardown.
            cancelSpeculativeASR()
            recordingStopTask?.cancel()
        default:
            cancelSpeculativeASR()
        }

        // The lifecycle dispatch presents preserved text as the session settles.
        if case .cancelled = lifecycle, !willShowDeferredHold {
            overlay.showInfoAndAutoHide("Recording canceled")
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
    /// otherwise land inside the FIRST dictation after every launch (measured
    /// 2026-08-25: cleanup+itn+dictionary stage 52 ms first press vs 5 ms warm,
    /// dominated by NSSpellChecker.shared first use in the grammar pass).
    /// Utility QoS, off the critical path; results discarded.
    private func warmupPostProcessing() {
        Task(priority: .utility) {
            _ = NemoTextProcessing.normalizeSentence("warmup one two three")
            #if canImport(AppKit)
            // Mirror the engine's grammar-pass call shape (checkString with
            // .spelling + .grammar) so the same subsystems initialize now.
            let checker = NSSpellChecker.shared
            let docTag = NSSpellChecker.uniqueSpellDocumentTag()
            _ = checker.check(
                "warmup sentence",
                range: NSRange(location: 0, length: 15),
                types: NSTextCheckingTypes(NSTextCheckingResult.CheckingType.spelling.union(.grammar).rawValue),
                options: nil,
                inSpellDocumentWithTag: docTag,
                orthography: nil,
                wordCount: nil
            )
            checker.closeSpellDocument(withTag: docTag)
            #endif
            await MainActor.run { [weak self] in
                self?.logger.info("Post-processing warmup complete")
            }
        }
    }

    /// off-main post-processing: nonisolated + async => runs on the global executor (SE-0338),
    /// NOT the MainActor. Captures only Sendable values.
    private nonisolated static func postProcessTranscript(
        _ processor: TranscriptPostProcessor,
        _ text: String
    ) async -> TranscriptPostProcessor.Output {
        processor.process(text)
    }

    private func requestMicrophoneAccessFromOnboarding() async {
        _ = await AudioRecorder.requestMicrophoneAccessIfNeeded()
        await prepareRuntimeIfPossible()
        refreshOnboardingState(reopenIfNeeded: false)
    }

    private func prepareRuntimeIfPossible() async {
        runtimePrepGeneration += 1
        let generation = runtimePrepGeneration

        let config = ModelsConfiguration.load()
        let selection = config.asrSelection
        if requestedASRSelection != selection {
            isASRReady = false
            isASRSetupIssue = false
            asrRecordingBlockMessage = "Model loading..."
        }
        requestedASRSelection = selection

        // Track 3A: overlap ASR initialization with launch-time audio graph preparation.
        async let asrInitError: Error? = {
            do {
                try await self.asr.initialize(using: config)
                return nil
            } catch {
                return error
            }
        }()

        let microphoneAuthorization = AVCaptureDevice.authorizationStatus(for: .audio)
        if microphoneAuthorization != .authorized {
            isAudioReady = false
        } else if !isRecording, !audio.isStartInFlight, recordingStopTask == nil {
            do {
                // Same candidate walk as press time so preparedInputDeviceID already
                // matches the device the first press will request (early-return path).
                _ = try prepareAudioForRecording()
                isAudioReady = true
                // Task-1: fill the spare so the next press hits the pool.
                warmPool.prewarmNext()
            } catch {
                isAudioReady = false
                logger.warning("Audio prepare failed errorSummary=\(privacySafeErrorSummary(error), privacy: .public)")
            }
        }

        if let error = await asrInitError {
            if error is CancellationError { return }
            logger.warning("ASR init failed errorSummary=\(privacySafeErrorSummary(error), privacy: .public)")
        }
        let status = await asr.status
        guard generation == runtimePrepGeneration, selection == ModelsConfiguration.load().asrSelection else { return }
        invalidateOnboardingSnapshot()
        isASRReady = status.isReady
        isASRSetupIssue = status.isSetupIssue
        asrRecordingBlockMessage = status.recordingBlockMessage
    }

    private func refreshAudioInputAfterDeviceChange() {
        onboardingController?.microphoneCheck.stop()
        NotificationCenter.default.post(name: .audioDevicesDidChange, object: nil)
        invalidateOnboardingSnapshot()
        inputRefreshPending = true
        warmPool.invalidate(reason: "deviceChange")

        let action = AudioInputTopologyAction.afterChange(
            starting: audio.isStartInFlight || pttState.isPending,
            recording: isRecording,
            draining: recordingStopTask != nil,
            streamIsLive: audio.captureEngineIsRunning && audioMonitor?.recordingDeviceIsAlive != false
        )
        switch action {
        case .rebuildGraph:
            refreshDeferredInputWhenIdle()
        case .abandonPendingStart:
            cancelPendingStartIfActive(reason: "deviceChange")
        case .deferRebuild:
            break
        case .finishCapture:
            pttUpTime = CFAbsoluteTimeGetCurrent()
            stopRecordingAndTranscribe(interruptedByDeviceChange: true)
        case .finishDrain:
            // An interrupted post-roll still owns the captured PCM. Cancel
            // its wait so its existing teardown hands the audio to ASR.
            interruptedDrainGeneration = audio.captureGeneration
            recordingStopTask?.cancel()
        }
        refreshOnboardingState(reopenIfNeeded: false)
    }

    private func refreshDeferredInputWhenIdle() {
        guard inputRefreshPending, !isRecording, !pttState.isPending,
              !audio.isStartInFlight, recordingStopTask == nil else { return }
        let loaded = MicrophonePriorityConfiguration.load()
        let normalized = MicrophoneDeviceService.normalize(config: loaded)
        if normalized != loaded { normalized.save() }

        do {
            _ = try prepareAudioForRecording()
            isAudioReady = true
        } catch {
            isAudioReady = false
            logger.warning("Audio refresh after device change failed errorSummary=\(privacySafeErrorSummary(error), privacy: .public)")
        }
        invalidateOnboardingSnapshot()
    }

    /// microphone recovery after sleep or device change: system woke. Two failure modes to clear:
    /// 1. A phantom PTT session (toggle started before sleep, key-up lost) —
    ///    the first post-wake keypress would otherwise act as a STOP and
    ///    instantly "transcribe" a junk clip. Reset the machine silently
    ///    (no chime, no toast — wake should not beep).
    /// 2. A stale audio-graph binding — same refresh as a device change.
    private func handleSystemWake() {
        invalidateOnboardingSnapshot()
        warmPool.invalidate(reason: "wake")
        logger.info("System wake: resetting PTT state and refreshing audio input")
        // A bounded start in flight across sleep cannot be trusted to commit:
        // abandon it (self-cleans) so the first post-wake press starts fresh.
        cancelPendingStartIfActive(reason: "wake")
        cancelSpeculativeASR()
        stopRecordingDucking()
        let wasLifecycleActive = lifecycle.isActive
        if isRecording || wasLifecycleActive {
            transcriptionWork?.task.cancel()
            transcriptionWork = nil
            overlay.hide()
        }
        if isRecording {
            cancelMicStallWatchdog()
            dictationDestination = nil
            dictationTargetElement = nil
            // K-52: heldTranscript survives — same never-destroyed policy as
            // Escape (a parked transcript is a settled session's).
            discardRecordingAudio()
        }
        // K-52: out-of-band reset — system wake tore the session down with no
        // lifecycle event in the vocabulary. The one sanctioned bypass of
        // dispatchLifecycle (logged alongside the wake line above).
        lifecycle = .idle
        cancelOverlayWatchdog()
        pendingHeldNotice = false
        // wake handler PTT field reset: abandon (recordingDidStop + flag clear), NOT
        // resetForConfigurationChange — the latter keeps isRecording == true,
        // so the first post-wake keypress acted as a STOP on a junk clip.
        pttState.abandonActiveSession()
        // Wake tore the session down: release the pool gate (the stopTask above
        // finishes the engine stop; refresh below invalidates + rebuilds idle).
        warmPool.setRecordingActive(false)
        refreshAudioInputAfterDeviceChange()
    }

    private func handleHotkeyEvent(isDown: Bool) {
        guard let configuredMode = hotkeyRegistration.activeConfiguration?.activationMode else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if isDown {
            onboardingController?.microphoneCheck.stop()
            pressedHotkeyActivationMode = configuredMode
        }
        let pressMode = pressedHotkeyActivationMode ?? configuredMode
        let events = ptt.handle(
            isDown: isDown,
            now: now,
            activationMode: pressMode,
            state: &pttState
        )
        if !isDown {
            pressedHotkeyActivationMode = nil
            if pressMode != configuredMode {
                pttState.resetForConfigurationChange()
            }
        }
        for event in events {
            switch event {
            case .start(let triggerMode):
                pttDownTime = now
                var probe = RecordingStartLatencyProbe()
                probe.markWithTime(.hotkeyReceived, now)
                startLatencyProbe = probe
                // The machine latches the pending start SYNCHRONOUSLY: the
                // bounded engine commit lands up to ~2 s later, and every key
                // event in that window must decide against the pending start
                // (stop press aborts; holdOrToggle quick release converts),
                // never against a stale idle machine.
                pttState.beginPending(triggerMode)
                // Bounded start runs async off-main (freeze hardening): the
                // hotkey loop stays responsive. The machine now routes
                // pending-window second presses to .stop, so this supersede
                // branch is belt-and-braces for any .start that slips through.
                if pendingStartTask != nil {
                    pendingStartTask?.cancel()
                    pendingStartTask = nil
                    pendingStartGeneration &+= 1
                }
                pendingStartGeneration &+= 1
                let pendingGeneration = pendingStartGeneration
                let frontmost = NSWorkspace.shared.frontmostApplication
                pendingStartTask = Task { @MainActor [weak self] in
                    // Generation-guarded rollback: a superseded task that
                    // resumes after a newer press committed must not wipe the
                    // live session (unconditional rollback vaporized it).
                    let started = await self?.performStartRecording(pendingGeneration: pendingGeneration, frontmost: frontmost) ?? false
                    if !started, self?.pendingStartGeneration == pendingGeneration {
                        self?.pttState.rollbackPending()
                    }
                    self?.clearPendingStart(generation: pendingGeneration)
                }
            case .stop:
                pttUpTime = now
                stopRecordingAndTranscribe()
            case .suppressNextKeyUp:
                pttState.suppressNextKeyUp()
            }
        }
    }

    private func resolvePriorityOrderedMicrophones() -> [MicrophoneDeviceDescriptor] {
        // Hot path (every press): single enumeration. Config normalization
        // (which itself enumerates) stays on the infrequent device-change path
        // so one press doesn't cost 2-3 full CoreAudio sweeps + log bursts.
        let config = MicrophonePriorityConfiguration.load()
        return MicrophoneDeviceService.mergedPriorityList(config: config)
            .filter(\.isAvailable)
    }

    private func prepareAudioForRecording() throws -> String? {
        if inputRefreshPending {
            audio.invalidatePreparedState()
            inputRefreshPending = false
        }
        let candidates = resolvePriorityOrderedMicrophones()
        for candidate in candidates {
            do {
                // K-61: pass the already-resolved UID so the pool consult costs
                // zero extra CoreAudio enumerations (single sweep per press).
                try audio.prepare(preferredInputDeviceID: candidate.deviceID, preferredUID: candidate.uid, warmPool: warmPool)
                // Last-used convergence: a prepare that misses the spare
                // schedules nothing by itself, so nudge toward the just-used
                // device (no-op when fresh or when a refill is in flight).
                warmPool.ensureSpare(for: candidate.uid)
                return candidate.uid
            } catch {
                logger.warning("Audio input bind failed errorSummary=\(privacySafeErrorSummary(error), privacy: .public)")
                continue
            }
        }
        try audio.prepare(preferredInputDeviceID: nil, preferredUID: nil, warmPool: warmPool)
        warmPool.ensureSpare(for: nil)
        return nil
    }

    /// Failed-start contract: the generation-guarded task above rolls the
    /// machine's pending start back when its own generation is still current
    /// (guard failure, engine start failure/timeout/supersede, stale commit).
    /// A failed start leaves the machine idle — the pre-hardening contract.

    private func performStartRecording(pendingGeneration: Int, frontmost: NSRunningApplication?) async -> Bool {
        guard !isRecording, pendingStartGeneration == pendingGeneration, !Task.isCancelled else { return false }
        await onboardingController?.microphoneCheck.stopAndWait()
        guard !isRecording, pendingStartGeneration == pendingGeneration, !Task.isCancelled else { return false }
        let onboardingSnapshot = currentOnboardingSnapshot()
        guard !onboardingSnapshot.hasIncompleteRequirements else {
            showOnboardingWindow(mode: .repair)
            overlay.showInfoAndAutoHide("Complete setup to start dictation")
            return false
        }
        guard isAudioReady else {
            logger.warning("PTT ignored because audio input is not ready")
            overlay.showError("Microphone not ready", action: .openMicrophoneSettings, autoHideAfter: 4.0)
            return false
        }
        guard isASRReady else {
            logger.warning("PTT ignored because ASR is not ready; setupIssue=\(self.isASRSetupIssue, privacy: .public)")
            if isASRSetupIssue {
                showOnboardingWindow(mode: .repair)
                overlay.showError(asrRecordingBlockMessage, action: nil, autoHideAfter: 4.0)
            } else {
                overlay.showInfoAndAutoHide(asrRecordingBlockMessage)
            }
            return false
        }
        startLatencyProbe?.mark(.guardsCompleted)

        let deadline = ContinuousClock.now + .milliseconds(AudioStartPolicy.timeoutMs)
        // Finish the previous capture before preparing a new graph. Its PCM
        // and destination remain available to the previous transcription.
        if let stopTask = recordingStopTask {
            stopTask.cancel()
            _ = await stopTask.value
        }
        let slotAvailable = await audio.waitForStartSlot(until: deadline)
        guard pendingStartGeneration == pendingGeneration, !Task.isCancelled else { return false }
        guard slotAvailable else {
            warmPool.setRecordingActive(false)
            overlay.showError("Microphone unavailable", action: .openMicrophoneSettings, autoHideAfter: 4.0)
            return false
        }

        warmPool.setRecordingActive(true)
        defer {
            if pendingStartGeneration == pendingGeneration, !isRecording {
                warmPool.setRecordingActive(false)
            }
        }

        do {
            let pickedUID = try prepareAudioForRecording()
            startLatencyProbe?.mark(.audioPrepared)
            UserDefaults.standard.set(pickedUID, forKey: GeneralSettingsKeys.selectedInputUID)
        } catch {
            logger.warning("Audio input setup failed before recording errorSummary=\(privacySafeErrorSummary(error), privacy: .public)")
            overlay.showError("Microphone setup failed", action: .openMicrophoneSettings, autoHideAfter: 4.0)
            return false
        }

        let startOutcome = await audio.startCollectingBounded(deadline: deadline) {
            pendingStartGeneration == pendingGeneration && pttState.commitPending()
        }
        guard startOutcome == .started else {
            if startOutcome != .superseded, pendingStartGeneration == pendingGeneration {
                overlay.showError("Microphone unavailable", action: .openMicrophoneSettings, autoHideAfter: 4.0)
            }
            return false
        }

        startLatencyProbe?.mark(.engineStarted)
        recordingSessions.beginNewRecording()
        let sessionID = recordingSessions.currentSessionID!
        let triggerMode = pttState.recordingTriggerMode ?? .hold
        audioMonitor?.trackRecordingDevice(audio.captureInputDeviceID)
        // Present "recording" only once audio is actually flowing. The capsule is
        // the user's "speak now" signal; showing it at engine-start invites
        // speech into a ~90 ms blind window (tap install + buffer fill +
        // converter prime on Bluetooth) and the opening fragment is lost. The
        // lifecycle still advances immediately below — only the visual signal
        // waits, bounded by a timeout so a dead mic can never suppress the UI
        // forever (the stall watchdog owns that case).
        do {
            let presentedSession = sessionID
            let presentedHoldMode = triggerMode == .hold
            Task { @MainActor [weak self] in
                guard let self else { return }
                let deadline = CFAbsoluteTimeGetCurrent() + 0.5
                var lastCallbacks = self.audio.publishedCallbackCount()
                while self.audio.lastSessionTiming.firstBufferAt == nil {
                    let remaining = deadline - CFAbsoluteTimeGetCurrent()
                    guard remaining > 0 else { break }
                    await self.audio.waitForNextBufferOrTimeout(
                        afterCallbackCount: lastCallbacks,
                        timeoutNanoseconds: UInt64(max(1, Int(remaining * 1_000_000_000)))
                    )
                    lastCallbacks = self.audio.publishedCallbackCount()
                    guard self.recordingSessions.isCurrentSession(presentedSession),
                          case .recording = self.lifecycle.phase else { return }
                }
                guard self.recordingSessions.isCurrentSession(presentedSession),
                      case .recording = self.lifecycle.phase else { return }
                self.overlay.showRecording(isHoldMode: presentedHoldMode)
                self.startLatencyProbe?.mark(.indicatorShown)
                if UserDefaults.standard.bool(forKey: LatencyTuningOptions.startStageTimingKey),
                   let line = self.startLatencyProbe?.summaryLine() {
                    self.logger.info("Recording start latency \(line, privacy: .public) transport=\(self.audio.lastSessionTiming.transportTag, privacy: .public)")
                }
                self.startLatencyProbe = nil
            }
        }
        // K-52: the start committed — advance the machine (this is where a
        // superseded session's transcript gets preserved / its tasks killed).
        dispatchLifecycle(.keyDown(session: sessionID), context: "start")
        // Credit-on-start approximation: the recorder exposes no main-thread
        // first-buffer hook, so `warming` collapses here. The warming-state
        // policy (abandon / Esc) stays exercised headlessly in the machine
        // tests; `locked` mirrors the PTT trigger mode (toggle = latched).
        dispatchLifecycle(.captureStarted(session: sessionID, locked: triggerMode == .toggle), context: "capture")
        // NOTE: indicatorShown + the latency summary line now live in the
        // first-buffer-gated presentation task above, so toIndicatorMs measures
        // the honest "speak now" signal rather than engine start.
        // Mid-hold stall watchdog starts only on a committed recording (same
        // gate as the lifecycle machine advance below).
        startMicStallWatchdog(isHoldMode: triggerMode == .hold)
        let isBluetoothStart = self.audio.lastSessionTiming.transportTag == "bluetooth"
        startSpeculativeWatcher(
            sessionID: sessionID,
            audioGeneration: audio.captureGeneration,
            padMs: isBluetoothStart ? 1000 : 300,
            isBluetooth: isBluetoothStart
        )

        // Bluetooth HFP protection: opening the SCO mic flips the whole
        // Bluetooth route (A2DP music -> HFP call). Any output touch during
        // that flip — chime at full volume, duck/mute volume set, ring
        // reconfig (skipped in prepare) — risks the HAL overload stall seen
        // live (617ms first buffer, then tap starvation to shortfall). The
        // indicator pill is the start cue on Bluetooth; audio stays untouched
        // until the stream settles. Mic-first order is unchanged.
        // Play chime (so user hears it at full volume)
        let chimeDuration: TimeInterval
        if isBluetoothStart {
            chimeDuration = 0
            logger.info("Bluetooth start: chime suppressed to protect HFP setup")
        } else {
            chimeDuration = playRecordingChime()
        }

        // Then duck system volume if enabled (slight delay so the chime is audible)
        if UserDefaults.standard.bool(forKey: "duckEnabled"), !isBluetoothStart {
            duckingStartWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isRecording, self.recordingSessions.isCurrentSession(sessionID) else { return }
                    SystemAudioDucker.shared.startDucking()
                }
            }
            duckingStartWorkItem = workItem
            let delay = max(0.12, min(0.6, chimeDuration))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        }

        // record-time paste target capture - deliberately AFTER the mic is live and
        // the indicator is up. Every AX reference involved is timeout-bounded
        // (AccessibilityFocusResolver bounds the system-wide query AND every
        // element it returns, so attribute reads cannot inherit the 6 s default).
        if let frontmost {
            dictationDestination = PasteService.Destination(frontmost)
            let resolution = try? AccessibilityFocusResolver.resolveFocusedElement(frontmostApp: frontmost).get()
            dictationTargetElement = resolution?.element
            if let resolution {
                overlay.refinePlacementIfMoved(focusHint: resolution.element)
            }
        } else {
            dictationDestination = nil
            dictationTargetElement = nil
        }
        // Task 5 (K-56): AX wake prefetch while the user is still speaking (not after transcript lands).
        // Lightweight, best-effort — warms the AX connection for the later Tier-1 SET.
        if let pid = dictationDestination?.pid {
            let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            // Fire and forget; no await, no log of transcript.
            _ = AccessibilityWaker.wakeIfNeeded(bundleID: bundleID, pid: pid)
        }
        return true
    }

    /// Returns true when a pending bounded start was active and has been
    /// abandoned. Rolls the machine's pending state back (a pending start IS
    /// machine decision state since the freeze hardening) and abandons the
    /// in-flight — possibly HAL-wedged — attempt, which self-cleans in the
    /// recorder. On success the machine has already committed, so this is
    /// only reachable while pending.
    @discardableResult
    private func cancelPendingStartIfActive(reason: String) -> Bool {
        guard pendingStartTask != nil || pttState.isPending else { return false }
        pttState.rollbackPending()
        pendingStartTask?.cancel()
        pendingStartTask = nil
        pendingStartGeneration &+= 1
        warmPool.setRecordingActive(false)
        logger.debug("Pending engine start abandoned reason=\(reason, privacy: .public)")
        return true
    }

    /// A finished pending-start task clears itself only if it is still the
    /// current one — a superseding press already advanced the generation, so
    /// the stale task's exit must not clobber the new pending handle.
    private func clearPendingStart(generation: Int) {
        guard pendingStartGeneration == generation else { return }
        pendingStartTask = nil
    }

    /// Mid-hold stall watchdog (Bluetooth-dropout hardening). Polls the tap
    /// callback count after a start grace; on stall it replaces the recording
    /// pill with a mic error (with a mic-settings action) so the user can
    /// release and retry instead of dictating into a dead mic. On recovery it
    /// re-shows the recording pill (timer restarts — cosmetic, documented).
    /// Warn-only: capture, transcription, and paste behavior are unchanged.
    private func cancelSpeculativeASR() {
        speculativeWatcherTask?.cancel()
        speculativeWatcherTask = nil
        pendingSpeculativeASR?.task.cancel()
        pendingSpeculativeASR = nil
        for chunk in sealedSpeculativeChunks {
            chunk.task.cancel()
        }
        sealedSpeculativeChunks.removeAll()
        sealedCommittedOffset = 0
    }

    private func takeSpeculativeSession(for generation: Int) -> SpeculativeSessionState? {
        speculativeWatcherTask?.cancel()
        speculativeWatcherTask = nil
        let pending = pendingSpeculativeASR
        pendingSpeculativeASR = nil
        let chunks = sealedSpeculativeChunks
        sealedSpeculativeChunks.removeAll()
        let committedOffset = sealedCommittedOffset
        sealedCommittedOffset = 0

        guard pending != nil || !chunks.isEmpty else { return nil }
        let matchingChunks = chunks.filter { $0.generation == generation }
        for chunk in chunks where chunk.generation != generation {
            chunk.task.cancel()
        }
        let matchingPending: PendingSpeculativeASR?
        if let pending, pending.generation == generation {
            matchingPending = pending
        } else {
            pending?.task.cancel()
            matchingPending = nil
        }
        guard matchingPending != nil || !matchingChunks.isEmpty else { return nil }
        return SpeculativeSessionState(
            generation: generation,
            sealedChunks: matchingChunks,
            committedSampleOffset: matchingChunks.isEmpty ? 0 : committedOffset,
            pendingTail: matchingPending
        )
    }

    private func startSpeculativeTask(
        samples: consuming [Float],
        startSampleOffset: Int = 0,
        snapshotSampleCount: Int? = nil,
        padMs: Int,
        generation: Int,
        postProcessor: TranscriptPostProcessor? = nil
    ) -> PendingSpeculativeASR {
        let totalSnapshotCount = snapshotSampleCount ?? (startSampleOffset + samples.count)
        let captured = CapturedPCM(consume samples)
        let task = Task<SpeculativeASRTaskResult, Never>(priority: .userInitiated) { [weak self, captured, totalSnapshotCount, padMs, postProcessor] in
            var input = captured.take()
            defer { input.secureZero() }
            guard let self, !Task.isCancelled else { return .failedOrCancelled }
            var preparationInput: [Float] = []
            swap(&preparationInput, &input)
            guard var prepared = await self.audioPreparation.prepare(samples: consume preparationInput, padMs: padMs) else {
                return .failedOrCancelled
            }
            defer { prepared.samples.secureZero() }
            guard !Task.isCancelled else { return .failedOrCancelled }
            guard let guardDiag = prepared.quality, guardDiag.verdict else {
                return .noSpeech(
                    originalSampleCount: prepared.originalSampleCount,
                    trimmedSampleCount: prepared.trimmedSampleCount,
                    quality: prepared.quality
                )
            }
            var normalized: [Float] = []
            swap(&normalized, &prepared.samples)
            let asrInputMs = Int(Double(normalized.count) / 16_000.0 * 1000)
            let asrStart = CFAbsoluteTimeGetCurrent()
            do {
                let text = try await self.asr.transcribe(samples: consume normalized)
                guard !Task.isCancelled else { return .failedOrCancelled }
                let asrDurationMs = Int((CFAbsoluteTimeGetCurrent() - asrStart) * 1000)
                let preProcessed: TranscriptPostProcessor.Output?
                if let postProcessor, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    preProcessed = await Self.postProcessTranscript(postProcessor, text.trimmingCharacters(in: .whitespacesAndNewlines))
                } else {
                    preProcessed = nil
                }
                guard !Task.isCancelled else { return .failedOrCancelled }
                return .transcribed(SpeculativeASROutcome(
                    snapshotSampleCount: totalSnapshotCount,
                    padMs: padMs,
                    originalSampleCount: prepared.originalSampleCount,
                    trimmedSampleCount: prepared.trimmedSampleCount,
                    trimCompletedAt: prepared.trimCompletedAt,
                    quality: guardDiag,
                    asrInputMs: asrInputMs,
                    text: text,
                    asrDurationMs: asrDurationMs,
                    postProcessed: preProcessed
                ))
            } catch {
                return .failedOrCancelled
            }
        }
        return PendingSpeculativeASR(
            generation: generation,
            startSampleOffset: startSampleOffset,
            snapshotSampleCount: totalSnapshotCount,
            padMs: padMs,
            task: task
        )
    }

    private func startSpeculativeWatcher(
        sessionID: SessionID,
        audioGeneration: Int,
        padMs: Int,
        isBluetooth: Bool
    ) {
        cancelSpeculativeASR()
        let defaults = UserDefaults.standard
        guard LatencyTuningOptions.isSpeculativeAsrEnabled(defaults: defaults) else { return }
        let snrConstants = LatencyTuningOptions.snrConstants(from: defaults)
        speculativeWatcherTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var lastCallbacks = self.audio.publishedCallbackCount()
            var lastAnalyzedCallbacks = lastCallbacks
            var lastSpeculatedCount: Int?
            var pauseTracker = ChunkedASRPolicy.PauseTracker()
            while !Task.isCancelled,
                  self.isRecording,
                  self.recordingSessions.isCurrentSession(sessionID) {
                await self.audio.waitForNextBufferOrTimeout(
                    afterCallbackCount: lastCallbacks,
                    timeoutNanoseconds: 40_000_000
                )
                guard !Task.isCancelled,
                      self.isRecording,
                      self.recordingSessions.isCurrentSession(sessionID) else { return }
                lastCallbacks = self.audio.publishedCallbackCount()

                guard var snapshot = self.audio.recentRingSnapshot(
                    expectedGeneration: audioGeneration, afterCallbackCount: lastAnalyzedCallbacks
                ) else { continue }
                lastAnalyzedCallbacks = snapshot.callbackCount
                let analysis = PostRollDecision.analyzeRingAtKeyUp(
                    samples: snapshot.samples,
                    sampleRate: 16_000,
                    floorMarginDb: snrConstants.floorMarginDb
                )
                snapshot.samples.secureZero()

                if let existing = self.pendingSpeculativeASR, analysis.trailingQuietMs == 0 {
                    existing.task.cancel()
                    self.pendingSpeculativeASR = nil
                }

                let count = snapshot.capturedSampleCount
                let committedOffset = self.sealedCommittedOffset
                let sustainedQuietMs = pauseTracker.observe(
                    capturedSamples: count,
                    committedOffset: committedOffset,
                    trailingQuietMs: analysis.trailingQuietMs
                )

                // 1C-2B / 1F-1 / 1F-3: On longer holds (>= 4 s wired / >= 6 s Bluetooth uncommitted
                // speech) with a sustained clause pause, seal the preceding chunk so ASR runs mid-hold.
                if let splitSample = ChunkedASRPolicy.shouldSealChunk(
                    committedOffset: committedOffset,
                    capturedSamples: count,
                    sustainedQuietMs: sustainedQuietMs,
                    ringAnalysis: analysis,
                    trustSnrDb: snrConstants.trustSnrDb,
                    isBluetooth: isBluetooth,
                    sealedChunkCount: self.sealedSpeculativeChunks.count
                ),
                await self.asr.isReady {
                    guard !Task.isCancelled,
                          self.isRecording,
                          self.recordingSessions.isCurrentSession(sessionID) else { return }
                    let sealedChunk: SealedChunkASR?
                    if let existing = self.pendingSpeculativeASR,
                       existing.generation == audioGeneration,
                       existing.startSampleOffset == committedOffset,
                       existing.padMs == padMs,
                       existing.snapshotSampleCount >= committedOffset + ChunkedASRPolicy.minimumChunkSamples(isBluetooth: isBluetooth) {
                        self.pendingSpeculativeASR = nil
                        sealedChunk = SealedChunkASR(
                            generation: audioGeneration,
                            startSampleOffset: committedOffset,
                            endSampleOffset: splitSample,
                            padMs: padMs,
                            task: existing.task
                        )
                    } else if let chunkSamples = self.audio.snapshotCapturedSamples(
                        expectedGeneration: audioGeneration,
                        range: committedOffset..<splitSample
                    ) {
                        self.pendingSpeculativeASR?.task.cancel()
                        self.pendingSpeculativeASR = nil
                        let chunkProcessor = TranscriptPostProcessor(
                            cleanupConfig: ModelsConfiguration.load().textCleanup,
                            dictionaryEngine: CustomDictionaryManager.shared.currentCompiledEngine
                        )
                        let chunkPending = self.startSpeculativeTask(
                            samples: consume chunkSamples,
                            startSampleOffset: committedOffset,
                            snapshotSampleCount: splitSample,
                            padMs: padMs,
                            generation: audioGeneration,
                            postProcessor: chunkProcessor
                        )
                        sealedChunk = SealedChunkASR(
                            generation: audioGeneration,
                            startSampleOffset: committedOffset,
                            endSampleOffset: splitSample,
                            padMs: padMs,
                            task: chunkPending.task
                        )
                    } else {
                        sealedChunk = nil
                    }
                    if let sealedChunk {
                        self.sealedSpeculativeChunks.append(sealedChunk)
                        self.sealedCommittedOffset = splitSample
                        self.lastSpeculatedCountResetHelper(&lastSpeculatedCount)
                        pauseTracker.reset()
                    }
                    continue
                }

                guard self.pendingSpeculativeASR == nil else { continue }
                let uncommittedCount = count - committedOffset
                guard SpeculativeASRPolicy.shouldTrigger(
                    capturedSamples: uncommittedCount,
                    lastSpeculatedSampleCount: lastSpeculatedCount.map { $0 - committedOffset },
                    ringAnalysis: analysis,
                    trustSnrDb: snrConstants.trustSnrDb,
                    isBluetooth: isBluetooth
                ),
                await self.asr.isReady else {
                    continue
                }
                guard !Task.isCancelled,
                      self.isRecording,
                      self.recordingSessions.isCurrentSession(sessionID),
                      let snapshot = self.audio.snapshotCapturedSamples(
                          expectedGeneration: audioGeneration,
                          range: committedOffset..<count
                      ) else {
                    continue
                }
                lastSpeculatedCount = count
                let specProcessor = TranscriptPostProcessor(
                    cleanupConfig: ModelsConfiguration.load().textCleanup,
                    dictionaryEngine: CustomDictionaryManager.shared.currentCompiledEngine
                )
                self.pendingSpeculativeASR = self.startSpeculativeTask(
                    samples: consume snapshot,
                    startSampleOffset: committedOffset,
                    snapshotSampleCount: count,
                    padMs: padMs,
                    generation: audioGeneration,
                    postProcessor: specProcessor
                )
            }
        }
    }

    private func lastSpeculatedCountResetHelper(_ value: inout Int?) {
        value = nil
    }

    private func startMicStallWatchdog(isHoldMode: Bool) {
        cancelMicStallWatchdog()
        micStallWatchdogTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(MicStallMonitor.graceMs) * 1_000_000)
            guard !Task.isCancelled, self.isRecording else { return }
            var monitor = MicStallMonitor()
            while !Task.isCancelled, self.isRecording {
                try? await Task.sleep(nanoseconds: UInt64(MicStallMonitor.pollIntervalMs) * 1_000_000)
                guard !Task.isCancelled, self.isRecording else { return }
                switch monitor.observe(count: self.audio.publishedCallbackCount()) {
                case .ok:
                    break
                case .warn:
                    // Warning level (not gated): visible at default log levels
                    // without verboseAudio, with a route-filterable transport tag.
                    let stalledTransport = self.audio.lastSessionTiming.transportTag
                    self.logger.warning("Mic stall detected: no audio callbacks recently transport=\(stalledTransport, privacy: .public)")
                    // Transport-aware copy: the old text always blamed AirPods,
                    // which misleads on builtin/USB stalls (e.g. HAL overload
                    // from background engine contention).
                    let stallMessage: String
                    switch stalledTransport {
                    case "bluetooth":
                        stallMessage = "Microphone signal lost — check your AirPods"
                    case "builtin":
                        stallMessage = "Microphone signal lost — check your Mac microphone"
                    case "usb":
                        stallMessage = "Microphone signal lost — check your USB microphone"
                    default:
                        stallMessage = "Microphone signal lost — check your microphone"
                    }
                    self.overlay.showError(stallMessage, action: .openMicrophoneSettings, autoHideAfter: nil)
                case .recovered:
                    self.logger.info("Mic stall recovered; signal flowing again")
                    self.overlay.showRecording(isHoldMode: isHoldMode)
                }
            }
        }
    }

    private func cancelMicStallWatchdog() {
        micStallWatchdogTask?.cancel()
        micStallWatchdogTask = nil
    }

    /// (Re)arms the overlay watchdog after a lifecycle transition. Terminal
    /// states cancel it — nothing can strand from idle/done/cancelled/failed.
    private func updateOverlayWatchdog() {
        overlayWatchdogTask?.cancel()
        overlayWatchdogTask = nil
        guard lifecycle.phase != nil else { return }
        lastLifecycleEventAt = CFAbsoluteTimeGetCurrent()
        overlayWatchdogGeneration &+= 1
        let generation = overlayWatchdogGeneration
        overlayWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(SessionRecoveryPolicy.OverlayWatchdog.timeoutSeconds * 1_000_000_000))
            guard let self, generation == self.overlayWatchdogGeneration else { return }
            let idleSeconds = CFAbsoluteTimeGetCurrent() - (self.lastLifecycleEventAt ?? 0)
            guard SessionRecoveryPolicy.OverlayWatchdog.shouldReset(
                isTerminalState: self.lifecycle.phase == nil,
                isRecording: self.isRecording,
                transcriptionActive: self.transcriptionWork != nil,
                idleSeconds: idleSeconds
            ) else { return }
            // Stranded: every live session died without a terminal presentation
            // (superseded stops return early by design, so nobody cleared the
            // overlay). Reset to idle rather than leaving transcribing up until
            // relaunch. Held transcripts survive — this only clears the chrome.
            self.logger.warning("Overlay watchdog fired: no lifecycle event for \(Int(idleSeconds))s with a non-idle overlay; resetting to idle")
            self.overlay.hide()
            self.lifecycle = .idle
            self.pendingHeldNotice = false
            self.pttState.abandonActiveSession()
        }
    }

    private func cancelOverlayWatchdog() {
        overlayWatchdogTask?.cancel()
        overlayWatchdogTask = nil
    }

    private func stopRecordingAndTranscribe(interruptedByDeviceChange: Bool = false) {
        if pttState.isPending {
            cancelPendingStartIfActive(reason: "stopDuringPending")
            return
        }
        guard isRecording else { return }
        pttState.recordingDidStop()
        cancelMicStallWatchdog()
        stopRecordingDucking()

        if !interruptedByDeviceChange { playRecordingChime() }

        overlay.showTranscribing()
        
        // Capture PTT times on MainActor before detaching
        let pttDown = self.pttDownTime
        let pttUp = self.pttUpTime
        let segmentEstimateMs = Int((pttUp - pttDown) * 1000)
        let postRollMs = interruptedByDeviceChange ? 0 : Self.postRollForSegment(
            pttDown: pttDown,
            pttUp: pttUp,
            defaults: .standard,
            logger: self.logger
        )
        // K-52: identity of the session being stopped — carried into the
        // transcription task so every pipeline callback names its session.
        let stopSessionID = recordingSessions.currentSessionID ?? UUID()
        // Pin the audio stop to the capture session being stopped NOW, before
        // any suspension. A rapid re-record bumps this id; the stale stop will
        // then no-op instead of draining the new session.
        let audioGeneration = audio.captureGeneration
        let captureTransport = audio.lastSessionTiming.transportTag
        let speculativeSession = interruptedByDeviceChange ? nil : takeSpeculativeSession(for: audioGeneration)
        if interruptedByDeviceChange { cancelSpeculativeASR() }

        // K-52: the unconditional cancels that lived here (and in
        // startRecording) are replaced by machine policy — a superseded
        // session's COMMITTED transcript is preserved, not vaporized (P0 #1);
        // an ASR-unfinished one is cancelled with its bytes discarded.
        dispatchLifecycle(.keyUp(session: stopSessionID), context: "stop")
        // K-52 (manual-gate finding): snapshot THIS session's paste target
        // now — a re-record re-captures the target before the interrupted
        // ASR returns, and the preserved text must promise the ORIGINAL app.
        let destination = self.dictationDestination
        let targetElement = self.dictationTargetElement

        // Audio teardown lives in its own task: the transcription task is
        // cancelled by the next session's start (stale-recording paste guard) and must NOT own the
        // engine-stop/drain step, or a rapid re-record would skip it and leave
        // the engine running under the next session.
        let stopTask = Task(priority: .userInitiated) { [weak self, audioGeneration, postRollMs, segmentEstimateMs] in
            guard let self else { return CapturedPCM([]) }
            defer {
                self.recordingStopTask = nil
                self.audioMonitor?.trackRecordingDevice(nil)
                if !self.isRecording && self.pendingStartTask == nil {
                    self.warmPool.setRecordingActive(false)
                }
                Task { @MainActor [weak self] in self?.refreshDeferredInputWhenIdle() }
            }
            if interruptedByDeviceChange {
                return CapturedPCM(self.audio.finishStop(expectedGeneration: audioGeneration))
            }
            // K-49: the tail-silence poll is the trailing-phoneme protection
            // (3 consecutive silent 20 ms windows + a small safety floor). The
            // old adaptive post-roll value is now the CEILING for the fixed
            // path; the SNR-aware policy (Task 3) extends it per room SNR.
            let config = LatencyTuningOptions.postRollConfig(postRollMs: postRollMs, defaults: .standard)
            return CapturedPCM(await self.audio.stopWithEarlyExit(
                pinnedGeneration: audioGeneration,
                config: config,
                segmentEstimateMs: segmentEstimateMs
            ))
        }
        recordingStopTask = stopTask
        
        // Run as an actor-inherited task instead of Task.detached so Swift 6 does not
        // send MainActor app state into an unisolated closure. Add post-roll to preserve trailing phonemes.
        let task = Task(priority: .userInitiated) { [weak self, pttDown, pttUp, segmentEstimateMs, postRollMs, stopTask, stopSessionID, destination, targetElement, speculativeSession] in
            defer { speculativeSession?.cancelAll() }
            guard let self else { return }
            defer {
                if self.transcriptionWork?.session == stopSessionID { self.transcriptionWork = nil }
            }
            guard !Task.isCancelled else { return }
            let defaults = UserDefaults.standard
            let stageTimingEnabled = defaults.bool(forKey: LatencyTuningOptions.enableStageTimingKey)
            let pipelineStart = CFAbsoluteTimeGetCurrent()
            var mark = pipelineStart
            
            func stageMark(_ label: String, at timestamp: CFAbsoluteTime? = nil) {
                guard stageTimingEnabled else { return }
                let now = timestamp ?? CFAbsoluteTimeGetCurrent()
                let deltaMs = Int((now - mark) * 1000.0)
                let cumulativeMs = Int((now - pipelineStart) * 1000.0)
                self.logger.info("Latency stage label=\(label, privacy: .public) deltaMs=\(deltaMs, privacy: .public) cumulativeMs=\(cumulativeMs, privacy: .public)")
                mark = now
            }
            
            let keyUpToStopStart = CFAbsoluteTimeGetCurrent()
            let prePostPadMs = captureTransport == "bluetooth" ? 1000 : 300
            let snrConstantsForStop = LatencyTuningOptions.snrConstants(from: defaults)
            let preBaseCleanupConfig = ModelsConfiguration.load().textCleanup
            let preProcessor = TranscriptPostProcessor(
                cleanupConfig: preBaseCleanupConfig,
                dictionaryEngine: CustomDictionaryManager.shared.currentCompiledEngine
            )
            let earlyNonAXClipboard = self.paster.prefetchClipboardSnapshotForNonAX(
                targetElement: targetElement,
                destinationPID: destination?.pid
            )
            var postKeyUpSpecTask: Task<PendingSpeculativeASR?, Never>?
            let isBluetoothStop = (captureTransport == "bluetooth")
            if !interruptedByDeviceChange,
               LatencyTuningOptions.isSpeculativeAsrEnabled(defaults: defaults),
               speculativeSession?.pendingTail == nil {
                let committedOffset = speculativeSession?.committedSampleOffset ?? 0
                let keyUpStartedAt = keyUpToStopStart
                postKeyUpSpecTask = Task<PendingSpeculativeASR?, Never>(priority: .userInitiated) { [weak self, audioGeneration, committedOffset, prePostPadMs, snrConstantsForStop, preProcessor, keyUpStartedAt, stopSessionID, isBluetoothStop] in
                    guard let self else { return nil }
                    var lastCallbacks: Int?
                    var lastAnalyzedCallbacks: Int?
                    let minDelayMs = isBluetoothStop
                        ? SpeculativeASRPolicy.bluetoothPostKeyUpTriggerDelayMs
                        : SpeculativeASRPolicy.postKeyUpTriggerDelayMs
                    let minQuietMs = isBluetoothStop
                        ? SpeculativeASRPolicy.bluetoothPostKeyUpMinTrailingQuietMs
                        : SpeculativeASRPolicy.postKeyUpMinTrailingQuietMs
                    while !Task.isCancelled, self.recordingSessions.isCurrentSession(stopSessionID) {
                        if let lastCallbacks {
                            await self.audio.waitForNextBufferOrTimeout(
                                afterCallbackCount: lastCallbacks,
                                timeoutNanoseconds: 15_000_000
                            )
                        }
                        guard !Task.isCancelled, self.recordingSessions.isCurrentSession(stopSessionID) else { return nil }
                        lastCallbacks = self.audio.publishedCallbackCount()
                        guard var snapshot = self.audio.recentRingSnapshot(
                            expectedGeneration: audioGeneration, afterCallbackCount: lastAnalyzedCallbacks
                        ) else { continue }
                        lastAnalyzedCallbacks = snapshot.callbackCount
                        let analysis = PostRollDecision.analyzeRingAtKeyUp(
                            samples: snapshot.samples,
                            sampleRate: 16_000,
                            floorMarginDb: snrConstantsForStop.floorMarginDb
                        )
                        snapshot.samples.secureZero()
                        let count = snapshot.capturedSampleCount
                        let uncommitted = count - committedOffset
                        if uncommitted > SpeculativeASRPolicy.maxSpeculativeSamples {
                            return nil
                        }
                        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - keyUpStartedAt) * 1000.0)
                        if elapsedMs >= minDelayMs,
                           analysis.trailingQuietMs >= minQuietMs,
                           analysis.snrDb < snrConstantsForStop.trustSnrDb {
                            return nil
                        }
                        if SpeculativeASRPolicy.postKeyUpDelaySatisfied(
                            elapsedMs: elapsedMs,
                            trailingQuietMs: analysis.trailingQuietMs,
                            trailingEnergyDropDb: analysis.trailingEnergyDropDb,
                            lastWindowDb: analysis.lastWindowDb,
                            isBluetooth: isBluetoothStop
                        ),
                        SpeculativeASRPolicy.shouldTriggerPostKeyUp(
                            uncommittedSamples: uncommitted,
                            ringAnalysis: analysis,
                            trustSnrDb: snrConstantsForStop.trustSnrDb,
                            isBluetooth: isBluetoothStop
                        ),
                        await self.asr.isReady {
                            guard !Task.isCancelled,
                                  self.recordingSessions.isCurrentSession(stopSessionID),
                                  let snapshot = self.audio.snapshotCapturedSamples(
                                      expectedGeneration: audioGeneration,
                                      range: committedOffset..<count
                                  ) else {
                                return nil
                            }
                            return self.startSpeculativeTask(
                                samples: consume snapshot,
                                startSampleOffset: committedOffset,
                                snapshotSampleCount: count,
                                padMs: prePostPadMs,
                                generation: audioGeneration,
                                postProcessor: preProcessor
                            )
                        }
                    }
                    return nil
                }
            }

            defer { postKeyUpSpecTask?.cancel() }
            var samples = await stopTask.value.take()
            defer { samples.secureZero() }
            postKeyUpSpecTask?.cancel()
            let postKeyUpPending = await postKeyUpSpecTask?.value
            let effectiveSpeculativeSession: SpeculativeSessionState? = {
                if let existing = speculativeSession {
                    if existing.pendingTail != nil || postKeyUpPending == nil {
                        return existing
                    }
                    return SpeculativeSessionState(
                        generation: existing.generation,
                        sealedChunks: existing.sealedChunks,
                        committedSampleOffset: existing.committedSampleOffset,
                        pendingTail: postKeyUpPending
                    )
                } else if let postKeyUpPending {
                    return SpeculativeSessionState(
                        generation: audioGeneration,
                        sealedChunks: [],
                        committedSampleOffset: 0,
                        pendingTail: postKeyUpPending
                    )
                }
                return nil
            }()
            defer { effectiveSpeculativeSession?.cancelAll() }
            let interruptedDuringDrain = self.interruptedDrainGeneration == audioGeneration
            if interruptedDuringDrain { self.interruptedDrainGeneration = nil }
            let captureWasInterrupted = interruptedByDeviceChange || interruptedDuringDrain
            let cancelled = Task.isCancelled
            guard !samples.isEmpty else {
                Self.finishEmptyStop(
                    session: stopSessionID, currentSession: self.recordingSessions.currentSessionID,
                    cancelled: cancelled, interrupted: captureWasInterrupted,
                    dispatch: { _ = self.dispatchLifecycle($0, context: $1) },
                    showInfo: self.overlay.showInfoAndAutoHide,
                    showError: self.overlay.showError
                )
                return
            }
            guard !cancelled, self.recordingSessions.isCurrentSession(stopSessionID) else { return }
            let afterStop = CFAbsoluteTimeGetCurrent()
            let keyDownToUp = pttUp - pttDown
            let upToSamples = afterStop - keyUpToStopStart
            var sessionTimingExtras = ""
            if stageTimingEnabled {
                let st = self.audio.lastSessionTiming
                if let fb = st.firstBufferAt {
                    sessionTimingExtras += " pttDownToFirstBufferMs=\(max(0, Int((fb - pttDown) * 1000)))"
                    if let es = st.engineStartAt {
                        sessionTimingExtras += " engineStartToFirstBufferMs=\(max(0, Int((fb - es) * 1000)))"
                    }
                }
                sessionTimingExtras += " transport=\(st.transportTag)"
                // Task 3: tag post-roll mode + room SNR with the latency summary
                // (ring read-back SNR estimated at key-up; still 0 if fixed path).
                let snr = self.audio.lastPostRollSNR
                sessionTimingExtras += String(format: " roomSNR=%.1f", snr)
                // Derive mode from the last config's policy + SNR trust gate for
                // human-readable logs; exact effectiveMax is in the PostRoll log.
                let trustDb = LatencyTuningOptions.snrConstants(from: defaults).trustSnrDb
                let mode: String
                if !LatencyTuningOptions.isSnrAwareEnabled(defaults: defaults) {
                    mode = "fixed"
                } else {
                    mode = snr < trustDb ? "snrAware-low" : "snrAware-trusted"
                }
                sessionTimingExtras += " postRollMode=\(mode)"
            }
            if KalamDiagnosticFlags.verboseAudio {
                self.logger.debug("Recording timing holdMs=\(Int(keyDownToUp * 1000), privacy: .public) keyUpToSamplesMs=\(Int(upToSamples * 1000), privacy: .public) postRollMs=\(postRollMs, privacy: .public)\(sessionTimingExtras, privacy: .public)")
            }
            stageMark("audio-stop+fetch")

            // Capture-pathology gate (Bluetooth-dropout hardening): when the
            // microphone delivered far less audio than the hold implies, or
            // near-total digital silence over a long capture, ASR would only
            // transcribe garbage — refuse to paste and point at the
            // microphone instead. Counts/levels only, never content.
            // Conservative by design: short holds always pass; downstream
            // stages still own quiet-but-real speech.
            let captureAssessment = CaptureHealthGuard.assess(
                stats: self.audio.lastCaptureStats, holdMs: segmentEstimateMs,
                allowInterruptedCapture: captureWasInterrupted)
            guard captureAssessment.healthy else {
                // User-visible no-paste outcome: one info line with the reason.
                self.logger.info("Capture pathological reason=\(captureAssessment.reason?.logName ?? "unknown", privacy: .public) capturedMs=\(captureAssessment.capturedMs, privacy: .public) holdMs=\(captureAssessment.holdMs, privacy: .public) nonZeroPct=\(Int(captureAssessment.nonZeroRatio * 100), privacy: .public)")
                if self.dispatchLifecycle(.captureEnded(session: stopSessionID, result: .noSpeech), context: "capture-pathology") {
                    self.overlay.showError("Microphone delivered no usable audio", action: .openMicrophoneSettings, autoHideAfter: 5.0)
                }
                return
            }
            
            // Trim with hysteresis/hangover/padding + conservative fallback
            // K-51: fused endpointing + peak normalization (one pass).
            // Bluetooth SCO ramps: the first ~0.5-1s arrives attenuated
            // while the codec/AGC settles, so speech there sits below the
            // start threshold and the 300ms pad can't reach it back. Give
            // Bluetooth a 1000ms pad (both edges; the trailing cost is ~30ms
            // of ASR) so immediate speech survives the ramp.
            let padMs = captureTransport == "bluetooth" ? 1000 : 300
            let floorMarginDb = LatencyTuningOptions.snrConstants(from: defaults).floorMarginDb

            func awaitTask(_ task: Task<SpeculativeASRTaskResult, Never>) async -> SpeculativeASRTaskResult {
                await withTaskCancellationHandler {
                    await task.value
                } onCancel: {
                    task.cancel()
                    effectiveSpeculativeSession?.cancelAll()
                }
            }

            do {
                let text: String
                let asrInputMs: Int
                let asrMs: Int
                let usedSpeculative: Bool
                var precomputedPostProcess: TranscriptPostProcessor.Output?
                var enteredTranscribing = false

                @MainActor
                func enterTranscribingIfNeeded(_ entered: inout Bool) -> Bool {
                    if entered { return true }
                    guard self.dispatchLifecycle(.captureEnded(session: stopSessionID, result: .delivered), context: "asr-in") else {
                        return false
                    }
                    self.dispatchLifecycle(.asrStarted(session: stopSessionID), context: "asr-start")
                    entered = true
                    return true
                }

                // 1C-2B: If sentence-pause chunking sealed earlier chunks mid-hold, await them
                // and only prepare/transcribe the tail after `committedSampleOffset`.
                var chunkedOutcome: (text: String, asrInputMs: Int, asrMs: Int, ranTailASR: Bool, preProcessed: TranscriptPostProcessor.Output?)?
                if let session = effectiveSpeculativeSession, !session.sealedChunks.isEmpty {
                    var parts: [String] = []
                    var preProcessedParts: [TranscriptPostProcessor.Output] = []
                    var canReusePreProcessed = true
                    var totalInputMs = 0
                    var totalAsrMs = 0
                    var allChunksOk = true
                    for chunk in session.sealedChunks {
                        switch await awaitTask(chunk.task) {
                        case .transcribed(let outcome):
                            parts.append(outcome.text)
                            totalInputMs += outcome.asrInputMs
                            totalAsrMs += outcome.asrDurationMs
                            if let pre = outcome.postProcessed {
                                preProcessedParts.append(pre)
                            } else {
                                canReusePreProcessed = false
                            }
                        case .noSpeech:
                            break
                        case .failedOrCancelled:
                            allChunksOk = false
                        }
                        if !allChunksOk || Task.isCancelled { break }
                    }
                    if allChunksOk && !Task.isCancelled && self.recordingSessions.isCurrentSession(stopSessionID) {
                        var tailHandled = false
                        var ranTailASR = false
                        if let pendingTail = session.pendingTail,
                           pendingTail.startSampleOffset == session.committedSampleOffset,
                           pendingTail.padMs == padMs,
                           SpeculativeASRPolicy.canReuse(
                               snapshotSampleCount: pendingTail.snapshotSampleCount,
                               finalSamples: samples,
                               floorMarginDb: floorMarginDb
                           ) {
                            switch await awaitTask(pendingTail.task) {
                            case .transcribed(let tailOutcome):
                                parts.append(tailOutcome.text)
                                totalInputMs += tailOutcome.asrInputMs
                                totalAsrMs += tailOutcome.asrDurationMs
                                if let pre = tailOutcome.postProcessed {
                                    preProcessedParts.append(pre)
                                } else {
                                    canReusePreProcessed = false
                                }
                                tailHandled = true
                            case .noSpeech:
                                tailHandled = true
                            case .failedOrCancelled:
                                tailHandled = false
                            }
                        } else {
                            session.pendingTail?.task.cancel()
                        }

                        if !tailHandled && samples.count > session.committedSampleOffset {
                            let tailSlice = Array(samples[session.committedSampleOffset...])
                            if var tailPrepared = await self.audioPreparation.prepare(samples: consume tailSlice, padMs: padMs) {
                                defer { tailPrepared.samples.secureZero() }
                                guard !Task.isCancelled, self.recordingSessions.isCurrentSession(stopSessionID) else { return }
                                if let diag = tailPrepared.quality, diag.verdict {
                                    guard enterTranscribingIfNeeded(&enteredTranscribing) else { return }
                                    ranTailASR = true
                                    var tailNorm: [Float] = []
                                    swap(&tailNorm, &tailPrepared.samples)
                                    let tailInputMs = Int(Double(tailNorm.count) / 16_000.0 * 1000)
                                    let tailAsrStart = CFAbsoluteTimeGetCurrent()
                                    let tailText = try await self.asr.transcribe(samples: consume tailNorm)
                                    guard !Task.isCancelled else { return }
                                    parts.append(tailText)
                                    totalInputMs += tailInputMs
                                    totalAsrMs += Int((CFAbsoluteTimeGetCurrent() - tailAsrStart) * 1000)
                                    if canReusePreProcessed {
                                        let trimmedTail = tailText.trimmingCharacters(in: .whitespacesAndNewlines)
                                        if !trimmedTail.isEmpty {
                                            preProcessedParts.append(await Self.postProcessTranscript(preProcessor, trimmedTail))
                                        }
                                    }
                                }
                            }
                        }
                        guard !Task.isCancelled, self.recordingSessions.isCurrentSession(stopSessionID) else { return }
                        stageMark("trim")
                        let mergedPreProcessed: TranscriptPostProcessor.Output? =
                            (canReusePreProcessed && ModelsConfiguration.load().textCleanup == preBaseCleanupConfig)
                            ? TranscriptPostProcessor.Output.merged(preProcessedParts)
                            : nil
                        chunkedOutcome = (
                            text: ChunkedASRPolicy.joinTranscripts(parts),
                            asrInputMs: totalInputMs,
                            asrMs: totalAsrMs,
                            ranTailASR: ranTailASR,
                            preProcessed: mergedPreProcessed
                        )
                    } else {
                        session.cancelAll()
                    }
                }

                if let chunked = chunkedOutcome {
                    usedSpeculative = true
                    asrInputMs = chunked.asrInputMs
                    asrMs = chunked.asrMs
                    text = chunked.text
                    precomputedPostProcess = chunked.preProcessed
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !chunked.ranTailASR {
                        self.logger.info("No speech detected across chunked capture")
                        if self.dispatchLifecycle(.captureEnded(session: stopSessionID, result: .noSpeech), context: "chunk-no-speech") {
                            self.overlay.showInfoAndAutoHide("No speech detected")
                        }
                        return
                    }
                    guard enterTranscribingIfNeeded(&enteredTranscribing) else { return }
                } else {
                    var singleSpeculativeResult: SpeculativeASRTaskResult?
                    if let spec = effectiveSpeculativeSession?.pendingTail,
                       effectiveSpeculativeSession?.sealedChunks.isEmpty == true,
                       spec.startSampleOffset == 0,
                       spec.padMs == padMs,
                       SpeculativeASRPolicy.canReuse(
                           snapshotSampleCount: spec.snapshotSampleCount,
                           finalSamples: samples,
                           floorMarginDb: floorMarginDb
                       ) {
                        singleSpeculativeResult = await awaitTask(spec.task)
                    } else {
                        effectiveSpeculativeSession?.cancelAll()
                    }
                    guard !Task.isCancelled, self.recordingSessions.isCurrentSession(stopSessionID) else { return }

                    switch singleSpeculativeResult {
                    case .transcribed(let outcome):
                        usedSpeculative = true
                        stageMark("trim")
                        if KalamDiagnosticFlags.verboseAudio {
                            let trimmedMs = Int(Double(outcome.trimmedSampleCount) / 16_000.0 * 1000)
                            let originalMs = Int(Double(outcome.originalSampleCount) / 16_000.0 * 1000)
                            let keepPct = Int(Double(outcome.trimmedSampleCount) / Double(max(1, outcome.originalSampleCount)) * 100)
                            self.logger.debug("Trim summary originalMs=\(originalMs, privacy: .public) trimmedMs=\(trimmedMs, privacy: .public) keepPct=\(keepPct, privacy: .public) holdMs=\(segmentEstimateMs, privacy: .public) padMs=\(padMs, privacy: .public) speculative=hit")
                            let guardDiag = outcome.quality
                            self.logger.debug("Clip accepted by speech-quality guard floorDb=\(guardDiag.noiseFloorDb, privacy: .public) thresholdDb=\(guardDiag.speechThresholdDb, privacy: .public) peakDb=\(guardDiag.peakDb, privacy: .public) maxRun=\(guardDiag.maxRunWindows, privacy: .public)/\(guardDiag.requiredWindows, privacy: .public) windows=\(guardDiag.totalWindows, privacy: .public) speculative=hit")
                        }
                        guard enterTranscribingIfNeeded(&enteredTranscribing) else { return }
                        asrInputMs = outcome.asrInputMs
                        text = outcome.text
                        asrMs = outcome.asrDurationMs
                        precomputedPostProcess = outcome.postProcessed

                    case .noSpeech(let originalSampleCount, let trimmedSampleCount, let quality):
                        stageMark("trim")
                        let trimmedMs = Int(Double(trimmedSampleCount) / 16_000.0 * 1000)
                        if KalamDiagnosticFlags.verboseAudio {
                            let originalMs = Int(Double(originalSampleCount) / 16_000.0 * 1000)
                            let keepPct = Int(Double(trimmedSampleCount) / Double(max(1, originalSampleCount)) * 100)
                            self.logger.debug("Trim summary originalMs=\(originalMs, privacy: .public) trimmedMs=\(trimmedMs, privacy: .public) keepPct=\(keepPct, privacy: .public) holdMs=\(segmentEstimateMs, privacy: .public) padMs=\(padMs, privacy: .public) speculative=hit")
                        }
                        if let guardDiag = quality {
                            self.logger.info("Clip rejected by speech-quality guard floorDb=\(guardDiag.noiseFloorDb, privacy: .public) thresholdDb=\(guardDiag.speechThresholdDb, privacy: .public) peakDb=\(guardDiag.peakDb, privacy: .public) maxRun=\(guardDiag.maxRunWindows, privacy: .public)/\(guardDiag.requiredWindows, privacy: .public) windows=\(guardDiag.totalWindows, privacy: .public) trimmedMs=\(trimmedMs, privacy: .public) holdMs=\(segmentEstimateMs, privacy: .public)")
                        } else {
                            self.logger.info("No speech detected after trimming")
                        }
                        if self.dispatchLifecycle(.captureEnded(session: stopSessionID, result: .noSpeech), context: "quality-reject") {
                            self.overlay.showInfoAndAutoHide("No speech detected")
                        }
                        return

                    case .failedOrCancelled, .none:
                        usedSpeculative = false
                        var preparationInput: [Float] = []
                        swap(&preparationInput, &samples)
                        guard var prepared = await self.audioPreparation.prepare(samples: consume preparationInput, padMs: padMs) else { return }
                        defer { prepared.samples.secureZero() }
                        guard !Task.isCancelled, self.recordingSessions.isCurrentSession(stopSessionID) else { return }

                        stageMark("trim", at: prepared.trimCompletedAt)
                        let trimmedMs = Int(Double(prepared.trimmedSampleCount) / 16_000.0 * 1000)
                        if KalamDiagnosticFlags.verboseAudio {
                            let originalMs = Int(Double(prepared.originalSampleCount) / 16_000.0 * 1000)
                            let keepPct = Int(Double(prepared.trimmedSampleCount) / Double(max(1, prepared.originalSampleCount)) * 100)
                            self.logger.debug("Trim summary originalMs=\(originalMs, privacy: .public) trimmedMs=\(trimmedMs, privacy: .public) keepPct=\(keepPct, privacy: .public) holdMs=\(segmentEstimateMs, privacy: .public) padMs=\(padMs, privacy: .public)")
                        }
                        guard let guardDiag = prepared.quality else {
                            self.logger.info("No speech detected after trimming")
                            if self.dispatchLifecycle(.captureEnded(session: stopSessionID, result: .noSpeech), context: "trim-empty") {
                                self.overlay.showInfoAndAutoHide("No speech detected")
                            }
                            return
                        }

                        guard guardDiag.verdict else {
                            self.logger.info("Clip rejected by speech-quality guard floorDb=\(guardDiag.noiseFloorDb, privacy: .public) thresholdDb=\(guardDiag.speechThresholdDb, privacy: .public) peakDb=\(guardDiag.peakDb, privacy: .public) maxRun=\(guardDiag.maxRunWindows, privacy: .public)/\(guardDiag.requiredWindows, privacy: .public) windows=\(guardDiag.totalWindows, privacy: .public) trimmedMs=\(trimmedMs, privacy: .public) holdMs=\(segmentEstimateMs, privacy: .public)")
                            if self.dispatchLifecycle(.captureEnded(session: stopSessionID, result: .noSpeech), context: "quality-reject") {
                                self.overlay.showInfoAndAutoHide("No speech detected")
                            }
                            return
                        }
                        if KalamDiagnosticFlags.verboseAudio {
                            self.logger.debug("Clip accepted by speech-quality guard floorDb=\(guardDiag.noiseFloorDb, privacy: .public) thresholdDb=\(guardDiag.speechThresholdDb, privacy: .public) peakDb=\(guardDiag.peakDb, privacy: .public) maxRun=\(guardDiag.maxRunWindows, privacy: .public)/\(guardDiag.requiredWindows, privacy: .public) windows=\(guardDiag.totalWindows, privacy: .public)")
                        }

                        guard enterTranscribingIfNeeded(&enteredTranscribing) else { return }
                        let asrStart = CFAbsoluteTimeGetCurrent()
                        var normalized: [Float] = []
                        swap(&normalized, &prepared.samples)
                        asrInputMs = Int(Double(normalized.count) / 16_000.0 * 1000)
                        text = try await self.asr.transcribe(samples: consume normalized)
                        guard !Task.isCancelled else { return }
                        let asrEnd = CFAbsoluteTimeGetCurrent()
                        asrMs = Int((asrEnd - asrStart) * 1000)
                    }
                }
                let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                // Empty/whitespace-only ASR output is NOT committed: committing it
                // would enter `inserting` with no paste leg to rest it, leaving the
                // machine stuck in inserting and causing the next start to preserve
                // a phantom ("Earlier transcript ready" for nothing). Route to
                // done(empty) instead so the next session starts from rest.
                guard !trimmedText.isEmpty else {
                    // User-visible no-paste outcome: one info line with the reason.
                    self.logger.info("Empty transcription result; skipping paste")
                    self.finishTranscription(.asrEmpty, session: stopSessionID)
                    return
                }
                // This task is already MainActor-isolated. Commit and check
                // delivery eligibility together before the next suspension.
                guard self.acceptTranscribedText(text, session: stopSessionID, destination: destination) else { return }
                defer {
                    if self.committedTranscript?.session == stopSessionID {
                        self.committedTranscript = nil
                    }
                }
                stageMark("asr")
                
                // off-main post-processing: snapshot Sendable inputs on-main, run cleanup+ITN+
                // dictionary OFF the main actor, keep only counts in logs.
                // ValidationGate (kept, silent): validates TextCleanupEngine
                // output only (ITN/dictionary are curated); on reject the
                // processor falls back to raw. The K-55 auto-degrade trip
                // store + banner were removed 2026-10-02 (owner: unrequested
                // feature) — rejects fall back silently, every time.
                let prefetchedClipboard: PasteService.PrefetchedClipboardSnapshot?
                let post: TranscriptPostProcessor.Output
                let resolvedEarlyClipboard: PasteService.PrefetchedClipboardSnapshot? = {
                    guard let earlyNonAXClipboard,
                          earlyNonAXClipboard.changeCount == NSPasteboard.general.changeCount else {
                        return nil
                    }
                    return earlyNonAXClipboard
                }()
                if let precomputedPostProcess {
                    post = precomputedPostProcess
                    prefetchedClipboard = resolvedEarlyClipboard ?? self.paster.prefetchClipboardSnapshotIfLikelyCmdV(
                        textUTF16Count: trimmedText.utf16.count,
                        targetElement: targetElement,
                        destinationPID: destination?.pid
                    )
                } else {
                    let baseCleanupConfig = ModelsConfiguration.load().textCleanup
                    let processor = TranscriptPostProcessor(
                        cleanupConfig: baseCleanupConfig,
                        dictionaryEngine: CustomDictionaryManager.shared.currentCompiledEngine
                    )
                    async let postResult = Self.postProcessTranscript(processor, trimmedText)
                    prefetchedClipboard = resolvedEarlyClipboard ?? self.paster.prefetchClipboardSnapshotIfLikelyCmdV(
                        textUTF16Count: trimmedText.utf16.count,
                        targetElement: targetElement,
                        destinationPID: destination?.pid
                    )
                    post = await postResult
                }
                guard !Task.isCancelled, self.recordingSessions.isCurrentSession(stopSessionID) else { return }
                stageMark("cleanup+itn+dictionary")
                // Post-processing (cleanup gate fallback aside) can empty the text:
                // rest the machine instead of stranding it in inserting.
                if post.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // User-visible no-paste outcome: one info line with the reason.
                    self.logger.info("Post-processed transcript empty; skipping paste")
                    self.finishTranscription(.postProcessEmpty, session: stopSessionID)
                    return
                }
                if KalamDiagnosticFlags.verboseAudio {
                    let gateReason: String
                    switch post.gateVerdict {
                    case .accept: gateReason = "accept"
                    case .reject(let r): gateReason = r
                    }
                    self.logger.debug("ValidationGate verdict=\(gateReason, privacy: .public) fallback=\(post.gateRawFallback, privacy: .public) lengthRatio=\(String(format: "%.2f", post.gateMetrics.lengthRatio), privacy: .public) containment=\(String(format: "%.2f", post.gateMetrics.tokenContainment), privacy: .public) trigram=\(post.gateMetrics.trigramOverlap.map { String(format: "%.2f", $0) } ?? "nil", privacy: .public) rawLen=\(trimmedText.count, privacy: .public) cleanedLen=\(post.text.count, privacy: .public)")
                }
                if KalamDiagnosticFlags.verboseAudio {
                    self.logger.debug("Transcription completed outputLength=\(post.text.count, privacy: .public) asrMs=\(asrMs, privacy: .public) asrInputMs=\(asrInputMs, privacy: .public) speculative=\(usedSpeculative, privacy: .public) cleanupEdits=\(post.stats.totalEdits, privacy: .public) cleanupMs=\(Int(post.stats.durationMs), privacy: .public) grammarEdits=\(post.stats.grammarEdits, privacy: .public) grammarAttempted=\(post.stats.grammarAttempted, privacy: .public) grammarTimedOut=\(post.stats.grammarTimedOut, privacy: .public) grammarSkippedForLength=\(post.stats.grammarSkippedForLength, privacy: .public) itnSpansMasked=\(post.itnSpansMasked, privacy: .public) itnEnabled=\(post.itnEnabled, privacy: .public) itnAvailable=\(post.itnAvailable, privacy: .public) itnChanged=\(post.itnChanged, privacy: .public) itnMs=\(post.itnMs, privacy: .public) replacements=\(post.replacements, privacy: .public) segmentEstimateMs=\(segmentEstimateMs, privacy: .public) gateFallback=\(post.gateRawFallback, privacy: .public)")
                }

                self.committedTranscript = CommittedTranscript(session: stopSessionID, text: post.text, destination: destination)
                let route = PasteService.PasteRouting.target(
                    capturedPID: destination?.pid,
                    capturedElement: targetElement,
                    frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
                )
                let pidPostingEnabled = defaults.bool(forKey: LatencyTuningOptions.pidPasteEnabledKey)
                let configuredPasteDelayMs = max(20, min(300, defaults.integer(forKey: segmentEstimateMs < 5000
                    ? LatencyTuningOptions.pasteDelayShortMsKey : LatencyTuningOptions.pasteDelayLongMsKey)))
                let elapsedSinceKeyUpMs = pttUp > 0
                    ? max(0, Int((CFAbsoluteTimeGetCurrent() - pttUp) * 1000.0))
                    : 0
                let delayMs = PasteService.frontmostSettleDelayMs(
                    target: route,
                    configuredDelayMs: configuredPasteDelayMs,
                    elapsedSinceKeyUpMs: elapsedSinceKeyUpMs,
                    activeModifierFlags: CGEventSource.flagsState(.hidSystemState)
                )

                try Task.checkCancellation()
                guard self.recordingSessions.isCurrentSession(stopSessionID) else { return }
                stageMark("paste-wait")

                do {
                    guard let destination, destination.isAlive() else {
                        throw PasteServiceError.destinationUnavailable
                    }
                    switch route {
                    case .frontmost:
                        try await self.paster.paste(post.text, preferPid: destination.pid,
                                                   pidPostingEnabled: pidPostingEnabled,
                                                   targetIsAlive: destination.isAlive, expectedElement: targetElement,
                                                   skipDescendantSearch: targetElement == nil,
                                                   prefetchedClipboard: prefetchedClipboard,
                                                   keyEventSettleDelayMs: delayMs,
                                                   keyEventSettleElapsedMs: elapsedSinceKeyUpMs)
                    case .capturedElement(let element):
                        do {
                            try await self.paster.paste(into: element, text: post.text, destination: destination)
                        } catch PasteServiceError.pasteExecutionFailed {
                            try await self.paster.pasteAfterActivation(post.text, destination: destination,
                                                                       expectedElement: element, bringToFront: self.bringDestinationToFront)
                        }
                    case .capturedApp:
                        try await self.paster.pasteAfterActivation(post.text, destination: destination,
                                                                   bringToFront: self.bringDestinationToFront)
                    }
                    if self.heldTranscript?.session == stopSessionID {
                        self.heldTranscript = nil
                        // Delivery may have completed before Escape was observed.
                        if self.lifecycle == .done(session: stopSessionID, outcome: .held) {
                            self.overlay.hide()
                        }
                    }
                    guard self.recordingSessions.isCurrentSession(stopSessionID), !Task.isCancelled else { return }
                    self.dictationTargetElement = nil
                    self.dictationDestination = nil
                    self.overlay.hide()
                    self.dispatchLifecycle(.insertSucceeded(session: stopSessionID, outcome: .pasted), context: "paste-ok")
                    stageMark("paste-dispatch")
                } catch is CancellationError {
                    return
                } catch {
                    let unconfirmed: Bool
                    if case PasteServiceError.deliveryUnconfirmed = error {
                        unconfirmed = true
                    } else {
                        unconfirmed = false
                    }
                    let held = PasteService.HeldTranscript(
                        session: stopSessionID, text: post.text, destination: destination,
                        deliveryUnconfirmed: unconfirmed)
                    if self.recordingSessions.isCurrentSession(stopSessionID), !Task.isCancelled {
                        self.heldTranscript = held
                        self.dictationTargetElement = nil
                        self.dictationDestination = nil
                        self.dispatchLifecycle(.insertSucceeded(session: stopSessionID, outcome: .held), context: "paste-held")
                        self.showHeldTranscript(held)
                    } else if unconfirmed, self.heldTranscript?.session == stopSessionID {
                        // A write may already have happened. Keep the held
                        // transcript and warn before the user explicitly retries.
                        self.heldTranscript = held
                        if self.lifecycle.phase == nil { self.showHeldTranscript(held) }
                    }
                    self.logger.info("Transcript delivery held")
                }
            } catch is CancellationError {
                return
            } catch {
                self.logger.warning("Transcription failed errorSummary=\(privacySafeErrorSummary(error), privacy: .public)")
                self.finishTranscription(.asrFailed, session: stopSessionID)
            }
        }
        transcriptionWork = (session: stopSessionID, task: task)
    }

    /// Returns true when this result may continue through automatic delivery.
    /// A superseded recognizer can still supply text for an explicit held paste.
    func acceptTranscribedText(_ text: String, session: SessionID, destination: PasteService.Destination?) -> Bool {
        guard !Task.isCancelled else { return false }
        let transcript = CommittedTranscript(session: session, text: text, destination: destination)
        if lifecycle == .transcribing(session: session) {
            committedTranscript = transcript
            return dispatchLifecycle(.asrFinished(session: session, result: .text), context: "asr-done")
        }
        if pendingPreserveSession == session {
            fulfillPendingPreservation(transcript)
        }
        return false
    }

    enum TranscriptionOutcome {
        case asrEmpty
        case asrFailed
        case postProcessEmpty
    }

    private func finishTranscription(_ outcome: TranscriptionOutcome, session: SessionID) {
        Self.finishTranscription(
            outcome, session: session, currentSession: recordingSessions.currentSessionID,
            cancelled: Task.isCancelled, clearPendingPreservation: {
                if self.pendingPreserveSession == session { self.pendingPreserveSession = nil }
            },
            dispatch: dispatchLifecycle, showInfo: overlay.showInfoAndAutoHide, showError: overlay.showError
        )
    }

    static func finishTranscription(
        _ outcome: TranscriptionOutcome,
        session: SessionID, currentSession: SessionID?, cancelled: Bool,
        clearPendingPreservation: () -> Void,
        dispatch: (DictationEvent, String) -> Bool,
        showInfo: (String) -> Void,
        showError: (String, DictationOverlayController.OverlayAction?, TimeInterval?) -> Void
    ) {
        // A superseded ASR task can still finish normally. Without text,
        // its deferred preservation has nothing left to materialize.
        switch outcome {
        case .asrEmpty, .asrFailed:
            clearPendingPreservation()
        case .postProcessEmpty:
            break
        }

        guard !cancelled, session == currentSession else { return }
        switch outcome {
        case .asrEmpty:
            guard dispatch(.asrFinished(session: session, result: .empty), "asr-empty") else { return }
            showInfo("No speech detected")
        case .asrFailed:
            guard dispatch(.asrFinished(session: session, result: .failed), "asr-fail") else { return }
            showError("Transcription failed", nil, 4.0)
        case .postProcessEmpty:
            guard dispatch(.insertSucceeded(session: session, outcome: .empty), "post-empty") else { return }
            showInfo("No speech detected")
        }
    }

    static func finishEmptyStop(
        session: SessionID, currentSession: SessionID?, cancelled: Bool, interrupted: Bool,
        dispatch: (DictationEvent, String) -> Void,
        showInfo: (String) -> Void,
        showError: (String, DictationOverlayController.OverlayAction?, TimeInterval?) -> Void
    ) {
        guard !cancelled, session == currentSession else { return }
        dispatch(.captureEnded(session: session, result: .noSpeech), interrupted ? "device-change-empty" : "capture-empty")
        if interrupted {
            showError("Microphone disconnected before it captured audio", .openMicrophoneSettings, 5.0)
        } else {
            showInfo("No audio captured")
        }
    }

    private func stopRecordingDucking() {
        duckingStartWorkItem?.cancel()
        duckingStartWorkItem = nil
        SystemAudioDucker.shared.stopDucking()
    }

    private func discardRecordingAudio() {
        cancelSpeculativeASR()
        var samples = audio.finishStop(expectedGeneration: audio.captureGeneration)
        samples.secureZero()
        audioMonitor?.trackRecordingDevice(nil)
        warmPool.setRecordingActive(false)
        refreshDeferredInputWhenIdle()
    }

    // MARK: - K-52 lifecycle plumbing

    /// Single mutation point for the dictation lifecycle: applies the pure
    /// machine, then realizes its ordered effects against app state. Illegal
    /// and stale events change nothing (machine contract).
    @discardableResult
    private func dispatchLifecycle(_ event: DictationEvent, context: String) -> Bool {
        let diagnostics = UserDefaults.standard.bool(forKey: LatencyTuningOptions.enableStageTimingKey)
        let before = lifecycle
        guard let transition = DictationStateMachine.transition(lifecycle, event) else {
            if diagnostics {
                logger.debug("Lifecycle drop ctx=\(context, privacy: .public) state=\(before, privacy: .public) event=\(event, privacy: .public)")
            }
            return false
        }
        lifecycle = transition.next
        // Every transition re-arms the stranded-capsule watchdog; terminal
        // states cancel it (updateOverlayWatchdog no-ops on phase == nil).
        updateOverlayWatchdog()

        for effect in transition.effects {
            switch effect {
            case .preserveTranscript(let session, let notice):
                // Materialize the committed text into the hold chip — never
                // destroy. Text lives app-side (`committedTranscript`); if it
                // has not landed yet (interrupt during the ASR await), record
                // the intent — `fulfillPendingPreservation` completes it when
                // the superseded ASR task returns.
                // Defense-in-depth for the empty-transcript phantom: whitespace-only
                // commits are never materialized and never arm a notice.
                if let committed = committedTranscript, committed.session == session {
                    self.committedTranscript = nil
                    if !committed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        heldTranscript = PasteService.HeldTranscript(
                            session: session, text: committed.text, destination: committed.destination)
                        if notice != .never { pendingHeldNotice = true }
                    }
                } else {
                    pendingPreserveSession = session
                    if notice != .never { pendingHeldNotice = true }
                }
            case .cancelWork(let sessions):
                if let work = transcriptionWork, sessions.contains(work.session) {
                    work.task.cancel()
                }
            case .discardAudio:
                // Buffers are session-scoped inside the recorder and never
                // persisted; nothing is retained across sessions to wipe.
                break
            }
        }

        settlePendingHeldNotice()

        if diagnostics {
            logger.info("Lifecycle ctx=\(context, privacy: .public) \(before, privacy: .public) -> \(self.lifecycle, privacy: .public) effects=\(transition.effects.count, privacy: .public)")
        }
        return true
    }

    /// Completes a deferred preserve: the interrupted task's ASR returned
    /// text after the preserve effect already fired. Runs on MainActor.
    private func fulfillPendingPreservation(_ transcript: CommittedTranscript) {
        pendingPreserveSession = nil
        heldTranscript = PasteService.HeldTranscript(
            session: transcript.session, text: transcript.text, destination: transcript.destination)
        pendingHeldNotice = true
        settlePendingHeldNotice()
    }

    private func settlePendingHeldNotice() {
        guard pendingHeldNotice, lifecycle.phase == nil else { return }
        pendingHeldNotice = false
        if let heldTranscript { showHeldTranscript(heldTranscript) }
    }

    private func showHeldTranscript(_ held: PasteService.HeldTranscript) {
        let name = held.destination?.name ?? "the original app"
        let message: String
        if held.destination?.isAlive() != true {
            message = "Transcript held. The original app is unavailable."
        } else if held.deliveryUnconfirmed {
            message = "Check \(name) for the transcript before retrying."
        } else {
            message = "Transcript ready. Paste into \(name)?"
        }
        overlay.showHeldTranscript(message: message)
    }

    private func bringDestinationToFront(_ destination: PasteService.Destination) async -> Bool {
        guard !Task.isCancelled, destination.isAlive(),
              let app = NSRunningApplication(processIdentifier: destination.pid) else { return false }
        if !app.activate() {
            guard let url = app.bundleURL, destination.isAlive() else { return false }
            do {
                let opened = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
                guard opened.processIdentifier == destination.pid else { return false }
            } catch {
                return false
            }
        }
        for _ in 0..<20 {
            guard !Task.isCancelled, destination.isAlive() else { return false }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == destination.pid { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private func pasteHeldTranscript() {
        guard let held = heldTranscript, heldDeliveryTask == nil else { return }
        heldDeliveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.heldDeliveryTask = nil }
            do {
                try await held.deliver(using: self.paster, bringToFront: self.bringDestinationToFront) {
                    self.heldTranscript?.session == held.session
                }
                if self.heldTranscript?.session == held.session {
                    self.heldTranscript = nil
                    if self.lifecycle.phase == nil { self.overlay.hide() }
                }
            } catch {
                guard self.heldTranscript?.session == held.session else { return }
                if case PasteServiceError.deliveryUnconfirmed = error {
                    self.heldTranscript?.deliveryUnconfirmed = true
                }
                if let current = self.heldTranscript, self.lifecycle.phase == nil {
                    self.showHeldTranscript(current)
                }
            }
        }
    }

    @discardableResult
    private func playRecordingChime() -> TimeInterval {
        if let player = recordingChimePlayer {
            player.volume = recordingChimeVolume
            player.currentTime = 0
            player.play()
            return player.duration > 0 ? player.duration : 0.12
        }

        if let sound = recordingChime {
            sound.stop()
            sound.volume = recordingChimeVolume
            sound.currentTime = 0
            sound.play()
            let duration = sound.duration
            return duration > 0 ? duration : 0.12
        }

        NSSound.beep()
        return 0.12
    }

    /// K-52 discard: clear the held-transcript slot WITHOUT delivering it. The
    /// user chose not to paste the preserved (earlier) transcript. Leaves no
    /// trace, consistent with the zero-retention posture for discarded text.
    private func discardHeldTranscript() {
        heldTranscript = nil
        heldDeliveryTask?.cancel()
        pendingPreserveSession = nil
        pendingHeldNotice = false
    }

    private func prepareRecordingChime() {
        let systemSoundPath = "/System/Library/Sounds/Breeze.aiff"
        let systemSoundURL = URL(fileURLWithPath: systemSoundPath)

        if FileManager.default.fileExists(atPath: systemSoundPath),
           let player = try? AVAudioPlayer(contentsOf: systemSoundURL) {
            player.volume = recordingChimeVolume
            player.prepareToPlay()
            recordingChimePlayer = player
            return
        }

        if let sound = recordingChime {
            sound.volume = recordingChimeVolume
        }
    }
}

#if DEBUG
extension AppDelegate {
    /// Sets up the real lifecycle without starting the microphone or loading a model.
    func beginDictationForTesting(phase: DictationPhase) -> SessionID {
        recordingSessions.beginNewRecording()
        let session = recordingSessions.currentSessionID!
        dispatchLifecycle(.keyDown(session: session), context: "test")
        dispatchLifecycle(.captureStarted(session: session, locked: false), context: "test")
        if phase == .finalizing || phase == .transcribing {
            dispatchLifecycle(.keyUp(session: session), context: "test")
        }
        if phase == .transcribing {
            dispatchLifecycle(.captureEnded(session: session, result: .delivered), context: "test")
        }
        return session
    }

    func setPendingStartForTesting(_ task: Task<Void, Never>) {
        pttState.beginPending(.hold)
        pendingStartTask = task
    }

    func setDictationWorkForTesting(session: SessionID, transcription: Task<Void, Never>, stop: Task<CapturedPCM, Never>? = nil) {
        transcriptionWork = (session: session, task: transcription)
        recordingStopTask = stop
    }

    var dictationStateForTesting: DictationState { lifecycle }
    var heldTranscriptForTesting: PasteService.HeldTranscript? { heldTranscript }
}
#endif
