import CoreAudio

/// One press owns one backup graph. A late start can only clean up its own graph.
@MainActor
final class BackupMicrophone {
    // A cold stereo USB input can trail built-in by more than 100 ms.
    // Keep startup allowance separate from one coalesced tap of tail jitter.
    static let openingBudgetMs = 220
    static let tailToleranceMs = 100
    nonisolated static let stallMs = 250

    // Some Mac arrays expose only one channel. VoiceIO can report a
    // successful start and then stop because it expects three or four.
    nonisolated static func rawPrimary(_ mic: MicrophoneDeviceDescriptor, stalledUID: String? = nil) -> AudioDeviceID? {
        if mic.uid == stalledUID || (mic.transportTag == "builtin" && mic.channelCount == 1) {
            return mic.deviceID
        }
        return nil
    }

    nonisolated static func stalled(_ stats: CaptureStats, expectedMs: Int) -> Bool {
        expectedMs - stats.durationMs >= stallMs
    }

    nonisolated static func needsRecovery(_ stats: CaptureStats, expectedMs: Int) -> Bool {
        stats.nonZeroCount == 0 || stalled(stats, expectedMs: expectedMs)
            || CaptureHealthGuard.assess(stats: stats, holdMs: expectedMs).reason == .silence
    }

    // Check only what is knowable before release. Speech and tail coverage
    // still require the complete recording.
    func canCoverMissingPrimary(since onset: ContinuousClock.Instant) -> Bool {
        watchdogCallbacks(since: onset) > 0
    }

    func watchdogCallbacks(since onset: ContinuousClock.Instant) -> Int {
        guard let generation, recorder.lastSessionTiming.firstBufferAt != nil else { return 0 }
        return Self.eligibleCallbacks(openingLagMs: openingLagMs(after: onset),
                                     usable: recorder.usableBackupCallbacks(expectedGeneration: generation))
    }

    static func eligibleCallbacks(openingLagMs: Int, usable: @autoclosure () -> Int) -> Int {
        openingLagMs <= openingBudgetMs ? usable() : 0
    }

    let recorder: AudioRecorder
    private var start: Task<Void, Never>?
    private var generation: Int?

    static func candidate(after uid: String?, in devices: [MicrophoneDeviceDescriptor]) -> AudioDeviceID? {
        guard let index = devices.firstIndex(where: { $0.uid == uid }) else { return nil }
        let primary = devices[index]
        return devices.dropFirst(index + 1).first {
            $0.isAvailable && $0.uid != primary.uid && $0.deviceID != primary.deviceID
        }?.deviceID
    }

    private func canTakeOver(at now: ContinuousClock.Instant, deadline: ContinuousClock.Instant) -> Bool {
        guard let generation, let first = recorder.lastSessionTiming.firstBufferAt,
              first < deadline else { return false }
        let frames = recorder.capturedSampleCount(expectedGeneration: generation)
        let elapsed = Int(first.duration(to: now).millisecondsDouble)
        return recorder.usableBackupCallbacks(expectedGeneration: generation) > 0
            && elapsed - frames / 16 < Self.stallMs
    }

    static func startCapture(
        primary: AudioRecorder, device: AudioDeviceID?, alternate: AudioDeviceID?,
        deadline: ContinuousClock.Instant, maxSamples: Int? = nil,
        primaryOperations: AudioRecorder.StartOperations? = nil,
        backupOperations: AudioRecorder.StartOperations? = nil,
        makeBackup: (() -> BackupMicrophone)? = nil,
        commit: (AudioRecorder) -> Bool
    ) async -> (AudioStartPolicy.Outcome, BackupMicrophone?) {
        var backup: BackupMicrophone?
        let outcome = await primary.startCollectingBounded(
            deadline: deadline, maxSamples: maxSamples, isolatedDevice: device,
            operations: primaryOperations, onSubmitted: {
                guard let alternate else { return }
                backup = makeBackup?() ?? BackupMicrophone(device: alternate, deadline: deadline,
                                          maxSamples: maxSamples, operations: backupOperations)
            }, commit: { commit(primary) }
        )
        // The timed-out worker still owns the primary graph until it self-cleans.
        // Transfer only a bound, collecting alternate. Never wait past the deadline.
        if outcome == .timedOut, let backup,
           backup.canTakeOver(at: primaryOperations?.now() ?? .now, deadline: deadline) {
            guard !Task.isCancelled, commit(backup.recorder) else {
                backup.discard()
                return (.superseded, nil)
            }
            backup.generation = nil
            return (.started, nil)
        }
        guard outcome == .started else {
            backup?.discard()
            return (outcome, nil)
        }
        return (outcome, backup)
    }

