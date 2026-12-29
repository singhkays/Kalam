import Foundation
import AVFoundation
import CoreAudio
import OSLog

// MARK: - WarmEnginePool (Task 1: device-warm prepared graph)

/// Holds ONE spare `AVAudioEngine` graph keyed by input-device UID.
/// The spare follows LAST-USED (owner decision 2026-10-02): the persisted pick
/// from the last successful prepare wins when still available, else top
/// priority. The spare is `construct + prepare()` ONLY — never `start()` /
/// tap-install while idle (mic-indicator invariant). Permission-gated,
/// coalesced 250 ms trailing debounce on invalidate/rebuild, and `take` hands
/// ownership to the recording session then schedules a refill.
protocol WarmEnginePoolCancellable {
    func cancel()
}
extension DispatchWorkItem: WarmEnginePoolCancellable {}

typealias WarmEnginePoolScheduler = (_ delay: TimeInterval, _ work: @escaping () -> Void) -> WarmEnginePoolCancellable

struct MicrophoneCandidatesCache {
    private(set) var cached: [MicrophoneDeviceDescriptor]?

    mutating func resolve(
        forceRefresh: Bool = false,
        loader: () -> [MicrophoneDeviceDescriptor]
    ) -> (candidates: [MicrophoneDeviceDescriptor], fromCache: Bool) {
        if !forceRefresh, let cached {
            return (cached, true)
        }
        let fresh = loader()
        cached = fresh
        return (fresh, false)
    }

    mutating func store(_ candidates: [MicrophoneDeviceDescriptor]) {
        cached = candidates
    }

    mutating func invalidate() {
        cached = nil
    }
}

final class WarmEnginePool: @unchecked Sendable {
    struct PreparedGraph {
        let deviceUID: String?
        let engine: AVAudioEngine
        let converter: AVAudioConverter?
        let converterInputSampleRate: Double
        let converterInputChannelCount: AVAudioChannelCount
        let boundDeviceID: AudioDeviceID?
        let inputFormat: AudioFormatSignature?
        let inspectsLiveHardware: Bool

        init(
            deviceUID: String?,
            engine: AVAudioEngine,
            converter: AVAudioConverter? = nil,
            converterInputSampleRate: Double = 0,
            converterInputChannelCount: AVAudioChannelCount = 0,
            boundDeviceID: AudioDeviceID? = nil,
            inputFormat: AudioFormatSignature? = nil,
            inspectsLiveHardware: Bool = false
        ) {
            self.deviceUID = deviceUID
            self.engine = engine
            self.converter = converter
            self.converterInputSampleRate = converterInputSampleRate
            self.converterInputChannelCount = converterInputChannelCount
            self.boundDeviceID = boundDeviceID
            self.inputFormat = inputFormat
            self.inspectsLiveHardware = inspectsLiveHardware
        }
    }

    private let logger = Logger(subsystem: "singhkays.Kalam", category: "WarmEnginePool")
    private let debounceInterval: TimeInterval
    private let permissionCheck: () -> Bool
    private let currentDeviceProvider: () -> String?
    private let graphFactory: (String?) throws -> PreparedGraph
    private let scheduler: WarmEnginePoolScheduler

    private let lock = NSLock()
    private var _spare: PreparedGraph?
    /// Retired graphs drained serially on `lifecycleQueue` outside `lock` so
    /// framework teardown never blocks callers, holds `lock`, or deadlocks on
    /// destructor re-entry. FIFO queue avoids single-slot traps under bursts.
    private var retired: [PreparedGraph] = []
    private var pendingRebuild: WarmEnginePoolCancellable?
    private var scheduleTicket: UInt64 = 0
    private var epoch: UInt64 = 0
    private var request: BuildRequest?
    private var workerQueued = false

    private enum BuildRequest {
        case resolve
        case uid(String?)
    }

    private let lifecycleQueue = DispatchQueue(
        label: "singhkays.Kalam.WarmEnginePool.lifecycle",
        qos: .utility
    )

    // MARK: - Recording gate (built-in stall hardening)

