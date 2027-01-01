import AppKit
@preconcurrency import AVFoundation
import ApplicationServices
import CoreAudio
import Foundation
import KalamTextEngine
import OSLog

// MARK: - App Nap Guard

/// Scopes macOS App Nap timer-coalescing prevention to active dictation/runtime-prep
/// sessions unless overridden by `internal.energy.keepAlwaysAwake`.
@MainActor
final class AppNapActivityGuard {
    static let keepAlwaysAwakeDefaultsKey = "internal.energy.keepAlwaysAwake"
    static let defaultReason = "Dictation session responsiveness"

    private let beginActivity: (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol
    private let endActivity: (NSObjectProtocol) -> Void
    private var token: NSObjectProtocol?

    init(
        beginActivity: @escaping (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol = { options, reason in
            ProcessInfo.processInfo.beginActivity(options: options, reason: reason)
        },
        endActivity: @escaping (NSObjectProtocol) -> Void = { token in
            ProcessInfo.processInfo.endActivity(token)
        }
    ) {
        self.beginActivity = beginActivity
        self.endActivity = endActivity
    }

    func sync(active: Bool, keepAlwaysAwake: Bool) {
        if active || keepAlwaysAwake {
            guard token == nil else { return }
            token = beginActivity([.userInitiatedAllowingIdleSystemSleep], Self.defaultReason)
        } else {
            endIfNeeded()
        }
    }

    func endIfNeeded() {
        guard let token else { return }
        self.token = nil
        endActivity(token)
    }

    var isHoldingActivityForTesting: Bool {
        token != nil
    }
}

@MainActor
protocol DictationRuntimeUI: AnyObject {
    var hasActiveMicrophoneCheck: Bool { get }
    func stopMicrophoneCheckForDictation() async
    func dictationRequirementsAreMet() -> Bool
    func showDictationSetupRepair()
    func dictationReadinessChanged()
    func heldTranscriptStateChanged()
}

extension DictationRuntimeUI {
    var hasActiveMicrophoneCheck: Bool { true }
    func heldTranscriptStateChanged() {}
}

enum RuntimePreparationFailure {
    case microphone, model
}

@MainActor
final class DictationRuntime {
    weak var ui: (any DictationRuntimeUI)?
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
        static let defaultSnrFloorMarginDb: Float = 5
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

        @MainActor
        static func postRollConfig(postRollMs: Int, settings: SessionSettings) -> PostRollDecision.Config {
            guard settings.snrAware else {
                return PostRollDecision.Config(minMs: DictationRuntime.postRollEarlyExitMinMs, maxMs: postRollMs)
            }
            // Enabled (default ON after Task 3)
            let constants = settings.snrConstants
            return PostRollDecision.Config(
                minMs: DictationRuntime.postRollEarlyExitMinMs,
                maxMs: postRollMs,
                extensionPolicy: .snrAware(constants)
            )
        }
    }

    /// K-49: small safety floor for the early-exit stop. The trailing-phoneme
    /// protection comes from the 3-consecutive-silent-polls rule; this floor
    /// just avoids finishing on the very first polls after key-up.
    nonisolated static let postRollEarlyExitMinMs = 60

    private let asr: ASRService
    private let selectedASRModel: () -> ASRModelSelection
    private let coordinator = AudioCaptureCoordinator<Session>()
    private let audioPreparation = AudioPreparation()
    private let accessibilityWorker: AccessibilityWorker
    private let screenVocabularyWorker: ScreenVocabularyWorker?
    private var nextScreenVocabularyGeneration: UInt64 = 0
    let overlay: DictationOverlayController
    private let paster: PasteService
    private let activationWaiter: AppActivationWaiter
    private let defaults: UserDefaults
    private let dictionaryEngine: () -> CompiledReplacementEngine
    private let logger = Logger(subsystem: "singhkays.Kalam", category: "DictationRuntime")
    private(set) var lastInteractionStageMetrics: InteractionStageMetrics?
    #if DEBUG
    var onDeliveryPreparationForTesting: (() -> Void)?
    var deliveryPreparationForTesting: Task<Void, Never>? { coordinator.deliveryPreparation }
    var frontmostPIDOverrideForTesting: (() -> pid_t?)?
    #endif

    /// Owns one attempt from the hotkey press through capture, ASR and delivery.
    /// An older finalizer can finish with its own payload while a new attempt starts.
    @MainActor
    private final class Session {
        static let earlyCaptureLimitSeconds = 60
        static let earlyCaptureLimitSamples = earlyCaptureLimitSeconds * 16_000

        let securityEpoch: UInt64
        let id = SessionID()
        let inferenceSession = InferenceSession()
        var diagnosticMode: SessionDiagnostics.Mode = .live
        let pressedAt: ContinuousClock.Instant
        var startProbe: RecordingStartLatencyProbe?
        var targetElement: AXUIElement?
        var capture: ActiveCapture?
        var discardedGeneration: Int?
        var startedWhileLoading: Bool { capture?.startedWhileLoading == true }
        var bufferedPCM: CapturedPCM?
        var speculativeASR: SpeculativeASRSession?
        var committedTranscript: ProcessedTranscript?
        var startTask: Task<Void, Never>?
        var focusCaptureTask: Task<Void, Never>?
        let screenVocabularyGeneration: UInt64
        var screenVocabulary: ScreenVocabularySnapshot?
        var screenVocabularyTask: Task<Void, Never>?
        var vocabularyProvider: @MainActor () -> (settled: Bool, snapshot: ScreenVocabularySnapshot?) {
            { [weak self] in
                guard let self else { return (false, nil) }
                return (screenVocabularyTask == nil, screenVocabulary)
            }
        }
        var presentationTask: Task<Void, Never>?
        var transcriptionTask: Task<Void, Never>?
        var drainTrace: CaptureDrainTrace?
        var drainTask: Task<CapturedPCM, Never>?
        var interrupted = false
        var backup: BackupMicrophone?
        var pinnedInput: AudioDeviceID?
        var primaryUID: String?
        var startedOnBackup = false
        var primaryDisconnected = false
        var drainedCapture: DrainedAudio?
        var micStallTask: Task<Void, Never>?
        var overlayWatchdogTask: Task<Void, Never>?
        var duckingTask: Task<Void, Never>?
        let settings: SessionSettings

        init(
            pressedAt: ContinuousClock.Instant,
            defaults: UserDefaults = .standard,
            securityEpoch: UInt64,
            screenVocabularyGeneration: UInt64 = 0
        ) {
            self.securityEpoch = securityEpoch
            self.pressedAt = pressedAt
            self.screenVocabularyGeneration = screenVocabularyGeneration
            self.settings = SessionSettings(defaults: defaults)
            var probe = RecordingStartLatencyProbe()
            probe.markWithTime(.hotkeyReceived, pressedAt)
            startProbe = probe
        }

        func clearScreenVocabulary() {
            screenVocabularyTask?.cancel()
            screenVocabularyTask = nil
            screenVocabulary = nil
        }

        /// Cancels any overdue capture without waiting, then moves out and clears
        /// the session snapshot if and only if its generation matches this session.
        func takeScreenVocabularyForFinalization() -> ScreenVocabularySnapshot? {
            screenVocabularyTask?.cancel()
            screenVocabularyTask = nil
            let snapshot = screenVocabulary
            screenVocabulary = nil
            return snapshot?.matching(generation: screenVocabularyGeneration)
        }
    }

    /// Reads settings at their existing pipeline stages. A stage that starts
    /// async text processing takes its own Sendable configuration snapshot.
    @MainActor
    private struct SessionSettings {
        let defaults: UserDefaults

        var postRollBounds: ClosedRange<Int> {
            let minimum = max(DictationRuntime.postRollEarlyExitMinMs, min(400, defaults.integer(forKey: LatencyTuningOptions.postRollMinMsKey)))
            let maximum = max(minimum, min(500, defaults.integer(forKey: LatencyTuningOptions.postRollMaxMsKey)))
            return minimum...maximum
        }
        var snrConstants: PostRollDecision.ExtensionConstants { LatencyTuningOptions.snrConstants(from: defaults) }
        var snrAware: Bool { LatencyTuningOptions.isSnrAwareEnabled(defaults: defaults) }
        var speculativeASREnabled: Bool { LatencyTuningOptions.isSpeculativeAsrEnabled(defaults: defaults) }
        var duckEnabled: Bool { GeneralSettingsConfiguration.load(from: defaults).muteWhileRecording }
        var stageTimingEnabled: Bool {
            guard defaults.object(forKey: LatencyTuningOptions.enableStageTimingKey) != nil else {
                return LatencyTuningOptions.defaultEnableStageTiming
            }
            return defaults.bool(forKey: LatencyTuningOptions.enableStageTimingKey)
        }
        var startTimingEnabled: Bool {
            guard defaults.object(forKey: LatencyTuningOptions.startStageTimingKey) != nil else {
                return true
            }
            return defaults.bool(forKey: LatencyTuningOptions.startStageTimingKey)
        }
        var pidPostingEnabled: Bool { defaults.bool(forKey: LatencyTuningOptions.pidPasteEnabledKey) }

        func pasteDelayMs(segmentEstimateMs: Int) -> Int {
            let key = segmentEstimateMs < 5000
                ? LatencyTuningOptions.pasteDelayShortMsKey : LatencyTuningOptions.pasteDelayLongMsKey
            return max(20, min(300, defaults.integer(forKey: key)))
        }

        func makePostProcessor(dictionaryEngine: CompiledReplacementEngine) -> TranscriptPostProcessor {
            let selection = ModelsConfiguration.loadASRSelection(from: defaults)
            return TranscriptPostProcessor(
                cleanupConfig: TextCleanupConfiguration.load(from: defaults),
                dictionaryEngine: dictionaryEngine,
                defaults: defaults,
                isEnglishOnlyModel: !selection.version.isMultilingual,
                libraryURL: selection.library
            )
        }
    }

    private var lifecycle: DictationState = .idle
    private var activeSession: Session?
    private var wakeWarmUpTask: Task<Void, Never>?
    private var pendingPreservation: Session?
    private let vault: HeldTranscriptVault

    private var isRecording: Bool { pttState.isRecording }
    private enum PreparationState { case preparing, ready, failed }
    private var modelState = PreparationState.preparing
    private var audioState = PreparationState.preparing
    var isASRReady: Bool { modelState == .ready }
    var isAudioReady: Bool { audioState == .ready }
    var preparationFailure: RuntimePreparationFailure? {
        if audioState == .failed { return .microphone }
        if modelState == .failed { return .model }
        return nil
    }
    private var isASRSetupIssue = false
    private var asrRecordingBlockMessage = "Model loading..."
    private let appNapGuard = AppNapActivityGuard()
    private var isPreparingRuntime = false
    private var pressedHotkeyActivationMode: PTTActivationMode?
    private var runtimePrepGeneration = 0
    private var requestedASRSelection: ASRModelSelection?
    private let ptt = PTTStateMachine()
    private var pttState = PTTStateMachine.State()

    private var audioMonitor: AudioDeviceMonitor?
    static let recordingCueURL = URL(fileURLWithPath: "/System/Library/Sounds/Pop.aiff")
    static let recordingCueAudibleDuration: TimeInterval = 0.16
    private let recordingChimeVolume: Float = 0.35
    private var recordingChimePlayer: AVAudioPlayer?

    init(
        asr: ASRService = ASRService(),
        selectedASRModel: @escaping () -> ASRModelSelection = { ModelsConfiguration.loadASRSelection() },
        paster: PasteService = PasteService(),
        overlay: DictationOverlayController? = nil,
        accessibilityWorker: AccessibilityWorker? = nil,
        screenVocabularyWorker: ScreenVocabularyWorker = .shared,
        screenVocabularyEnabled: Bool = false,
        activationWaiter: AppActivationWaiter = AppActivationWaiter(),
        heldTranscriptTimeout: Duration = SessionRecoveryPolicy.HeldTranscriptLifetime.defaultInactivityTimeout,
        heldTranscriptClock: SessionClock = .continuous,
        distributedNotificationCenter: NotificationCenter = DistributedNotificationCenter.default(),
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        defaults: UserDefaults = .standard,
        dictionaryEngine: @escaping () -> CompiledReplacementEngine = { CustomDictionaryManager.shared.currentCompiledEngine }
    ) {
        self.asr = asr
        self.selectedASRModel = selectedASRModel
        self.paster = paster
        let worker = accessibilityWorker ?? paster.accessibilityWorker
        self.accessibilityWorker = worker
        // Until explicit consent is available, never schedule a window read by default.
        self.screenVocabularyWorker = screenVocabularyEnabled ? screenVocabularyWorker : nil
        self.overlay = overlay ?? DictationOverlayController(accessibilityWorker: worker)
        self.activationWaiter = activationWaiter
        vault = HeldTranscriptVault(distributed: distributedNotificationCenter, workspace: workspaceNotificationCenter,
                                    timeout: heldTranscriptTimeout, clock: heldTranscriptClock)
        self.defaults = defaults
        self.dictionaryEngine = dictionaryEngine
        vault.onBoundary = { [weak self] in self?.discardAtSecurityBoundary($0) }
        vault.onExpire = { [weak self] in
            self?.clearHeldTranscript(reason: .inactivityTimeout, clearPendingPreservation: false)
        }
    }

    var hasHeldTranscript: Bool { vault.heldTranscript != nil }
    var heldTranscriptDestinationName: String? { vault.heldTranscript?.destination?.name }

    func prepareForLaunch() {
        prepareRecordingChime()
        registerRuntimeDefaults()
        syncAppNapActivity()
        SystemAudioDucker.shared.initialize()
    }

    func registerRuntimeDefaults() {
        defaults.register(defaults: [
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
            AppNapActivityGuard.keepAlwaysAwakeDefaultsKey: false
        ])
    }

    func recentWaveform() -> [Float] {
        coordinator.audio.recentWaveform(sampleCount: 512)
    }

    func attachAudioMonitor(_ monitor: AudioDeviceMonitor) {
        audioMonitor = monitor
    }

    var canStartMicrophoneCheck: Bool { captureIsIdle }

    private var captureIsIdle: Bool {
        coordinator.isIdle(recording: isRecording, pending: pttState.isPending)
    }

    func microphonePriorityDidChange() {
        coordinator.microphoneCandidatesCache.invalidate()
    }

    func hotkeyConfigurationDidChange() {
        if pressedHotkeyActivationMode == nil {
            pttState.resetForConfigurationChange()
        }
    }

    func modelConfigurationDidChange() {
        let selected = selectedASRModel()
        if requestedASRSelection != selected {
            modelState = .preparing
            cancelPendingStartIfActive(reason: "modelChanged")
        }
    }

    func terminate() {
        // Abandon any pending bounded start FIRST so an in-flight (possibly
        // HAL-wedged) attempt can never commit or surface UI during teardown.
        // Deliberately no engine.stop() here: the audio stack is the one thing
        // that can hang, and process death reclaims the mic indicator anyway.
        coordinator.deliveryPreparation?.cancel()
        coordinator.idleAudioRefreshTask?.cancel()
        coordinator.idleAudioRefreshTask = nil
        wakeWarmUpTask?.cancel()
        wakeWarmUpTask = nil
        cancelPendingStartIfActive(reason: "terminate")
        activeSession?.focusCaptureTask?.cancel()
        activeSession?.clearScreenVocabulary()
        activeSession?.presentationTask?.cancel()
        activeSession?.overlayWatchdogTask?.cancel()
        pendingPreservation?.transcriptionTask?.cancel()
        pendingPreservation?.committedTranscript = nil
        pendingPreservation = nil
        vault.heldDeliveryTask?.cancel()
        cancelSpeculativeASR(activeSession)
        stopRecordingDucking(activeSession)
        activeSession?.transcriptionTask?.cancel()
        if let session = activeSession {
            clearEarlyRecording(session)
            session.committedTranscript = nil
        }
        coordinator.drainingSession?.drainTask?.cancel()
        activeSession?.backup?.terminate()
        coordinator.drainingSession?.backup?.terminate()
        coordinator.audio.discardBufferedCapture()
        clearHeldTranscript(reason: .terminated, clearPendingPreservation: true)
        vault.stopHeldTranscriptObservers()
        cancelMicStallWatchdog(activeSession)
        activeSession = nil
        audioMonitor?.stop()
        audioMonitor = nil
        appNapGuard.endIfNeeded()
    }

    func handleEscapeEvent(_ event: NSEvent, defaults override: UserDefaults? = nil) {
        let defaults = override ?? self.defaults
        guard event.keyCode == 53 else { return } // Escape
        // Abandon a bounded start even when cancellation of committed sessions is disabled.
        if cancelPendingStartIfActive(reason: "escDuringPending") { return }
        guard let phase = lifecycle.phase, let session = activeSession,
              GeneralSettingsConfiguration.load(from: defaults).escapeCancelsRecording else { return }

        guard dispatchLifecycle(.escPressed, context: "esc") else { return }
        defer { settlePendingHeldNotice() }

        switch phase {
        case .recording:
            pttState.recordingDidStop()
            cancelMicStallWatchdog(session)
            stopRecordingDucking(session)
            discardRecordingAudio(session)
        case .finalizing:
            // Interrupt post-roll. The existing stop task still owns the drain and teardown.
            cancelSpeculativeASR(session)
            coordinator.drainingSession?.drainTask?.cancel()
        default:
            cancelSpeculativeASR(session)
        }

        if case .cancelled = lifecycle {
            overlay.showInfoAndAutoHide("Recording canceled")
        }
    }

    func prepareRuntimeIfPossible() async {
        isPreparingRuntime = true
        syncAppNapActivity()
        defer {
            isPreparingRuntime = false
            syncAppNapActivity()
        }
        runtimePrepGeneration += 1
        let generation = runtimePrepGeneration

        let previousAudio = audioState
        let previousModel = modelState
        if modelState == .failed { modelState = .preparing }
        let config = ModelsConfiguration.load()
        let selection = config.asrSelection
        if requestedASRSelection != selection {
            modelState = .preparing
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
            audioState = .preparing
        } else if captureIsIdle {
            let prepareResult = await prepareAudioForRecordingOffMain(
                deadline: .now + .milliseconds(AudioStartPolicy.idlePrepareTimeoutMs)
            )
            switch prepareResult {
            case .completed:
                audioState = .ready
            case .failed(let error):
                audioState = .failed
                logger.warning("Audio prepare failed code=\((error as NSError).code, privacy: .public)")
            case .timedOut:
                audioState = .failed
                logger.warning("Audio prepare timed out")
            case .busy, .cancelled:
                break
            }
            if coordinator.inputRefreshPending, !isRecording, !pttState.isPending,
               !coordinator.audio.engineIsBusy, coordinator.drainingSession?.drainTask == nil {
                refreshDeferredInputWhenIdle()
            }
        }

        // Surface microphone readiness while the model is still loading.
        if previousAudio != audioState || previousModel != modelState {
            ui?.dictationReadinessChanged()
        }
        if let error = await asrInitError {
            if error is CancellationError { return }
            logger.warning("ASR init failed errorSummary=\(privacySafeErrorSummary(error), privacy: .public)")
        }
        let status = await asr.status
        guard generation == runtimePrepGeneration, selection == ModelsConfiguration.load().asrSelection else { return }
        modelState = status.isReady ? .ready : .failed
        ui?.dictationReadinessChanged()
        isASRSetupIssue = status.isSetupIssue
        asrRecordingBlockMessage = status.recordingBlockMessage
        if status.isReady, previousModel == .ready {
            await asr.reWarmIfIdle(afterIdleSeconds: 15 * 60, hasActiveRecording: !captureIsIdle)
        }
        if !status.isReady, isRecording, let session = activeSession,
           session.startedWhileLoading, session.capture?.processing?.model.selection == selection {
            abandonEarlyRecording(message: status.recordingBlockMessage)
        }
    }

    func refreshAudioInputAfterDeviceChange() {
        ui?.dictationReadinessChanged()
        coordinator.inputChanged()

        let action = AudioInputTopologyAction.afterChange(
            starting: coordinator.audio.isStartInFlight || pttState.isPending,
            recording: isRecording,
            draining: coordinator.drainingSession?.drainTask != nil,
            streamIsLive: coordinator.audio.captureEngineIsRunning && audioMonitor?.recordingDeviceIsAlive != false
        )
        switch action {
        case .finishCapture where activeSession.map({ canUseBackup($0) }) == true:
            // A physical disconnect is not evidence of a stalled VP graph.
            activeSession?.primaryDisconnected = true
        case .finishCapture where activeSession?.startedWhileLoading == true,
             .finishDrain where activeSession?.startedWhileLoading == true:
            abandonEarlyRecording(message: "Microphone disconnected", action: .openMicrophoneSettings)
        case .rebuildGraph:
            refreshDeferredInputWhenIdle()
        case .abandonPendingStart:
            // A pinned unit validates its own binding on the bounded worker.
            // A notification about another input must not cancel that start.
            if coordinator.pendingStart?.pinnedInput == nil { cancelPendingStartIfActive(reason: "deviceChange") }
        case .deferRebuild:
            break
        case .finishCapture:
            stopRecordingAndTranscribe(releasedAt: .now, interruptedByDeviceChange: true)
        case .finishDrain:
            // An interrupted post-roll still owns the captured PCM. Cancel
            // its wait so its existing teardown hands the audio to ASR.
            coordinator.drainingSession?.interrupted = true
            coordinator.drainingSession?.drainTask?.cancel()
        }
    }

    private func refreshDeferredInputWhenIdle() {
        guard coordinator.inputRefreshPending, captureIsIdle, coordinator.idleAudioRefreshTask == nil else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            coordinator.inputRefreshPending = false
            audioState = .preparing
            ui?.dictationReadinessChanged()
            return
        }
        coordinator.idleAudioRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.coordinator.idleAudioRefreshTask = nil } }
            // Coalesce a burst into one refresh and at most one trailing pass.
            for _ in 0..<2 {
                guard !Task.isCancelled, self.coordinator.inputRefreshPending, self.captureIsIdle else { return }
                await self.refreshIdleInput()
            }
        }
    }

    private actor PriorityNormalizer {
        func normalize(_ configuration: MicrophonePriorityConfiguration) -> MicrophonePriorityConfiguration {
            MicrophoneDeviceService.normalize(config: configuration)
        }
    }

    private let priorityNormalizer = PriorityNormalizer()

    private func refreshIdleInput() async {
        let loaded = MicrophonePriorityConfiguration.load()
        let normalized = await priorityNormalizer.normalize(loaded)
        guard !Task.isCancelled, captureIsIdle, coordinator.inputRefreshPending else { return }
        if normalized != loaded, MicrophonePriorityConfiguration.load() == loaded { normalized.save() }
        let result = await prepareAudioForRecordingOffMain(
            deadline: .now + .milliseconds(AudioStartPolicy.idlePrepareTimeoutMs)
        )
        guard !Task.isCancelled else { return }
        switch result {
        case .completed:
            audioState = .ready
        case .failed(let error):
            audioState = .failed
            logger.warning("Audio refresh after device change failed code=\((error as NSError).code, privacy: .public)")
        case .timedOut:
            audioState = .failed
            logger.warning("Audio refresh after device change timed out")
        case .busy, .cancelled:
            break
        }
        ui?.dictationReadinessChanged()
    }

    /// microphone recovery after sleep or device change: system woke. Two failure modes to clear:
    /// 1. A phantom PTT session (toggle started before sleep, key-up lost) —
    ///    the first post-wake keypress would otherwise act as a STOP and
    ///    instantly "transcribe" a junk clip. Reset the machine silently
    ///    (no chime, no toast — wake should not beep).
    /// 2. A stale audio-graph binding — same refresh as a device change.
    func handleSystemWake() {
        ui?.dictationReadinessChanged()
        coordinator.microphoneCandidatesCache.invalidate()
        logger.info("System wake: resetting PTT state and refreshing audio input")
        // A bounded start in flight across sleep cannot be trusted to commit:
        // abandon it (self-cleans) so the first post-wake press starts fresh.
        cancelPendingStartIfActive(reason: "wake")
        if let session = activeSession {
            if session.startedWhileLoading {
                clearEarlyRecording(session)
            }
            session.committedTranscript = nil
        }
        coordinator.drainingSession?.drainTask?.cancel()
        pendingPreservation?.transcriptionTask?.cancel()
        pendingPreservation?.committedTranscript = nil
        pendingPreservation = nil
        cancelSpeculativeASR(activeSession)
        stopRecordingDucking(activeSession)
        if isRecording || lifecycle.isActive {
            activeSession?.focusCaptureTask?.cancel()
            activeSession?.clearScreenVocabulary()
            activeSession?.presentationTask?.cancel()
            activeSession?.transcriptionTask?.cancel()
            overlay.hide()
        }
        if isRecording, let session = activeSession {
            cancelMicStallWatchdog(session)
            // K-52: vault.heldTranscript survives — same never-destroyed policy as
            // Escape (a parked transcript is a settled session's).
            discardRecordingAudio(session)
        }
        // K-52: out-of-band reset — system wake tore the session down with no
        // lifecycle event in the vocabulary. The one sanctioned bypass of
        // dispatchLifecycle (logged alongside the wake line above).
        lifecycle = .idle
        syncAppNapActivity()
        activeSession?.overlayWatchdogTask?.cancel()
        activeSession = nil
        vault.pendingHeldNotice = false
        // wake handler PTT field reset: abandon (recordingDidStop + flag clear), NOT
        // resetForConfigurationChange — the latter keeps isRecording == true,
        // so the first post-wake keypress acted as a STOP on a junk clip.
        pttState.abandonActiveSession()
        refreshAudioInputAfterDeviceChange()
        wakeWarmUpTask?.cancel()
        wakeWarmUpTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, self.captureIsIdle else { return }
            await self.asr.reWarmIfIdle()
        }
    }

    func handleHotkeyEvent(
        isDown: Bool, configuredMode: PTTActivationMode, receivedAt now: ContinuousClock.Instant = .now
    ) {
        if isDown {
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
                wakeWarmUpTask?.cancel()
                wakeWarmUpTask = nil
                if !isRecording { abandonEarlyRecording() }
                coordinator.pendingStart?.startTask?.cancel()
                let session = makeSession(pressedAt: now)
                coordinator.beginStart(session)
                // Latch pending synchronously so a release can abandon a bounded start.
                pttState.beginPending(triggerMode)
                // Preserve any previous session's in-flight delivery UI until commit.
                if !lifecycle.isActive { overlay.showStarting() }
                let frontmost = NSWorkspace.shared.frontmostApplication
                session.startTask = Task { [weak self] in
                    guard let self else { return }
                    let started = await self.performStartRecording(session, frontmost: frontmost)
                    guard self.coordinator.pendingStart === session else { return }
                    if !started {
                        self.pttState.rollbackPending()
                        self.overlay.hideIfStarting()
                    }
                    session.startTask = nil
                    self.coordinator.endStart(session)
                    self.syncAppNapActivity()
                }
                syncAppNapActivity()
            case .stop:
                stopRecordingAndTranscribe(releasedAt: now)
            case .suppressNextKeyUp:
                pttState.suppressNextKeyUp()
            }
        }
    }

    nonisolated private static func resolvePriorityOrderedMicrophones() -> [MicrophoneDeviceDescriptor] {
        // Hot path (every press): single enumeration. Config normalization
        // (which itself enumerates) stays on the infrequent device-change path
        // so one press doesn't cost 2-3 full CoreAudio sweeps + log bursts.
        let config = MicrophonePriorityConfiguration.load()
        return MicrophoneDeviceService.mergedPriorityList(config: config)
            .filter(\.isAvailable)
    }

    nonisolated private static func tryBindCandidate(
        _ candidate: MicrophoneDeviceDescriptor,
        recorder: AudioRecorder,
        logger: Logger, idle: Bool
    ) -> String? {
        do {
            try recorder.prepare(preferredInputDeviceID: candidate.deviceID, preferredUID: candidate.uid, idle: idle)
            return candidate.uid
        } catch {
            logger.warning("Audio input bind failed code=\((error as NSError).code, privacy: .public)")
            return nil
        }
    }

    private func prepareAudioForRecordingOffMain(
        deadline: ContinuousClock.Instant?, usesBackup: Bool? = nil
    ) async -> AudioRecorder.PrepareOffMainResult<String?> {
        let stalledUID = coordinator.audio.stalledPrimaryUID
        let hybrid = usesBackup ?? defaults.bool(forKey: GeneralSettingsKeys.backupMicrophone)
        coordinator.audio.syncVoiceIsolationEnabled(VoiceIsolationConfiguration.isEnabled(defaults: defaults))
        if coordinator.inputRefreshPending {
            coordinator.audio.invalidatePreparedState()
            coordinator.microphoneCandidatesCache.invalidate()
            coordinator.inputRefreshPending = false
        }
        let cached = coordinator.microphoneCandidatesCache.cached
        let idle = usesBackup == nil
        let recorder = self.coordinator.audio
        let logger = self.logger

        let result = await recorder.runOnEngineOpQueue(deadline: deadline) { () throws -> (boundUID: String?, refreshedCandidates: [MicrophoneDeviceDescriptor]?) in
            let initialCandidates = cached ?? Self.resolvePriorityOrderedMicrophones()
            let newlyLoaded = cached == nil ? initialCandidates : nil
            for candidate in initialCandidates {
                if hybrid, BackupMicrophone.rawPrimary(candidate, stalledUID: stalledUID) != nil { return (candidate.uid, newlyLoaded) }
                if let bound = Self.tryBindCandidate(candidate, recorder: recorder, logger: logger, idle: idle) {
                    return (bound, newlyLoaded)
                }
            }
            var refreshedCandidates = newlyLoaded
            if cached != nil {
                let fresh = Self.resolvePriorityOrderedMicrophones()
                refreshedCandidates = fresh
                for candidate in fresh {
                    if hybrid, BackupMicrophone.rawPrimary(candidate, stalledUID: stalledUID) != nil { return (candidate.uid, fresh) }
                    if let bound = Self.tryBindCandidate(candidate, recorder: recorder, logger: logger, idle: idle) {
                        return (bound, fresh)
                    }
                }
            }
            try recorder.prepare(preferredInputDeviceID: nil, preferredUID: nil, idle: idle)
            return (nil, refreshedCandidates)
        }

        switch result {
        case .completed(let payload):
            if let refreshed = payload.refreshedCandidates, !coordinator.inputRefreshPending {
                coordinator.microphoneCandidatesCache.store(refreshed)
            }
            return .completed(payload.boundUID)
        case .failed(let error):
            return .failed(error)
        case .busy:
            return .busy
        case .timedOut:
            return .timedOut
        case .cancelled:
            return .cancelled
        }
    }

    /// Failed-start contract: the generation-guarded task above rolls the
    /// machine's pending start back when its own generation is still current
    /// (guard failure, engine start failure/timeout/supersede, stale commit).
    /// A failed start leaves the machine idle — the pre-hardening contract.

    private func performStartRecording(_ session: Session, frontmost: NSRunningApplication?) async -> Bool {
        guard !isRecording, coordinator.pendingStart === session, !Task.isCancelled else { return false }
        if ui?.hasActiveMicrophoneCheck == true {
            await ui?.stopMicrophoneCheckForDictation()
            guard !isRecording, coordinator.pendingStart === session, !Task.isCancelled else { return false }
        }
        guard ui?.dictationRequirementsAreMet() == true else {
            ui?.showDictationSetupRepair()
            overlay.showInfoAndAutoHide("Complete setup to start dictation")
            return false
        }
        guard isAudioReady else {
            logger.warning("PTT ignored because audio input is not ready")
            overlay.showError("Microphone not ready", action: .openMicrophoneSettings, autoHideAfter: 4.0)
            return false
        }
        let selection = selectedASRModel()
        var availability = await asr.recordingAvailability(for: selection)
        guard coordinator.pendingStart === session, !Task.isCancelled else { return false }
        if case .blocked = availability {
            let config = ModelsConfiguration.load()
            if config.asrSelection == selection, config.availability(for: selection.version).isInstalled {
                availability = await asr.startOrJoinRecordingLoad(using: config)
                guard coordinator.pendingStart === session, !Task.isCancelled else { return false }
                if case .loading = availability {
                    requestedASRSelection = selection
                    modelState = .preparing
                    isASRSetupIssue = false
                    asrRecordingBlockMessage = "Model loading..."
                    Task { @MainActor [weak self] in
                        await self?.prepareRuntimeIfPossible()
                    }
                }
            }
        }
        let recordingModel: ASRService.RecordingModel
        let startsWhileLoading: Bool
        switch availability {
        case .ready(let model):
            recordingModel = model
            startsWhileLoading = false
        case .loading(let model):
            recordingModel = model
            startsWhileLoading = true
        case .blocked:
            logger.warning("PTT ignored because the selected ASR model is unavailable")
            if requestedASRSelection == selection, isASRSetupIssue {
                ui?.showDictationSetupRepair()
                overlay.showError(asrRecordingBlockMessage, action: nil, autoHideAfter: 4.0)
            } else {
                overlay.showInfoAndAutoHide("Preparing model…")
            }
            return false
        }
        session.startProbe?.mark(.guardsCompleted)

        let deadline = ContinuousClock.now + .milliseconds(AudioStartPolicy.timeoutMs)
        coordinator.idleAudioRefreshTask?.cancel()
        coordinator.idleAudioRefreshTask = nil
        // Finish the previous capture before preparing a new graph. Its PCM
        // and destination remain available to the previous transcription.
        if let stopTask = coordinator.drainingSession?.drainTask {
            stopTask.cancel()
            _ = await stopTask.value
        }
        let slotAvailable = await coordinator.audio.waitForStartSlot(until: deadline)
        guard coordinator.pendingStart === session, !Task.isCancelled else { return false }
        guard slotAvailable, !coordinator.audio.engineIsBusy else {
            overlay.showError("Microphone unavailable", action: .openMicrophoneSettings, autoHideAfter: 4.0)
            return false
        }

        let pickedUID: String?
        let hybrid = defaults.bool(forKey: GeneralSettingsKeys.backupMicrophone)
        let prepareResult = await prepareAudioForRecordingOffMain(deadline: deadline, usesBackup: hybrid)
        switch prepareResult {
        case .completed(let uid):
            guard coordinator.pendingStart === session, !Task.isCancelled else { return false }
            pickedUID = uid
            session.startProbe?.mark(.audioPrepared)
        case .cancelled:
            return false
        case .timedOut, .busy:
            logger.warning("Audio input setup unavailable before recording")
            overlay.showError("Microphone unavailable", action: .openMicrophoneSettings, autoHideAfter: 4.0)
            return false
        case .failed(let error):
            logger.warning("Audio input setup failed before recording code=\((error as NSError).code, privacy: .public)")
            overlay.showError("Microphone setup failed", action: .openMicrophoneSettings, autoHideAfter: 4.0)
            return false
        }

        let primary = hybrid ? coordinator.microphoneCandidatesCache.cached?.first(where: { $0.uid == pickedUID }) : nil
        session.primaryUID = primary?.uid
        session.pinnedInput = primary?.deviceID
        let isolatedDevice = primary.flatMap { BackupMicrophone.rawPrimary($0, stalledUID: coordinator.audio.stalledPrimaryUID) }
        let alternate = primary == nil ? nil : BackupMicrophone.candidate(
            after: pickedUID, in: coordinator.microphoneCandidatesCache.cached ?? []
        )
        let alternateDevice = coordinator.microphoneCandidatesCache.cached?.first { $0.deviceID == alternate }
        let (startOutcome, backup) = await BackupMicrophone.startCapture(
            primary: coordinator.audio, device: isolatedDevice, alternate: alternate,
            deadline: deadline, maxSamples: startsWhileLoading ? Session.earlyCaptureLimitSamples : nil
        ) { source in
            let expected = source === coordinator.audio ? primary?.deviceID : alternate
            guard expected == nil || source.captureInputDeviceID == expected,
                  coordinator.pendingStart === session, selection == selectedASRModel(),
                  pttState.commitPending() else { return false }
            if source !== coordinator.audio, let alternateDevice {
                adoptBackup(source, alternate: alternateDevice, session: session)
            }
            return true
        }
        guard startOutcome == .started else {
            if startOutcome != .superseded, coordinator.pendingStart === session {
                overlay.showError("Microphone unavailable", action: .openMicrophoneSettings, autoHideAfter: 4.0)
            }
            return false
        }

        session.backup = backup
        session.startProbe?.mark(.engineStarted)
        let sessionID = session.id
        let processing = RecordingProcessingConfiguration(
            model: recordingModel,
            defaults: defaults,
            dictionaryEngine: dictionaryEngine()
        )
        let captureGeneration = coordinator.audio.captureGeneration
        session.capture = ActiveCapture(
            generation: captureGeneration, processing: processing, postProcessor: processing.postProcessor,
            startedWhileLoading: startsWhileLoading, destination: frontmost.map { PasteService.Destination($0) }
        )
        let settings = session.settings
        let triggerMode = pttState.recordingTriggerMode ?? .hold
        let isBluetoothStart = coordinator.audio.lastSessionTiming.transportTag == "bluetooth"
        let presentedHoldMode = triggerMode == .hold
        // K-52: the start committed — advance the machine (this is where a
        // superseded session's transcript gets preserved / its tasks killed).
        dispatchLifecycle(.keyDown(session: sessionID), context: "start", starting: session)
        // Credit-on-start approximation: the recorder exposes no main-thread
        // first-buffer hook, so `warming` collapses here. The warming-state
        // policy (abandon / Esc) stays exercised headlessly in the machine
        // tests; `locked` mirrors the PTT trigger mode (toggle = latched).
        dispatchLifecycle(.captureStarted(session: sessionID, locked: triggerMode == .toggle), context: "capture")
        whenPrimaryReady(session) { [weak self] in
            guard let self else { return }
            self.presentRecordingReady(for: session, isHoldMode: presentedHoldMode, isBluetoothStart: isBluetoothStart, settings: settings)
        }
        if !session.startedOnBackup, !MicrophonePriorityConfiguration.load(from: defaults).priorityUIDs.isEmpty,
           pickedUID != defaults.string(forKey: GeneralSettingsKeys.selectedInputUID) {
            defaults.set(pickedUID, forKey: GeneralSettingsKeys.selectedInputUID)
        }
        audioMonitor?.trackRecordingDevice(coordinator.audio.captureInputDeviceID)
        // NOTE: indicatorShown + the latency summary line now live in
        // presentRecordingReady, so toIndicatorMs measures the honest "speak now"
        // signal rather than engine start.
        // Mid-hold stall watchdog starts only on a committed recording (same
        // gate as the lifecycle machine advance below).
        startMicStallWatchdog(for: session, isHoldMode: triggerMode == .hold)
        startPrimarySpeculation(for: session, generation: captureGeneration, capture: coordinator.audio,
                                isBluetooth: isBluetoothStart, postProcessor: processing.postProcessor)

        // record-time paste target capture - off-main via AccessibilityWorker so
        // stalled target apps never freeze `@MainActor` or Escape cancellation.
        // Every AX reference involved is timeout-bounded (AccessibilityFocusResolver
        // bounds the system-wide query AND every element it returns).
        if let frontmost {
            if let appSnapshot = AccessibilityAppSnapshot(application: frontmost) {
                startRecordingFocusCapture(for: session, appSnapshot: appSnapshot)
                startScreenVocabularyCapture(for: session, appSnapshot: appSnapshot)
            }
        }
        return true
    }

    private func makeSession(pressedAt: ContinuousClock.Instant) -> Session {
        nextScreenVocabularyGeneration += 1
        return Session(
            pressedAt: pressedAt,
            defaults: defaults,
            securityEpoch: vault.securityEpoch,
            screenVocabularyGeneration: nextScreenVocabularyGeneration
        )
    }

    private func startScreenVocabularyCapture(for session: Session, appSnapshot: AccessibilityAppSnapshot) {
        let sessionID = session.id
        let generation = session.screenVocabularyGeneration
        session.clearScreenVocabulary()
        guard let screenVocabularyWorker else { return }
        session.screenVocabularyTask = Task(priority: .utility) { [weak self, weak session] in
            guard let self, let session else { return }
            defer {
                if session.screenVocabularyGeneration == generation {
                    session.screenVocabularyTask = nil
                }
            }
            let snapshot = await screenVocabularyWorker.capture(
                appSnapshot: appSnapshot,
                generation: generation
            )
            guard !Task.isCancelled,
                  let snapshot,
                  !snapshot.isEmpty,
                  snapshot.generation == generation,
                  self.activeSession === session,
                  self.lifecycle.session == sessionID,
                  case .recording = self.lifecycle.phase else { return }
            session.screenVocabulary = snapshot
        }
    }

    private func startPrimarySpeculation(
        for session: Session, generation: Int, capture: any SpeculativeASRCapture,
        isBluetooth: Bool, postProcessor: TranscriptPostProcessor
    ) {
        guard !session.startedWhileLoading else { return }
        let sessionID = session.id
        let settings = session.settings
        let speculative = SpeculativeASRSession(
            generation: generation, capture: capture, preparation: audioPreparation,
            asr: asr, recordingModel: session.capture?.processing?.model,
            asrOptions: session.capture?.processing?.asrOptions ?? .default,
            inferenceSession: session.inferenceSession,
            vocabulary: session.vocabularyProvider
        )
        session.speculativeASR = speculative
        speculative.watchRecording(
            enabled: settings.speculativeASREnabled,
            isBluetooth: isBluetooth,
            padMs: isBluetooth ? 1000 : 300,
            snrConstants: settings.snrConstants,
            isCurrent: { [weak self] in
                guard let self else { return false }
                return self.isRecording && self.lifecycle.session == sessionID
            },
            postProcessor: postProcessor
        )
    }

    private func startRecordingFocusCapture(for session: Session, appSnapshot: AccessibilityAppSnapshot) {
        let sessionID = session.id
        session.focusCaptureTask?.cancel()
        session.focusCaptureTask = Task { [weak self, weak session] in
            guard let self, let session else { return }
            defer { session.focusCaptureTask = nil }
            let token = await self.accessibilityWorker.resolveRecordingFocus(appSnapshot: appSnapshot)
            guard !Task.isCancelled,
                  self.activeSession === session,
                  self.lifecycle.session == sessionID else { return }
            session.targetElement = token?.element
            if let element = token?.element, case .recording = self.lifecycle.phase {
                self.overlay.refinePlacementIfMoved(focusHint: element)
            }
        }
    }

    /// Returns true when a pending bounded start was active and has been
    /// abandoned. Rolls the machine's pending state back (a pending start IS
    /// machine decision state since the freeze hardening) and abandons the
    /// in-flight — possibly HAL-wedged — attempt, which self-cleans in the
    /// recorder. On success the machine has already committed, so this is
    /// only reachable while pending.
    @discardableResult
    func cancelPendingStartIfActive(reason: String) -> Bool {
        guard coordinator.pendingStart != nil || pttState.isPending else { return false }
        pttState.rollbackPending()
        coordinator.pendingStart?.startTask?.cancel()
        coordinator.pendingStart?.startTask = nil
        if let owner = coordinator.pendingStart { coordinator.endStart(owner) }
        overlay.hideIfStarting()
        syncAppNapActivity()
        logger.debug("Pending engine start abandoned reason=\(reason, privacy: .public)")
        return true
    }

    private func cancelSpeculativeASR(_ session: Session?) {
        session?.speculativeASR?.cancel()
        session?.speculativeASR = nil
    }

    private func clearEarlyRecording(_ session: Session) {
        session.bufferedPCM?.discard()
        session.bufferedPCM = nil
        if let capture = session.capture {
            session.discardedGeneration = capture.generation
            session.capture = nil
        }
    }

    private func abandonEarlyRecording(message: String? = nil, action: DictationOverlayController.OverlayAction? = nil) {
        guard let session = activeSession, session.startedWhileLoading else { return }
        let wasRecording = isRecording
        let hasCommittedText = lifecycle.phase == .inserting
        guard dispatchLifecycle(.inputInvalidated(session: session.id), context: "early-recording-invalidated") else { return }
        defer { settlePendingHeldNotice() }
        if wasRecording {
            pttState.recordingDidStop()
            cancelMicStallWatchdog(session)
            stopRecordingDucking(session)
            discardRecordingAudio(session)
        } else {
            coordinator.drainingSession?.drainTask?.cancel()
        }
        if hasCommittedText { return }
        if let message {
            overlay.showError(message, action: action, autoHideAfter: 4.0)
        } else if let heldTranscript = vault.heldTranscript {
            showHeldTranscript(heldTranscript)
        } else {
            overlay.hide()
        }
    }

    private func awaitEarlyModel(_ model: ASRService.RecordingModel, session: Session, pcm: CapturedPCM, showsModelPreparation: Bool) async -> Bool {
        guard activeSession === session, session.startedWhileLoading else { return false }
        session.bufferedPCM = pcm
        let result = await model.waitUntilReady()
        guard !Task.isCancelled, activeSession === session, session.startedWhileLoading else { return false }
        switch result {
        case .ready:
            session.bufferedPCM = nil
            if showsModelPreparation { overlay.showTranscribing() }
            return true
        case .failed:
            abandonEarlyRecording(message: "Model initialization failed")
        case .timedOut:
            abandonEarlyRecording(message: "Model load timed out")
        case .cancelled:
            abandonEarlyRecording()
        }
        return false
    }

    /// Mid-hold stall watchdog (Bluetooth-dropout hardening). Polls the tap
    /// callback count after a start grace; on stall it replaces the recording
    /// pill with a mic error (with a mic-settings action) so the user can
    /// release and retry instead of dictating into a dead mic. On recovery it
    /// re-shows the recording pill (timer restarts — cosmetic, documented).
    /// Early recordings also end at their capture deadline.
    private func startMicStallWatchdog(for session: Session, isHoldMode: Bool) {
        let earlyCaptureDeadline = session.startedWhileLoading
            ? ContinuousClock.now + .seconds(Session.earlyCaptureLimitSeconds)
            : nil
        session.micStallTask = Task { [weak self, weak session] in
            guard let self, let session else { return }
            try? await Task.sleep(nanoseconds: UInt64(MicStallMonitor.graceMs) * 1_000_000)
            guard !Task.isCancelled, self.activeSession === session, self.isRecording else { return }
            var monitor = MicStallMonitor()
            while !Task.isCancelled, self.activeSession === session, self.isRecording {
                try? await Task.sleep(nanoseconds: UInt64(MicStallMonitor.pollIntervalMs) * 1_000_000)
                guard !Task.isCancelled, self.activeSession === session, self.isRecording else { return }
                if let earlyCaptureDeadline, .now >= earlyCaptureDeadline {
                    self.abandonEarlyRecording(message: "Recording limit reached")
                    return
                }
                let secondaryCount = session.backup?.watchdogCallbacks(since: self.captureOnset(session)) ?? 0
                switch monitor.observe(count: self.coordinator.audio.publishedCallbackCount() + secondaryCount) {
                case .ok:
                    break
                case .warn:
                    // Warning level (not gated): visible at default log levels
                    // without verboseAudio, with a route-filterable transport tag.
                    let stalledTransport = self.coordinator.audio.lastSessionTiming.transportTag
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
                    self.overlay.showRecording(isHoldMode: isHoldMode, recoveringFromStall: true)
                }
            }
        }
    }

    private func cancelMicStallWatchdog(_ session: Session?) {
        session?.micStallTask?.cancel()
        session?.micStallTask = nil
    }

    private func updateOverlayWatchdog(for session: Session?) {
        guard let session else { return }
        session.overlayWatchdogTask?.cancel()
        session.overlayWatchdogTask = nil
        guard lifecycle.isActive else { return }
        let clock = overlay.clock
        let started = clock.now()
        let deadline = started + .seconds(SessionRecoveryPolicy.OverlayWatchdog.timeoutSeconds)
        session.overlayWatchdogTask = Task { [weak self, weak session] in
            do {
                try await clock.sleepUntil(deadline)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, let session, self.activeSession === session else { return }
            let idleSeconds = started.duration(to: clock.now()).secondsDouble
            guard SessionRecoveryPolicy.OverlayWatchdog.shouldReset(
                isTerminalState: !self.lifecycle.isActive,
                isRecording: self.isRecording,
                transcriptionActive: session.transcriptionTask != nil,
                idleSeconds: idleSeconds
            ) else { return }
            self.logger.warning("Overlay watchdog fired after \(Int(idleSeconds), privacy: .public)s; resetting to idle")
            self.overlay.hide()
            self.lifecycle = .idle
            self.activeSession = nil
            self.syncAppNapActivity()
            self.vault.pendingHeldNotice = false
            self.pttState.abandonActiveSession()
        }
    }

    private func stopRecordingAndTranscribe(releasedAt: ContinuousClock.Instant, interruptedByDeviceChange: Bool = false) {
        if pttState.isPending {
            cancelPendingStartIfActive(reason: "stopDuringPending")
            return
        }
        guard isRecording, let session = activeSession, let active = session.capture else { return }
        let generation = active.generation
        let stallTracker = MainThreadStallTracker()
        stallTracker.begin()
        pttState.recordingDidStop()
        session.presentationTask?.cancel()
        cancelMicStallWatchdog(session)
        let segmentEstimateMs = Int(session.pressedAt.duration(to: releasedAt).millisecondsDouble)
        let settings = session.settings
        let bounds = settings.postRollBounds
        let postRollMs = interruptedByDeviceChange ? 0 : min(bounds.upperBound, max(bounds.lowerBound, segmentEstimateMs))
        if !interruptedByDeviceChange, KalamDiagnosticFlags.verboseAudio {
            logger.debug("Post-roll computed segmentEstimateMs=\(segmentEstimateMs, privacy: .public) postRollMs=\(postRollMs, privacy: .public)")
        }
        let transport = coordinator.audio.lastSessionTiming.transportTag
        session.interrupted = interruptedByDeviceChange
        if interruptedByDeviceChange { cancelSpeculativeASR(session) }
        session.speculativeASR?.handoff(expectedGeneration: generation)
        dispatchLifecycle(.keyUp(session: session.id), context: "stop")

        // Shortening post-roll cancels the wait, but the drain still runs and
        // owns engine teardown. A new start waits on this task before using audio.
        let trace: CaptureDrainTrace? = CaptureDrainTrace(released: releasedAt)
        session.drainTrace = trace
        stallTracker.drainTrace = trace
        let config = interruptedByDeviceChange ? nil :
            LatencyTuningOptions.postRollConfig(postRollMs: postRollMs, settings: settings)
        let onset = captureOnset(session)
        let expectedMs = session.backup == nil ? segmentEstimateMs :
            max(0, Int(onset.duration(to: releasedAt).millisecondsDouble))
        let stopTask = coordinator.audio.startDrain(
            generation: generation, config: config, segmentEstimateMs: segmentEstimateMs, trace: trace,
            backupCoverageMs: config != nil && canUseBackup(session) ? expectedMs : nil
        ) { [weak self] primary, pollBackup in
            guard let self, self.coordinator.drainingSession === session else {
                session.drainTask = nil
                return primary
            }
            defer {
                session.drainTask = nil
                if self.coordinator.endDrain(session) {
                    self.audioMonitor?.trackRecordingDevice(nil)
                    Task { [weak self] in self?.refreshDeferredInputWhenIdle() }
                }
            }
            guard self.coordinator.audio.captureGeneration == generation else {
                session.backup?.discard()
                session.backup = nil
                return primary
            }
            var pcm = primary
            var source = self.coordinator.audio
            if session.backup != nil, !session.primaryDisconnected, !session.interrupted {
                self.coordinator.audio.recordHybridCoverage(uid: session.primaryUID, expectedMs: expectedMs)
            }
            if !BackupMicrophone.needsRecovery(self.coordinator.audio.lastCaptureStats, expectedMs: expectedMs) {
                session.backup?.discard()
            } else if let backup = session.backup,
                      let alternate = await backup.finish(config: pollBackup ? config : nil,
                                                          segmentMs: segmentEstimateMs, trace: trace) {
                guard self.coordinator.drainingSession === session, self.coordinator.audio.captureGeneration == generation else {
                    alternate.discard()
                    return primary
                }
                pcm = BackupMicrophone.selectForDelivery(
                    primary: pcm, stats: self.coordinator.audio.lastCaptureStats,
                    backup: alternate, backupStats: backup.recorder.lastCaptureStats, holdMs: expectedMs,
                    openingLagMs: backup.openingLagMs(after: onset)
                )
                if pcm === alternate {
                    source = backup.recorder
                    // Every preview, sealed chunk and pending tail belongs to the primary.
                    self.cancelSpeculativeASR(session)
                }
            }
            session.backup = nil
            session.drainedCapture = DrainedAudio(
                stats: source.lastCaptureStats,
                timing: source.lastSessionTiming,
                diagnostics: SessionDiagnostics(
                    attempt: session.id,
                    path: interruptedByDeviceChange ? .interrupted :
                        (source !== self.coordinator.audio || session.startedOnBackup ? .backup : .primary),
                    mode: session.diagnosticMode,
                    startedWhileLoading: session.startedWhileLoading,
                    speculationEnabled: settings.speculativeASREnabled,
                    policy: config?.extensionPolicy ?? .fixed,
                    recorderSNR: source.lastPostRollSNR,
                    recorderDiagnostics: source.lastPostRollDiagnostics,
                    backupPolled: config != nil && (session.startedOnBackup || (pollBackup && source !== self.coordinator.audio)),
                    primaryPolled: config != nil && !pollBackup
                ),
                expectedMs: expectedMs
            )
            trace?.mark { $0.delivered = .now }
            return pcm
        }
        session.drainTask = stopTask
        coordinator.beginDrain(session)

        trace?.mark { $0.duckStart = .now }
        stopRecordingDucking(session)
        trace?.mark { $0.duckEnd = .now }

        let showsModelPreparation = session.startedWhileLoading
            && !(isASRReady && requestedASRSelection == session.capture?.processing?.model.selection)
        if showsModelPreparation {
            overlay.showPreparingModel()
        } else {
            overlay.showTranscribing()
        }

        session.drainTrace?.mark { $0.overlayEnd = .now }
        session.transcriptionTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else {
                defer { _ = stallTracker.finish() }
                (await stopTask.value).discard()
                return
            }
            defer {
                self.cancelSpeculativeASR(session)
                self.clearEarlyRecording(session)
                session.transcriptionTask = nil
                session.committedTranscript = nil
                if self.pendingPreservation === session {
                    self.pendingPreservation = nil
                }
                // Terminal feedback may have replaced the indicator while the
                // older transcript was waiting for this dictation to settle.
                self.settlePendingHeldNotice()
            }
            await self.finalizeTranscription(
                session, active: active, releasedAt: releasedAt, segmentEstimateMs: segmentEstimateMs, postRollMs: postRollMs,
                captureTransport: transport, showsModelPreparation: showsModelPreparation,
                stopTask: stopTask, stallTracker: stallTracker
            )
        }
        trace?.handlerReturned()
    }

    private func finalizeTranscription(
        _ session: Session, active: ActiveCapture, releasedAt pttUp: ContinuousClock.Instant, segmentEstimateMs: Int, postRollMs: Int,
        captureTransport: String, showsModelPreparation: Bool, stopTask: Task<CapturedPCM, Never>,
        stallTracker: MainThreadStallTracker
    ) async {
        session.drainTrace?.mark { $0.finalizeStart = .now }
        let stopSessionID = session.id
        let pttDown = session.pressedAt
        let processing = active.processing
        let recordingModel = processing?.model
        let startedWhileLoading = active.startedWhileLoading
        let destination = active.destination
        let settings = session.settings
        let postProcessor = active.postProcessor
        session.screenVocabularyTask?.cancel()
        defer { session.clearScreenVocabulary() }
        let stageTimingEnabled = settings.stageTimingEnabled
        let pipelineStart = ContinuousClock.now
        var mark = pipelineStart

        var captureDrainedMs = 0
        var modelWaitMs = 0
        var audioPrepMs = 0
        var asrStageMs = 0
        var postProcessMs = 0
        let screenVocabTermsCount = session.screenVocabulary?.terms.count ?? 0
        var screenVocabMatchesCount = 0
        let pasteMetrics = PasteService.PasteMetricsCollector()
        var speculativeMode: InteractionStageMetrics.SpeculativeMode = .off
        var stageRecovery: InteractionStageMetrics.Recovery = .none
        var finalOutcome: InteractionStageMetrics.Outcome?

        func elapsedMs(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Int {
            max(0, Int(start.duration(to: end).millisecondsDouble.rounded()))
        }

        defer {
            let longestStallMs = stallTracker.finish()
            let resolvedOutcome = finalOutcome ?? (Task.isCancelled ? .cancelled : .superseded)
            let resolvedRecovery: InteractionStageMetrics.Recovery
            if pasteMetrics.recovery != .none {
                resolvedRecovery = pasteMetrics.recovery
            } else if stageRecovery != .none {
                resolvedRecovery = stageRecovery
            } else {
                switch resolvedOutcome {
                case .held:
                    resolvedRecovery = .held
                case .heldUnconfirmed:
                    resolvedRecovery = .heldUnconfirmed
                default:
                    resolvedRecovery = .none
                }
            }
            let totalMs = elapsedMs(from: pttUp, to: .now)
            let postRollDiagnostics = session.drainedCapture?.diagnostics.postRoll ?? .empty
            let specReason = session.speculativeASR?.lastDiagnosticReason ?? .off
            let specDetailDb = session.speculativeASR?.lastDetailDb ?? -120
            let timing = session.inferenceSession.timing
            let metrics = InteractionStageMetrics(
                captureDrainedMs: captureDrainedMs,
                modelWaitMs: modelWaitMs,
                audioPrepMs: audioPrepMs,
                asrMs: asrStageMs,
                asrQueueMs: Int(timing.queue.millisecondsDouble),
                asrInferenceMs: Int(timing.inference.millisecondsDouble),
                postProcessMs: postProcessMs,
                axResolveMs: pasteMetrics.axResolveMs,
                pasteSettleMs: pasteMetrics.pasteSettleMs,
                dispatchMs: pasteMetrics.dispatchMs,
                verifiedInsertMs: pasteMetrics.verifiedInsertMs,
                longestMainThreadStallMs: longestStallMs,
                totalMs: totalMs,
                outcome: resolvedOutcome,
                recovery: resolvedRecovery,
                pasteLeg: pasteMetrics.pasteLeg,
                speculative: speculativeMode,
                transport: session.drainedCapture?.timing.transportTag ?? captureTransport,
                postRollExit: postRollDiagnostics.exitReason,
                keyUpSnrDb: postRollDiagnostics.keyUpSnrDb,
                keyUpQuietMs: postRollDiagnostics.keyUpQuietMs,
                tailFloorDb: postRollDiagnostics.tailFloorDb,
                tailMaxDb: postRollDiagnostics.tailMaxDb,
                quietResetCount: postRollDiagnostics.quietResetCount,
                specReason: specReason,
                specDetailDb: specDetailDb,
                screenVocabTerms: screenVocabTermsCount,
                screenVocabMatches: screenVocabMatchesCount
            )
            self.lastInteractionStageMetrics = metrics
            if stageTimingEnabled {
                self.logger.info("Interaction stages captureDrainedMs=\(metrics.captureDrainedMs, privacy: .public) modelWaitMs=\(metrics.modelWaitMs, privacy: .public) audioPrepMs=\(metrics.audioPrepMs, privacy: .public) asrMs=\(metrics.asrMs, privacy: .public) asrQueueMs=\(metrics.asrQueueMs, privacy: .public) asrInferenceMs=\(metrics.asrInferenceMs, privacy: .public) postProcessMs=\(metrics.postProcessMs, privacy: .public) axResolveMs=\(metrics.axResolveMs, privacy: .public) pasteSettleMs=\(metrics.pasteSettleMs, privacy: .public) dispatchMs=\(metrics.dispatchMs, privacy: .public) verifiedInsertMs=\(metrics.verifiedInsertMs, privacy: .public) longestMainThreadStallMs=\(metrics.longestMainThreadStallMs, privacy: .public) totalMs=\(metrics.totalMs, privacy: .public) outcome=\(metrics.outcome.rawValue, privacy: .public) recovery=\(metrics.recovery.rawValue, privacy: .public) pasteLeg=\(metrics.pasteLeg.rawValue, privacy: .public) speculative=\(metrics.speculative.rawValue, privacy: .public) transport=\(metrics.transportTag, privacy: .public) postRollExit=\(metrics.postRollExit.rawValue, privacy: .public) keyUpSnrDb=\(metrics.keyUpSnrDb, privacy: .public) keyUpQuietMs=\(metrics.keyUpQuietMs, privacy: .public) tailFloorDb=\(metrics.tailFloorDb, privacy: .public) tailMaxDb=\(metrics.tailMaxDb, privacy: .public) quietResetCount=\(metrics.quietResetCount, privacy: .public) specReason=\(metrics.specReason.rawValue, privacy: .public) specDetailDb=\(metrics.specDetailDb, privacy: .public) screenVocabTerms=\(screenVocabTermsCount, privacy: .public) screenVocabMatches=\(screenVocabMatchesCount, privacy: .public)")
            }
        }

        func stageMark(_ label: String, at timestamp: ContinuousClock.Instant? = nil) {
            guard stageTimingEnabled else { return }
            let now = timestamp ?? .now
            let deltaMs = Int(mark.duration(to: now).millisecondsDouble)
            let cumulativeMs = Int(pipelineStart.duration(to: now).millisecondsDouble)
            self.logger.info("Latency stage label=\(label, privacy: .public) deltaMs=\(deltaMs, privacy: .public) cumulativeMs=\(cumulativeMs, privacy: .public)")
            mark = now
        }

        session.drainTrace?.mark { $0.watchStart = .now }
        let keyUpToStopStart = ContinuousClock.now
        let prePostPadMs = captureTransport == "bluetooth" ? 1000 : 300
        if !Task.isCancelled {
            session.speculativeASR?.watchPostRoll(
                enabled: settings.speculativeASREnabled,
                isBluetooth: captureTransport == "bluetooth",
                padMs: prePostPadMs,
                snrConstants: settings.snrConstants,
                keyUpStartedAt: keyUpToStopStart,
                postProcessor: postProcessor,
                isCurrent: { [weak self] in self?.lifecycle.session == stopSessionID }
            )
        }
        session.drainTrace?.mark { $0.awaitStart = .now }
        let captured: CapturedPCM
        if let speculativeSession = session.speculativeASR, !Task.isCancelled {
            captured = await speculativeSession.finishCapture(after: stopTask)
        } else {
            captured = await stopTask.value
        }
        // The drain may have switched microphones while finishCapture suspended.
        // Only the surviving session can supply results for the selected PCM.
        let speculativeSession = session.speculativeASR
        speculativeMode = speculativeSession == nil ? .off : .miss
        defer { captured.discard() }
        let afterStop = ContinuousClock.now
        captureDrainedMs = elapsedMs(from: pttUp, to: afterStop)
        if stageTimingEnabled, let trace = session.drainTrace {
            trace.log(to: logger, received: afterStop)
        }
        let captureWasInterrupted = session.interrupted
        let cancelled = Task.isCancelled
        guard captured.count > 0 else {
            finalOutcome = cancelled ? .cancelled : (captureWasInterrupted ? .earlyInterrupted : .emptyCapture)
            Self.finishEmptyStop(
                session: stopSessionID, currentSession: self.lifecycle.session,
                cancelled: cancelled, interrupted: captureWasInterrupted,
                dispatch: { _ = self.dispatchLifecycle($0, context: $1) },
                showInfo: self.overlay.showInfoAndAutoHide,
                showError: self.overlay.showError
            )
            return
        }
        guard !cancelled, self.lifecycle.session == stopSessionID, let capture = session.drainedCapture else {
            finalOutcome = cancelled ? .cancelled : .superseded
            return
        }
        if startedWhileLoading {
            if captureWasInterrupted {
                finalOutcome = .earlyInterrupted
                self.abandonEarlyRecording(message: "Microphone disconnected", action: .openMicrophoneSettings)
                return
            }
            if captured.count >= Session.earlyCaptureLimitSamples {
                finalOutcome = .earlyLimit
                self.abandonEarlyRecording(message: "Recording limit reached")
                return
            }
        }
        let keyDownToUp = pttDown.duration(to: pttUp).secondsDouble
        let upToSamples = keyUpToStopStart.duration(to: afterStop).secondsDouble
        var sessionTimingExtras = ""
        if stageTimingEnabled {
            let st = capture.timing
            if let fb = st.firstBufferAt {
                sessionTimingExtras += " pttDownToFirstBufferMs=\(max(0, Int(pttDown.duration(to: fb).millisecondsDouble)))"
                if let es = st.engineStartAt {
                    sessionTimingExtras += " engineStartToFirstBufferMs=\(max(0, Int(es.duration(to: fb).millisecondsDouble)))"
                }
            }
            sessionTimingExtras += " transport=\(st.transportTag)"
            // Task 3: tag post-roll mode + room SNR with the latency summary
            // (ring read-back SNR estimated at key-up; still 0 if fixed path).
            let snr = capture.postRollSNR
            sessionTimingExtras += String(format: " roomSNR=%.1f", snr)
            // Derive mode from the last config's policy + SNR trust gate for
            // human-readable logs; exact effectiveMax is in the PostRoll log.
            let trustDb = settings.snrConstants.trustSnrDb
            let mode: String
            if !settings.snrAware {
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
            stats: capture.stats, holdMs: capture.expectedMs,
            allowInterruptedCapture: captureWasInterrupted)
        guard captureAssessment.healthy else {
            finalOutcome = .capturePathology
            // User-visible no-paste outcome: one info line with the reason.
            self.logger.info("Capture pathological reason=\(captureAssessment.reason?.logName ?? "unknown", privacy: .public) capturedMs=\(captureAssessment.capturedMs, privacy: .public) holdMs=\(captureAssessment.holdMs, privacy: .public) nonZeroPct=\(Int(captureAssessment.nonZeroRatio * 100), privacy: .public)")
            if self.dispatchLifecycle(.captureEnded(session: stopSessionID, result: .noSpeech), context: "capture-pathology") {
                self.overlay.showError("Microphone delivered no usable audio", action: .openMicrophoneSettings, autoHideAfter: 5.0)
            }
            return
        }

        if startedWhileLoading, let recordingModel {
            let modelWaitStart = ContinuousClock.now
            let ready = await self.awaitEarlyModel(
                recordingModel, session: session, pcm: captured, showsModelPreparation: showsModelPreparation
            )
            modelWaitMs = elapsedMs(from: modelWaitStart, to: .now)
            guard ready else {
                if finalOutcome == nil {
                    finalOutcome = Task.isCancelled ? .cancelled : .superseded
                }
                return
            }
            stageMark("model-ready")
        }
        var samples = captured.take()
        defer { samples.secureZero() }

        // Trim with hysteresis/hangover/padding + conservative fallback
        // K-51: fused endpointing + peak normalization (one pass).
        // Bluetooth SCO ramps: the first ~0.5-1s arrives attenuated
        // while the codec/AGC settles, so speech there sits below the
        // start threshold and the 300ms pad can't reach it back. Give
        // Bluetooth a 1000ms pad (both edges; the trailing cost is ~30ms
        // of ASR) so immediate speech survives the ramp.
        let padMs = capture.timing.transportTag == "bluetooth" ? 1000 : 300
        let floorMarginDb = settings.snrConstants.floorMarginDb

        do {
            let transcriptInput: TranscriptInput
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

            // 1C-2B: If sentence-pause chunking sealed earlier chunks mid-hold, await them,
            // reuse/re-decode any `?` seams (with background pre-decode reuse when available),
            // and fall back cleanly to whole-clip ASR on any failed chunk or seam.
            var chunkedOutcome: (input: TranscriptInput, asrInputMs: Int, asrMs: Int, ranTailASR: Bool)?
            let sealedWaitStart = ContinuousClock.now
            let hadCommittedChunks = (speculativeSession?.committedSampleOffset ?? 0) > 0
            let sealedChunkResults = await speculativeSession?.sealedChunkResults()
            if hadCommittedChunks, sealedChunkResults == nil {
                stageRecovery = .chunkFallback
            }
            if let speculativeSession, let sealedChunkResults {
                guard !Task.isCancelled, self.lifecycle.session == stopSessionID else { return }
                let committedOffset = speculativeSession.committedSampleOffset
                let tailReuse = speculativeSession.windowReuseContext(for: padMs, startSampleOffset: committedOffset)
                let pendingTailResult = await speculativeSession.tailResult(
                    finalSamples: samples, padMs: padMs, floorMarginDb: floorMarginDb
                )
                let sealedAndTailDoneAt = ContinuousClock.now
                asrStageMs += elapsedMs(from: sealedWaitStart, to: sealedAndTailDoneAt)
                guard !Task.isCancelled, self.lifecycle.session == stopSessionID else { return }

                let audioPrep = self.audioPreparation
                let asrService = self.asr
                let asrOptions = processing?.asrOptions ?? .default
                let seamOutcome = await ChunkedSeamReDecoder.finalize(
                    samples: samples,
                    padMs: padMs,
                    committedSampleOffset: committedOffset,
                    sealedChunks: sealedChunkResults,
                    pendingTailResult: pendingTailResult,
                    windowReuseContext: tailReuse,
                    protectedLeadingWords: postProcessor.effectiveProtectedLeadingWords(screenVocabulary: session.screenVocabulary),
                    predecodedInteriorSeam: { range in
                        await speculativeSession.predecodedSeamResult(for: range, padMs: padMs)
                    },
                    predecodedTailSeam: { range in
                        await speculativeSession.extendedTailResult(
                            for: range,
                            finalSamples: samples,
                            padMs: padMs,
                            floorMarginDb: floorMarginDb
                        )
                    },
                    discardPendingTail: { speculativeSession.discardPendingTail() },
                    isCurrent: { self.lifecycle.session == stopSessionID },
                    enterTranscribing: { enterTranscribingIfNeeded(&enteredTranscribing) },
                    prepare: { slice, slicePadMs in
                        await audioPrep.prepare(samples: consume slice, padMs: slicePadMs)
                    },
                    transcribe: { norm, reuse in
                        let request = InferenceRequest(.chunk, session: session.inferenceSession)
                        if let recordingModel {
                            return try await asrService.transcribe(
                                samples: consume norm,
                                recordingModel: recordingModel,
                                reuse: reuse,
                                options: asrOptions, request: request
                            )
                        } else {
                            return try await asrService.transcribe(
                                samples: consume norm,
                                reuse: reuse, request: request
                            )
                        }
                    },
                    onAudioPrepMs: { audioPrepMs += $0 },
                    onAsrStageMs: { asrStageMs += $0 }
                )

                switch seamOutcome {
                case .assembled(let input, let totalInputMs, let totalAsrMs, let ranTailASR, let interiorSeamCount, let tailSeamAbsorbed):
                    speculativeMode = .chunked
                    if interiorSeamCount > 0 || tailSeamAbsorbed {
                        self.logger.info(
                            "Chunked seam re-decode chunks=\(sealedChunkResults.count, privacy: .public) interiorSeamCount=\(interiorSeamCount, privacy: .public) tailSeamAbsorbed=\(tailSeamAbsorbed ? "true" : "false", privacy: .public)"
                        )
                    }
                    stageMark("trim")
                    chunkedOutcome = (
                        input: input,
                        asrInputMs: totalInputMs,
                        asrMs: totalAsrMs,
                        ranTailASR: ranTailASR
                    )
                case .fallbackToFullClip:
                    speculativeSession.cancel()
                    stageRecovery = .chunkFallback
                    chunkedOutcome = nil
                case .cancelled:
                    return
                }
            }

            if let chunked = chunkedOutcome {
                usedSpeculative = true
                asrInputMs = chunked.asrInputMs
                asrMs = chunked.asrMs
                transcriptInput = chunked.input
                if transcriptInput.text.isEmpty && !chunked.ranTailASR {
                    finalOutcome = .noSpeech
                    self.logger.info("No speech detected across chunked capture")
                    if self.dispatchLifecycle(.captureEnded(session: stopSessionID, result: .noSpeech), context: "chunk-no-speech") {
                        self.overlay.showInfoAndAutoHide("No speech detected")
                    }
                    return
                }
                guard enterTranscribingIfNeeded(&enteredTranscribing) else { return }
            } else {
                let tailCheckStart = ContinuousClock.now
                let singleSpeculativeResult = await speculativeSession?.tailResult(
                    finalSamples: samples, padMs: padMs, floorMarginDb: floorMarginDb
                )
                let tailCheckEnd = ContinuousClock.now
                guard !Task.isCancelled, self.lifecycle.session == stopSessionID else { return }

                switch singleSpeculativeResult {
                case .transcribed(let outcome):
                    usedSpeculative = true
                    speculativeMode = .hit
                    asrStageMs = elapsedMs(from: tailCheckStart, to: tailCheckEnd)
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
                    transcriptInput = TranscriptInput(text: outcome.text, timings: outcome.timings)
                    asrMs = outcome.asrDurationMs
                    precomputedPostProcess = outcome.postProcessed

                case .noSpeech(let originalSampleCount, let trimmedSampleCount, let quality):
                    speculativeMode = .hit
                    audioPrepMs = elapsedMs(from: tailCheckStart, to: tailCheckEnd)
                    finalOutcome = .noSpeech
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
                    speculativeMode = speculativeSession == nil ? .off : .miss
                    var preparationInput: [Float] = []
                    swap(&preparationInput, &samples)
                    let fullReuse = speculativeSession?.windowReuseContext(for: padMs, startSampleOffset: 0)
                    let prepStart = ContinuousClock.now
                    guard var prepared = await self.audioPreparation.prepare(
                        samples: consume preparationInput,
                        padMs: padMs
                    ) else {
                        audioPrepMs = elapsedMs(from: prepStart, to: .now)
                        return
                    }
                    audioPrepMs = elapsedMs(from: prepStart, to: .now)
                    defer { prepared.samples.secureZero() }
                    guard !Task.isCancelled, self.lifecycle.session == stopSessionID else { return }

                    stageMark("trim", at: prepared.trimCompletedAt)
                    let trimmedMs = Int(Double(prepared.trimmedSampleCount) / 16_000.0 * 1000)
                    if KalamDiagnosticFlags.verboseAudio {
                        let originalMs = Int(Double(prepared.originalSampleCount) / 16_000.0 * 1000)
                        let keepPct = Int(Double(prepared.trimmedSampleCount) / Double(max(1, prepared.originalSampleCount)) * 100)
                        self.logger.debug("Trim summary originalMs=\(originalMs, privacy: .public) trimmedMs=\(trimmedMs, privacy: .public) keepPct=\(keepPct, privacy: .public) holdMs=\(segmentEstimateMs, privacy: .public) padMs=\(padMs, privacy: .public)")
                    }
                    guard let guardDiag = prepared.quality else {
                        finalOutcome = .noSpeech
                        self.logger.info("No speech detected after trimming")
                        if self.dispatchLifecycle(.captureEnded(session: stopSessionID, result: .noSpeech), context: "trim-empty") {
                            self.overlay.showInfoAndAutoHide("No speech detected")
                        }
                        return
                    }

                    guard guardDiag.verdict else {
                        finalOutcome = .noSpeech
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
                    let asrStart = ContinuousClock.now
                    var normalized: [Float] = []
                    swap(&normalized, &prepared.samples)
                    asrInputMs = Int(Double(normalized.count) / 16_000.0 * 1000)
                    let transcript: ASRTranscript
                    let request = InferenceRequest(.final, session: session.inferenceSession)
                    if let recordingModel {
                        transcript = try await self.asr.transcribe(
                            samples: consume normalized,
                            recordingModel: recordingModel,
                            reuse: fullReuse,
                            options: processing?.asrOptions ?? .default, request: request
                        )
                    } else {
                        transcript = try await self.asr.transcribe(
                            samples: consume normalized,
                            reuse: fullReuse, request: request
                        )
                    }
                    transcriptInput = TranscriptInput(text: transcript.text, timings: transcript.timings)
                    guard !Task.isCancelled else { return }
                    let asrEnd = ContinuousClock.now
                    asrMs = Int(asrStart.duration(to: asrEnd).millisecondsDouble)
                    asrStageMs = elapsedMs(from: asrStart, to: asrEnd)
                }
            }
            let recoverableText = postProcessor.languageAllowlist.filter(transcriptInput.text)
            let trimmedText = recoverableText.trimmingCharacters(in: .whitespacesAndNewlines)
            // Empty/whitespace-only ASR output is NOT committed: committing it
            // would enter `inserting` with no paste leg to rest it, leaving the
            // machine stuck in inserting and causing the next start to preserve
            // a phantom ("Earlier transcript ready" for nothing). Route to
            // done(empty) instead so the next session starts from rest.
            guard !trimmedText.isEmpty else {
                finalOutcome = .asrEmpty
                // User-visible no-paste outcome: one info line with the reason.
                self.logger.info("Empty transcription result; skipping paste")
                self.finishTranscription(.asrEmpty, session: stopSessionID)
                return
            }
            guard lifecycle == .transcribing(session: stopSessionID) || pendingPreservation === session else { return }
            stageMark("asr")

            let postProcessStart = ContinuousClock.now
            let prefetchedClipboard: PasteService.PrefetchedClipboardSnapshot?
            let post: TranscriptPostProcessor.Output
            let activeScreenVocabulary = session.takeScreenVocabularyForFinalization()
            let effectiveProtectedLeadingWords = postProcessor.effectiveProtectedLeadingWords(
                screenVocabulary: activeScreenVocabulary
            )
            if let precomputedPostProcess,
               precomputedPostProcess.screenVocabularyGeneration == activeScreenVocabulary?.generation {
                post = precomputedPostProcess
                prefetchedClipboard = self.paster.prefetchClipboardSnapshotIfLikelyCmdV(
                    textUTF16Count: trimmedText.utf16.count,
                    targetElement: session.targetElement,
                    destinationPID: destination?.pid
                )
            } else {
                async let postResult = postProcessor.processOffMain(
                    transcriptInput,
                    screenVocabulary: activeScreenVocabulary
                )
                prefetchedClipboard = self.paster.prefetchClipboardSnapshotIfLikelyCmdV(
                    textUTF16Count: trimmedText.utf16.count,
                    targetElement: session.targetElement,
                    destinationPID: destination?.pid
                )
                post = await postResult
            }
            postProcessMs = elapsedMs(from: postProcessStart, to: .now)
            screenVocabMatchesCount = post.screenVocabMatches
            guard !Task.isCancelled else { return }
            stageMark("cleanup+itn+dictionary")
            if post.gateRawFallback && stageRecovery == .none {
                stageRecovery = .rawFallback
            }
            // Empty cleanup output completes transcription before insertion starts.
            if post.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finalOutcome = .postProcessEmpty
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
                self.logger.debug("Transcription completed outputLength=\(post.text.count, privacy: .public) asrMs=\(asrMs, privacy: .public) asrInputMs=\(asrInputMs, privacy: .public) speculative=\(usedSpeculative, privacy: .public) cleanupEdits=\(post.stats.totalEdits, privacy: .public) cleanupMs=\(Int(post.stats.durationMs), privacy: .public) itnSpansMasked=\(post.itnSpansMasked, privacy: .public) itnEnabled=\(post.itnEnabled, privacy: .public) itnAvailable=\(post.itnAvailable, privacy: .public) itnChanged=\(post.itnChanged, privacy: .public) itnMs=\(post.itnMs, privacy: .public) replacements=\(post.replacements, privacy: .public) screenVocabTermsCount=\(screenVocabTermsCount, privacy: .public) screenVocabMatchesCount=\(screenVocabMatchesCount, privacy: .public) segmentEstimateMs=\(segmentEstimateMs, privacy: .public) gateFallback=\(post.gateRawFallback, privacy: .public)")
            }

            let preserving = pendingPreservation === session
            let transcript = ProcessedTranscript(text: post.text, destination: destination,
                                                 protectedLeadingWords: postProcessor.protectedLeadingWords)
            guard acceptTranscribedText(transcript, for: session) else {
                if preserving { finalOutcome = .held }
                return
            }
            let targetElement = session.targetElement
            let routeStart = pasteMetrics.mark()
            let frontmostPID: pid_t?
            #if DEBUG
            frontmostPID = self.frontmostPIDOverrideForTesting?() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
            #else
            frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            #endif
            let route = PasteService.PasteRouting.target(
                capturedPID: destination?.pid,
                capturedElement: targetElement,
                frontmostPID: frontmostPID
            )
            pasteMetrics.addAxResolve(since: routeStart)
            let configuredPasteDelayMs = settings.pasteDelayMs(segmentEstimateMs: segmentEstimateMs)
            let elapsedSinceKeyUpMs = max(0, Int(pttUp.duration(to: .now).millisecondsDouble))
            let delayMs = PasteService.frontmostSettleDelayMs(
                target: route,
                configuredDelayMs: configuredPasteDelayMs,
                elapsedSinceKeyUpMs: elapsedSinceKeyUpMs,
                activeModifierFlags: self.paster.currentActiveModifierFlags
            )

            try Task.checkCancellation()
            guard self.lifecycle.session == stopSessionID else { return }
            stageMark("paste-wait")

            let deliveryOutcome = await self.deliverCommittedTranscript(
                transcript.text,
                session: stopSessionID,
                route: route,
                destination: destination,
                targetElement: targetElement,
                delayMs: delayMs,
                elapsedSinceKeyUpMs: elapsedSinceKeyUpMs,
                pidPostingEnabled: settings.pidPostingEnabled,
                prefetchedClipboard: prefetchedClipboard,
                protectedLeadingWords: effectiveProtectedLeadingWords,
                heldProtectedLeadingWords: transcript.protectedLeadingWords,
                metrics: pasteMetrics
            )
            finalOutcome = deliveryOutcome
            if deliveryOutcome == .pasted {
                stageMark("paste-dispatch")
            }
        } catch is CancellationError {
            finalOutcome = .cancelled
            return
        } catch {
            finalOutcome = .asrFailed
            self.logger.warning("Transcription failed errorSummary=\(privacySafeErrorSummary(error), privacy: .public)")
            self.finishTranscription(.asrFailed, session: stopSessionID)
        }
    }

    @discardableResult
    private func deliverCommittedTranscript(
        _ text: String,
        session stopSessionID: SessionID,
        route: PasteService.PasteTarget,
        destination: PasteService.Destination?,
        targetElement: AXUIElement?,
        delayMs: Int,
        elapsedSinceKeyUpMs: Int,
        pidPostingEnabled: Bool,
        prefetchedClipboard: PasteService.PrefetchedClipboardSnapshot?,
        protectedLeadingWords: Set<String> = [],
        heldProtectedLeadingWords: Set<String>? = nil,
        metrics: PasteService.PasteMetricsCollector? = nil
    ) async -> InteractionStageMetrics.Outcome {
        let epoch = vault.securityEpoch
        // A late callback may run outside the task cancelled at a security boundary.
        guard lifecycle == .inserting(session: stopSessionID), !Task.isCancelled else { return .cancelled }
        do {
            guard let destination, destination.isAlive() else {
                throw PasteServiceError.destinationUnavailable
            }
            switch route {
            case .frontmost:
                try await paster.paste(
                    text,
                    preferPid: destination.pid,
                    pidPostingEnabled: pidPostingEnabled,
                    targetIsAlive: destination.isAlive,
                    expectedElement: targetElement,
                    skipDescendantSearch: targetElement == nil,
                    prefetchedClipboard: prefetchedClipboard,
                    keyEventSettleDelayMs: delayMs,
                    keyEventSettleElapsedMs: elapsedSinceKeyUpMs,
                    protectedLeadingWords: protectedLeadingWords,
                    metrics: metrics
                )
            case .capturedElement(let element):
                do {
                    try await paster.paste(
                        into: element,
                        text: text,
                        destination: destination,
                        protectedLeadingWords: protectedLeadingWords,
                        metrics: metrics
                    )
                } catch PasteServiceError.uncertainContent {
                    try await paster.pasteAfterActivation(
                        text, destination: destination, expectedElement: element,
                        bringToFront: bringDestinationToFront, protectedLeadingWords: protectedLeadingWords,
                        uncertainContent: true, metrics: metrics
                    )
                } catch PasteServiceError.pasteExecutionFailed {
                    try await paster.pasteAfterActivation(
                        text,
                        destination: destination,
                        expectedElement: element,
                        bringToFront: bringDestinationToFront,
                        protectedLeadingWords: protectedLeadingWords,
                        metrics: metrics
                    )
                }
            case .capturedApp:
                try await paster.pasteAfterActivation(
                    text,
                    destination: destination,
                    bringToFront: bringDestinationToFront,
                    protectedLeadingWords: protectedLeadingWords,
                    metrics: metrics
                )
            }
            if vault.heldTranscript?.session == stopSessionID {
                clearHeldTranscript(reason: .delivered, clearPendingPreservation: false)
                // Delivery may have completed before Escape was observed.
                if lifecycle == .done(session: stopSessionID, outcome: .held) {
                    overlay.hide()
                }
            }
            guard lifecycle == .inserting(session: stopSessionID), !Task.isCancelled else { return .cancelled }
            overlay.hide()
            dispatchLifecycle(.insertSucceeded(session: stopSessionID, outcome: .pasted), context: "paste-ok")
            scheduleAudioPreparation(after: stopSessionID)
            return .pasted
        } catch is CancellationError {
            return .cancelled
        } catch {
            let holdReason = PasteService.HeldTranscript.HoldReason(error: error)
            let unconfirmed = holdReason == .deliveryUnconfirmed
            let held = PasteService.HeldTranscript(
                session: stopSessionID,
                text: text,
                destination: destination,
                holdReason: holdReason,
                protectedLeadingWords: heldProtectedLeadingWords ?? protectedLeadingWords
            )
            if lifecycle == .inserting(session: stopSessionID), !Task.isCancelled {
                guard setHeldTranscript(held, epoch: epoch) else { return .cancelled }
                dispatchLifecycle(.insertSucceeded(session: stopSessionID, outcome: .held), context: "paste-held")
                showHeldTranscript(held)
            } else if unconfirmed, vault.heldTranscript?.session == stopSessionID {
                // A write may already have happened. Keep the held
                // transcript and warn before the user explicitly retries.
                guard setHeldTranscript(held, epoch: epoch) else { return .cancelled }
                if lifecycle.phase == nil { showHeldTranscript(held) }
            }
            let reason = holdReason?.logName ?? "pasteFailed"
            logger.info("Transcript delivery held reason=\(reason, privacy: .public)")
            return unconfirmed ? .heldUnconfirmed : .held
        }
    }

    /// Give the next press priority, including presses queued while paste was completing.
    private func scheduleAudioPreparation(after session: SessionID) {
        guard !Task.isCancelled, captureIsIdle,
              case .done(session, _) = lifecycle else { return }
        let generation = coordinator.audio.captureGeneration
        coordinator.deliveryPreparation = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.captureIsIdle,
                  !self.coordinator.inputRefreshPending, !self.isPreparingRuntime,
                  case .done(session, _) = self.lifecycle else { return }
            #if DEBUG
            self.onDeliveryPreparationForTesting?()
            #endif
            await self.coordinator.audio.prepareAfterDelivery(expectedGeneration: generation)
            self.refreshDeferredInputWhenIdle()
        }
    }

    /// Returns true when this result may continue through automatic delivery.
    /// A superseded recognizer can still supply text for an explicit held paste.
    private func acceptTranscribedText(_ transcript: ProcessedTranscript, for session: Session) -> Bool {
        guard !Task.isCancelled else { return false }
        if lifecycle == .transcribing(session: session.id) {
            session.committedTranscript = transcript
            return dispatchLifecycle(.asrFinished(session: session.id, result: .text), context: "asr-done")
        }
        if pendingPreservation === session {
            pendingPreservation = nil
            holdTranscript(transcript, from: session, notice: .deferredUntilSettled)
            settlePendingHeldNotice()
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
            outcome, session: session, currentSession: lifecycle.session,
            cancelled: Task.isCancelled, clearPendingPreservation: {
                if self.pendingPreservation?.id == session { self.pendingPreservation = nil }
            },
            dispatch: { self.dispatchLifecycle($0, context: $1) }, showInfo: overlay.showInfoAndAutoHide, showError: overlay.showError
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
        clearPendingPreservation()

        guard !cancelled, session == currentSession else { return }
        switch outcome {
        case .asrEmpty:
            guard dispatch(.asrFinished(session: session, result: .empty), "asr-empty") else { return }
            showInfo("No speech detected")
        case .asrFailed:
            guard dispatch(.asrFinished(session: session, result: .failed), "asr-fail") else { return }
            showError("Transcription failed", nil, 4.0)
        case .postProcessEmpty:
            guard dispatch(.asrFinished(session: session, result: .empty), "post-empty") else { return }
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

    private func stopRecordingDucking(_ session: Session?) {
        session?.duckingTask?.cancel()
        session?.duckingTask = nil
        SystemAudioDucker.shared.stopDucking()
    }

    private func discardRecordingAudio(_ session: Session) {
        session.backup?.discard()
        session.backup = nil
        cancelSpeculativeASR(session)
        if let generation = session.capture?.generation ?? session.discardedGeneration {
            var samples = coordinator.audio.finishStop(expectedGeneration: generation)
            samples.secureZero()
        }
        audioMonitor?.trackRecordingDevice(nil)
        refreshDeferredInputWhenIdle()
    }

    // MARK: - K-52 lifecycle plumbing

    private func syncAppNapActivity() {
        let active = isPreparingRuntime || coordinator.pendingStart != nil || lifecycle.isActive
        let keepAlwaysAwake = defaults.bool(forKey: AppNapActivityGuard.keepAlwaysAwakeDefaultsKey)
        appNapGuard.sync(active: active, keepAlwaysAwake: keepAlwaysAwake)
    }

    /// Single mutation point for the dictation lifecycle: applies the pure
    /// machine, then realizes its ordered effects against app state. Illegal
    /// and stale events change nothing (machine contract).
    @discardableResult
    private func dispatchLifecycle(_ event: DictationEvent, context: String, starting: Session? = nil) -> Bool {
        let previous = activeSession
        let diagnostics = (starting ?? previous)?.settings.stageTimingEnabled == true
        let before = lifecycle
        guard let transition = DictationStateMachine.transition(lifecycle, event) else {
            if diagnostics {
                logger.debug("Lifecycle drop ctx=\(context, privacy: .public) state=\(before, privacy: .public) event=\(event, privacy: .public)")
            }
            return false
        }
        lifecycle = transition.next
        if let starting {
            previous?.focusCaptureTask?.cancel()
            previous?.clearScreenVocabulary()
            previous?.overlayWatchdogTask?.cancel()
            activeSession = starting
        }
        syncAppNapActivity()
        updateOverlayWatchdog(for: activeSession)

        for effect in transition.effects {
            switch effect {
            case .preserveTranscript(let id, let notice):
                guard let previous, previous.id == id else { continue }
                if let transcript = previous.committedTranscript {
                    previous.committedTranscript = nil
                    holdTranscript(transcript, from: previous, notice: notice)
                } else {
                    pendingPreservation?.transcriptionTask?.cancel()
                    previous.inferenceSession.preserve()
                    pendingPreservation = previous
                }
            case .cancelWork(let ids):
                if let previous, ids.contains(previous.id) {
                    previous.focusCaptureTask?.cancel()
                    previous.clearScreenVocabulary()
                    previous.presentationTask?.cancel()
                    previous.transcriptionTask?.cancel()
                }
            case .discardAudio(let id):
                if let previous, previous.id == id { clearEarlyRecording(previous) }
            }
        }

        if !lifecycle.isActive {
            previous?.clearScreenVocabulary()
            activeSession = nil
        }

        if diagnostics {
            logger.info("Lifecycle ctx=\(context, privacy: .public) \(before, privacy: .public) -> \(self.lifecycle, privacy: .public) effects=\(transition.effects.count, privacy: .public)")
        }
        return true
    }

    private func holdTranscript(_ transcript: ProcessedTranscript, from session: Session, notice: HoldNoticePolicy) {
        guard !transcript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard setHeldTranscript(
            PasteService.HeldTranscript(
                session: session.id,
                text: transcript.text,
                destination: transcript.destination,
                protectedLeadingWords: transcript.protectedLeadingWords
            ), epoch: session.securityEpoch
        ) else { return }
        if notice != .never { vault.pendingHeldNotice = true }
    }

    private func setHeldTranscript(_ held: PasteService.HeldTranscript, epoch: UInt64) -> Bool {
        guard vault.park(held, afterSecurityEpoch: epoch) else { return false }
        ui?.heldTranscriptStateChanged()
        return true
    }

    private func clearHeldTranscript(
        reason: SessionRecoveryPolicy.HeldTranscriptLifetime.ClearReason,
        clearPendingPreservation: Bool,
        cancelDeliveryTask: Bool = true
    ) {
        let hadHeld = vault.heldTranscript != nil
        let hadPendingPreservation = clearPendingPreservation && pendingPreservation != nil
        let hadDelivery = cancelDeliveryTask && vault.heldDeliveryTask != nil

        vault.clear(cancelDeliveryTask: cancelDeliveryTask)
        if clearPendingPreservation {
            pendingPreservation?.transcriptionTask?.cancel()
            pendingPreservation = nil
        }
        overlay.hideIfShowingHeldTranscript()
        if hadHeld {
            logger.info("Held transcript cleared reason=\(reason.rawValue, privacy: .public)")
        }
        if hadHeld || hadPendingPreservation || hadDelivery {
            ui?.heldTranscriptStateChanged()
        }
    }

    private func discardAtSecurityBoundary(_ reason: SessionRecoveryPolicy.HeldTranscriptLifetime.ClearReason) {
        cancelPendingStartIfActive(reason: reason.rawValue)
        let recording = isRecording
        pttState.abandonActiveSession()
        coordinator.drainingSession?.drainTask?.cancel()
        if let session = activeSession {
            session.committedTranscript = nil
            cancelSpeculativeASR(session)
            cancelMicStallWatchdog(session)
            stopRecordingDucking(session)
            dispatchLifecycle(.securityBoundary, context: "security-boundary")
            if recording { discardRecordingAudio(session) }
            overlay.hide()
        }
        pendingPreservation?.committedTranscript = nil
        pendingPreservation?.clearScreenVocabulary()
        clearHeldTranscript(reason: reason, clearPendingPreservation: true)
    }

    private func settlePendingHeldNotice() {
        guard vault.pendingHeldNotice, lifecycle.phase == nil else { return }
        vault.pendingHeldNotice = false
        if let heldTranscript = vault.heldTranscript { showHeldTranscript(heldTranscript) }
    }

    private func showHeldTranscript(_ held: PasteService.HeldTranscript) {
        let name = held.destination?.name ?? "the original app"
        let message: String
        if held.destination?.isAlive() != true {
            message = "Transcript held. The original app is unavailable."
        } else {
            switch held.holdReason {
            case .deliveryUnconfirmed:
                message = "Check \(name) for the transcript before retrying."
            case .clipboardIncomplete:
                message = "Clipboard item couldn't be saved. Paste into \(name)?"
            case .modifiersHeld:
                message = "Release the modifier keys, then retry pasting into \(name)."
            case .clipboardTooLarge:
                message = "Clipboard is too large to save. Paste into \(name)?"
            case nil:
                message = "Transcript ready. Paste into \(name)?"
            }
        }
        overlay.showHeldTranscript(message: message)
    }

    private func bringDestinationToFront(_ destination: PasteService.Destination) async -> Bool {
        await activationWaiter.bringToFront(destination)
    }

    func pasteHeldTranscript() {
        guard let held = vault.heldTranscript, let deliveryID = vault.beginDelivery() else { return }
        vault.heldDeliveryTask = Task { @MainActor [weak self] in
            guard let self, self.vault.heldDeliveryID == deliveryID else { return }
            defer { self.vault.finishDelivery(deliveryID) }
            do {
                try await held.deliver(using: self.paster, bringToFront: self.bringDestinationToFront) {
                    self.vault.heldDeliveryID == deliveryID
                }
                if self.vault.heldDeliveryID == deliveryID {
                    self.clearHeldTranscript(reason: .delivered, clearPendingPreservation: false, cancelDeliveryTask: false)
                    if self.lifecycle.phase == nil { self.overlay.hide() }
                    self.scheduleAudioPreparation(after: held.session)
                }
            } catch {
                guard self.vault.heldDeliveryID == deliveryID else { return }
                self.vault.retryFailed(error, attempt: deliveryID)
                if let current = self.vault.heldTranscript, self.lifecycle.phase == nil {
                    self.showHeldTranscript(current)
                }
            }
        }
    }

    private func adoptBackup(_ source: AudioRecorder, alternate: MicrophoneDeviceDescriptor, session: Session) {
        source.inheritStalledPrimary(from: coordinator.audio)
        coordinator.audio = source
        session.primaryUID = alternate.uid
        session.startedOnBackup = true
        session.pinnedInput = alternate.deviceID
    }

    private func captureOnset(_ session: Session) -> ContinuousClock.Instant {
        let timing = coordinator.audio.lastSessionTiming
        return timing.firstBufferAt ?? timing.engineStartAt ?? session.pressedAt
    }

    private func canUseBackup(_ session: Session) -> Bool {
        session.backup?.canCoverMissingPrimary(since: captureOnset(session)) == true
    }

    private func whenPrimaryReady(_ session: Session, ready: @escaping @MainActor () -> Void) {
        // Present immediately if the first audio buffer already arrived; otherwise
        // arm a user-initiated wakeup before CoreAudio listener/AX/speculative work.
        if coordinator.audio.lastSessionTiming.firstBufferAt != nil {
            ready()
        } else {
            session.presentationTask = Task(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                defer { session.presentationTask = nil }
                var lastCallbacks = self.coordinator.audio.publishedCallbackCount()
                let grace = ContinuousClock.now + .milliseconds(BackupMicrophone.stallMs)
                while self.coordinator.audio.lastSessionTiming.firstBufferAt == nil {
                    if .now >= grace, self.canUseBackup(session) { break }
                    await self.coordinator.audio.waitForNextBufferOrTimeout(
                        afterCallbackCount: lastCallbacks,
                        timeoutNanoseconds: session.backup == nil ? 500_000_000 : 50_000_000
                    )
                    lastCallbacks = self.coordinator.audio.publishedCallbackCount()
                    guard self.activeSession === session, !Task.isCancelled,
                          case .recording = self.lifecycle.phase else { return }
                }
                guard self.activeSession === session, !Task.isCancelled,
                      case .recording = self.lifecycle.phase else { return }
                ready()
            }
        }
    }

    private func presentRecordingReady(
        for session: Session,
        isHoldMode: Bool,
        isBluetoothStart: Bool,
        settings: SessionSettings
    ) {
        overlay.showRecording(isHoldMode: isHoldMode)
        if let element = session.targetElement {
            overlay.refinePlacementIfMoved(focusHint: element)
        }
        session.startProbe?.mark(.indicatorShown)
        if settings.startTimingEnabled,
           let line = session.startProbe?.summaryLine() {
            let timing = self.coordinator.audio.lastSessionTiming
            if let vpFallback = timing.voiceProcessingFallbackReason {
                logger.info("Recording start latency \(line, privacy: .public) transport=\(timing.transportTag, privacy: .public) vp=\(timing.voiceProcessingMode.rawValue, privacy: .public) vpFallback=\(vpFallback.rawValue, privacy: .public)")
            } else {
                logger.info("Recording start latency \(line, privacy: .public) transport=\(timing.transportTag, privacy: .public) vp=\(timing.voiceProcessingMode.rawValue, privacy: .public)")
            }
        }
        session.startProbe = nil
        if !isBluetoothStart {
            if recordingChimePlayer != nil {
                overlay.holdWaveformCeilingAdaptation(for: .milliseconds(250))
            }
            playStartChime()
            if settings.duckEnabled { scheduleDucking(for: session) }
        }
    }

    #if DEBUG
    var drainTraceForTesting: CaptureDrainTrace? { coordinator.drainingSession?.drainTrace }
    var drainTaskForTesting: Task<CapturedPCM, Never>? { coordinator.drainingSession?.drainTask }
    var captureStatsForTesting: CaptureStats { coordinator.audio.lastCaptureStats }
    var chimeProbe: (() -> Void)?
    func presentReadyForTesting(bluetooth: Bool) {
        guard let session = activeSession else { return }
        presentRecordingReady(for: session, isHoldMode: true, isBluetoothStart: bluetooth, settings: session.settings)
    }
    #endif

    private func playStartChime() {
        #if DEBUG
        if let chimeProbe { chimeProbe(); return }
        #endif
        guard let player = recordingChimePlayer else { return }
        player.currentTime = 0
        if !player.play() { logger.warning("Recording cue playback unavailable") }
    }

    private func scheduleDucking(for session: Session) {
        session.duckingTask = Task { [weak self, weak session] in
            await Self.waitForCue {
                guard let player = self?.recordingChimePlayer else { return (false, 0) }
                return (player.isPlaying, player.currentTime)
            }
            guard !Task.isCancelled, let self, let session,
                  self.activeSession === session, self.isRecording else { return }
            SystemAudioDucker.shared.startDucking()
        }
    }

    // Check actual player progress after the minimum grace period so Pop.aiff's
    // silent tail doesn't stall speaker ducking, and a stalled output device
    // cannot prevent muting for the rest of a recording.
    static func waitForCue(
        audibleDuration: TimeInterval = recordingCueAudibleDuration,
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        progress: () -> (isPlaying: Bool, currentTime: TimeInterval)
    ) async {
        do {
            try await sleep(.milliseconds(120))
            for _ in 0..<24 {
                let state = progress()
                guard state.isPlaying, state.currentTime < audibleDuration else { break }
                try await sleep(.milliseconds(20))
            }
        } catch { return }
    }

    /// K-52 discard: clear the held-transcript slot WITHOUT delivering it. The
    /// user chose not to paste the preserved (earlier) transcript. Leaves no
    /// trace, consistent with the zero-retention posture for discarded text.
    func discardHeldTranscript() {
        clearHeldTranscript(reason: .manualDiscard, clearPendingPreservation: true)
    }

    private func prepareRecordingChime() {
        guard let player = try? AVAudioPlayer(contentsOf: Self.recordingCueURL) else {
            logger.warning("Recording cue unavailable")
            return
        }
        player.volume = recordingChimeVolume
        player.prepareToPlay()
        recordingChimePlayer = player
    }
}

#if DEBUG
extension DictationRuntime {
    /// Sets up the real lifecycle without starting the microphone or loading a model.
    func beginDictationForTesting(phase: DictationPhase) -> SessionID {
        beginTestSession(phase: phase, pressedAt: .now).id
    }

    private func beginTestSession(phase: DictationPhase, pressedAt: ContinuousClock.Instant) -> Session {
        let session = makeSession(pressedAt: pressedAt)
        dispatchLifecycle(.keyDown(session: session.id), context: "test", starting: session)
        dispatchLifecycle(.captureStarted(session: session.id, locked: false), context: "test")
        if phase == .finalizing || phase == .transcribing {
            dispatchLifecycle(.keyUp(session: session.id), context: "test")
        }
        if phase == .transcribing {
            dispatchLifecycle(.captureEnded(session: session.id, result: .delivered), context: "test")
        }
        return session
    }

    /// Synthetic capture drives the production release and transcription path.
    func releaseRecordingForTesting(
        load: ASRService.RecordingModel? = nil, buffer: AVAudioPCMBuffer? = nil,
        destination: PasteService.Destination? = nil, targetElement: AXUIElement? = nil,
        transportTag: String? = nil, interrupted: Bool = false, backup: AudioRecorder? = nil
    ) -> (SessionID, Task<Void, Never>?) {
        abandonEarlyRecording()
        let releasedAt = ContinuousClock.now
        let duration = buffer.map { Double($0.frameLength) / $0.format.sampleRate } ?? 0
        let session = beginTestSession(phase: .recording(locked: false), pressedAt: releasedAt - .secondsInterval(duration))
        let processing = load.map {
            RecordingProcessingConfiguration(model: $0, defaults: defaults, dictionaryEngine: dictionaryEngine())
        }
        session.targetElement = targetElement
        pttState.beginPending(.hold)
        _ = pttState.commitPending()
        if let transportTag {
            coordinator.audio.setTransportTagForTesting(transportTag)
        }
        coordinator.audio.beginCollectingForTesting(maxSamples: load == nil ? nil : Session.earlyCaptureLimitSamples)
        session.capture = ActiveCapture(
            generation: coordinator.audio.captureGeneration, processing: processing,
            postProcessor: processing?.postProcessor ?? session.settings.makePostProcessor(dictionaryEngine: dictionaryEngine()),
            startedWhileLoading: load != nil, destination: destination
        )
        if let buffer { coordinator.audio.process(buffer: buffer) }
        if let backup { session.backup = BackupMicrophone(synthetic: backup) }
        stopRecordingAndTranscribe(releasedAt: releasedAt, interruptedByDeviceChange: interrupted)
        return (session.id, session.transcriptionTask)
    }

    func beginSyntheticRecordingForTesting(
        recordingModel: ASRService.RecordingModel? = nil,
        destination: PasteService.Destination? = nil,
        targetElement: AXUIElement? = nil,
        transportTag: String? = nil,
        watchSpeculative: Bool = false,
        backup: AudioRecorder? = nil,
        speculativeCapture: ((Int) -> any SpeculativeASRCapture)? = nil
    ) -> SessionID {
        abandonEarlyRecording()
        let pressedAt = ContinuousClock.now
        let session = beginTestSession(phase: .recording(locked: false), pressedAt: pressedAt)
        let processing = recordingModel.map {
            RecordingProcessingConfiguration(model: $0, defaults: defaults, dictionaryEngine: dictionaryEngine())
        }
        let frozenPostProcessor = processing?.postProcessor ?? session.settings.makePostProcessor(dictionaryEngine: dictionaryEngine())
        session.targetElement = targetElement
        pttState.beginPending(.hold)
        _ = pttState.commitPending()
        if let transportTag {
            coordinator.audio.setTransportTagForTesting(transportTag)
        }
        coordinator.audio.beginCollectingForTesting()
        let generation = coordinator.audio.captureGeneration
        session.capture = ActiveCapture(generation: generation, processing: processing, postProcessor: frozenPostProcessor,
                                        startedWhileLoading: false, destination: destination)
        if let backup { session.backup = BackupMicrophone(synthetic: backup) }
        if watchSpeculative {
            startPrimarySpeculation(
                for: session, generation: generation, capture: speculativeCapture?(generation) ?? coordinator.audio,
                isBluetooth: transportTag == "bluetooth", postProcessor: frozenPostProcessor
            )
        }
        return session.id
    }

    func adoptBackupForTesting(_ source: AudioRecorder, devices: [MicrophoneDeviceDescriptor])
        -> (actual: String?, stalled: String?, next: String?) {
        guard let session = activeSession else { return (nil, nil, nil) }
        coordinator.microphoneCandidatesCache.store(devices)
        session.primaryUID = devices.first?.uid
        coordinator.audio.recordHybridCoverage(uid: session.primaryUID, expectedMs: 1000)
        // A topology notification can clear the cache during bounded startup.
        coordinator.microphoneCandidatesCache.invalidate()
        guard let alternate = devices.last else { return (nil, nil, nil) }
        adoptBackup(source, alternate: alternate, session: session)
        _ = coordinator.microphoneCandidatesCache.resolve { devices }
        session.capture = session.capture?.replacingGeneration(coordinator.audio.captureGeneration)
        return (session.primaryUID, coordinator.audio.stalledPrimaryUID, coordinator.microphoneCandidatesCache.cached?.first?.uid)
    }

    func stopAndReadDiagnosticsForTesting() async -> SessionDiagnostics? {
        guard let session = activeSession else { return nil }
        await stopSyntheticRecordingForTesting()?.value
        return session.drainedCapture?.diagnostics
    }

    func whenPrimaryReadyForTesting(_ ready: @escaping @MainActor () -> Void) {
        if let session = activeSession { whenPrimaryReady(session, ready: ready) }
    }

    var keyUpInspectedForTesting: Bool {
        activeSession?.speculativeASR?.keyUpInspectedForTesting == true
    }

    var recordingWatcherArmedForTesting: Bool {
        activeSession?.speculativeASR?.recordingWatcherArmedForTesting == true
    }

    func feedSyntheticBufferForTesting(_ buffer: AVAudioPCMBuffer) {
        coordinator.audio.process(buffer: buffer)
    }

    func replayPrimaryPostRollForTesting(_ frame: @escaping @MainActor @Sendable (Int) -> Duration) {
        coordinator.audio.replayPostRollFrame.withLock { $0 = frame }
    }

    func stopSyntheticRecordingForTesting(
        interrupted: Bool = false, elapsedMs: Int? = nil,
        postRoll: (@MainActor @Sendable () async -> Void)? = nil
    ) -> Task<Void, Never>? {
        coordinator.audio.syntheticPostRoll.withLock { $0 = postRoll }
        defer {
            if interrupted || activeSession == nil {
                coordinator.audio.syntheticPostRoll.withLock { $0 = nil }
            }
        }
        let taskBefore = activeSession?.transcriptionTask
        let origin = coordinator.audio.lastSessionTiming.firstBufferAt ?? activeSession?.pressedAt ?? .now
        stopRecordingAndTranscribe(releasedAt: elapsedMs.map { origin + .milliseconds($0) } ?? .now,
                                   interruptedByDeviceChange: interrupted)
        return activeSession?.transcriptionTask ?? taskBefore
    }

    var overlayMessageForTesting: String { overlay.presentationStateForTesting.presentation.message }
    var overlayWatchdogForTesting: Task<Void, Never>? { activeSession?.overlayWatchdogTask }
    var heldDeliveryForTesting: Task<Void, Never>? { vault.heldDeliveryTask }
    var startWorkForTesting: Task<Void, Never>? { coordinator.pendingStart?.startTask }
    var earlyPCMForTesting: CapturedPCM? { activeSession?.bufferedPCM }

    func setPendingStartForTesting(_ task: Task<Void, Never>, pinnedInput: AudioDeviceID? = nil) {
        pttState.beginPending(.hold)
        let session = Session(pressedAt: .now, defaults: defaults, securityEpoch: vault.securityEpoch)
        session.startTask = task
        session.pinnedInput = pinnedInput
        coordinator.beginStart(session)
    }

    func setDictationWorkForTesting(session id: SessionID, transcription: Task<Void, Never>, stop: Task<CapturedPCM, Never>? = nil) {
        guard let session = activeSession, session.id == id else { return }
        session.transcriptionTask = transcription
        session.drainTask = stop
        if stop != nil { coordinator.beginDrain(session) }
    }

    func acceptTranscribedText(_ text: String, session id: SessionID, destination: PasteService.Destination?) -> Bool {
        let owner = activeSession?.id == id ? activeSession : pendingPreservation
        guard let owner, owner.id == id else { return false }
        let transcript = ProcessedTranscript(text: text, destination: destination,
                                             protectedLeadingWords: owner.capture?.postProcessor.protectedLeadingWords ?? [])
        return acceptTranscribedText(transcript, for: owner)
    }

    func bringDestinationToFrontForTesting(_ destination: PasteService.Destination) async -> Bool {
        await bringDestinationToFront(destination)
    }

    func deliverTranscriptForTesting(
        _ text: String,
        session id: SessionID,
        destination: PasteService.Destination?
    ) async {
        _ = await deliverCommittedTranscript(
            text,
            session: id,
            route: .frontmost,
            destination: destination,
            targetElement: nil,
            delayMs: 0,
            elapsedSinceKeyUpMs: 0,
            pidPostingEnabled: false,
            prefetchedClipboard: nil
        )
    }

    var postRollBoundsForTesting: ClosedRange<Int> { SessionSettings(defaults: defaults).postRollBounds }
    var dictationStateForTesting: DictationState { lifecycle }
    var heldTranscriptForTesting: PasteService.HeldTranscript? { vault.heldTranscript }
    var heldTranscriptGenerationForTesting: UInt64 { vault.heldTranscriptGeneration }
    var hasPendingPreservationForTesting: Bool { pendingPreservation != nil }
    var focusCaptureForTesting: Task<Void, Never>? { activeSession?.focusCaptureTask }
    var targetElementForTesting: AXUIElement? { activeSession?.targetElement }
    var hasBufferedAudioForTesting: Bool { coordinator.audio.hasBufferedAudioForTesting }

    func recordHeldTranscriptForTesting(_ held: PasteService.HeldTranscript) {
        _ = setHeldTranscript(held, epoch: vault.securityEpoch)
    }

    func beginRecordingFocusCaptureForTesting(session id: SessionID, appSnapshot: AccessibilityAppSnapshot) {
        guard let session = activeSession, session.id == id else { return }
        startRecordingFocusCapture(for: session, appSnapshot: appSnapshot)
    }

    var vocabularyProviderForTesting: (@MainActor () -> (settled: Bool, snapshot: ScreenVocabularySnapshot?))? {
        activeSession?.vocabularyProvider
    }

    var activeSessionScreenVocabularyForTesting: ScreenVocabularySnapshot? {
        activeSession?.screenVocabulary
    }

    var screenVocabularyCaptureForTesting: Task<Void, Never>? {
        activeSession?.screenVocabularyTask
    }

    func beginScreenVocabularyCaptureForTesting(session id: SessionID, appSnapshot: AccessibilityAppSnapshot) {
        guard let session = activeSession, session.id == id else { return }
        startScreenVocabularyCapture(for: session, appSnapshot: appSnapshot)
    }
}
#endif
