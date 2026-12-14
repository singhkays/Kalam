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

/// Decides whether `prepare()` must rebuild the audio graph. Extracted from
/// `AudioRecorder.prepare` so the early-return logic is headless-testable
/// (microphone recovery after sleep or device change; the test host cannot touch `engine.inputNode`).
enum AudioPrepareDecision {
    static func shouldReconfigure(
        isPrepared: Bool,
        lastDeviceID: AudioDeviceID?,
        preferredDeviceID: AudioDeviceID?,
        invalidated: Bool
    ) -> Bool {
        !(isPrepared && lastDeviceID == preferredDeviceID && !invalidated)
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

final class AudioRecorder: @unchecked Sendable {
    private let logger = Logger(subsystem: "singhkays.Kalam", category: "AudioRecorder")
    private var engine = AVAudioEngine()
    private var isPrepared = false
    private var tapInstalled = false
    private var sinkNode: AVAudioSinkNode?
    private var boundCaptureDeviceID: AudioDeviceID?

    @MainActor
    var captureInputDeviceID: AudioDeviceID? { boundCaptureDeviceID }

    @MainActor
    var captureEngineIsRunning: Bool { !engineIsBusy && engine.isRunning }

    private var preparedInputDeviceID: AudioDeviceID?
    private var preparedStateInvalidated = false
    private var stoppedGeneration: Int?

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
            engine.disconnectNodeInput(sink)
            engine.detach(sink)
            sinkNode = nil
        }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }

    private func tearDownCurrentEngineAndConverter() {
        stoppedGeneration = nil
        if engine.isRunning {
            engine.stop()
        }
        detachCaptureTapOrSink()
        exchange.withExclusiveAccess { state in
            state.converter = nil
            state.converterInputSampleRate = 0
            state.converterInputChannelCount = 0
        }
    }

    /// - Parameter preferredUID: pre-resolved device UID from the caller (K-61).
    ///   When provided, the pool is consulted with zero extra CoreAudio
    ///   enumerations; when nil, falls back to resolving from the device ID
    ///   (one enumeration, old behavior).
    func prepare(preferredInputDeviceID: AudioDeviceID?, preferredUID: String? = nil, warmPool: WarmEnginePool? = nil) throws {
        // Track 2A: steady-state same-device presses reuse the already-prepared
        // graph (preserving attached AVAudioSinkNode + prebuilt AVAudioConverter)
        // without consuming the warm pool spare or scheduling a background
        // CoreAudio rebuild on every session. The pool spare is reserved for
        // first prepare, device switches, sleep/wake, or invalidations.
        if !AudioPrepareDecision.shouldReconfigure(
            isPrepared: isPrepared,
            lastDeviceID: preparedInputDeviceID,
            preferredDeviceID: preferredInputDeviceID,
            invalidated: preparedStateInvalidated
        ) {
            if KalamDiagnosticFlags.verboseAudio { logger.debug("Audio graph already prepared; skipping reconfigure") }
            return
        }
        // Task-1: consult pool when reconfiguration is needed — a fresh spare
        // can be adopted without rebuilding the graph inline (device-change win).
        // Single atomic take (K-61); misses log one line naming both UIDs (K-60).
        if let pool = warmPool {
            let uid = preferredUID ?? pool.resolveUID(for: preferredInputDeviceID)
            if let graph = pool.takeIfFresh(for: uid) {
                tearDownCurrentEngineAndConverter()
                engine = graph.engine
                if let converter = graph.converter {
                    exchange.installPrebuiltConverter(
                        converter,
                        inputSampleRate: graph.converterInputSampleRate,
                        inputChannelCount: graph.converterInputChannelCount
                    )
                }
                isPrepared = true
                preparedInputDeviceID = preferredInputDeviceID
                preparedStateInvalidated = false
                timingMarks.setTransportTag(AudioTransportTag.label(forDeviceID: preferredInputDeviceID))
                if KalamDiagnosticFlags.verboseAudio { logger.debug("Adopted warm pool graph") }
                return
            }
        }
        preparedStateInvalidated = false

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .denied, .restricted, .notDetermined:
            throw AudioRecorderError.micPermissionDenied
        @unknown default:
            throw AudioRecorderError.micPermissionDenied
        }

        tearDownCurrentEngineAndConverter()
        
        // Log current default input device details (to confirm e.g. Logitech C920)
        AudioDeviceDebug.logDefaultInputDeviceSummary()
        