    /// True while a recording session owns the live engine (set by AppDelegate
    /// before press-time prepare, cleared after the stop teardown finishes).
    /// While true, `scheduleRebuild` defers instead of constructing a second
    /// engine on the same device mid-hold: the refill factory binds the same
    /// input device and used to shrink its HAL ring buffer, which reconfigures
    /// the stream the live engine is reading and drops tap callbacks (HAL
    /// "skipping cycle due to overload" → `Mic stall detected` on builtin).
    private var _isRecordingActive = false
    /// A refill was requested while recording (take/invalidate/ensureSpare).
    /// Flushed by `setRecordingActive(false)` once the engine has stopped.
    private var _deferredRefillNeeded = false

    deinit {
        var cancel: WarmEnginePoolCancellable?
        var leftover: [PreparedGraph] = []
        lock.lock()
        cancel = pendingRebuild
        pendingRebuild = nil
        leftover = retired
        retired.removeAll()
        if let current = _spare {
            leftover.append(current)
            _spare = nil
        }
        lock.unlock()
        cancel?.cancel()
        leftover.removeAll()
    }

    /// Must be called with `lock` held.
    private func enqueueLocked() {
        guard !workerQueued else { return }
        workerQueued = true
        lifecycleQueue.async { [self] in
            while autoreleasepool(invoking: { self.processOne() }) {}
        }
    }

    /// Runs exclusively on `lifecycleQueue`. Releases retired graphs before
    /// constructing new ones, drops all displaced/rejected graphs outside
    /// `lock`, and fences publication against `epoch` and `_isRecordingActive`.
    private func processOne() -> Bool {
        var dead: PreparedGraph?
        lock.lock()
        if !retired.isEmpty {
            dead = retired.removeFirst()
            lock.unlock()
            dead = nil
            return true
        }
        guard let next = request else {
            workerQueued = false
            lock.unlock()
            return false
        }
        request = nil
        let buildEpoch = epoch
        if _isRecordingActive {
            if _spare == nil { _deferredRefillNeeded = true }
            lock.unlock()
            return true
        }
        lock.unlock()

        guard permissionCheck() else {
            if KalamDiagnosticFlags.verboseAudio {
                logger.debug("WarmEnginePool build skipped: mic permission not authorized")
            }
            return true
        }

        let target: String?
        switch next {
        case .resolve:
            target = currentDeviceProvider()
        case .uid(let uid):
            target = uid
        }

        lock.lock()
        if buildEpoch != epoch || _isRecordingActive {
            if _isRecordingActive && _spare == nil { _deferredRefillNeeded = true }
            lock.unlock()
            return true
        }
        if let current = _spare, current.deviceUID == target {
            lock.unlock()
            if KalamDiagnosticFlags.verboseAudio {
                logger.debug("WarmEnginePool build skipped: matching spare already fresh")
            }
            return true
        }
        lock.unlock()

        do {
            let built = try graphFactory(target)
            if built.engine.isRunning {
                logger.warning("WarmEnginePool factory returned RUNNING engine — stopping (invariant violation)")
                built.engine.stop()
            }
            guard permissionCheck() else {
                withExtendedLifetime(built) {}
                return true
            }
            var candidate: PreparedGraph? = PreparedGraph(
                deviceUID: target,
                engine: built.engine,
                converter: built.converter,
                converterInputSampleRate: built.converterInputSampleRate,
                converterInputChannelCount: built.converterInputChannelCount,
                boundDeviceID: built.boundDeviceID,
                inputFormat: built.inputFormat,
                inspectsLiveHardware: built.inspectsLiveHardware
            )
            var installed = false
            lock.lock()
            if buildEpoch == epoch && !_isRecordingActive {
                swap(&_spare, &candidate)
                _deferredRefillNeeded = false
                installed = true
            } else if _isRecordingActive && _spare == nil {
                _deferredRefillNeeded = true
            }
            lock.unlock()
            // Release any displaced old spare or rejected candidate outside `lock`.
            candidate = nil
            if installed && KalamDiagnosticFlags.verboseAudio {
                logger.debug("WarmEnginePool spare READY")
            }
        } catch {
            logger.warning("WarmEnginePool build failed code=\((error as NSError).code, privacy: .public)")
        }
        return true
    }

