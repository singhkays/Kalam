import Darwin
import Foundation
@preconcurrency import AVFoundation
import CoreAudio
import OSLog
import os

// MARK: - Secure Memory Zeroing
extension Array where Element == Float {
    mutating func secureZero() {
        self.withUnsafeMutableBufferPointer { buffer in
            if let baseAddress = buffer.baseAddress, !buffer.isEmpty {
                let byteCount = buffer.count * MemoryLayout<Float>.size
                _ = memset_s(baseAddress, byteCount, 0, byteCount)
            }
        }
    }
}

/// A completed stop task holds the wrapper. Taking the PCM empties its
/// storage so the task has no Array alias when the consumer wipes it.
@MainActor
final class CapturedPCM {
    private var samples: [Float]

    init(_ samples: consuming [Float]) {
        self.samples = consume samples
    }

    func take() -> [Float] {
        var result: [Float] = []
        swap(&result, &samples)
        return result
    }

    var count: Int { samples.count }

    var hasSpeechEvidence: Bool {
        SpeechQualityGuard.isSpeechLike(samples: samples, sampleRate: 16_000)
    }

    func discard() {
        samples.secureZero()
        samples.removeAll()
    }

    deinit { samples.secureZero() }
}

// MARK: - Audio Recorder (AVAudioEngine + resample to 16kHz mono Float32)

enum AudioRecorderError: LocalizedError {
    case micPermissionDenied
    case invalidInputFormat
    case converterCreationFailed
    case engineStartFailed(Error)
    
    var errorDescription: String? {
        switch self {
        case .micPermissionDenied:
            return "Microphone permission denied."
        case .invalidInputFormat:
            return "Invalid input format."
        case .converterCreationFailed:
            return "Failed to create AVAudioConverter."
        case .engineStartFailed(let error):
            return "Audio engine failed to start: \(error.localizedDescription)"
        }
    }
}

/// Immutable, framework-light capture format signature for headless-testable
/// format-agreement checks across prepare, warm-pool adoption, and post-start.
struct AudioFormatSignature: Sendable, Equatable {
    let sampleRate: Double
    let channelCount: AVAudioChannelCount
    let commonFormat: AVAudioCommonFormat
    let isInterleaved: Bool

    init(
        sampleRate: Double,
        channelCount: AVAudioChannelCount,
        commonFormat: AVAudioCommonFormat = .pcmFormatFloat32,
        isInterleaved: Bool = false
    ) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.commonFormat = commonFormat
        self.isInterleaved = isInterleaved
    }

    init(_ format: AVAudioFormat) {
        self.init(
            sampleRate: format.sampleRate,
            channelCount: format.channelCount,
            commonFormat: format.commonFormat,
            isInterleaved: format.isInterleaved
        )
    }

    var isValid: Bool {
        sampleRate.isFinite && sampleRate > 0 && channelCount > 0
    }

    var isDirectTargetFormat: Bool {
        abs(sampleRate - 16_000) < 1.0 && channelCount == 1 && !isInterleaved && commonFormat == .pcmFormatFloat32
    }

    func matchesSampleRate(_ rate: Double) -> Bool {
        rate.isFinite && rate > 0 && abs(sampleRate - rate) < 1.0
    }

    func matchesRateAndChannels(sampleRate: Double, channelCount: AVAudioChannelCount) -> Bool {
        matchesSampleRate(sampleRate) && self.channelCount == channelCount
    }

    func matchesRateAndChannels(_ other: AudioFormatSignature) -> Bool {
        matchesRateAndChannels(sampleRate: other.sampleRate, channelCount: other.channelCount)
    }
}

/// Pure validation rules for live capture format agreement and warm-pool spare
/// adoption. Headless-testable without live CoreAudio hardware.
enum AudioCaptureFormatValidation {
    enum MismatchReason: String, Sendable, Equatable {
        case invalidLiveInputFormat
        case attachedSinkDivergedFromInputBus
        case outputBusDivergedFromInputBus
        case hardwareSampleRateDiverged
        case converterDivergedFromSink
        case boundDeviceDiverged
    }

    /// Validates that an attached sink/tap format, live engine input/output bus
    /// formats, bound CoreAudio hardware sample rate, converter format, and bound
    /// device ID all agree. Returns `nil` when consistent, or the first mismatch.
    static func validateLiveCapture(
        attachedFormat: AudioFormatSignature?,
        liveInputBusFormat: AudioFormatSignature,
        liveOutputBusFormat: AudioFormatSignature?,
        hardwareNominalSampleRate: Double?,
        converterFormat: (sampleRate: Double, channelCount: AVAudioChannelCount)?,
        expectedDeviceID: AudioDeviceID?,
        liveBoundDeviceID: AudioDeviceID?
    ) -> MismatchReason? {
        guard liveInputBusFormat.isValid else {
            return .invalidLiveInputFormat
        }
        if let expectedDeviceID, let liveBoundDeviceID, expectedDeviceID != liveBoundDeviceID {
            return .boundDeviceDiverged
        }
        if let hardwareNominalSampleRate, hardwareNominalSampleRate.isFinite, hardwareNominalSampleRate > 0,
           !liveInputBusFormat.matchesSampleRate(hardwareNominalSampleRate) {
            return .hardwareSampleRateDiverged
        }
        if let attachedFormat {
            guard attachedFormat.isValid,
                  attachedFormat.matchesRateAndChannels(liveInputBusFormat),
                  attachedFormat.commonFormat == liveInputBusFormat.commonFormat,
                  attachedFormat.isInterleaved == liveInputBusFormat.isInterleaved else {
                return .attachedSinkDivergedFromInputBus
            }
            if let liveOutputBusFormat, liveOutputBusFormat.isValid,
               !liveOutputBusFormat.matchesRateAndChannels(attachedFormat) {
                return .outputBusDivergedFromInputBus
            }
            if !attachedFormat.isDirectTargetFormat, let converterFormat {
                if !attachedFormat.matchesRateAndChannels(
                    sampleRate: converterFormat.sampleRate,
                    channelCount: converterFormat.channelCount
                ) {
                    return .converterDivergedFromSink
                }
            }
        } else if let liveOutputBusFormat, liveOutputBusFormat.isValid,
                  !liveOutputBusFormat.matchesRateAndChannels(liveInputBusFormat) {
            return .outputBusDivergedFromInputBus
        }
        return nil
    }
}

/// Decides whether `prepare()` must rebuild the audio graph. Extracted from
/// `AudioRecorder.prepare` so the early-return logic is headless-testable
/// (microphone recovery after sleep or device change; the test host cannot touch `engine.inputNode`).
enum AudioPrepareDecision {
    static func matchesBinding(prepared: AudioDeviceID?, actual: AudioDeviceID?) -> Bool {
        prepared == nil || prepared == actual
    }

    static func shouldReconfigure(
        isPrepared: Bool,
        lastDeviceID: AudioDeviceID?,
        preferredDeviceID: AudioDeviceID?,
        invalidated: Bool,
        lastBoundDeviceID: AudioDeviceID? = nil,
        currentExpectedBoundDeviceID: AudioDeviceID? = nil,
        liveBoundDeviceID: AudioDeviceID? = nil,
        attachedFormat: AudioFormatSignature? = nil,
        currentInputFormat: AudioFormatSignature? = nil,
        currentOutputFormat: AudioFormatSignature? = nil,
        hardwareNominalSampleRate: Double? = nil,
        lastVoiceProcessing: Bool = false,
        wantedVoiceProcessing: Bool = false
    ) -> Bool {
        guard isPrepared,
              lastDeviceID == preferredDeviceID,
              !invalidated,
              lastVoiceProcessing == wantedVoiceProcessing else {
            return true
        }
        if let lastBoundDeviceID, let currentExpectedBoundDeviceID,
           lastBoundDeviceID != currentExpectedBoundDeviceID {
            return true
        }
        if let lastBoundDeviceID, let liveBoundDeviceID,
           lastBoundDeviceID != liveBoundDeviceID {
            return true
        }
        if let currentInputFormat {
            guard currentInputFormat.isValid else { return true }
            if let attachedFormat,
               !(attachedFormat.matchesRateAndChannels(currentInputFormat)
                 && attachedFormat.commonFormat == currentInputFormat.commonFormat
                 && attachedFormat.isInterleaved == currentInputFormat.isInterleaved) {
                return true
            }
            if let attachedFormat, let currentOutputFormat, currentOutputFormat.isValid,
               !currentOutputFormat.matchesRateAndChannels(attachedFormat) {
                return true
            }
            if let hardwareNominalSampleRate, hardwareNominalSampleRate.isFinite, hardwareNominalSampleRate > 0,
               !currentInputFormat.matchesSampleRate(hardwareNominalSampleRate) {
                return true
            }
        } else if let attachedFormat, let hardwareNominalSampleRate,
                  hardwareNominalSampleRate.isFinite, hardwareNominalSampleRate > 0,
                  !attachedFormat.matchesSampleRate(hardwareNominalSampleRate) {
            return true
        }
        return false
    }
}

/// Snapshot of a finished capture session. Counts and peak level only —
/// never audio content. Consumed by `CaptureHealthGuard` (see
/// SpeechQualityGuard.swift) to refuse pasting unusable bytes.
struct CaptureStats: Sendable, Equatable {
    var sampleCount: Int
    var durationMs: Int
    var callbacks: Int
    var dropped: Int
    var nonZeroCount: Int

    static let empty = CaptureStats(
        sampleCount: 0, durationMs: 0, callbacks: 0,
        dropped: 0, nonZeroCount: 0)
}

/// Mid-hold stall watchdog state (Bluetooth-dropout hardening). Polls the
/// published tap-callback count; reports `.warn` once when no new audio
/// arrives for `stallThresholdMs`, and `.recovered` when the stream resumes
/// after a warning (so the caller can heal the indicator). Pure; the
/// polling loop lives in DictationRuntime.
enum MicStallEvent: Sendable, Equatable {
    case ok
    case warn
    case recovered
}

struct MicStallMonitor: Sendable {
    /// Covers the worst observed Bluetooth engine start (~450 ms) plus
    /// converter priming with wide margin; the first poll only baselines.
    static let graceMs = 2500
    static let pollIntervalMs = 1000
    /// Two consecutive stalled polls (matches the ~2.4 s systematic AirPods
    /// stall: warns ~4.5 s into a dead hold instead of wasting all of it).
    static let stallThresholdMs = 2000

    private(set) var lastCount: Int?
    private(set) var stalledMs = 0
    private(set) var warned = false

    /// Returns the single action for this poll. Warns at most once per
    /// stall episode; a resume re-arms the next episode.
    mutating func observe(count: Int) -> MicStallEvent {
        defer { lastCount = count }
        guard let last = lastCount else { return .ok }
        if count != last {
            stalledMs = 0
            if warned {
                warned = false
                return .recovered
            }
            return .ok
        }
        stalledMs += Self.pollIntervalMs
        if !warned, stalledMs >= Self.stallThresholdMs {
            warned = true
            return .warn
        }
        return .ok
    }
}

// MARK: - Bounded engine start (main-thread freeze hardening)

/// A deadline can resolve only the attempt that scheduled it.
private final class BoundedAudioStart: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: AudioStartPolicy.Outcome?
    private var waiter: CheckedContinuation<AudioStartPolicy.Outcome, Never>?

    func wait(_ continuation: CheckedContinuation<AudioStartPolicy.Outcome, Never>) {
        lock.withLock {
            if let outcome {
                continuation.resume(returning: outcome)
            } else {
                waiter = continuation
            }
        }
    }

    @discardableResult
    func resolve(_ proposed: AudioStartPolicy.Outcome) -> AudioStartPolicy.Outcome {
        lock.withLock {
            if let outcome { return outcome }
            outcome = proposed
            waiter?.resume(returning: proposed)
            waiter = nil
            return proposed
        }
    }

    var isResolved: Bool { lock.withLock { outcome != nil } }
}

/// Pure policy behind the bounded engine start (2026-09-09 audio-start
/// hardening design plan). Framework-free so the deadline and outcome
/// classification are headless-testable.
///
/// Background: `AVAudioEngine.start()` used to run synchronously on the main
/// thread. When the HAL wedges mid-start (USB device churn: `error 35` /
/// `no such object` cascade, `AVAudioIONodeImpl err = 1852797029`), the call
/// parks indefinitely instead of throwing — freezing the entire app, overlay
/// timer included, and making quit impossible. The start now runs off-main
/// under a hard deadline owned here.
enum AudioStartPolicy {
    /// Hard deadline for the entire bounded start, including the one recovery
    /// re-prepare + retry that lives inside `startCollecting`. 2000 ms covers
    /// the worst observed Bluetooth start (~450 ms — see
    /// `MicStallMonitor.graceMs`) with wide margin while keeping the perceived
    /// hang under ~2 s. A wedged HAL never returns, so this is the only bound.
    /// Revisit only with a measured `toEngineMs` distribution that approaches
    /// the margin.
    static let timeoutMs: Int = 2000

    /// Hard deadline for idle launch / device-change audio graph preparation.
    static let idlePrepareTimeoutMs: Int = 5000

    /// Poll cadence while waiting for a still-in-flight previous attempt to
    /// clear the engine (supersede path). Short enough that a superseding
    /// press feels immediate; cheap by construction.
    static let inFlightWaitPollMs: Int = 25

    /// Outcomes of a bounded start attempt.
    /// - `started`: engine live, tap installed, session may commit.
    /// - `failed`: the attempt threw (device gone, permission, bind error…).
    /// - `timedOut`: the deadline elapsed first — the attempt may still be
    ///   parked inside CoreAudio and will self-clean when/if it returns.
    /// - `superseded`: the press was abandoned while in flight (key-up, Esc,
    ///   second press, device change, wake, quit). Never surfaces a toast.
    enum Outcome: Equatable, Sendable {
        case started
        case timedOut
        case failed
        case superseded
    }