        let input = engine.inputNode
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
        }

        // K-49 lever (a): best-effort device-ring shrink on whichever device
        // the graph is bound to (preferred or system default input).
        let boundDeviceID: AudioDeviceID?
        if preferredInputDeviceID != nil {
            var bound = AudioDeviceID(0)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioOutputUnitProperty_CurrentDevice,
                mScope: kAudioUnitScope_Global,
                mElement: 0)
            let inputAU = input.audioUnit
            let qStatus = inputAU.map {
                AudioUnitGetProperty($0, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &bound, &size)
            }
            boundDeviceID = (qStatus == noErr) ? bound : nil
            if boundDeviceID == nil {
                if KalamDiagnosticFlags.verboseAudio { logger.debug("Device ring shrink skipped: bound-device query failed osStatus=\(qStatus.map { Int($0) } ?? -1, privacy: .public)") }
            }
        } else {
            let (def, qStatus) = AudioDeviceDebug.defaultInputDeviceID()
            boundDeviceID = (qStatus == noErr) ? def : nil
            if boundDeviceID == nil {
                if KalamDiagnosticFlags.verboseAudio { logger.debug("Device ring shrink skipped: default-input query failed osStatus=\(Int(qStatus), privacy: .public)") }
            }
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
            if let applied = Self.shrinkDeviceRingBuffer(deviceID: boundDeviceID) {
                if KalamDiagnosticFlags.verboseAudio { logger.debug("Device ring buffer applied frames=\(applied, privacy: .public)") }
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
        engine.prepare()
        if KalamDiagnosticFlags.verboseAudio { logger.debug("Audio engine prepared tapBufferSize=\(self.tapBufferSizeFrames, privacy: .public)") }
        isPrepared = true
        preparedInputDeviceID = preferredInputDeviceID
    }

    /// Forces the next `prepare()` call to fully rebuild the audio graph
    /// (engine stop, tap removal, device re-bind). Called on CoreAudio device
    /// changes and system wake (microphone recovery after sleep or device change) — without it, prepare() early-returns
    /// on an unchanged device ID and stays bound to a stale device.
    func invalidatePreparedState() {
        preparedStateInvalidated = true
        stoppedGeneration = nil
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

    @discardableResult
    func attachSinkNodeForTesting() -> Bool {
        attachSinkNodeIfPossible()
    }
    
    @discardableResult
    private func attachSinkNodeIfPossible() -> Bool {
        if sinkNode != nil { return true }
        let sinkFormat = engine.inputNode.inputFormat(forBus: 0)
        guard sinkFormat.sampleRate > 0, sinkFormat.channelCount > 0 else { return false }

        if KalamDiagnosticFlags.verboseAudio {
            logger.debug("Attaching AVAudioSinkNode sampleRate=\(sinkFormat.sampleRate, privacy: .public) channels=\(sinkFormat.channelCount, privacy: .public)")
        }
        let sink = AVAudioSinkNode { [weak self] _, frameCount, audioBufferList in
            self?.process(audioBufferList: audioBufferList, frameCount: frameCount, format: sinkFormat)
            return noErr
        }
        engine.attach(sink)
        engine.connect(engine.inputNode, to: sink, format: sinkFormat)
        sinkNode = sink

        let prebuilt = exchange.prebuildConverter(
            inputSampleRate: sinkFormat.sampleRate,
            inputChannelCount: sinkFormat.channelCount
        )
        if KalamDiagnosticFlags.verboseAudio {
            logger.debug("Converter pre-built ok=\(prebuilt, privacy: .public) inputSampleRate=\(sinkFormat.sampleRate, privacy: .public)")
        }
        return true
    }

    private func installFallbackTapIfNeeded() {
        guard sinkNode == nil, !tapInstalled else { return }
        let tapFormat = engine.inputNode.inputFormat(forBus: 0)
        guard tapFormat.sampleRate > 0, tapFormat.channelCount > 0 else { return }
        if KalamDiagnosticFlags.verboseAudio {
            logger.debug("Installing fallback tap sampleRate=\(tapFormat.sampleRate, privacy: .public) channels=\(tapFormat.channelCount, privacy: .public)")
        }
        engine.inputNode.installTap(onBus: 0, bufferSize: tapBufferSizeFrames, format: tapFormat) { [weak self] (buffer, _) in
            self?.process(buffer: buffer)
        }
        tapInstalled = true

        let prebuilt = exchange.prebuildConverter(
            inputSampleRate: tapFormat.sampleRate,
            inputChannelCount: tapFormat.channelCount
        )
        if KalamDiagnosticFlags.verboseAudio {
            logger.debug("Converter pre-built ok=\(prebuilt, privacy: .public) inputSampleRate=\(tapFormat.sampleRate, privacy: .public)")
        }
    }

    private func startCollecting(maxSamples: Int?) throws {
        // microphone recovery after sleep or device change: reset capture state BEFORE touching the engine — the old
        // order (reset at the end) left stale state when engine.start()
        // failed, and the failure was silently swallowed.
        exchange.resetForNewSession(maxSamples: maxSamples)
        timingMarks.beginSession()

        // Prefer AVAudioSinkNode over installTap to receive true HAL render slices
        // (~10 ms) instead of ~90 ms coalesced tap bursts.
        if sinkNode == nil && !tapInstalled {
            if !attachSinkNodeIfPossible(), KalamDiagnosticFlags.verboseAudio {
                logger.debug("Deferring sink attach: output format not yet valid")
            }
        }

        if !engine.isRunning {
            do {
                try engine.start()
                if KalamDiagnosticFlags.verboseAudio { logger.debug("Audio engine started for recording") }
                let liveOutputFormat = engine.inputNode.outputFormat(forBus: 0)
                let liveInputBusFormat = engine.inputNode.inputFormat(forBus: 0)
                if KalamDiagnosticFlags.verboseAudio { logger.debug("Live input output format sampleRate=\(liveOutputFormat.sampleRate, privacy: .public) channels=\(liveOutputFormat.channelCount, privacy: .public)") }
                if KalamDiagnosticFlags.verboseAudio { logger.debug("Live input bus format sampleRate=\(liveInputBusFormat.sampleRate, privacy: .public) channels=\(liveInputBusFormat.channelCount, privacy: .public)") }
            } catch {
                // One recovery attempt: invalidate the stale graph binding
                // (sleep/wake, dock reconnect) and retry from a fresh prepare.
                logger.warning("Audio engine start failed code=\((error as NSError).code, privacy: .public); attempting re-prepare")
                detachCaptureTapOrSink()
                invalidatePreparedState()
                do {
                    try prepare(preferredInputDeviceID: preparedInputDeviceID)
                    _ = attachSinkNodeIfPossible()
                    try engine.start()
                    if KalamDiagnosticFlags.verboseAudio { logger.debug("Audio engine started after re-prepare") }
                } catch {
                    throw AudioRecorderError.engineStartFailed(error)
                }
            }
        }
        // Single success point covers primary start, recovery re-start and an
        // already-running engine alike; latest-wins semantics in the marks box.
        timingMarks.markEngineStart()

        if sinkNode == nil && !tapInstalled {
            if !attachSinkNodeIfPossible() {
                installFallbackTapIfNeeded()
            }
        }

        // Read the device bound to this graph on the same worker that starts it.
        boundCaptureDeviceID = currentInputDeviceID() ?? preparedInputDeviceID
        if KalamDiagnosticFlags.verboseAudio { logger.debug("Started collecting audio samples") }
    }

    // MARK: Bounded engine start (main thread must never block on the HAL)

    /// The engine queue owns the graph until a start commits or finishes cleanup.
    var isStartInFlight: Bool { startFlightLock.withLock { activeStart != nil } }

    @MainActor private var preparingForReuse = false
    @MainActor private var preparationWaiters: [UUID: Task<Void, Never>] = [:]

    @MainActor var engineIsBusy: Bool { preparingForReuse || isStartInFlight }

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
        exchange.discardCapture(expectedGeneration: captureGeneration)
        if engine.isRunning { engine.stop() }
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
        operations: StartOperations? = nil,
        commit: () -> Bool
    ) async -> AudioStartPolicy.Outcome {
        guard !Task.isCancelled else { return .superseded }
        guard !engineIsBusy, .now < deadline else { return .timedOut }
        let attempt = BoundedAudioStart()
        startFlightLock.withLock { activeStart = attempt }
        let operations = operations ?? StartOperations(
            start: { [self] in
                guard Self.defaultInputDeviceLooksAlive() else {
                    throw AudioRecorderError.invalidInputFormat
                }
                try startCollecting(maxSamples: maxSamples)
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
        if engine.isRunning {
            let stopStart = ContinuousClock.now
            engine.stop()
            stoppedGeneration = expectedGeneration
            let stopElapsed = stopStart.duration(to: .now).millisecondsDouble
            if KalamDiagnosticFlags.verboseAudio {
                logger.debug("Audio engine stopped stopMs=\(Int(stopElapsed), privacy: .public)")
            }
        }
    }

    private func currentInputDeviceID() -> AudioDeviceID? {
        guard let unit = engine.inputNode.audioUnit else { return nil }
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                   0, &device, &size) == noErr, device != kAudioObjectUnknown else { return nil }
        return device
    }

    /// Reallocate render resources once for the graph stopped by this capture.
    /// Never rebuild a graph, change device settings or start input here.
    @MainActor
    func prepareAfterDelivery(expectedGeneration: Int) async {
        guard !Task.isCancelled, !engineIsBusy, stoppedGeneration == expectedGeneration,
              captureGeneration == expectedGeneration, isPrepared, !preparedStateInvalidated,
              let device = boundCaptureDeviceID, preparedInputDeviceID == device else { return }
        stoppedGeneration = nil
        await prepareStoppedGraph(validate: { [self] in
            !engine.isRunning && AudioDeviceMonitor.deviceIsAlive(device) == true &&
                currentInputDeviceID() == device &&
                AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        }, prepare: { [self] in engine.prepare() })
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
    func finishStop(expectedGeneration: Int, deferEngineStop: Bool = false) -> [Float] {
        guard !engineIsBusy, captureGeneration == expectedGeneration else {
            if KalamDiagnosticFlags.verboseAudio { logger.debug("Stop superseded by a newer capture session; skipping teardown") }
            return []
        }

        var out = exchange.stopCapture(expectedGeneration: expectedGeneration)

        // Fold in buffers the render thread deferred while a consumer held the
        // capture lock (lossless capture, 2026-10-02). Without this they would
        // be dropped at session end — the tail of a fast dictation is exactly
        // when the waveform poll is most likely to collide.
        var deferred = exchange.drainDeferredChunks(expectedGeneration: expectedGeneration)
        if !deferred.isEmpty {
            if KalamDiagnosticFlags.verboseAudio { logger.debug("Recovered deferred buffers samples=\(deferred.count, privacy: .public) durationMs=\(Int(Double(deferred.count) / 16_000.0 * 1000), privacy: .public)") }
            out.append(contentsOf: deferred)
            deferred.secureZero()
        }

        // Drain any residual frames from the converter (resampler tail) and reset it
        // now that `stopCapture` has set `collecting = false`.
        var drainedTail = exchange.drainConverterRemainder(expectedGeneration: expectedGeneration)
        if !drainedTail.isEmpty {
            if KalamDiagnosticFlags.verboseAudio { logger.debug("Drained converter tail samples=\(drainedTail.count, privacy: .public) durationMs=\(Int(Double(drainedTail.count) / 16_000.0 * 1000), privacy: .public)") }
        }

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
        if deferEngineStop {
            if engine.isRunning {
                Task { @MainActor [weak self] in
                    self?.stopEngineIfStillIdle(expectedGeneration: expectedGeneration)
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
    func stopWithEarlyExit(pinnedGeneration: Int, config: PostRollDecision.Config, segmentEstimateMs: Int? = nil) async -> [Float] {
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

        let maxMs = snrContext.map {
            PostRollDecision.effectiveMaxMs(config: config, segmentEstimateMs: $0.segmentMs, snrDb: $0.snrDb)
        } ?? config.maxMs
        let start = ContinuousClock.now
        var quietSince: ContinuousClock.Instant? = (snrContext?.creditedQuietMs ?? 0) > 0 ? start : nil
        var postKeyUpQuietChecks = 0
        var consecutiveSilent = 0
        var pollCount = 0
        var quietResetCount = 0
        var lastTailFloorDb = -120
        var lastTailMaxDb = -120
        var exitedByMax = false
        var lastElapsedMs = 0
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
            lastObservedCallbacks = exchange.stats().callbacks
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
        return await finishStop(expectedGeneration: pinnedGeneration, deferEngineStop: true)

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
    }

    func discardBufferedCapture() {
        exchange.discardCapture(expectedGeneration: captureGeneration)
    }

    #if DEBUG
    var hasBufferedAudioForTesting: Bool {
        exchange.hasBufferedAudioForTesting
    }
    #endif
    
    /// Render-thread entry point (installTap callback). Never blocks — the
    /// publish path try-locks and drops (and counts) on contention (render-thread audio lock fix).
    /// Internal for testability (KalamTests drives it with synthetic buffers).
    @discardableResult
    func process(buffer: AVAudioPCMBuffer) -> Bool {
        // Task 0: one-time stamp; steady-state callbacks exit on the nil-check.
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
        if engine.isRunning {
            engine.stop()
        }
        detachCaptureTapOrSink()
        if KalamDiagnosticFlags.verboseAudio { logger.debug("AudioRecorder deinitialized; engine stopped and sink/tap removed") }
    }
}

#if DEBUG
extension AudioRecorder {
    func setTransportTagForTesting(_ tag: String) {
        timingMarks.setTransportTag(tag)
    }
}
#endif