    init(device: AudioDeviceID, deadline: ContinuousClock.Instant, maxSamples: Int?,
         operations: AudioRecorder.StartOperations? = nil) {
        recorder = AudioRecorder()
        start = Task { [weak self, recorder] in
            let outcome = await recorder.startCollectingBounded(
                deadline: deadline, maxSamples: maxSamples, isolatedDevice: device, operations: operations
            ) { self != nil && recorder.captureInputDeviceID == device }
            if outcome == .started { self?.generation = recorder.captureGeneration }
        }
    }

    #if DEBUG
    init(synthetic recorder: AudioRecorder) {
        self.recorder = recorder
        generation = recorder.captureGeneration
    }
    #endif

    func openingLagMs(after primary: ContinuousClock.Instant?) -> Int {
        guard let primary, let first = recorder.lastSessionTiming.firstBufferAt else { return 0 }
        return Int(primary.duration(to: first).millisecondsDouble)
    }

    func finish() -> CapturedPCM? {
        start?.cancel()
        start = nil
        guard let generation else { return nil }
        self.generation = nil
        return CapturedPCM(recorder.finishStop(expectedGeneration: generation, reuseInput: false))
    }

    func finish(config: PostRollDecision.Config?, segmentMs: Int, trace: CaptureDrainTrace?) async -> CapturedPCM? {
        guard let config else { return finish() }
        start?.cancel()
        start = nil
        guard let generation else { return nil }
        self.generation = nil
        return CapturedPCM(await recorder.stopWithEarlyExit(
            pinnedGeneration: generation, config: config, segmentEstimateMs: segmentMs,
            trace: trace, reuseInput: false
        ))
    }

    func discard() {
        start?.cancel()
        start = nil
        guard let generation else { return }
        self.generation = nil
        recorder.discardInput(expectedGeneration: generation, reuseInput: false)
    }

    func terminate() {
        discard()
    }

    /// Check speech before losing the primary prefix to stationary room noise.
    static func selectForDelivery(primary: CapturedPCM, stats: CaptureStats,
                                  backup: CapturedPCM, backupStats: CaptureStats,
                                  holdMs: Int, openingLagMs: Int = 0) -> CapturedPCM {
        guard backup.hasSpeechEvidence else {
            backup.discard()
            return primary
        }
        return select(primary: primary, stats: stats, backup: backup, backupStats: backupStats,
                      holdMs: holdMs, openingLagMs: openingLagMs)
    }

    static func select(primary: CapturedPCM, stats: CaptureStats,
                       backup: CapturedPCM, backupStats: CaptureStats, holdMs: Int, openingLagMs: Int = 0) -> CapturedPCM {
        // A truncated primary cannot establish the required end of the backup.
        guard needsRecovery(stats, expectedMs: holdMs),
              backupStats.nonZeroCount > 0, backupStats.dropped == 0,
              openingLagMs <= openingBudgetMs,
              backupStats.durationMs + openingLagMs + tailToleranceMs >= max(stats.durationMs, holdMs),
              CaptureHealthGuard.assess(stats: backupStats, holdMs: holdMs).healthy else {
            backup.discard()
            return primary
        }
        primary.discard()
        return backup
    }
}