    /// Single classification point for a completed or abandoned attempt.
    /// Precedence: abandonment wins (the session is no longer wanted — even a
    /// technically-successful start must self-clean, never commit), then a
    /// thrown error, then the deadline as fallback.
    static func classify(elapsedMs: Int, didThrow: Bool, wasAbandoned: Bool) -> Outcome {
        if wasAbandoned { return .superseded }
        if didThrow { return .failed }
        if elapsedMs >= timeoutMs { return .timedOut }
        return .started
    }

    /// An abandoned attempt must ALWAYS self-clean (engine stop + graph
    /// invalidation): an engine that started late must never be left running
    /// with no committed session behind it.
    static func shouldSelfClean(wasAbandoned: Bool) -> Bool { wasAbandoned }
}

enum AudioVoiceProcessingStartOutcome: Equatable, Sendable {
    case rawStarted(actualDeviceID: AudioDeviceID?)
    case voiceProcessingStarted(actualDeviceID: AudioDeviceID?)
    case fellBackToRaw(reason: VoiceIsolationFallbackReason, actualDeviceID: AudioDeviceID?)
}

/// Pure orchestrator for the bounded VP start with Obj-C exception capture,
/// post-start device-ID verification, and at most one inline raw fallback retry.
enum AudioVoiceProcessingStartRunner {
    static func start(
        wantedVoiceProcessing: Bool,
        expectedDeviceID: AudioDeviceID?,
        startVP: () throws -> AudioDeviceID?,
        tearDownVPForFallback: () -> Void,
        recordFallback: (VoiceIsolationFallbackReason) -> Void,
        startRaw: () throws -> AudioDeviceID?
    ) throws -> AudioVoiceProcessingStartOutcome {
        guard wantedVoiceProcessing else {
            return .rawStarted(actualDeviceID: try startRaw())
        }

        let actualDeviceID: AudioDeviceID?
        do {
            actualDeviceID = try ObjCExceptionBridge.catching(startVP)
        } catch is ObjCExceptionError {
            tearDownVPForFallback()
            recordFallback(.objcException)
            return .fellBackToRaw(reason: .objcException, actualDeviceID: try startRaw())
        } catch {
            tearDownVPForFallback()
            recordFallback(.startFailed)
            return .fellBackToRaw(reason: .startFailed, actualDeviceID: try startRaw())
        }

        if let expectedDeviceID, actualDeviceID != expectedDeviceID {
            tearDownVPForFallback()
            recordFallback(.deviceHijacked)
            return .fellBackToRaw(reason: .deviceHijacked, actualDeviceID: try startRaw())
        }

        return .voiceProcessingStarted(actualDeviceID: actualDeviceID)
    }
}

final class AudioRecorder: @unchecked Sendable {
    private let logger = Logger(subsystem: "singhkays.Kalam", category: "AudioRecorder")
    private var legacyEngine: AVAudioEngine?
    private var engine: AVAudioEngine {
        get {
            if let legacyEngine { return legacyEngine }
            let graph = AVAudioEngine()
            legacyEngine = graph
            installConfigurationChangeObserver(for: graph)
            return graph
        }
        set { legacyEngine = newValue }
    }
    // Hybrid only. A stopped stream can have passed every VoiceIO startup check.
    @MainActor private(set) var stalledPrimaryUID: String?

    @MainActor
    func recordHybridCoverage(uid: String?, expectedMs: Int) {
        guard let uid else { return }
        stalledPrimaryUID = BackupMicrophone.stalled(lastCaptureStats, expectedMs: expectedMs) ? uid : nil
    }

    @MainActor
    func inheritStalledPrimary(from previous: AudioRecorder) {
        stalledPrimaryUID = previous.stalledPrimaryUID
    }

    private func needsBackupPostRoll(generation: Int, expectedMs: Int) -> Bool {
        let snapshot: CaptureStats = exchange.withExclusiveAccess { state in
            guard state.sessionGeneration == generation, state.collecting else { return .empty }
            let count = state.sampleBuffer.count
            return CaptureStats(sampleCount: count, durationMs: count / 16, callbacks: state.callbackCount,
                                dropped: 0, nonZeroCount: Self.countNonZeroSamples(state.sampleBuffer))
        }
        return BackupMicrophone.needsRecovery(snapshot, expectedMs: expectedMs)
    }

    private var isPrepared = false
    private var tapInstalled = false
    private var sinkNode: AVAudioSinkNode?
    private var attachedSinkFormat: AudioFormatSignature?
    private var attachedTapFormat: AudioFormatSignature?
    private var boundCaptureDeviceID: AudioDeviceID?

    private let voiceIsolationPolicy = OSAllocatedUnfairLock(initialState: VoiceIsolationPolicy(enabled: false))
    private let isReconfiguringGraph = OSAllocatedUnfairLock(initialState: 0)
    private let configChangeObserverLock = NSLock()
    private var configChangeObserver: NSObjectProtocol?
    private var configChangeObserverGeneration: Int = 0
    // Configuration notifications can arrive on arbitrary CoreAudio threads.
    private let graphIdentity = OSAllocatedUnfairLock(initialState: (vp: false, key: String?.none))
    private var preparedVoiceProcessing: Bool {
        get { graphIdentity.withLock { $0.vp } }
        set { graphIdentity.withLock { $0.vp = newValue } }
    }
    private var pinned: (any LocalMicrophone)?
    // Only the engine worker touches the stopped unit between prepare and start.
    private var idleInput: (any LocalMicrophone)?

    private func configureInput(_ device: AudioDeviceID) throws -> any LocalMicrophone {
        let input = try makeInput(exchange, timingMarks)
        do {
            try input.prepare(device: device)
            return input
        } catch {
            input.stop()
            throw error
        }
    }

    private func dropIdleInput() {
        idleInput?.stop()
        idleInput = nil
    }

    @MainActor private var closingInput = false

    @MainActor private func closeInput(discard generation: Int? = nil, reuse: Bool = true) {
        guard let input = pinned else { return }
        pinned = nil
        closingInput = true
        engineOpQueue.async { [self] in
            self.dropIdleInput()
            if reuse && input.suspend() {
                self.idleInput = input
            } else {
                input.stop()
            }
            if let generation { exchange.discardCapture(expectedGeneration: generation) }
            Task { @MainActor [weak self] in self?.closingInput = false }
        }
    }
    private var preparedDeviceKey: String? {
        get { graphIdentity.withLock { $0.key } }
        set { graphIdentity.withLock { $0.key = newValue } }
    }
    private let makeInput: @Sendable (AudioCaptureExchange, SessionTimingMarks) throws -> any LocalMicrophone
    private let microphoneAuthorization: @Sendable () -> AVAuthorizationStatus
    private let transportTag: @Sendable (AudioDeviceID?) -> String

    init(
        makeInput: @escaping @Sendable (AudioCaptureExchange, SessionTimingMarks) throws -> any LocalMicrophone = {
            try DeviceInput(exchange: $0, timing: $1)
        },
        microphoneAuthorization: @escaping @Sendable () -> AVAuthorizationStatus = {
            AVCaptureDevice.authorizationStatus(for: .audio)
        },
        transportTag: @escaping @Sendable (AudioDeviceID?) -> String = {
            AudioTransportTag.label(forDeviceID: $0)
        }
    ) {
        self.makeInput = makeInput
        self.microphoneAuthorization = microphoneAuthorization
        self.transportTag = transportTag
    }

    func syncVoiceIsolationEnabled(_ enabled: Bool) {
        let changed = voiceIsolationPolicy.withLock { policy -> Bool in
            let wasEnabled = policy.isEnabled
            policy.setEnabled(enabled)
            return wasEnabled != enabled
        }
        if changed {
            invalidatePreparedState()
        }
        syncVoiceIsolationTimingMarks()
    }

    private func syncVoiceIsolationTimingMarks() {
        guard Self.supportsVoiceProcessing(transportTag: timingMarks.snapshot().transportTag) else {
            timingMarks.setVoiceProcessingTelemetry(mode: .off, fallbackReason: nil)
            return
        }
        let snapshot = voiceIsolationPolicy.withLock { ($0.telemetryMode, $0.fallbackReason) }
        timingMarks.setVoiceProcessingTelemetry(mode: snapshot.0, fallbackReason: snapshot.1)
    }

    private func withReconfigureGuard<T>(_ body: () throws -> T) rethrows -> T {
        isReconfiguringGraph.withLock { $0 += 1 }
        // CoreAudio posts configuration changes asynchronously. Keep the
        // guard through the next main-queue turn, including nested rebuilds.
        defer {
            DispatchQueue.main.async { [weak self] in
                self?.isReconfiguringGraph.withLock { $0 -= 1 }
            }
        }
        return try body()
    }