    // MARK: - Init

    convenience init(defaults: UserDefaults = .standard) {
        self.init(
            debounceInterval: 0.25,
            permissionCheck: {
                !defaults.bool(forKey: GeneralSettingsKeys.backupMicrophone) &&
                    AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            },
            currentDeviceProvider: {
                // Hot path (prewarm/refill/take): single enumeration, no
                // normalize — normalize enumerates again and spams logs.
                // Last-used first (owner decision 2026-10-02): the persisted
                // pick from the last successful prepare wins when still
                // available, else top priority. First launch (no pick stored
                // yet) behaves exactly as before.
                let config = MicrophonePriorityConfiguration.load()
                let availableUIDs = MicrophoneDeviceService.mergedPriorityList(config: config)
                    .filter(\.isAvailable)
                    .map(\.uid)
                let lastUsed = UserDefaults.standard.string(forKey: GeneralSettingsKeys.selectedInputUID)
                return WarmEnginePool.preferredSpareUID(lastUsedUID: lastUsed, availableUIDs: availableUIDs)
            },
            graphFactory: { uid in
                try WarmEnginePool.defaultPreparedGraphFactory(for: uid)
            },
            scheduler: { delay, work in
                let item = DispatchWorkItem(block: work)
                // Hang hardening: the rebuild factory binds + prepares a HAL
                // graph, which parks on a wedged USB device (observed: C920
                // after a superseded start). Never run that on main — a
                // post-failure flush would beachball the app into force-quit.
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: item)
                return item
            }
        )
    }

    init(
        debounceInterval: TimeInterval = 0.25,
        permissionCheck: @escaping () -> Bool,
        currentDeviceProvider: @escaping () -> String?,
        engineFactory: @escaping (String?) throws -> AVAudioEngine,
        scheduler: @escaping WarmEnginePoolScheduler
    ) {
        self.debounceInterval = debounceInterval
        self.permissionCheck = permissionCheck
        self.currentDeviceProvider = currentDeviceProvider
        self.graphFactory = { uid in
            PreparedGraph(deviceUID: uid, engine: try engineFactory(uid))
        }
        self.scheduler = scheduler
    }

    init(
        debounceInterval: TimeInterval = 0.25,
        permissionCheck: @escaping () -> Bool,
        currentDeviceProvider: @escaping () -> String?,
        graphFactory: @escaping (String?) throws -> PreparedGraph,
        scheduler: @escaping WarmEnginePoolScheduler
    ) {
        self.debounceInterval = debounceInterval
        self.permissionCheck = permissionCheck
        self.currentDeviceProvider = currentDeviceProvider
        self.graphFactory = graphFactory
        self.scheduler = scheduler
    }

    // MARK: - Public API

    /// Live-recording gate for the pool. `true` before press-time prepare,
    /// `false` after the stop teardown finishes (engine stopped). While active,
    /// refills defer (see `scheduleRebuild`); transitioning to active cancels
    /// any pending refill so it cannot fire mid-hold; transitioning to idle
    /// flushes one deferred refill. Callers gate the idle flush on
    /// `!isRecording` so a rapid re-record's teardown never clears the new
    /// session's ownership (the fire-time guard re-defers if a press wins the
    /// 250 ms debounce race anyway).
    func setRecordingActive(_ active: Bool) {
        lock.lock()
        _isRecordingActive = active
        if active {
            epoch &+= 1
            scheduleTicket &+= 1
            request = nil
            let cancel = pendingRebuild
            pendingRebuild = nil
            if _spare == nil { _deferredRefillNeeded = true }
            lock.unlock()
            cancel?.cancel()
            return
        }
        let shouldFlush = _deferredRefillNeeded && _spare == nil && pendingRebuild == nil && request == nil
        if shouldFlush || _spare != nil {
            _deferredRefillNeeded = false
        }
        lock.unlock()
        if shouldFlush { scheduleRebuild() }
    }

    /// Permission-gated prewarm for a specific UID. Enqueues serialized
    /// construction on `lifecycleQueue` so callers never block on CoreAudio
    /// graph creation or teardown.
    func prewarm(for deviceUID: String?) {
        lock.lock()
        if _isRecordingActive {
            if deviceUID == nil || _spare?.deviceUID != deviceUID {
                _deferredRefillNeeded = true
            }
            lock.unlock()
            if KalamDiagnosticFlags.verboseAudio { logger.debug("WarmEnginePool prewarm deferred: recording active") }
            return
        }
        if let uid = deviceUID, _spare?.deviceUID == uid, request == nil {
            lock.unlock()
            if KalamDiagnosticFlags.verboseAudio { logger.debug("WarmEnginePool prewarm skipped: matching spare already fresh") }
            return
        }
        epoch &+= 1
        scheduleTicket &+= 1
        let cancel = pendingRebuild
        pendingRebuild = nil
        request = deviceUID.map { .uid($0) } ?? .resolve
        enqueueLocked()
        lock.unlock()
        cancel?.cancel()
    }

    func prewarmNext() {
        prewarm(for: nil)
    }

    func isFresh(for deviceUID: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _spare != nil && _spare?.deviceUID == deviceUID
    }

    @discardableResult
    func take(for deviceUID: String?) -> PreparedGraph? {
        takeIfFresh(for: deviceUID)
    }

    /// Single-resolution take for callers that already know the UID (K-61):
    /// one atomic check-and-take with NO device enumeration (the caller
    /// resolved once upstream). A miss — stale spare or empty pool — logs one
    /// verbose line indicating whether a spare was present (K-60: misses were
    /// previously silent) and the caller builds inline.
    @discardableResult
    func takeIfFresh(for uid: String?) -> PreparedGraph? {
        var adopted: PreparedGraph?
        var hadSpare = false
        lock.lock()
        hadSpare = (_spare != nil)
        if let current = _spare, current.deviceUID == uid {
            swap(&_spare, &adopted)
        }
        lock.unlock()
        guard let graph = adopted else {
            if KalamDiagnosticFlags.verboseAudio { logger.debug("WarmEnginePool miss: building inline hadSpare=\(hadSpare, privacy: .public)") }
            return nil
        }
        if KalamDiagnosticFlags.verboseAudio { logger.debug("WarmEnginePool consumed spare, scheduling refill") }
        scheduleRebuild()
        return graph
    }

    /// UID resolution for callers without a pre-resolved UID (K-61 fallback
    /// path only — prefer passing the UID down so the hot path enumerates once).
    func resolveUID(for deviceID: AudioDeviceID?) -> String? {
        Self.uid(for: deviceID, provider: currentDeviceProvider)
    }

    func invalidate(reason: String) {
        var hadSpare = false
        var cancel: WarmEnginePoolCancellable?
        lock.lock()
        epoch &+= 1
        scheduleTicket &+= 1
        request = nil
        cancel = pendingRebuild
        pendingRebuild = nil
        if let current = _spare {
            hadSpare = true
            _spare = nil
            retired.append(current)
            enqueueLocked()
        }
        lock.unlock()
        cancel?.cancel()
        if KalamDiagnosticFlags.verboseAudio { logger.debug("WarmEnginePool invalidated reason=\(reason, privacy: .public) hadSpare=\(hadSpare, privacy: .public)") }
        scheduleRebuild()
    }

    /// Convergence hook for the last-used policy (owner decision 2026-10-02):
    /// call after a prepare that did NOT adopt the spare. If the spare already
    /// names `uid`, or a refill is already in flight with no spare, this is a
    /// no-op; otherwise it schedules the debounced rebuild, which re-reads the
    /// provider at fire time (by then persisting the just-used pick) and
    /// converges the spare to the just-used device after one miss. Without
    /// this, a miss schedules nothing and the spare never follows a newly
    /// used device (proven live 2026-10-01: second consecutive BT press still
    /// missed, spare still USB).
    func ensureSpare(for uid: String?) {
        lock.lock()
        let needed = _spare != nil ? _spare?.deviceUID != uid : (pendingRebuild == nil && request == nil)
        lock.unlock()
        if needed { scheduleRebuild() }
    }

    // MARK: - Internals

    private func scheduleRebuild() {
        lock.lock()
        // Mid-hold deferral: never construct/bind a second engine on the live
        // device while it is streaming. Remember the need; the recording-end
        // flush (`setRecordingActive(false)`) rebuilds once the engine stops.
        scheduleTicket &+= 1
        let ticket = scheduleTicket
        let previous = pendingRebuild
        pendingRebuild = nil
        if _isRecordingActive {
            _deferredRefillNeeded = true
            lock.unlock()
            previous?.cancel()
            if KalamDiagnosticFlags.verboseAudio { logger.debug("WarmEnginePool rebuild deferred: recording active") }
            return
        }
        lock.unlock()
        previous?.cancel()

        let scheduled = scheduler(debounceInterval) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard self.scheduleTicket == ticket else {
                self.lock.unlock()
                return
            }
            self.scheduleTicket &+= 1
            self.pendingRebuild = nil
            // Fire-time guard: a press won the debounce race (take flushed at
            // stop, new hold started within 250 ms). Re-defer instead of
            // building on the now-live device.
            if self._isRecordingActive {
                self._deferredRefillNeeded = true
                self.lock.unlock()
                return
            }
            self.request = .resolve
            self.enqueueLocked()
            self.lock.unlock()
        }

        lock.lock()
        let stillCurrent = (scheduleTicket == ticket && !_isRecordingActive)
        if stillCurrent {
            pendingRebuild = scheduled
        } else if _isRecordingActive && _spare == nil {
            _deferredRefillNeeded = true
        }
        lock.unlock()
        if !stillCurrent {
            scheduled.cancel()
        }
    }

    // MARK: - UID mapping helper

    /// Spare-keying policy (pure/headless): last-used wins when still
    /// available, else top priority, else nil. Owner decision 2026-10-02 —
    /// switch rarely, stay long: sustained use of a non-top mic converges to
    /// hits after the first dictation persists the pick.
    static func preferredSpareUID(lastUsedUID: String?, availableUIDs: [String]) -> String? {
        if let lastUsedUID, availableUIDs.contains(lastUsedUID) {
            return lastUsedUID
        }
        return availableUIDs.first
    }

    private static func uid(for deviceID: AudioDeviceID?, provider: () -> String?) -> String? {
        guard let deviceID else { return nil }
        let config = MicrophonePriorityConfiguration.load()
        let candidates = MicrophoneDeviceService.mergedPriorityList(config: config)
        if let match = candidates.first(where: { $0.deviceID == deviceID }) {
            return match.uid
        }
        return provider()
    }

    // MARK: - Default engine factory (construct + prepare ONLY)

    static func prebuiltConverter(
        sampleRate: Double,
        channelCount: AVAudioChannelCount
    ) -> (converter: AVAudioConverter, sampleRate: Double, channelCount: AVAudioChannelCount)? {
        guard sampleRate > 0, channelCount > 0,
              let inputFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: sampleRate,
                  channels: channelCount,
                  interleaved: false
              ),
              let targetFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: 16_000,
                  channels: 1,
                  interleaved: false
              ),
              let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            return nil
        }
        return (converter, sampleRate, channelCount)
    }

    static func defaultPreparedGraphFactory(for deviceUID: String?) throws -> PreparedGraph {
        try defaultPreparedGraphFactory(
            for: deviceUID,
            authorizationCheck: { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
            deviceIDResolver: { AudioDeviceDebug.deviceID(forUID: $0) }
        )
    }

    static func defaultPreparedGraphFactory(
        for deviceUID: String?,
        authorizationCheck: () -> Bool,
        deviceIDResolver: (String) -> AudioDeviceID?
    ) throws -> PreparedGraph {
        guard authorizationCheck() else {
            throw AudioRecorderError.micPermissionDenied
        }
        // Fail fast before constructing an engine when a specific UID cannot
        // be resolved — silently falling through would bind the spare to
        // CADefaultDeviceAggregate (e.g. 48 kHz) under the requested UID.
        let explicitDeviceID: AudioDeviceID?
        if let uid = deviceUID {
            guard let resolved = deviceIDResolver(uid) else {
                throw AudioRecorderError.invalidInputFormat
            }
            explicitDeviceID = resolved
        } else {
            explicitDeviceID = nil
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        var boundDeviceID: AudioDeviceID?
        if let deviceID = explicitDeviceID {
            guard let audioUnit = input.audioUnit else {
                throw AudioRecorderError.invalidInputFormat
            }
            var id = deviceID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &id,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                throw AudioRecorderError.engineStartFailed(NSError(domain: "Kalam.AudioRecorder", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Warm pool: bind failed OSStatus \(status)"]))
            }
            boundDeviceID = deviceID
        } else {
            // Best-effort bind to the physical default input device to avoid
            // CADefaultDeviceAggregate coupling a 16 kHz USB mic to a 48 kHz
            // output clock.
            let (defaultID, defaultStatus) = AudioDeviceDebug.defaultInputDeviceID()
            if defaultStatus == noErr, defaultID != kAudioObjectUnknown, let audioUnit = input.audioUnit {
                var id = defaultID
                if AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &id,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                ) == noErr {
                    boundDeviceID = defaultID
                }
            }
        }
        if boundDeviceID == nil, let audioUnit = input.audioUnit {
            var current = AudioDeviceID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            if AudioUnitGetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &current,
                &size
            ) == noErr, current != kAudioObjectUnknown {
                boundDeviceID = current
            }
        }
        // NOTE: no device ring-buffer shrink here by design. The ring size is
        // device-global state: `AudioRecorder.prepare` (live, press-time, engine
        // idle) owns it, and the setting persists on the device — re-applying
        // it from a background refill while the live engine streams
        // reconfigures the HAL mid-hold (overload → dropped tap callbacks →
        // builtin mic stall). The pool only constructs + binds + prepares +
        // prebuilds converter metadata (Track 2D).
        let preFmt = input.inputFormat(forBus: 0)
        guard preFmt.channelCount > 0, preFmt.sampleRate > 0 else {
            throw AudioRecorderError.invalidInputFormat
        }
        engine.prepare()
        assert(!engine.isRunning, "engine must not be running after prepare")
        let fmt = input.inputFormat(forBus: 0)
        let signature = AudioFormatSignature(fmt)
        guard signature.isValid else {
            throw AudioRecorderError.invalidInputFormat
        }
        if let boundDeviceID,
           let hardwareRate = AudioDeviceDebug.nominalSampleRate(for: boundDeviceID),
           !signature.matchesSampleRate(hardwareRate) {
            throw AudioRecorderError.invalidInputFormat
        }
        let built = prebuiltConverter(sampleRate: fmt.sampleRate, channelCount: fmt.channelCount)
        return PreparedGraph(
            deviceUID: deviceUID,
            engine: engine,
            converter: built?.converter,
            converterInputSampleRate: built?.sampleRate ?? 0,
            converterInputChannelCount: built?.channelCount ?? 0,
            boundDeviceID: boundDeviceID,
            inputFormat: signature,
            inspectsLiveHardware: true
        )
    }

    static func defaultEngineFactory(for deviceUID: String?) throws -> AVAudioEngine {
        try defaultPreparedGraphFactory(for: deviceUID).engine
    }

    // MARK: - Test hooks

    var spareForTesting: PreparedGraph? { lock.lock(); defer { lock.unlock() }; return _spare }
    var hasPendingRebuildForTesting: Bool { lock.lock(); defer { lock.unlock() }; return pendingRebuild != nil }
    var deferredRefillNeededForTesting: Bool { lock.lock(); defer { lock.unlock() }; return _deferredRefillNeeded }
    func setSpareForTesting(_ graph: PreparedGraph?) {
        lock.lock()
        epoch &+= 1
        if let current = _spare {
            _spare = nil
            retired.append(current)
            enqueueLocked()
        }
        _spare = graph
        lock.unlock()
    }
    #if DEBUG
    func waitForLifecycleIdleForTesting() {
        lifecycleQueue.sync {}
    }
    #endif
}