    private func installConfigurationChangeObserver(for targetEngine: AVAudioEngine) {
        let (previous, generation) = configChangeObserverLock.withLock { () -> (NSObjectProtocol?, Int) in
            let existing = configChangeObserver
            configChangeObserver = nil
            configChangeObserverGeneration &+= 1
            return (existing, configChangeObserverGeneration)
        }
        if let previous {
            NotificationCenter.default.removeObserver(previous)
        }
        let token = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: targetEngine,
            queue: nil
        ) { [weak self] _ in
            guard let self, self.configChangeObserverLock.withLock({
                self.configChangeObserverGeneration == generation
            }) else { return }
            self.handleEngineConfigurationChange()
        }
        let shouldRemove = configChangeObserverLock.withLock { () -> Bool in
            guard configChangeObserverGeneration == generation else { return true }
            configChangeObserver = token
            return false
        }
        if shouldRemove {
            NotificationCenter.default.removeObserver(token)
        }
    }

    private func replaceEngineInstance(_ newEngine: AVAudioEngine) {
        engine = newEngine
        installConfigurationChangeObserver(for: newEngine)
    }

    func handleEngineConfigurationChange(at nowMs: Int64? = nil) {
        guard isReconfiguringGraph.withLock({ $0 == 0 }) else { return }
        invalidatePreparedState()
        let graph = graphIdentity.withLock { $0 }
        guard graph.vp, let key = graph.key,
              Self.supportsVoiceProcessing(transportTag: timingMarks.snapshot().transportTag) else {
            syncVoiceIsolationTimingMarks()
            return
        }
        let timestampMs = nowMs ?? Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
        let outcome = voiceIsolationPolicy.withLock { policy -> VoiceIsolationConfigChangeOutcome in
            guard policy.activeDeviceKey == key else { return .ignored }
            return policy.recordConfigurationChange(at: timestampMs, for: key)
        }
        if outcome == .latchedFallback {
            syncVoiceIsolationTimingMarks()
            logger.warning("Voice isolation fell back to raw capture reason=\(VoiceIsolationFallbackReason.configChangeLoop.rawValue, privacy: .public)")
        }
    }

    var voiceIsolationPolicySnapshotForTesting: (mode: VoiceProcessingTelemetryMode, fallbackReason: VoiceIsolationFallbackReason?, isPreparedWithVP: Bool) {
        let snapshot = voiceIsolationPolicy.withLock { ($0.telemetryMode, $0.fallbackReason) }
        return (snapshot.0, snapshot.1, preparedVoiceProcessing)
    }

    @MainActor
    var captureInputDeviceID: AudioDeviceID? { boundCaptureDeviceID }

    @MainActor
    var captureEngineIsRunning: Bool {
        guard !engineIsBusy else { return false }
        if let pinned { return pinned.running && pinned.currentDevice == boundCaptureDeviceID }
        return legacyEngine?.isRunning == true
    }

    private var preparedInputDeviceID: AudioDeviceID?
    private var preparedBoundDeviceID: AudioDeviceID?
    private var hasBoundInputNode = false
    private let preparedInvalidationLock = OSAllocatedUnfairLock(initialState: false)
    private var preparedStateInvalidated: Bool {
        get { preparedInvalidationLock.withLock { $0 } }
        set { preparedInvalidationLock.withLock { $0 = newValue } }
    }
    private let stoppedGenerationLock = OSAllocatedUnfairLock<Int?>(initialState: nil)
    private var stoppedGeneration: Int? {
        get { stoppedGenerationLock.withLock { $0 } }
        set { stoppedGenerationLock.withLock { $0 = newValue } }
    }

    // Bounded-start flight state (main-thread freeze hardening). Lock-guarded.
    // While the active attempt owns the graph, the engineOpQueue owns
    // ALL engine access; main-thread callers (prepare, finishStop, refresh)
    // must check `engineIsBusy` and defer instead of touching the engine.
    private let startFlightLock = NSLock()
    private var activeStart: BoundedAudioStart?

    /// Serial home for engine start and stopped-graph preparation. One block at a time; the
    /// in-flight guard keeps main from entering concurrently, so engine state
    /// is never touched from two contexts at once.
    private let engineOpQueue = DispatchQueue(label: "singhkays.Kalam.audio.engineops", qos: .userInitiated)

    // render-thread audio lock fix: all capture state (buffers, converter, counters) lives behind
    // AudioCaptureExchange; the render thread publishes non-blockingly
    // (try-lock), consumers use exclusive access.
    private let exchange = AudioCaptureExchange()

    /// Task 0 latency instrumentation: per-session engine-start / first-buffer
    /// stamps + mic-transport tag (see `SessionTimingMarks`). Timings only,
    /// never content. Read by KalamApp's gated latency log lines.
    private let timingMarks = SessionTimingMarks()
    
    // Tap buffer size reduced to lower tail latency at key-up
    private let tapBufferSizeFrames: AVAudioFrameCount = 1024

    /// Last SNR-aware post-roll SNR (dB) read back from the waveform ring at
    /// key-up. Written only in the SNR-aware stop path; read by KalamApp's
    /// latency summary to tag `roomSNR=` without re-estimating.
    private var _lastPostRollSNR: Float = 0
    private var _lastPostRollDiagnostics = PostRollDecision.Diagnostics.empty
    private let lastSNRlock = NSLock()
    var lastPostRollSNR: Float {
        lastSNRlock.lock(); defer { lastSNRlock.unlock() }; return _lastPostRollSNR
    }
    var lastPostRollDiagnostics: PostRollDecision.Diagnostics {
        lastSNRlock.lock(); defer { lastSNRlock.unlock() }; return _lastPostRollDiagnostics
    }
    private func setLastPostRollSNR(_ v: Float) {
        lastSNRlock.lock(); _lastPostRollSNR = v; lastSNRlock.unlock()
    }
    private func setLastPostRollDiagnostics(_ d: PostRollDecision.Diagnostics) {
        lastSNRlock.lock(); _lastPostRollDiagnostics = d; lastSNRlock.unlock()
    }

    /// Snapshot of the most recently finished capture session. Counts and
    /// levels only — never content. Read by KalamApp's capture-pathology
    /// gate (Bluetooth-dropout hardening) to refuse pasting garbage.
    private var _lastCaptureStats = CaptureStats.empty
    private let lastCaptureStatsLock = NSLock()
    var lastCaptureStats: CaptureStats {
        lastCaptureStatsLock.lock(); defer { lastCaptureStatsLock.unlock() }; return _lastCaptureStats
    }
    private func setLastCaptureStats(_ v: CaptureStats) {
        lastCaptureStatsLock.lock(); _lastCaptureStats = v; lastCaptureStatsLock.unlock()
    }

    /// The generation of the capture session this recorder most recently
    /// started. Callers capture this synchronously at stop-decision time and
    /// pass it into `stopAndFetchSamples` — the stop must never adopt a newer
    /// session's id (rapid re-record).
    var captureGeneration: Int { exchange.currentGeneration() }

    /// Immutable copy of the current session's timing stamps. Safe from any
    /// thread (interior locking); intended for the stage-timing log lines.
    var lastSessionTiming: SessionTimingSnapshot { timingMarks.snapshot() }

    static func requestMicrophoneAccessIfNeeded() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }
    
    private func detachCaptureTapOrSink() {
        if let sink = sinkNode {
            legacyEngine?.disconnectNodeInput(sink)
            legacyEngine?.detach(sink)
            sinkNode = nil
        }
        attachedSinkFormat = nil
        if tapInstalled {
            legacyEngine?.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        attachedTapFormat = nil
    }

    private func tearDownCurrentEngineAndConverter(replaceEngine: Bool = false) {
        withReconfigureGuard {
            stoppedGeneration = nil
            if legacyEngine?.isRunning == true {
                legacyEngine?.stop()
            }
            detachCaptureTapOrSink()
            hasBoundInputNode = false
            preparedBoundDeviceID = nil
            if replaceEngine {
                replaceEngineInstance(AVAudioEngine())
            }
            exchange.withExclusiveAccess { state in
                state.converter = nil
                state.converterInputSampleRate = 0
                state.converterInputChannelCount = 0
            }
        }
    }

    /// - Parameter preferredUID: pre-resolved device UID from the caller (K-61).
    func prepare(preferredInputDeviceID: AudioDeviceID?, preferredUID: String? = nil, idle: Bool = false) throws {
        // Track 2A: steady-state same-device presses reuse the already-prepared
        // graph (preserving attached AVAudioSinkNode + prebuilt AVAudioConverter)
        // without scheduling a background CoreAudio rebuild on every session.
        // Reconfigure immediately if the bound device, default input, attached
        // sink format, or hardware nominal sample rate drifted since prepare.
        let deviceKey = preferredUID ?? preferredInputDeviceID.map { "id:\($0)" } ?? "default"
        let targetTransportDeviceID: AudioDeviceID? = {
            if let preferredInputDeviceID { return preferredInputDeviceID }
            let (def, status) = AudioDeviceDebug.defaultInputDeviceID()
            return (status == noErr && def != kAudioObjectUnknown) ? def : nil
        }()
        let targetTransportTag = transportTag(targetTransportDeviceID)
        if idle && !Self.shouldPrepareAfterDelivery(transportTag: targetTransportTag) {
            timingMarks.setTransportTag(targetTransportTag)
            syncVoiceIsolationTimingMarks()
            return
        }
        let vpSupportedForTransport = Self.supportsVoiceProcessing(transportTag: targetTransportTag)
        let desiredPath = voiceIsolationPolicy.withLock {
            $0.resolveDesiredPath(for: deviceKey, transportTag: targetTransportTag)
        }
        let wantedVP = (desiredPath == .voiceProcessing)
        let route = MicrophoneRoute.select(device: preferredInputDeviceID, transport: targetTransportTag,
                                           voiceProcessing: wantedVP)
        if route == .engine || preparedStateInvalidated || preparedDeviceKey != deviceKey ||
            preparedInputDeviceID != preferredInputDeviceID {
            dropIdleInput()
        }
        if vpSupportedForTransport {
            syncVoiceIsolationTimingMarks()
        } else {
            // Report honest `vp=off` telemetry on Bluetooth instead of leaking
            // the global policy state (`.active` or another mic's fallback).
            timingMarks.setVoiceProcessingTelemetry(mode: .off, fallbackReason: nil)
        }

        if case .inputOnly(let device) = route {
            timingMarks.setTransportTag(targetTransportTag)
            if isPrepared, !preparedStateInvalidated, !preparedVoiceProcessing,
               preparedInputDeviceID == device, preparedDeviceKey == deviceKey,
               idleInput?.matches(device) == true {
                if KalamDiagnosticFlags.verboseAudio { logger.debug("Input-only microphone already prepared; skipping reconfigure") }
                return
            }
            switch microphoneAuthorization() {
            case .authorized:
                break
            case .denied, .restricted, .notDetermined:
                throw AudioRecorderError.micPermissionDenied
            @unknown default:
                throw AudioRecorderError.micPermissionDenied
            }
            if legacyEngine != nil {
                tearDownCurrentEngineAndConverter(replaceEngine: false)
                legacyEngine = nil
            }
            isPrepared = false
            hasBoundInputNode = false
            preparedVoiceProcessing = false
            preparedInputDeviceID = nil
            preparedBoundDeviceID = nil
            preparedDeviceKey = nil
            if idleInput?.matches(device) != true {
                dropIdleInput()
                idleInput = try configureInput(device)
            }
            isPrepared = true
            preparedInputDeviceID = device
            preparedBoundDeviceID = device
            preparedDeviceKey = deviceKey
            preparedStateInvalidated = false
            return
        }

        let expectedBoundDeviceID: AudioDeviceID? = {
            if let preferredInputDeviceID { return preferredInputDeviceID }
            guard hasBoundInputNode else { return nil }
            let (def, status) = AudioDeviceDebug.defaultInputDeviceID()
            return (status == noErr && def != kAudioObjectUnknown) ? def : nil
        }()
        let liveBoundDeviceID: AudioDeviceID? = (isPrepared && hasBoundInputNode) ? currentInputDeviceID() : nil
        let currentInputFormat: AudioFormatSignature? = (isPrepared && hasBoundInputNode)
            ? AudioFormatSignature(preparedVoiceProcessing ? engine.inputNode.outputFormat(forBus: 0) : engine.inputNode.inputFormat(forBus: 0))
            : nil
        let currentOutputFormat: AudioFormatSignature? = (isPrepared && hasBoundInputNode)
            ? AudioFormatSignature(engine.inputNode.outputFormat(forBus: 0))
            : nil
        let currentHardwareRate: Double? = (isPrepared && hasBoundInputNode && !wantedVP)
            ? (liveBoundDeviceID ?? expectedBoundDeviceID).flatMap { AudioDeviceDebug.nominalSampleRate(for: $0) }
            : nil

        if !AudioPrepareDecision.shouldReconfigure(
            isPrepared: isPrepared,
            lastDeviceID: preparedInputDeviceID,
            preferredDeviceID: preferredInputDeviceID,
            invalidated: preparedStateInvalidated,
            lastBoundDeviceID: preparedBoundDeviceID,
            currentExpectedBoundDeviceID: expectedBoundDeviceID,
            liveBoundDeviceID: liveBoundDeviceID,
            attachedFormat: attachedSinkFormat ?? attachedTapFormat,
            currentInputFormat: currentInputFormat,
            currentOutputFormat: currentOutputFormat,
            hardwareNominalSampleRate: currentHardwareRate,
            lastVoiceProcessing: preparedVoiceProcessing,
            wantedVoiceProcessing: wantedVP
        ) {
            if KalamDiagnosticFlags.verboseAudio { logger.debug("Audio graph already prepared; skipping reconfigure") }
            return
        }
        preparedStateInvalidated = false

        switch microphoneAuthorization() {
        case .authorized:
            break
        case .denied, .restricted, .notDetermined:
            throw AudioRecorderError.micPermissionDenied
        @unknown default:
            throw AudioRecorderError.micPermissionDenied
        }

        if wantedVP {
            do {
                try withReconfigureGuard {
                    // Replace AVAudioEngine on every VP transition/reconfigure so
                    // AUHAL/AUVoiceIO state never lingers across graphs.
                    tearDownCurrentEngineAndConverter(replaceEngine: true)
                    AudioDeviceDebug.logDefaultInputDeviceSummary()

                    let input = engine.inputNode
                    try ObjCExceptionBridge.catching {
                        // Exact macOS VPIO order: enable VP first (replaces AUHAL
                        // with AUVoiceIO), set min ducking, then bind device ID.
                        try input.setVoiceProcessingEnabled(true)
                        input.voiceProcessingOtherAudioDuckingConfiguration =
                            AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                                enableAdvancedDucking: false,
                                duckingLevel: .min
                            )

                        var resolvedDefaultDeviceID: AudioDeviceID?
                        let vpInputElement = Self.devicePropertyElement(voiceProcessingEnabled: true)
                        if let preferredInputDeviceID, let audioUnit = input.audioUnit {
                            var id = preferredInputDeviceID
                            let status = AudioUnitSetProperty(
                                audioUnit,
                                kAudioOutputUnitProperty_CurrentDevice,
                                kAudioUnitScope_Global,
                                vpInputElement,
                                &id,
                                UInt32(MemoryLayout<AudioDeviceID>.size)
                            )
                            guard status == noErr else {
                                throw AudioRecorderError.engineStartFailed(
                                    NSError(
                                        domain: "Kalam.AudioRecorder",
                                        code: Int(status),
                                        userInfo: [NSLocalizedDescriptionKey: "Failed to bind input device (OSStatus \(status))"]
                                    )
                                )
                            }
                        } else if preferredInputDeviceID == nil {
                            let (def, qStatus) = AudioDeviceDebug.defaultInputDeviceID()
                            if qStatus == noErr, def != kAudioObjectUnknown {
                                resolvedDefaultDeviceID = def
                                if let audioUnit = input.audioUnit {
                                    var id = def
                                    let bindStatus = AudioUnitSetProperty(
                                        audioUnit,
                                        kAudioOutputUnitProperty_CurrentDevice,
                                        kAudioUnitScope_Global,
                                        vpInputElement,
                                        &id,
                                        UInt32(MemoryLayout<AudioDeviceID>.size)
                                    )
                                    if bindStatus != noErr, KalamDiagnosticFlags.verboseAudio {
                                        logger.debug("Default input explicit bind skipped osStatus=\(Int(bindStatus), privacy: .public)")
                                    }
                                }
                            }
                        }

                        let boundDeviceID = Self.currentInputDeviceID(of: engine, voiceProcessingEnabled: true) ?? resolvedDefaultDeviceID
                        timingMarks.setTransportTag(AudioTransportTag.label(forDeviceID: boundDeviceID))

                        let vpFormat = input.outputFormat(forBus: 0)
                        guard vpFormat.channelCount > 0, vpFormat.sampleRate > 0 else {
                            throw AudioRecorderError.invalidInputFormat
                        }

                        preparedVoiceProcessing = true
                        preparedInputDeviceID = preferredInputDeviceID
                        preparedBoundDeviceID = boundDeviceID

                        // On macOS, AUVoiceIO locks inputNode's internal srcFormat
                        // once engine.prepare() initializes the aggregate unit, so
                        // the mono sink must be attached before engine.prepare().
                        if Self.shouldAttachSinkBeforePrepare(voiceProcessingEnabled: true) {
                            guard try attachSinkNodeOrThrow() else {
                                throw AudioRecorderError.invalidInputFormat
                            }
                        }

                        // Skip device ring-buffer shrink while VP is active to avoid
                        // provoking VPIO reconfiguration storms.
                        engine.prepare()

                        let postPrepareFormat = input.outputFormat(forBus: 0)
                        guard postPrepareFormat.channelCount > 0, postPrepareFormat.sampleRate > 0 else {
                            throw AudioRecorderError.invalidInputFormat
                        }

                        hasBoundInputNode = true
                        isPrepared = true
                        preparedDeviceKey = deviceKey
                    }
                }
                syncVoiceIsolationTimingMarks()
                return
            } catch {
                let reason: VoiceIsolationFallbackReason = (error is ObjCExceptionError) ? .objcException : .enableThrew
                voiceIsolationPolicy.withLock { $0.recordFailure(reason, for: deviceKey) }
                syncVoiceIsolationTimingMarks()
                logger.warning("Voice isolation fell back to raw capture reason=\(reason.rawValue, privacy: .public)")
                tearDownCurrentEngineAndConverter(replaceEngine: false)
                legacyEngine = nil
                preparedVoiceProcessing = false
                try prepare(preferredInputDeviceID: preferredInputDeviceID, preferredUID: preferredUID, idle: idle)
                return
            }
        }

        try withReconfigureGuard {
            // Replace AVAudioEngine on full reconfigure so prior device AUHAL
            // output-bus formats cannot linger across 48 kHz <-> 16 kHz switches.
            tearDownCurrentEngineAndConverter(replaceEngine: true)
            
            // Log current default input device details (to confirm e.g. Logitech C920)
            AudioDeviceDebug.logDefaultInputDeviceSummary()
            
            let input = engine.inputNode
            var resolvedDefaultDeviceID: AudioDeviceID?
            if let preferredInputDeviceID, let audioUnit = input.audioUnit {
                var id = preferredInputDeviceID
                let status = AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &id,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                )
                guard status == noErr else {
                    throw AudioRecorderError.engineStartFailed(
                        NSError(
                            domain: "Kalam.AudioRecorder",
                            code: Int(status),
                            userInfo: [NSLocalizedDescriptionKey: "Failed to bind input device (OSStatus \(status))"]
                        )
                    )
                }
            } else if preferredInputDeviceID == nil {
                // Best-effort bind to the physical default input device so macOS
                // does not wrap a 16 kHz USB mic inside a 48 kHz CADefaultDeviceAggregate.
                let (def, qStatus) = AudioDeviceDebug.defaultInputDeviceID()
                if qStatus == noErr, def != kAudioObjectUnknown {
                    resolvedDefaultDeviceID = def
                    if let audioUnit = input.audioUnit {
                        var id = def
                        let bindStatus = AudioUnitSetProperty(
                            audioUnit,
                            kAudioOutputUnitProperty_CurrentDevice,
                            kAudioUnitScope_Global,
                            0,
                            &id,
                            UInt32(MemoryLayout<AudioDeviceID>.size)
                        )
                        if bindStatus != noErr, KalamDiagnosticFlags.verboseAudio {
                            logger.debug("Default input explicit bind skipped osStatus=\(Int(bindStatus), privacy: .public)")
                        }
                    }
                }
            }

            // K-49 lever (a): best-effort device-ring shrink on whichever device
            // the graph is bound to (preferred or system default input).
            let boundDeviceID: AudioDeviceID?
            if let currentBound = currentInputDeviceID() {
                boundDeviceID = currentBound
            } else if let resolvedDefaultDeviceID {
                boundDeviceID = resolvedDefaultDeviceID
            } else {
                boundDeviceID = nil
                if KalamDiagnosticFlags.verboseAudio { logger.debug("Device ring shrink skipped: bound-device query failed") }
            }
            // Task 0: classify the bound device's transport once per graph build
            // (built-in / usb / bluetooth) so baseline logs are route-filterable.
            let boundTransportTag = AudioTransportTag.label(forDeviceID: boundDeviceID)
            timingMarks.setTransportTag(boundTransportTag)
            if boundTransportTag == "bluetooth" {
                // HFP/SCO streams renegotiate on open — reconfiguring the
                // device ring mid-flip drops tap callbacks (HAL overload).
                // The shrink is a latency lever only; Bluetooth keeps its default.
                if KalamDiagnosticFlags.verboseAudio { logger.debug("Device ring shrink skipped: bluetooth transport (HFP setup protection)") }
            } else if let boundDeviceID {
                let rate = Self.nominalSampleRate(for: boundDeviceID) ?? 48_000
                let requestedFrames = Self.targetRingBufferFrames(sampleRate: rate, transportTag: boundTransportTag) ?? 256
                if let applied = Self.shrinkDeviceRingBuffer(deviceID: boundDeviceID, requestedFrames: requestedFrames) {
                    if KalamDiagnosticFlags.verboseAudio { logger.debug("Device ring buffer applied frames=\(applied, privacy: .public) requested=\(requestedFrames, privacy: .public)") }
                } else {
                    if KalamDiagnosticFlags.verboseAudio { logger.debug("Device ring buffer shrink failed (set or read-back); leaving device default") }
                }
            }

            let inputFormat = input.inputFormat(forBus: 0)
            
            guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0 else {
                throw AudioRecorderError.invalidInputFormat
            }
            
            if KalamDiagnosticFlags.verboseAudio { logger.debug("Input format sampleRate=\(inputFormat.sampleRate, privacy: .public) channels=\(inputFormat.channelCount, privacy: .public)") }
            
            // Prepare engine but don't start it yet - we'll start it when recording begins
            try ObjCExceptionBridge.catching {
                engine.prepare()
            }
            let postPrepareFormat = input.inputFormat(forBus: 0)
            guard postPrepareFormat.channelCount > 0, postPrepareFormat.sampleRate > 0 else {
                throw AudioRecorderError.invalidInputFormat
            }
            if KalamDiagnosticFlags.verboseAudio { logger.debug("Audio engine prepared tapBufferSize=\(self.tapBufferSizeFrames, privacy: .public)") }
            hasBoundInputNode = true
            isPrepared = true
            preparedVoiceProcessing = false
            preparedDeviceKey = deviceKey
            preparedInputDeviceID = preferredInputDeviceID
            preparedBoundDeviceID = boundDeviceID
        }
        syncVoiceIsolationTimingMarks()
    }

    /// Forces the next `prepare()` call to fully rebuild the audio graph
    /// (engine stop, tap removal, device re-bind). Called on CoreAudio device
    /// changes and system wake (microphone recovery after sleep or device change) — without it, prepare() early-returns
    /// on an unchanged device ID and stays bound to a stale device.
    func invalidatePreparedState() {
        preparedStateInvalidated = true
        stoppedGeneration = nil
    }

    /// Whether Apple Voice Processing (`AUVoiceIO`) should run for this transport.
    /// Skips Bluetooth headsets for the same HFP/SCO stability reasons as
    /// `targetRingBufferFrames` and `shouldPrepareAfterDelivery` (see
    /// `VoiceIsolationPolicy.supportsVoiceProcessing(transportTag:)`).
    nonisolated static func supportsVoiceProcessing(transportTag: String?) -> Bool {
        VoiceIsolationPolicy.supportsVoiceProcessing(transportTag: transportTag)
    }

    /// Rate-aware HAL input buffer target (~5-8 ms) for non-Bluetooth devices.
    /// <=24 kHz inputs (e.g. C920 at 16 kHz) use 128 frames (8 ms), cutting ~11 ms
    /// off cold-start first callback vs 256 frames (16 ms) with zero overloads;
    /// >24 kHz inputs (e.g. built-in at 48 kHz) keep 256 frames (5.3 ms).
    nonisolated static func targetRingBufferFrames(sampleRate: Double, transportTag: String) -> UInt32? {
        guard transportTag != "bluetooth", sampleRate > 0 else { return nil }
        return sampleRate <= 24_000 ? 128 : 256
    }

    nonisolated static func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var rate: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr,
              rate > 0 else { return nil }
        return rate
    }

    /// Never re-prepare Bluetooth graphs after delivery: keeping the HFP unit
    /// warm risks disturbing SCO negotiation or route handoff.
    nonisolated static func shouldPrepareAfterDelivery(transportTag: String) -> Bool {
        transportTag != "bluetooth"
    }

    /// K-49 lever (a): shrink the device-level HAL ring so less un-drained
    /// audio sits in the driver at key-up. Best-effort: devices may clamp or
    /// refuse; the APPLIED value is returned after read-back, or nil when the
    /// set failed. Never fatal — recording proceeds either way.
    static func shrinkDeviceRingBuffer(deviceID: AudioDeviceID, requestedFrames: UInt32 = 256) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var requested = requestedFrames
        let setStatus = AudioObjectSetPropertyData(
            deviceID, &addr, 0, nil,
            UInt32(MemoryLayout<UInt32>.size), &requested)
        guard setStatus == noErr else { return nil }
        var applied: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        let getStatus = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &dataSize, &applied)
        guard getStatus == noErr else { return nil }
        return applied
    }

    var isPreparedStateInvalidatedForTesting: Bool { preparedStateInvalidated }
    var attachedSinkFormatForTesting: AudioFormatSignature? { attachedSinkFormat }
    var preparedBoundDeviceIDForTesting: AudioDeviceID? { preparedBoundDeviceID }

    @discardableResult
    func attachSinkNodeForTesting() -> Bool {
        attachSinkNodeIfPossible()
    }
    
    /// On macOS, AUVoiceIO exposes multi-channel discrete formats (e.g. 9ch on
    /// Apple Silicon built-in mic: 3 mic + 6 speaker reference) whose direct
    /// discrete-to-mono AVAudioConverter path outputs silence. Connecting the
    /// sink/tap as mono Float32 at the VP bus sample rate asks AUVoiceIO for
    /// processed mono speech directly.
    nonisolated static func preferredCaptureFormat(
        voiceProcessingEnabled: Bool,
        inputBusFormat: AVAudioFormat,
        outputBusFormat: AVAudioFormat
    ) -> AVAudioFormat {
        guard voiceProcessingEnabled else { return inputBusFormat }
        let rate = outputBusFormat.sampleRate > 0 ? outputBusFormat.sampleRate : inputBusFormat.sampleRate
        guard rate.isFinite, rate > 0,
              let monoFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: rate,
                  channels: 1,
                  interleaved: false
              ) else {
            return outputBusFormat
        }
        return monoFormat
    }

    nonisolated static func shouldAttachSinkBeforePrepare(voiceProcessingEnabled: Bool) -> Bool {
        voiceProcessingEnabled
    }

    nonisolated static func shouldRebuildWholeGraphOnFormatMismatch(
        voiceProcessingEnabled: Bool,
        reason: AudioCaptureFormatValidation.MismatchReason
    ) -> Bool {
        if voiceProcessingEnabled {
            return true
        }
        switch reason {
        case .boundDeviceDiverged, .hardwareSampleRateDiverged, .invalidLiveInputFormat:
            return true
        case .attachedSinkDivergedFromInputBus, .outputBusDivergedFromInputBus, .converterDivergedFromSink:
            return false
        }
    }

    @discardableResult
    private func attachSinkNodeOrThrow() throws -> Bool {
        let sinkFormat = Self.preferredCaptureFormat(
            voiceProcessingEnabled: preparedVoiceProcessing,
            inputBusFormat: engine.inputNode.inputFormat(forBus: 0),
            outputBusFormat: engine.inputNode.outputFormat(forBus: 0)
        )
        let sinkSignature = AudioFormatSignature(sinkFormat)
        guard sinkSignature.isValid else { return false }

        if sinkNode != nil {
            let outputSignature = AudioFormatSignature(engine.inputNode.outputFormat(forBus: 0))
            let mismatch = AudioCaptureFormatValidation.validateLiveCapture(
                attachedFormat: attachedSinkFormat,
                liveInputBusFormat: sinkSignature,
                liveOutputBusFormat: outputSignature,
                hardwareNominalSampleRate: preparedVoiceProcessing ? nil : currentInputDeviceID().flatMap { AudioDeviceDebug.nominalSampleRate(for: $0) },
                converterFormat: exchange.converterFormatInfo,
                expectedDeviceID: preparedInputDeviceID,
                liveBoundDeviceID: currentInputDeviceID()
            )
            if mismatch == nil {
                return true
            }
            logger.warning(
                "Detaching stale AVAudioSinkNode before start attachedRate=\(Int(self.attachedSinkFormat?.sampleRate ?? 0), privacy: .public) liveInputRate=\(Int(sinkSignature.sampleRate), privacy: .public) liveOutputRate=\(Int(outputSignature.sampleRate), privacy: .public)"
            )
            detachCaptureTapOrSink()
            exchange.clearConverterIfIdle()
        }

        if KalamDiagnosticFlags.verboseAudio {
            logger.debug("Attaching AVAudioSinkNode sampleRate=\(sinkFormat.sampleRate, privacy: .public) channels=\(sinkFormat.channelCount, privacy: .public)")
        }
        let sink = AVAudioSinkNode { [weak self] _, frameCount, audioBufferList in
            self?.process(audioBufferList: audioBufferList, frameCount: frameCount, format: sinkFormat)
            return noErr
        }
        do {
            try ObjCExceptionBridge.catching {
                engine.attach(sink)
                engine.connect(engine.inputNode, to: sink, format: sinkFormat)
            }
        } catch {
            if sink.engine != nil {
                engine.disconnectNodeInput(sink)
                engine.detach(sink)
            }
            throw error
        }
        sinkNode = sink
        attachedSinkFormat = sinkSignature

        let prebuilt = exchange.prebuildConverter(
            inputFormat: sinkFormat,
            replaceIfIdle: true
        )
        if KalamDiagnosticFlags.verboseAudio {
            logger.debug("Converter pre-built ok=\(prebuilt, privacy: .public) inputSampleRate=\(sinkFormat.sampleRate, privacy: .public)")
        }
        return true
    }

    @discardableResult
    private func attachSinkNodeIfPossible() -> Bool {
        do {
            return try attachSinkNodeOrThrow()
        } catch {
            logger.warning("AVAudioSinkNode attach failed code=\((error as NSError).code, privacy: .public)")
            return false
        }
    }

    private func installFallbackTapIfNeeded() {
        guard sinkNode == nil, !tapInstalled else { return }
        let tapFormat = Self.preferredCaptureFormat(
            voiceProcessingEnabled: preparedVoiceProcessing,
            inputBusFormat: engine.inputNode.inputFormat(forBus: 0),
            outputBusFormat: engine.inputNode.outputFormat(forBus: 0)
        )
        let tapSignature = AudioFormatSignature(tapFormat)
        guard tapSignature.isValid else { return }
        if KalamDiagnosticFlags.verboseAudio {
            logger.debug("Installing fallback tap sampleRate=\(tapFormat.sampleRate, privacy: .public) channels=\(tapFormat.channelCount, privacy: .public)")
        }
        do {
            try ObjCExceptionBridge.catching {
                engine.inputNode.installTap(onBus: 0, bufferSize: tapBufferSizeFrames, format: tapFormat) { [weak self] (buffer, _) in
                    self?.process(buffer: buffer)
                }
            }
        } catch {
            logger.warning("Fallback tap install failed code=\((error as NSError).code, privacy: .public)")
            return
        }
        tapInstalled = true
        attachedTapFormat = tapSignature

        let prebuilt = exchange.prebuildConverter(
            inputFormat: tapFormat,
            replaceIfIdle: true
        )
        if KalamDiagnosticFlags.verboseAudio {
            logger.debug("Converter pre-built ok=\(prebuilt, privacy: .public) inputSampleRate=\(tapFormat.sampleRate, privacy: .public)")
        }
    }

    struct LiveFormatProbeSnapshot: Sendable {
        let attachedFormat: AudioFormatSignature?
        let liveInputBusFormat: AudioFormatSignature
        let liveOutputBusFormat: AudioFormatSignature?
        let hardwareNominalSampleRate: Double?
        let converterFormat: (sampleRate: Double, channelCount: AVAudioChannelCount)?
        let expectedDeviceID: AudioDeviceID?
        let liveBoundDeviceID: AudioDeviceID?
    }

    struct LiveFormatRecoveryOperations {
        let probe: () -> LiveFormatProbeSnapshot
        let rebuildAndRestart: (_ reason: AudioCaptureFormatValidation.MismatchReason) throws -> Void
        let abortOnPersistentMismatch: () -> Void
    }

    /// Validates post-start capture format consistency and performs a single
    /// stop → detach → rebuild → restart recovery when the live bus/hardware
    /// format diverges from the closed-over sink or converter format.
    func validateLiveCaptureOrRebuild(using operations: LiveFormatRecoveryOperations) throws {
        let initial = operations.probe()
        guard let mismatch = AudioCaptureFormatValidation.validateLiveCapture(
            attachedFormat: initial.attachedFormat,
            liveInputBusFormat: initial.liveInputBusFormat,
            liveOutputBusFormat: initial.liveOutputBusFormat,
            hardwareNominalSampleRate: initial.hardwareNominalSampleRate,
            converterFormat: initial.converterFormat,
            expectedDeviceID: initial.expectedDeviceID,
            liveBoundDeviceID: initial.liveBoundDeviceID
        ) else {
            return
        }

        logger.warning(
            "Post-start format mismatch; rebuilding capture graph attachedRate=\(Int(initial.attachedFormat?.sampleRate ?? 0), privacy: .public) liveInputRate=\(Int(initial.liveInputBusFormat.sampleRate), privacy: .public) liveOutputRate=\(Int(initial.liveOutputBusFormat?.sampleRate ?? 0), privacy: .public) hardwareRate=\(Int(initial.hardwareNominalSampleRate ?? 0), privacy: .public) attachedChannels=\(Int(initial.attachedFormat?.channelCount ?? 0), privacy: .public) liveChannels=\(Int(initial.liveInputBusFormat.channelCount), privacy: .public)"
        )
        do {
            try operations.rebuildAndRestart(mismatch)
        } catch {
            operations.abortOnPersistentMismatch()
            throw error
        }

        let rechecked = operations.probe()
        if AudioCaptureFormatValidation.validateLiveCapture(
            attachedFormat: rechecked.attachedFormat,
            liveInputBusFormat: rechecked.liveInputBusFormat,
            liveOutputBusFormat: rechecked.liveOutputBusFormat,
            hardwareNominalSampleRate: rechecked.hardwareNominalSampleRate,
            converterFormat: rechecked.converterFormat,
            expectedDeviceID: rechecked.expectedDeviceID,
            liveBoundDeviceID: rechecked.liveBoundDeviceID
        ) != nil {
            logger.warning(
                "Post-start format mismatch persisted after rebuild; aborting capture attachedRate=\(Int(rechecked.attachedFormat?.sampleRate ?? 0), privacy: .public) liveInputRate=\(Int(rechecked.liveInputBusFormat.sampleRate), privacy: .public) hardwareRate=\(Int(rechecked.hardwareNominalSampleRate ?? 0), privacy: .public)"
            )
            operations.abortOnPersistentMismatch()
            throw AudioRecorderError.invalidInputFormat
        }
    }

    private func probeLiveCaptureFormat() -> LiveFormatProbeSnapshot {
        if let pinned {
            return LiveFormatProbeSnapshot(
                attachedFormat: nil,
                liveInputBusFormat: AudioFormatSignature(
                    sampleRate: 16_000,
                    channelCount: 1,
                    commonFormat: .pcmFormatFloat32,
                    isInterleaved: false
                ),
                liveOutputBusFormat: nil,
                hardwareNominalSampleRate: nil,
                converterFormat: nil,
                expectedDeviceID: preparedInputDeviceID,
                liveBoundDeviceID: pinned.currentDevice
            )
        }
        let liveBoundID = currentInputDeviceID()
        let liveOutput = AudioFormatSignature(engine.inputNode.outputFormat(forBus: 0))
        let liveInput = preparedVoiceProcessing ? liveOutput : AudioFormatSignature(engine.inputNode.inputFormat(forBus: 0))
        let hardwareRate = preparedVoiceProcessing ? nil : liveBoundID.flatMap { AudioDeviceDebug.nominalSampleRate(for: $0) }
        return LiveFormatProbeSnapshot(
            attachedFormat: attachedSinkFormat ?? attachedTapFormat,
            liveInputBusFormat: liveInput,
            liveOutputBusFormat: liveOutput,
            hardwareNominalSampleRate: hardwareRate,
            converterFormat: exchange.converterFormatInfo,
            expectedDeviceID: preparedInputDeviceID,
            liveBoundDeviceID: liveBoundID
        )
    }

    private func startPinnedInput(
        device: AudioDeviceID,
        maxSamples: Int?,
        cancelled: () -> Bool
    ) throws {
        let input: any LocalMicrophone
        if let ready = idleInput, !preparedStateInvalidated, ready.matches(device) {
            idleInput = nil
            input = ready
        } else {
            dropIdleInput()
            input = try configureInput(device)
        }
        pinned = input
        stoppedGeneration = nil
        boundCaptureDeviceID = nil
        exchange.resetForNewSession(maxSamples: maxSamples)
        timingMarks.beginSession()
        do {
            try input.start(cancelled: cancelled)
            guard input.currentDevice == device, input.running else {
                throw AudioRecorderError.invalidInputFormat
            }
        } catch {
            input.stop()
            pinned = nil
            boundCaptureDeviceID = nil
            exchange.discardCapture(expectedGeneration: captureGeneration)
            throw error
        }
        boundCaptureDeviceID = device
        timingMarks.markEngineStart()
    }

    private func startPreparedRawBackend(
        maxSamples: Int?,
        cancelled: () -> Bool
    ) throws -> AudioDeviceID? {
        try prepare(preferredInputDeviceID: preparedInputDeviceID, preferredUID: preparedDeviceKey)
        if let device = preparedInputDeviceID, idleInput != nil, legacyEngine == nil {
            try startPinnedInput(device: device, maxSamples: maxSamples, cancelled: cancelled)
            return device
        }
        _ = attachSinkNodeIfPossible()
        try ObjCExceptionBridge.catching { try engine.start() }
        return currentInputDeviceID()
    }

    private func startCollecting(
        maxSamples: Int?,
        cancelled: @escaping () -> Bool = { false },
        startVoiceProcessing: (() throws -> AudioDeviceID?)? = nil
    ) throws {
        // microphone recovery after sleep or device change: reset capture state BEFORE touching the engine — the old
        // order (reset at the end) left stale state when engine.start()
        // failed, and the failure was silently swallowed.
        exchange.resetForNewSession(maxSamples: maxSamples)
        timingMarks.beginSession()

        // Prefer AVAudioSinkNode over installTap to receive true HAL render slices
        // (~10 ms) instead of ~90 ms coalesced tap bursts. Always verify an
        // already-attached sink still matches the current input bus format.
        if !tapInstalled && !preparedVoiceProcessing {
            if !attachSinkNodeIfPossible(), KalamDiagnosticFlags.verboseAudio {
                logger.debug("Deferring sink attach: input format not yet valid")
            }
        }

        if legacyEngine?.isRunning != true {
            let expectedDeviceID: AudioDeviceID? = {
                if let preparedInputDeviceID { return preparedInputDeviceID }
                let (def, status) = AudioDeviceDebug.defaultInputDeviceID()
                return (status == noErr && def != kAudioObjectUnknown) ? def : nil
            }()
            let wasStartingVP = preparedVoiceProcessing
            let startOutcome = try AudioVoiceProcessingStartRunner.start(
                wantedVoiceProcessing: wasStartingVP,
                expectedDeviceID: expectedDeviceID,
                startVP: { [self] in
                    if let startVoiceProcessing {
                        return try startVoiceProcessing()
                    }
                    if !tapInstalled {
                        guard try attachSinkNodeOrThrow() else {
                            throw AudioRecorderError.invalidInputFormat
                        }
                    }
                    // AudioVoiceProcessingStartRunner wraps this entire closure.
                    try engine.start()
                    if KalamDiagnosticFlags.verboseAudio { logger.debug("Audio engine started with voice processing") }
                    return currentInputDeviceID()
                },
                tearDownVPForFallback: { [self] in
                    withReconfigureGuard {
                        if legacyEngine?.isRunning == true { legacyEngine?.stop() }
                        detachCaptureTapOrSink()
                        invalidatePreparedState()
                        legacyEngine = nil
                        preparedVoiceProcessing = false
                    }
                },
                recordFallback: { [self] reason in
                    voiceIsolationPolicy.withLock { $0.recordFailure(reason, for: preparedDeviceKey) }
                    syncVoiceIsolationTimingMarks()
                    logger.warning("Voice isolation fell back to raw capture reason=\(reason.rawValue, privacy: .public)")
                },
                startRaw: { [self] in
                    if wasStartingVP {
                        do {
                            return try startPreparedRawBackend(maxSamples: maxSamples, cancelled: cancelled)
                        } catch {
                            throw AudioRecorderError.engineStartFailed(error)
                        }
                    }
                    do {
                        try ObjCExceptionBridge.catching { try engine.start() }
                        if KalamDiagnosticFlags.verboseAudio { logger.debug("Audio engine started for recording") }
                        let liveOutputFormat = engine.inputNode.outputFormat(forBus: 0)
                        let liveInputBusFormat = engine.inputNode.inputFormat(forBus: 0)
                        if KalamDiagnosticFlags.verboseAudio { logger.debug("Live input output format sampleRate=\(liveOutputFormat.sampleRate, privacy: .public) channels=\(liveOutputFormat.channelCount, privacy: .public)") }
                        if KalamDiagnosticFlags.verboseAudio { logger.debug("Live input bus format sampleRate=\(liveInputBusFormat.sampleRate, privacy: .public) channels=\(liveInputBusFormat.channelCount, privacy: .public)") }
                        return currentInputDeviceID()
                    } catch {
                        // One recovery attempt: invalidate the stale graph binding
                        // (sleep/wake, dock reconnect) and retry from a fresh prepare.
                        logger.warning("Audio engine start failed code=\((error as NSError).code, privacy: .public); attempting re-prepare")
                        detachCaptureTapOrSink()
                        invalidatePreparedState()
                        do {
                            let deviceID = try startPreparedRawBackend(maxSamples: maxSamples, cancelled: cancelled)
                            if pinned == nil, KalamDiagnosticFlags.verboseAudio {
                                logger.debug("Audio engine started after re-prepare")
                            }
                            return deviceID
                        } catch {
                            throw AudioRecorderError.engineStartFailed(error)
                        }
                    }
                }
            )
            if case .fellBackToRaw = startOutcome {
                syncVoiceIsolationTimingMarks()
            }
            if pinned != nil {
                if KalamDiagnosticFlags.verboseAudio { logger.debug("Started collecting audio samples via input-only fallback") }
                return
            }
        }

        if sinkNode == nil && !tapInstalled {
            if !attachSinkNodeIfPossible() {
                installFallbackTapIfNeeded()
            }
        }

        // Validate that the started graph's live input/output bus formats,
        // bound hardware nominal rate, closed-over sink format, and converter
        // all agree. If the HAL settled to a different format (e.g. 48 kHz ->
        // 16 kHz across built-in <-> USB switches), rebuild once before
        // committing the session so capture can never run a mismatched resampler.
        try validateLiveCaptureOrRebuild(using: LiveFormatRecoveryOperations(
            probe: { [self] in probeLiveCaptureFormat() },
            rebuildAndRestart: { [self] reason in
                if engine.isRunning {
                    engine.stop()
                }
                detachCaptureTapOrSink()
                exchange.resetForFormatRebuild(maxSamples: maxSamples)
                timingMarks.beginSession()
                if Self.shouldRebuildWholeGraphOnFormatMismatch(
                    voiceProcessingEnabled: preparedVoiceProcessing,
                    reason: reason
                ) {
                    invalidatePreparedState()
                    try prepare(preferredInputDeviceID: preparedInputDeviceID, preferredUID: preparedDeviceKey)
                    if let device = preparedInputDeviceID, idleInput != nil, legacyEngine == nil {
                        try startPinnedInput(device: device, maxSamples: maxSamples, cancelled: cancelled)
                        return
                    }
                }
                if !attachSinkNodeIfPossible() {
                    installFallbackTapIfNeeded()
                }
                try ObjCExceptionBridge.catching { engine.prepare() }
                do {
                    try ObjCExceptionBridge.catching { try engine.start() }
                } catch {
                    throw AudioRecorderError.engineStartFailed(error)
                }
            },
            abortOnPersistentMismatch: { [self] in
                if let input = pinned {
                    input.stop()
                    pinned = nil
                    boundCaptureDeviceID = nil
                }
                if legacyEngine?.isRunning == true {
                    legacyEngine?.stop()
                }
                detachCaptureTapOrSink()
                exchange.discardCapture(expectedGeneration: captureGeneration)
                invalidatePreparedState()
            }
        ))

        if pinned != nil { return }

        // Single success point covers primary start, recovery re-start and an
        // already-running engine alike; latest-wins semantics in the marks box.
        timingMarks.markEngineStart()

        // Read the device bound to this graph on the same worker that starts it.
        let liveDeviceID = currentInputDeviceID()
        boundCaptureDeviceID = liveDeviceID ?? preparedInputDeviceID
        if let liveDeviceID {
            preparedBoundDeviceID = liveDeviceID
        }
        if KalamDiagnosticFlags.verboseAudio { logger.debug("Started collecting audio samples") }
    }

    // MARK: Bounded engine start (main thread must never block on the HAL)

    /// The engine queue owns the graph until a start commits or finishes cleanup.
    var isStartInFlight: Bool { startFlightLock.withLock { activeStart != nil } }

    @MainActor private var preparingForReuse = false
    @MainActor private var activePrepareToken: AnyObject?
    @MainActor private var preparationWaiters: [UUID: Task<Void, Never>] = [:]

    @MainActor var engineIsBusy: Bool { closingInput || preparingForReuse || isStartInFlight }

    enum PrepareOffMainResult<Value: Sendable>: Sendable {
        case completed(Value)
        case failed(Error)
        case busy
        case timedOut
        case cancelled
    }

    private final class BoundedPrepareState<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: PrepareOffMainResult<Value>?
        private var waiter: CheckedContinuation<PrepareOffMainResult<Value>, Never>?
        private var workerFinished = false
        private var released = false

        func wait(_ continuation: CheckedContinuation<PrepareOffMainResult<Value>, Never>) {
            let immediate: PrepareOffMainResult<Value>? = lock.withLock {
                if let result { return result }
                waiter = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }

        @discardableResult
        func resolve(_ proposed: PrepareOffMainResult<Value>) -> Bool {
            let toResume: CheckedContinuation<PrepareOffMainResult<Value>, Never>? = lock.withLock {
                guard result == nil else { return nil }
                result = proposed
                let currentWaiter = waiter
                waiter = nil
                return currentWaiter
            }
            guard let toResume else { return false }
            toResume.resume(returning: proposed)
            return true
        }

        /// Records worker completion and returns `true` if the caller waiter was
        /// already resolved (timeout/cancel) so the worker must schedule an
        /// async `@MainActor` release of `preparingForReuse`.
        func finishWorker(with proposed: PrepareOffMainResult<Value>) -> Bool {
            let outcome: (waiter: CheckedContinuation<PrepareOffMainResult<Value>, Never>?, needsAsyncRelease: Bool) = lock.withLock {
                workerFinished = true
                if result == nil {
                    result = proposed
                    let currentWaiter = waiter
                    waiter = nil
                    return (currentWaiter, false)
                }
                return (nil, !released)
            }
            if let waiter = outcome.waiter {
                waiter.resume(returning: proposed)
            }
            return outcome.needsAsyncRelease
        }

        func markSkippedWorkerFinished() -> Bool {
            lock.withLock {
                workerFinished = true
                return !released
            }
        }

        var isResolved: Bool {
            lock.withLock { result != nil }
        }

        var isWorkerFinished: Bool {
            lock.withLock { workerFinished }
        }

        func claimRelease() -> Bool {
            lock.withLock {
                guard workerFinished, !released else { return false }
                released = true
                return true
            }
        }
    }

    @MainActor
    private func releasePrepareIfClaimed<Value: Sendable>(_ state: BoundedPrepareState<Value>) {
        guard state.claimRelease(), activePrepareToken === state else { return }
        activePrepareToken = nil
        preparingForReuse = false
        let waiters = Array(preparationWaiters.values)
        preparationWaiters.removeAll()
        for timeout in waiters {
            timeout.cancel()
        }
    }

    nonisolated private static func makePrepareDeadlineItem<Value: Sendable>(
        for state: BoundedPrepareState<Value>
    ) -> DispatchWorkItem {
        DispatchWorkItem {
            state.resolve(.timedOut)
        }
    }

    nonisolated private static func enqueuePrepareWork<Value: Sendable>(
        on queue: DispatchQueue,
        state: BoundedPrepareState<Value>,
        work: @escaping @Sendable () throws -> Value,
        onLateFinish: @escaping @Sendable () -> Void
    ) {
        queue.async {
            guard !state.isResolved else {
                if state.markSkippedWorkerFinished() {
                    onLateFinish()
                }
                return
            }
            let proposed: PrepareOffMainResult<Value>
            do {
                proposed = .completed(try work())
            } catch {
                proposed = .failed(error)
            }
            if state.finishWorker(with: proposed) {
                onLateFinish()
            }
        }
    }

    /// Runs stopped-graph preparation work on `engineOpQueue` without blocking `@MainActor`.
    /// On normal completion or failure, `preparingForReuse` is cleared synchronously before
    /// returning so an immediate `startCollectingBounded` sees the slot free. On timeout or
    /// cancellation, `preparingForReuse` stays `true` until the worker block exits.
    @MainActor
    func runOnEngineOpQueue<Value: Sendable>(
        deadline: ContinuousClock.Instant? = nil,
        work: @escaping @Sendable () throws -> Value
    ) async -> PrepareOffMainResult<Value> {
        guard !Task.isCancelled else { return .cancelled }
        guard !engineIsBusy else { return .busy }
        if let deadline, .now >= deadline { return .timedOut }

        let state = BoundedPrepareState<Value>()
        preparingForReuse = true
        activePrepareToken = state

        let deadlineItem: DispatchWorkItem?
        if let deadline {
            let remaining = ContinuousClock.now.duration(to: deadline)
            let ms = remaining.components.seconds * 1_000 + remaining.components.attoseconds / 1_000_000_000_000_000
            let item = Self.makePrepareDeadlineItem(for: state)
            deadlineItem = item
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + .milliseconds(Int(max(0, ms + 1))),
                execute: item
            )
        } else {
            deadlineItem = nil
        }

        let onLateFinish: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                self?.releasePrepareIfClaimed(state)
            }
        }

        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<PrepareOffMainResult<Value>, Never>) in
                state.wait(continuation)
                Self.enqueuePrepareWork(
                    on: engineOpQueue,
                    state: state,
                    work: work,
                    onLateFinish: onLateFinish
                )
            }
        } onCancel: {
            state.resolve(.cancelled)
        }

        deadlineItem?.cancel()
        if state.isWorkerFinished {
            releasePrepareIfClaimed(state)
        }
        return outcome
    }

    private func releaseStart(_ attempt: BoundedAudioStart) {
        startFlightLock.withLock {
            if activeStart === attempt { activeStart = nil }
        }
    }

    @MainActor
    func waitForStartSlot(until deadline: ContinuousClock.Instant) async -> Bool {
        while engineIsBusy {
            // A press can arrive inside prepare(). Wake on completion instead
            // of adding a full abandoned-start poll interval to that press.
            if preparingForReuse {
                guard !Task.isCancelled, .now < deadline else { return false }
                let id = UUID()
                let timeout = Task<Void, Never> { try? await Task.sleep(until: deadline, clock: .continuous) }
                preparationWaiters[id] = timeout
                await withTaskCancellationHandler {
                    await timeout.value
                } onCancel: {
                    timeout.cancel()
                }
                preparationWaiters[id] = nil
                guard !Task.isCancelled, .now < deadline else { return false }
                continue
            }
            guard .now < deadline else { return false }
            do {
                try await Task.sleep(for: .milliseconds(AudioStartPolicy.inFlightWaitPollMs))
            } catch {
                return false
            }
        }
        return !Task.isCancelled
    }

    /// Best-effort liveness probe: can CoreAudio name a default input device?
    /// A failed/unknown answer means the device is already gone (unplug, dock
    /// churn) and the engine start would just park on a dead node — fail
    /// before touching the graph. The query itself can block on a wedged HAL,
    /// which is why it runs off-main inside the bounded window, never on main.
    static func defaultInputDeviceLooksAlive() -> Bool {
        let (deviceID, status) = AudioDeviceDebug.defaultInputDeviceID()
        return status == noErr && deviceID != kAudioObjectUnknown
    }

    private func discardUncommittedStart() {
        if let input = pinned {
            input.stop()
            pinned = nil
            boundCaptureDeviceID = nil
            exchange.discardCapture(expectedGeneration: captureGeneration)
            return
        }
        exchange.discardCapture(expectedGeneration: captureGeneration)
        if legacyEngine?.isRunning == true { legacyEngine?.stop() }
        detachCaptureTapOrSink()
        invalidatePreparedState()
    }

    struct StartOperations: Sendable {
        let start: @Sendable () throws -> Void
        let discard: @Sendable () -> Void
        let scheduleDeadline: @Sendable (@escaping @Sendable () -> Void) -> Void
        var now: @Sendable () -> ContinuousClock.Instant = { .now }
    }

    /// The engine queue retains ownership after a timeout or cancellation.
    /// A successful worker hands ownership to the main actor for the commit.
    @MainActor
    func startCollectingBounded(
        deadline: ContinuousClock.Instant,
        maxSamples: Int? = nil,
        isolatedDevice: AudioDeviceID? = nil,
        operations: StartOperations? = nil,
        onSubmitted: () -> Void = {},
        commit: () -> Bool
    ) async -> AudioStartPolicy.Outcome {
        guard !Task.isCancelled else { return .superseded }
        guard !engineIsBusy, pinned == nil, .now < deadline else { return .timedOut }
        let attempt = BoundedAudioStart()
        startFlightLock.withLock { activeStart = attempt }
        let operations = operations ?? StartOperations(
            start: { [self] in
                if let isolatedDevice {
                    if isPrepared {
                        if legacyEngine != nil {
                            tearDownCurrentEngineAndConverter(replaceEngine: false)
                            legacyEngine = nil
                        }
                        isPrepared = false
                        preparedVoiceProcessing = false
                    }
                    timingMarks.setVoiceProcessingTelemetry(mode: .off, fallbackReason: nil)
                    timingMarks.setTransportTag(transportTag(isolatedDevice))
                }
                let route = isolatedDevice.map(MicrophoneRoute.inputOnly) ??
                    MicrophoneRoute.select(device: preparedInputDeviceID,
                                           transport: timingMarks.snapshot().transportTag,
                                           voiceProcessing: preparedVoiceProcessing)
                if case .inputOnly(let device) = route {
                    try startPinnedInput(device: device, maxSamples: maxSamples, cancelled: { attempt.isResolved })
                    return
                }
                guard Self.defaultInputDeviceLooksAlive() else {
                    throw AudioRecorderError.invalidInputFormat
                }
                try startCollecting(maxSamples: maxSamples, cancelled: { attempt.isResolved })
            },
            discard: { [self] in discardUncommittedStart() },
            scheduleDeadline: { fire in
                let remaining = ContinuousClock.now.duration(to: deadline)
                let ms = remaining.components.seconds * 1_000 + remaining.components.attoseconds / 1_000_000_000_000_000
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(Int(max(0, ms + 1))), execute: fire)
            }
        )

        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                attempt.wait(continuation)
                operations.scheduleDeadline { attempt.resolve(.timedOut) }
                engineOpQueue.async { [self] in
                    guard !attempt.isResolved else {
                        releaseStart(attempt)
                        return
                    }
                    let didThrow: Bool
                    do {
                        try operations.start()
                        didThrow = false
                    } catch {
                        didThrow = true
                    }
                    let proposed: AudioStartPolicy.Outcome = operations.now() >= deadline ? .timedOut : (didThrow ? .failed : .started)
                    if attempt.resolve(proposed) != .started {
                        operations.discard()
                        releaseStart(attempt)
                    }
                }
                // Primary work is already queued. Only schedule independent work here.
                if !Task.isCancelled { onSubmitted() }
            }
        } onCancel: {
            attempt.resolve(.superseded)
        }

        guard outcome == .started else { return outcome }
        guard !Task.isCancelled, commit() else {
            engineOpQueue.async { [self] in
                operations.discard()
                releaseStart(attempt)
            }
            return .superseded
        }
        releaseStart(attempt)
        return .started
    }

    /// A single cancellation handle owns the wait, pinned teardown and handoff.
    /// Create it outside MainActor so UI work cannot delay the first ring read.
    nonisolated func startDrain(
        generation: Int, config: PostRollDecision.Config?, segmentEstimateMs: Int,
        trace: CaptureDrainTrace?, backupCoverageMs: Int? = nil,
        complete: @escaping @MainActor @Sendable (CapturedPCM, Bool) async -> CapturedPCM
    ) -> Task<CapturedPCM, Never> {
        trace?.mark { $0.submitted = .now }
        return Task(priority: .userInitiated) { [self] in
            // Scan long captures on the drain worker, never in the hotkey handler.
            let pollBackup = backupCoverageMs.map {
                needsBackupPostRoll(generation: generation, expectedMs: $0)
            } ?? false
            let samples: [Float]
            if let config, !pollBackup {
                samples = await stopWithEarlyExit(
                    pinnedGeneration: generation, config: config,
                    segmentEstimateMs: segmentEstimateMs, trace: trace
                )
            } else {
                trace?.mark { $0.entered = .now }
                samples = await finishStop(expectedGeneration: generation, trace: pollBackup ? nil : trace)
            }
            return await complete(CapturedPCM(samples), pollBackup)
        }
    }

    // Post-roll capture is applied before stopping and fetching samples.
    // Convenience async wrapper (test seam): pins the generation at call time,
    // sleeps the post-roll, then finishes THAT session. Production callers
    // capture the generation before any suspension and call `finishStop`.
    func stopAndFetchSamples(postRollMs: Int = 200) async -> [Float] {
        let generation = captureGeneration
        let delayMs = max(0, min(500, postRollMs))
        if delayMs > 0 {
            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
        }
        return await finishStop(expectedGeneration: generation)
    }

    @MainActor
    private func stopEngineIfStillIdle(expectedGeneration: Int) {
        guard !engineIsBusy, captureGeneration == expectedGeneration else { return }
        if legacyEngine?.isRunning == true {
            let stopStart = ContinuousClock.now
            legacyEngine?.stop()
            stoppedGeneration = expectedGeneration
            let stopElapsed = stopStart.duration(to: .now).millisecondsDouble
            if KalamDiagnosticFlags.verboseAudio {
                logger.debug("Audio engine stopped stopMs=\(Int(stopElapsed), privacy: .public)")
            }
        }
    }

    /// On macOS, AUHAL binds input on element 0 whereas AUVoiceIO binds output
    /// on element 0 and input on element 1.
    nonisolated static func devicePropertyElement(voiceProcessingEnabled: Bool) -> AudioUnitElement {
        voiceProcessingEnabled ? 1 : 0
    }

    private static func currentInputDeviceID(of engine: AVAudioEngine, voiceProcessingEnabled: Bool = false) -> AudioDeviceID? {
        guard let unit = engine.inputNode.audioUnit else { return nil }
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let element = Self.devicePropertyElement(voiceProcessingEnabled: voiceProcessingEnabled)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                   element, &device, &size) == noErr, device != kAudioObjectUnknown else { return nil }
        return device
    }


    private func currentInputDeviceID() -> AudioDeviceID? {
        Self.currentInputDeviceID(of: engine, voiceProcessingEnabled: preparedVoiceProcessing)
    }
    /// Reallocate render resources once for the graph stopped by this capture.
    /// Never rebuild a graph, change device settings or start input here.
    @MainActor
    func prepareAfterDelivery(expectedGeneration: Int) async {
        guard !Task.isCancelled, !engineIsBusy, stoppedGeneration == expectedGeneration,
              captureGeneration == expectedGeneration, isPrepared, !preparedStateInvalidated,
              Self.shouldPrepareAfterDelivery(transportTag: timingMarks.snapshot().transportTag),
              let device = boundCaptureDeviceID, preparedInputDeviceID == device else { return }
        stoppedGeneration = nil
        await prepareStoppedGraph(validate: { [self] in
            guard !engine.isRunning,
                  AudioDeviceMonitor.deviceIsAlive(device) == true,
                  currentInputDeviceID() == device,
                  AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return false }
            if let attached = attachedSinkFormat ?? attachedTapFormat {
                let liveOutput = AudioFormatSignature(engine.inputNode.outputFormat(forBus: 0))
                let liveInput = preparedVoiceProcessing ? liveOutput : AudioFormatSignature(engine.inputNode.inputFormat(forBus: 0))
                let hardwareRate = preparedVoiceProcessing ? nil : AudioDeviceDebug.nominalSampleRate(for: device)
                if AudioCaptureFormatValidation.validateLiveCapture(
                    attachedFormat: attached,
                    liveInputBusFormat: liveInput,
                    liveOutputBusFormat: liveOutput,
                    hardwareNominalSampleRate: hardwareRate,
                    converterFormat: exchange.converterFormatInfo,
                    expectedDeviceID: device,
                    liveBoundDeviceID: device
                ) != nil {
                    return false
                }
            }
            return true
        }, prepare: { [self] in
            do { try ObjCExceptionBridge.catching { engine.prepare() } }
            catch { invalidatePreparedState() }
        })
    }

    /// Once AVAudioEngine.prepare() begins it cannot be interrupted. Keep
    /// exclusive ownership through its return even if the caller cancels.
    @MainActor
    func prepareStoppedGraph(validate: @escaping @Sendable () -> Bool,
                             prepare: @escaping @Sendable () -> Void) async {
        guard !Task.isCancelled, !engineIsBusy else { return }
        preparingForReuse = true
        defer {
            preparingForReuse = false
            for timeout in preparationWaiters.values { timeout.cancel() }
        }
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                engineOpQueue.async {
                    defer { continuation.resume() }
                    guard cancelled.withLock({ !$0 }), validate(),
                          cancelled.withLock({ !$0 }) else { return }
                    prepare()
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private static func countNonZeroSamples(_ samples: [Float]) -> Int {
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return 0 }

            let threshold: Float = 0.0001
            let thresholds = SIMD4<Float>(repeating: threshold)
            let vectorEnd = buffer.count - buffer.count % 4
            var counts = SIMD4<UInt64>.zero
            for offset in stride(from: 0, to: vectorEnd, by: 4) {
                let lanes = UnsafeRawPointer(base + offset).loadUnaligned(as: SIMD4<Float>.self)
                // Ordered comparisons preserve abs(sample) > threshold for NaNs and threshold ties.
                let mask = (lanes .> thresholds) .| (lanes .< -thresholds)
                let increments = SIMD4<UInt32>.zero.replacing(with: 1, where: mask)
                counts &+= SIMD4<UInt64>(truncatingIfNeeded: increments)
            }

            var count = Int(counts.wrappedSum())
            for offset in vectorEnd..<buffer.count where abs(buffer[offset]) > threshold {
                count += 1
            }
            return count
        }
    }

    /// Synchronous stop critical section. Call on the main thread (production
    /// callers are MainActor-inherited tasks). Contains NO suspension points,
    /// so a newer session cannot start between the staleness check and the
    /// capture drain — a stop that was superseded by a rapid re-record returns
    /// empty WITHOUT touching the newer session's buffers or engine.
    @MainActor
    func finishStop(expectedGeneration: Int, deferEngineStop: Bool = false, trace: CaptureDrainTrace? = nil, reuseInput: Bool = true) -> [Float] {
        finishStop(expectedGeneration: expectedGeneration, deferEngineStop: deferEngineStop,
                   trace: trace, ifCallbacksEqual: nil, reuseInput: reuseInput) ?? []
    }

    @MainActor
    private func finishStop(expectedGeneration: Int, deferEngineStop: Bool,
                            trace: CaptureDrainTrace?, ifCallbacksEqual count: Int?,
                            reuseInput: Bool = true) -> [Float]? {
        guard !engineIsBusy, captureGeneration == expectedGeneration else {
            if KalamDiagnosticFlags.verboseAudio { logger.debug("Stop superseded by a newer capture session; skipping teardown") }
            return []
        }

        let finishing = trace == nil ? nil : ContinuousClock.now
        let visitCPU = trace == nil ? 0 : clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        guard var out = exchange.stopCapture(expectedGeneration: expectedGeneration,
                                             ifCallbacksEqual: count, trace: trace) else {
            trace?.recordVisit(finishing, cpu: visitCPU, accepted: false)
            return nil
        }
        trace?.recordVisit(finishing, cpu: visitCPU, accepted: true)
        defer { trace?.mark { $0.finished = .now } }

        // Fold in buffers the render thread deferred while a consumer held the
        // capture lock (lossless capture, 2026-10-02). Without this they would
        // be dropped at session end — the tail of a fast dictation is exactly
        // when the waveform poll is most likely to collide.
        var deferred = exchange.drainDeferredChunks(expectedGeneration: expectedGeneration)
        trace?.mark { [count = deferred.count] in $0.deferredFrames = count }
        if !deferred.isEmpty {
            if KalamDiagnosticFlags.verboseAudio { logger.debug("Recovered deferred buffers samples=\(deferred.count, privacy: .public) durationMs=\(Int(Double(deferred.count) / 16_000.0 * 1000), privacy: .public)") }
        }

        // Drain any residual frames from the converter (resampler tail) and reset it
        // now that `stopCapture` has set `collecting = false`.
        var drainedTail = exchange.drainConverterRemainder(expectedGeneration: expectedGeneration)
        trace?.mark { [count = drainedTail.count] in $0.converterFrames = count }
        if !drainedTail.isEmpty {
            if KalamDiagnosticFlags.verboseAudio { logger.debug("Drained converter tail samples=\(drainedTail.count, privacy: .public) durationMs=\(Int(Double(drainedTail.count) / 16_000.0 * 1000), privacy: .public)") }
        }

        AudioCaptureExchange.ensureSecureCapacity(out.count + deferred.count + drainedTail.count, for: &out)
        out.append(contentsOf: deferred)
        deferred.secureZero()
        out.append(contentsOf: drainedTail)
        drainedTail.secureZero()

        let durationMs = out.isEmpty ? 0 : Int(Double(out.count) / 16_000.0 * 1000)
        let (callbacks, dropped) = exchange.stats()
        if KalamDiagnosticFlags.verboseAudio { logger.debug("Stopped collecting samples=\(out.count, privacy: .public) durationMs=\(durationMs, privacy: .public) callbacks=\(callbacks, privacy: .public) dropped=\(dropped, privacy: .public)") }

        // Count the final PCM, including both drains, without adding work to the render callback.
        let nonZeroCount = Self.countNonZeroSamples(out)
        if KalamDiagnosticFlags.verboseAudio { logger.debug("Audio sample summary nonZeroSamples=\(nonZeroCount, privacy: .public) totalSamples=\(out.count, privacy: .public)") }
        setLastCaptureStats(CaptureStats(
            sampleCount: out.count, durationMs: durationMs,
            callbacks: callbacks, dropped: dropped,
            nonZeroCount: nonZeroCount))

        // Stop the engine on the main thread to turn off the microphone indicator.
        // When `deferEngineStop` is true (early-exit path), schedule teardown on
        // the next MainActor turn so AudioPreparation + ASR start immediately.
        if pinned != nil {
            closeInput(reuse: reuseInput)
        } else if deferEngineStop {
            if legacyEngine?.isRunning == true {
                closingInput = true
                engineOpQueue.async { [self] in
                    let stopStart = ContinuousClock.now
                    if self.legacyEngine?.isRunning == true {
                        self.legacyEngine?.stop()
                        self.stoppedGeneration = expectedGeneration
                        let stopElapsed = stopStart.duration(to: .now).millisecondsDouble
                        if KalamDiagnosticFlags.verboseAudio {
                            self.logger.debug("Audio engine stopped stopMs=\(Int(stopElapsed), privacy: .public)")
                        }
                    }
                    Task { @MainActor [weak self] in self?.closingInput = false }
                }
            }
        } else {
            stopEngineIfStillIdle(expectedGeneration: expectedGeneration)
        }
        return out
    }

    /// Live tap-callback count for the mid-hold stall watchdog. Consumer
    /// side; mirrors `stats().callbacks` without the drop counter.
    func publishedCallbackCount() -> Int {
        exchange.stats().callbacks
    }

    func usableBackupCallbacks(expectedGeneration: Int) -> Int {
        guard capturedSampleCount(expectedGeneration: expectedGeneration) > 0 else { return 0 }
        let stats = exchange.stats()
        return stats.dropped == 0 ? stats.callbacks : 0
    }

    /// Ring read-back helper: estimate room SNR from the recent waveform
    /// ring (256 ms capacity). Best-effort: empty ring → 0 dB. Pure via
    /// `PostRollDecision.estimatedSNR`. Never logs content.
    func estimateRoomSNR(expectedGeneration: Int) -> Float {
        guard var snapshot = recentRingSnapshot(expectedGeneration: expectedGeneration) else { return 0 }
        defer { snapshot.samples.secureZero() }
        return PostRollDecision.estimatedSNR(samples: snapshot.samples, sampleRate: 16_000)
    }

    /// K-49: adaptive post-roll with energy-polled early exit. Polls the
    /// trailing buffer every `config.pollIntervalMs`; finishes as soon as the
    /// tail reads silent for `requiredSilentPolls` consecutive polls AND the
    /// minimum elapsed, or at the ceiling, whichever comes first. The
    /// generation was pinned by the CALLER before the first suspension; the
    /// final teardown is the same `finishStop` critical section the fixed
    /// sleep used, so rapid-re-record staleness semantics are unchanged.
    ///
    /// Task 3 (K-54): when `config.extensionPolicy == .snrAware`, the ceiling
    /// and quiet gate extend per estimated room SNR and segment duration.
    /// `segmentEstimateMs` is required for the relative cap; when nil the
    /// policy falls back to the fixed path (backward compat for tests).
    func stopWithEarlyExit(pinnedGeneration: Int, config: PostRollDecision.Config, segmentEstimateMs: Int? = nil,
                           trace: CaptureDrainTrace? = nil, reuseInput: Bool = true) async -> [Float] {
        trace?.mark { $0.entered = .now }
        setLastPostRollDiagnostics(.empty)
        struct SNRPollingContext {
            let constants: PostRollDecision.ExtensionConstants
            let segmentMs: Int
            let snrDb: Float
            let isBluetooth: Bool
            var creditedQuietMs: Int
            var effectiveMinMs: Int
            var minPostKeyUpChecks: Int
        }

        var lastObservedCallbacks = exchange.stats().callbacks
        var lastAnalyzedCallbacks = lastObservedCallbacks

        var keyUpSnrDb = 0
        var keyUpQuietMs = 0

        // SNR-aware path needs both a policy and a segment estimate to compute
        // the per-segment relative cap. Fall back to the fixed loop otherwise.
        var snrContext: SNRPollingContext? = {
            guard case .snrAware(let c) = config.extensionPolicy, let segmentMs = segmentEstimateMs else { return nil }
            let ringAnalysis: PostRollDecision.KeyUpRingAnalysis
            if var snapshot = recentRingSnapshot(expectedGeneration: pinnedGeneration) {
                lastAnalyzedCallbacks = max(lastAnalyzedCallbacks, snapshot.callbackCount)
                ringAnalysis = PostRollDecision.analyzeRingAtKeyUp(
                    samples: snapshot.samples,
                    sampleRate: 16_000,
                    floorMarginDb: c.floorMarginDb,
                    sessionPeakDb: snapshot.sessionPeakDb
                )
                snapshot.samples.secureZero()
            } else {
                ringAnalysis = PostRollDecision.KeyUpRingAnalysis(snrDb: 0, trailingQuietMs: 0)
            }
            setLastPostRollSNR(ringAnalysis.snrDb)
            keyUpSnrDb = Int(ringAnalysis.snrDb.rounded())
            keyUpQuietMs = ringAnalysis.trailingQuietMs
            let isBluetooth = timingMarks.snapshot().transportTag == "bluetooth"
            let credit = PostRollDecision.preKeyUpCredit(
                config: config,
                snrDb: ringAnalysis.snrDb,
                trailingQuietMs: ringAnalysis.trailingQuietMs,
                isBluetooth: isBluetooth
            )
            let mode = ringAnalysis.snrDb < c.trustSnrDb ? "snrAware-low" : "snrAware-trusted"
            if KalamDiagnosticFlags.verboseAudio { logger.debug("PostRoll SNR-aware start snrDb=\(ringAnalysis.snrDb, privacy: .public) mode=\(mode, privacy: .public) segmentEstimateMs=\(segmentMs, privacy: .public) minMs=\(credit.effectiveMinMs, privacy: .public) creditedQuietMs=\(credit.creditedQuietMs, privacy: .public) maxMs=\(config.maxMs, privacy: .public) effectiveMaxMs=\(PostRollDecision.effectiveMaxMs(config: config, segmentEstimateMs: segmentMs, snrDb: ringAnalysis.snrDb), privacy: .public)") }
            return SNRPollingContext(
                constants: c,
                segmentMs: segmentMs,
                snrDb: ringAnalysis.snrDb,
                isBluetooth: isBluetooth,
                creditedQuietMs: credit.creditedQuietMs,
                effectiveMinMs: credit.effectiveMinMs,
                minPostKeyUpChecks: credit.minPostKeyUpChecks
            )
        }()
        if snrContext == nil {
            setLastPostRollSNR(0)
            if KalamDiagnosticFlags.verboseAudio { logger.debug("PostRoll fixed start minMs=\(config.minMs, privacy: .public) maxMs=\(config.maxMs, privacy: .public) pollMs=\(config.pollIntervalMs, privacy: .public) requiredSilentPolls=\(config.requiredSilentPolls, privacy: .public)") }
        }

        #if DEBUG
        let feed = syntheticPostRoll.withLock { slot in
            defer { slot = nil }
            return slot
        }
        await feed?()
        #endif
        let maxMs = snrContext.map {
            PostRollDecision.effectiveMaxMs(config: config, segmentEstimateMs: $0.segmentMs, snrDb: $0.snrDb)
        } ?? config.maxMs
        let start = ContinuousClock.now
        trace?.mark { $0.polling = start }
        var awaitingFresh = trace != nil
        var quietSince: ContinuousClock.Instant? = (snrContext?.creditedQuietMs ?? 0) > 0 ? start : nil
        var postKeyUpQuietChecks = 0
        var consecutiveSilent = 0
        var pollCount = 0
        var quietResetCount = 0
        var lastTailFloorDb = -120
        var lastTailMaxDb = -120
        var exitedByMax = false
        var lastElapsedMs = 0
        var quietCapture: [Float]?
        while true {
            await exchange.waitForNextBufferOrTimeout(
                afterCallbackCount: lastObservedCallbacks,
                timeoutNanoseconds: config.minIntervalNanos
            )
            if Task.isCancelled { break }
            pollCount += 1
            let now = ContinuousClock.now
            let elapsedMs = Int(start.duration(to: now).millisecondsDouble)
            lastElapsedMs = elapsedMs
            let observed = exchange.stats().callbacks
            if awaitingFresh && observed > lastObservedCallbacks {
                trace?.mark { $0.fresh = now }
                awaitingFresh = false
            }
            lastObservedCallbacks = observed
            let done: Bool
            if elapsedMs >= maxMs {
                exitedByMax = true
                done = true
            } else if var snapshot = exchange.freshWaveform(
                sampleCount: 960,
                expectedGeneration: pinnedGeneration,
                afterCallbackCount: lastAnalyzedCallbacks
            ) {
                lastAnalyzedCallbacks = snapshot.callbackCount
                defer { snapshot.samples.secureZero() }
                done = evaluateTail(snapshot.samples, now: now, elapsedMs: elapsedMs)
            } else {
                // Timer wakeups and contended reads contribute no silence evidence.
                // The fixed policy also supports a time-only stop at its minimum.
                done = snrContext == nil && config.requiredSilentPolls == 0 && elapsedMs >= config.minMs
            }
            if done {
                trace?.mark { $0.decided = .now; if $0.firstDecision == nil { $0.firstDecision = $0.decided } }
                // MainActor may have been busy for several callbacks. Only commit
                // silence if the analyzed tail still belongs to the latest buffer.
                // A retry keeps the original start and ceiling. Never defer a cap.
                if !exitedByMax && (snrContext != nil || config.requiredSilentPolls > 0) {
                    quietCapture = await finishStop(
                        expectedGeneration: pinnedGeneration, deferEngineStop: true,
                        trace: trace, ifCallbacksEqual: lastAnalyzedCallbacks, reuseInput: reuseInput
                    )
                    if quietCapture == nil {
                        trace?.mark { $0.quietRetries += 1 }
                        continue
                    }
                }
                let totalMs = Int(start.duration(to: .now).millisecondsDouble)
                if KalamDiagnosticFlags.verboseAudio {
                    if let snr = snrContext {
                        let mode = snr.snrDb < snr.constants.trustSnrDb ? "snrAware-low" : "snrAware-trusted"
                        logger.debug("PostRoll SNR-aware done totalMs=\(totalMs, privacy: .public) polls=\(pollCount, privacy: .public) consecutiveSilent=\(consecutiveSilent, privacy: .public) snrDb=\(snr.snrDb, privacy: .public) mode=\(mode, privacy: .public) cancelled=\(Task.isCancelled, privacy: .public)")
                    } else {
                        logger.debug("PostRoll fixed done totalMs=\(totalMs, privacy: .public) polls=\(pollCount, privacy: .public) consecutiveSilent=\(consecutiveSilent, privacy: .public) cancelled=\(Task.isCancelled, privacy: .public)")
                    }
                }
                break
            }
        }
        if Task.isCancelled && quietCapture == nil { trace?.mark { $0.decided = .now; if $0.firstDecision == nil { $0.firstDecision = $0.decided } } }
        let exitReason: PostRollDecision.ExitReason
        if Task.isCancelled {
            exitReason = .cancelled
        } else if let snr = snrContext {
            if exitedByMax || lastElapsedMs >= maxMs {
                exitReason = maxMs >= snr.constants.absoluteCapMs ? .absoluteCap : .relativeCap
            } else {
                exitReason = .quietSettled
            }
        } else {
            exitReason = (exitedByMax || lastElapsedMs >= maxMs) ? .fixedCap : .fixedMin
        }
        setLastPostRollDiagnostics(PostRollDecision.Diagnostics(
            exitReason: exitReason,
            keyUpSnrDb: keyUpSnrDb,
            keyUpQuietMs: keyUpQuietMs,
            tailFloorDb: lastTailFloorDb,
            tailMaxDb: lastTailMaxDb,
            quietResetCount: quietResetCount
        ))
        if let quietCapture { return quietCapture }
        return await finishStop(expectedGeneration: pinnedGeneration, deferEngineStop: true, trace: trace, reuseInput: reuseInput)

        func evaluateTail(_ tail: [Float], now: ContinuousClock.Instant, elapsedMs: Int) -> Bool {
            if var snr = snrContext {
                let tailStatus = PostRollDecision.analyzeTail(
                    samples: tail, sampleRate: 16_000, floorMarginDb: snr.constants.floorMarginDb
                )
                lastTailFloorDb = Int(tailStatus.floorDb.rounded())
                lastTailMaxDb = Int(tailStatus.maxWindowDb.rounded())
                if tailStatus.isSilent && !tailStatus.isSpeechLike {
                    postKeyUpQuietChecks += 1
                    if quietSince == nil {
                        quietSince = PostRollDecision.quietStartAfterTailClear(
                            now: now, start: start, tailSampleCount: tail.count, sampleRate: 16_000
                        )
                    }
                    consecutiveSilent += 1
                } else {
                    postKeyUpQuietChecks = 0
                    quietSince = nil
                    consecutiveSilent = 0
                    quietResetCount += 1
                    // Trailing speech arrived after key-up — revoke any pre-key-up
                    // credit so the full uncredited quiet window protects the tail.
                    snr.creditedQuietMs = 0
                    snr.effectiveMinMs = config.minMs
                    snr.minPostKeyUpChecks = config.requiredSilentPolls
                    snrContext = snr
                }
                let continuousQuietMs = quietSince.map { snr.creditedQuietMs + Int($0.duration(to: now).millisecondsDouble) } ?? 0
                return PostRollDecision.shouldFinishWithSilenceDuration(
                    config: config,
                    segmentEstimateMs: snr.segmentMs,
                    snrDb: snr.snrDb,
                    elapsedMs: elapsedMs,
                    continuousQuietMs: continuousQuietMs,
                    postKeyUpQuietChecks: postKeyUpQuietChecks,
                    tailIsSpeechLike: tailStatus.isSpeechLike,
                    effectiveMinMs: snr.effectiveMinMs,
                    minPostKeyUpChecks: snr.minPostKeyUpChecks,
                    tailMaxWindowDb: tailStatus.maxWindowDb,
                    isBluetooth: snr.isBluetooth
                )
            } else {
                let isSilent = PostRollDecision.tailIsSilent(samples: tail, sampleRate: 16_000)
                consecutiveSilent = isSilent ? consecutiveSilent + 1 : 0
                return PostRollDecision.shouldFinish(
                    config: config, elapsedMs: elapsedMs, consecutiveSilentPolls: consecutiveSilent
                )
            }
        }
    }

    /// Test-only: activate capture state without touching the audio engine
    /// (the test host has no microphone input device, so AVAudioEngine input
    /// graph construction asserts — the app's onboarding guarantees one in
    /// production). Mirrors the state portion of `startCollecting()`.
    func beginCollectingForTesting(maxSamples: Int? = nil) {
        exchange.resetForNewSession(maxSamples: maxSamples)
        timingMarks.beginSession()
    }

    @MainActor
    func discardInput(expectedGeneration: Int, reuseInput: Bool = true) {
        guard !engineIsBusy, captureGeneration == expectedGeneration else { return }
        if pinned != nil {
            closeInput(discard: expectedGeneration, reuse: reuseInput)
        } else {
            exchange.discardCapture(expectedGeneration: expectedGeneration)
        }
    }

    func discardBufferedCapture() {
        exchange.discardCapture(expectedGeneration: captureGeneration)
    }

    #if DEBUG
    let syntheticPostRoll = OSAllocatedUnfairLock<(@MainActor @Sendable () async -> Void)?>(initialState: nil)

    var hasBufferedAudioForTesting: Bool {
        exchange.hasBufferedAudioForTesting
    }

    var hasLegacyEngineForTesting: Bool {
        legacyEngine != nil
    }
    #endif
    
    /// Render-thread entry point (installTap callback). Never blocks — the
    /// publish path try-locks and drops (and counts) on contention (render-thread audio lock fix).
    /// Internal for testability (KalamTests drives it with synthetic buffers).
    @discardableResult
    func process(buffer: AVAudioPCMBuffer) -> Bool {
        // Subsequent callbacks only read the atomic first-buffer flag.
        timingMarks.markFirstBufferIfNeeded()
        return exchange.publish(buffer)
    }

    @discardableResult
    func process(
        audioBufferList: UnsafePointer<AudioBufferList>,
        frameCount: AVAudioFrameCount,
        format: AVAudioFormat
    ) -> Bool {
        timingMarks.markFirstBufferIfNeeded()
        return exchange.publish(audioBufferList: audioBufferList, frameCount: frameCount, format: format)
    }

    func capturedSampleCount(expectedGeneration: Int) -> Int {
        exchange.capturedSampleCount(expectedGeneration: expectedGeneration)
    }

    func snapshotCapturedSamples(expectedGeneration: Int) -> [Float]? {
        exchange.snapshotSamples(expectedGeneration: expectedGeneration)
    }

    func snapshotCapturedSamples(expectedGeneration: Int, range: Range<Int>) -> [Float]? {
        exchange.snapshotSamples(expectedGeneration: expectedGeneration, range: range)
    }

    func recentRingSnapshot(
        expectedGeneration: Int,
        afterCallbackCount: Int? = nil
    ) -> AudioCaptureExchange.WaveformSnapshot? {
        exchange.freshWaveform(
            sampleCount: exchange.recentWaveformCapacity,
            expectedGeneration: expectedGeneration,
            afterCallbackCount: afterCallbackCount
        )
    }

    func waitForNextBufferOrTimeout(afterCallbackCount: Int, timeoutNanoseconds: UInt64) async {
        await exchange.waitForNextBufferOrTimeout(
            afterCallbackCount: afterCallbackCount,
            timeoutNanoseconds: timeoutNanoseconds
        )
    }

    func recentWaveform(sampleCount: Int = 512) -> [Float] {
        exchange.waveform(sampleCount: sampleCount)
    }

    deinit {
        idleInput?.stop()
        pinned?.stop()
        if let observer = configChangeObserverLock.withLock({ () -> NSObjectProtocol? in
            configChangeObserverGeneration &+= 1
            let old = configChangeObserver
            configChangeObserver = nil
            return old
        }) {
            NotificationCenter.default.removeObserver(observer)
        }
        legacyEngine?.stop()
        detachCaptureTapOrSink()
        if KalamDiagnosticFlags.verboseAudio { logger.debug("AudioRecorder deinitialized; engine stopped and sink/tap removed") }
    }
}

#if DEBUG
extension AudioRecorder {
    func selectInputForTesting(_ device: AudioDeviceID, transport: String) {
        preparedInputDeviceID = device
        timingMarks.setTransportTag(transport)
    }

    func setTransportTagForTesting(_ tag: String) {
        timingMarks.setTransportTag(tag)
    }

    func seedActiveVoiceIsolationDeviceForTesting(_ deviceKey: String?) {
        voiceIsolationPolicy.withLock { _ = $0.resolveDesiredPath(for: deviceKey) }
        preparedDeviceKey = deviceKey
        preparedVoiceProcessing = true
        syncVoiceIsolationTimingMarks()
    }

    func clearPreparedStateInvalidationForTesting() {
        preparedStateInvalidated = false
    }

    func performWithReconfigureGuardForTesting(_ body: () -> Void) {
        withReconfigureGuard(body)
    }

    func seedPreparedVoiceProcessingForTesting(deviceID: AudioDeviceID, deviceKey: String, transport: String) {
        voiceIsolationPolicy.withLock {
            $0.setEnabled(true)
            _ = $0.resolveDesiredPath(for: deviceKey, transportTag: transport)
        }
        preparedInputDeviceID = deviceID
        preparedBoundDeviceID = deviceID
        preparedDeviceKey = deviceKey
        preparedVoiceProcessing = true
        isPrepared = true
        preparedStateInvalidated = false
        timingMarks.setTransportTag(transport)
        syncVoiceIsolationTimingMarks()
    }

    func startCollectingWithVoiceProcessingStartForTesting(
        maxSamples: Int? = nil,
        startVoiceProcessing: @escaping () throws -> AudioDeviceID?
    ) throws {
        try startCollecting(maxSamples: maxSamples, startVoiceProcessing: startVoiceProcessing)
    }
}
#endif
