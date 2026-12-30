import Foundation

/// Pure policy for the adaptive post-roll early exit (K-49). After PTT key-up
/// the stop path polls trailing-buffer energy; this type decides when the stop
/// may finish. Headless-testable by design — the polling loop that consumes it
/// lives in `AudioRecorder.stopWithEarlyExit`.
///
/// Safety posture: the configured minimum ALWAYS elapses (trailing-phoneme
/// protection inherited from the fixed-sleep behavior), the maximum is a hard
/// ceiling, and finishing between them requires N CONSECUTIVE silent polls so
/// a brief inter-word pause can never truncate mid-speech.
enum PostRollDecision {

    enum ExitReason: String, Sendable, Equatable {
        case none
        case quietSettled = "quiet-settled"
        case relativeCap = "relative-cap"
        case absoluteCap = "absolute-cap"
        case fixedMin = "fixed-min"
        case fixedCap = "fixed-cap"
        case cancelled
    }

    struct Diagnostics: Sendable, Equatable {
        var exitReason: ExitReason = .none
        var keyUpSnrDb: Int = 0
        var keyUpQuietMs: Int = 0
        var tailFloorDb: Int = -120
        var tailMaxDb: Int = -120
        var quietResetCount: Int = 0

        static let empty = Diagnostics()
    }

    // MARK: - SNR-aware extension (Task 3 / K-54)

    /// Jot-derived constants mapped onto Kalam's floorDb/percentile model
    /// (the operative speech-like margin is `floorMarginDb`).
    struct ExtensionConstants: Sendable, Equatable {
        var quietToStopMs: Int = 100
        var highSnrDb: Float = 18
        var highSnrQuietToStopMs: Int = 65
        var highSnrTailPeakCapDb: Float = -45
        var creditedMinMs: Int = 15
        var absoluteCapMs: Int = 1500
        var floorMarginDb: Float = 5
        var trustSnrDb: Float = 12
        var relativeCap: Float = 0.30
    }

    enum ExtensionPolicy: Sendable, Equatable {
        case fixed
        case snrAware(ExtensionConstants)
    }

    struct Config {
        /// Floor: the adaptive post-roll value (`postRollForSegment`). Never
        /// finishes before this regardless of tail energy.
        var minMs: Int
        /// Hard ceiling. Elapsed >= max finishes unconditionally (the old
        /// fixed-sleep worst case is never exceeded).
        var maxMs: Int
        var pollIntervalMs: Int = 15
        /// Consecutive silent polls required to finish before the max.
        /// `0` means finish as soon as the minimum elapses.
        var requiredSilentPolls: Int = 3
        /// Task 3: when `.snrAware`, the ceiling and quiet gate extend per SNR.
        var extensionPolicy: ExtensionPolicy = .fixed

        var minIntervalNanos: UInt64 { UInt64(max(1, pollIntervalMs)) * 1_000_000 }

        /// Asserts `maxMs >= minMs`: the configured minimum ALWAYS elapses,
        /// so a config whose ceiling sits below its floor would silently
        /// break that safety posture (debug-only guard).
        init(minMs: Int, maxMs: Int, pollIntervalMs: Int = 15, requiredSilentPolls: Int = 3, extensionPolicy: ExtensionPolicy = .fixed) {
            assert(
                maxMs >= minMs,
                "PostRollDecision.Config: maxMs (\(maxMs)) must be >= minMs (\(minMs))"
            )
            self.minMs = minMs
            self.maxMs = maxMs
            self.pollIntervalMs = pollIntervalMs
            self.requiredSilentPolls = requiredSilentPolls
            self.extensionPolicy = extensionPolicy
        }
    }

    static func shouldFinish(config: Config, elapsedMs: Int, consecutiveSilentPolls: Int) -> Bool {
        if elapsedMs >= config.maxMs { return true }
        guard elapsedMs >= config.minMs else { return false }
        return consecutiveSilentPolls >= config.requiredSilentPolls
    }

    // MARK: - SNR estimation + speech-like tail (Task 3)

    /// Estimated room SNR in dB: peak (95th percentile) minus floor (5th
    /// percentile) over `windowMs` RMS energies, clamped [-60, 60].
    /// Pure; headless-testable. Uses the same `windowedEnergiesDb` /
    /// `percentile` primitives as `tailIsSilent` and `SpeechQualityGuard`.
    static func estimatedSNR(
        samples: [Float],
        sampleRate: Int,
        windowMs: Int = 20
    ) -> Float {
        guard !samples.isEmpty else { return 0 }
        var energies = SilenceTrimmer.windowedEnergiesDb(samples: samples, sampleRate: sampleRate, windowMs: windowMs)
        energies.sort()
        let floor = SilenceTrimmer.percentile(inSorted: energies, p: 0.05)
        let peak = SilenceTrimmer.percentile(inSorted: energies, p: 0.95)
        let snr = peak - floor
        return min(60, max(0, snr))
    }

    /// Tail contains speech-like energy: ANY window exceeds
    /// `floorDb + floorMarginDb` (relative) AND is above `absoluteCapDb`.
    /// The `floorMarginDb = 3` mapping is intentionally more sensitive than
    /// `tailIsSilent`'s 6 dB stop margin — the 0.08 linear ratio (≈ -11 dB)
    /// from Jot lands between them; 3 dB is the chosen Kalam probe-verified
    /// operating point (see plan review amendment 1).
    static func tailIsSpeechLike(
        samples: [Float],
        sampleRate: Int,
        windowMs: Int = 20,
        floorMarginDb: Float = 5,
        absoluteCapDb: Float = -35
    ) -> Bool {
        !tailIsSilent(
            samples: samples,
            sampleRate: sampleRate,
            windowMs: windowMs,
            stopMarginDb: floorMarginDb,
            absoluteCapDb: absoluteCapDb
        )
    }

    /// Effective ceiling under the extension policy. Pure.
    static func effectiveMaxMs(
        config: Config,
        segmentEstimateMs: Int,
        snrDb: Float
    ) -> Int {
        switch config.extensionPolicy {
        case .fixed:
            return config.maxMs
        case .snrAware(let c):
            if snrDb < c.trustSnrDb {
                // Low-SNR: extend toward absolute backstop, never clip early.
                return c.absoluteCapMs
            } else {
                // Trusted room: per-segment cap, bounded by absolute.
                let relativeCapMs = Int(Float(segmentEstimateMs) * c.relativeCap)
                let cap = max(config.maxMs, relativeCapMs)
                return min(c.absoluteCapMs, cap)
            }
        }
    }

    /// Quiet polls required before finishing in the post-min window.
    static func requiredQuietPolls(
        config: Config,
        snrDb: Float
    ) -> Int {
        switch config.extensionPolicy {
        case .fixed:
            return config.requiredSilentPolls
        case .snrAware(let c):
            if snrDb < c.trustSnrDb {
                return config.requiredSilentPolls
            } else {
                let quietPolls = (c.quietToStopMs + config.pollIntervalMs - 1) / config.pollIntervalMs
                return max(config.requiredSilentPolls, quietPolls)
            }
        }
    }

    /// SNR-aware finish predicate. Retains the 60 ms floor + 3-poll posture
    /// in ALL modes; low-SNR never clips, trusted waits for quietToStopMs.
    static func shouldFinishExtended(
        config: Config,
        segmentEstimateMs: Int,
        snrDb: Float,
        elapsedMs: Int,
        consecutiveSilentPolls: Int,
        tailIsSpeechLike: Bool
    ) -> Bool {
        let effectiveMax = effectiveMaxMs(config: config, segmentEstimateMs: segmentEstimateMs, snrDb: snrDb)
        if elapsedMs >= effectiveMax { return true }
        guard elapsedMs >= config.minMs else { return false }
        // If tail still carries speech-like energy, don't finish early —
        // the trailing phoneme hasn't landed regardless of silent-poll count.
        if tailIsSpeechLike { return false }
        let required = requiredQuietPolls(config: config, snrDb: snrDb)
        return consecutiveSilentPolls >= required
    }

    struct KeyUpRingAnalysis: Equatable, Sendable {
        let snrDb: Float
        let trailingQuietMs: Int
        let trailingEnergyDropDb: Float
        let lastWindowDb: Float
        let quietThresholdDb: Float

        init(
            snrDb: Float,
            trailingQuietMs: Int,
            trailingEnergyDropDb: Float = 0,
            lastWindowDb: Float = -120,
            quietThresholdDb: Float = -35
        ) {
            self.snrDb = snrDb
            self.trailingQuietMs = trailingQuietMs
            self.trailingEnergyDropDb = trailingEnergyDropDb
            self.lastWindowDb = lastWindowDb
            self.quietThresholdDb = quietThresholdDb
        }
    }

    struct PreKeyUpCredit: Equatable, Sendable {
        let effectiveMinMs: Int
        let creditedQuietMs: Int
        let minPostKeyUpChecks: Int
    }

    /// Single-pass analysis of the recent waveform ring at PTT key-up.
    /// Computes room SNR (p95 - p05, exact parity with `estimatedSNR`), the
    /// contiguous trailing non-speech-like quiet duration (in ms) already
    /// present before key-up, and the trailing energy drop from prior ring peak
    /// to the latest window (`1F-1` optimistic key-up release detection). When
    /// `samples` has at least one full window and `samples.count` is not an exact
    /// multiple of the window size, trims leading remainder samples so windows
    /// align to the trailing edge (preventing a partial trailing slice from
    /// reporting a full `windowMs` of quiet).
    static func analyzeRingAtKeyUp(
        samples: [Float],
        sampleRate: Int,
        windowMs: Int = 20,
        floorMarginDb: Float = 5,
        absoluteCapDb: Float = -35,
        sessionPeakDb: Float? = nil
    ) -> KeyUpRingAnalysis {
        guard !samples.isEmpty else {
            return KeyUpRingAnalysis(snrDb: 0, trailingQuietMs: 0, trailingEnergyDropDb: 0, lastWindowDb: -120)
        }
        let winSamples = max(1, (sampleRate * windowMs) / 1000)
        let remainder = samples.count >= winSamples ? (samples.count % winSamples) : 0
        let energiesDb = SilenceTrimmer.windowedEnergiesDb(
            samples: samples, sampleRate: sampleRate, windowMs: windowMs,
            droppingLeadingSamples: remainder
        )
        let sorted = energiesDb.sorted()
        let floorDb = SilenceTrimmer.percentile(inSorted: sorted, p: 0.05)
        let peakDb = SilenceTrimmer.percentile(inSorted: sorted, p: 0.95)
        let effectivePeakDb = max(peakDb, sessionPeakDb ?? peakDb)
        let snrDb = min(60, max(0, effectivePeakDb - floorDb))
        let quietThreshold = min(floorDb + floorMarginDb, absoluteCapDb)
        var quietWindows = 0
        for db in energiesDb.reversed() {
            if db <= quietThreshold {
                quietWindows += 1
            } else {
                break
            }
        }
        let lastWindowDb = energiesDb.last ?? -120
        let priorPeakDb: Float = energiesDb.count > 1 ? (energiesDb.dropLast().max() ?? lastWindowDb) : lastWindowDb
        let trailingEnergyDropDb = max(0, priorPeakDb - lastWindowDb)
        return KeyUpRingAnalysis(
            snrDb: snrDb,
            trailingQuietMs: quietWindows * windowMs,
            trailingEnergyDropDb: trailingEnergyDropDb,
            lastWindowDb: lastWindowDb,
            quietThresholdDb: quietThreshold
        )
    }

    /// Credits pre-key-up trailing silence ONLY in trusted quiet rooms
    /// (`snrDb >= trustSnrDb`) on non-Bluetooth transports. Always retains a
    /// hardware/resampler flush floor (`creditedMinMs = 30 ms`) and at least
    /// 2 post-key-up quiet observations so a trailing phoneme arriving at t=0
    /// resets the credit and falls back to the full uncredited window.
    static func preKeyUpCredit(
        config: Config,
        snrDb: Float,
        trailingQuietMs: Int,
        isBluetooth: Bool
    ) -> PreKeyUpCredit {
        guard case .snrAware(let c) = config.extensionPolicy,
              !isBluetooth,
              snrDb >= c.trustSnrDb,
              trailingQuietMs > 0 else {
            return PreKeyUpCredit(
                effectiveMinMs: config.minMs,
                creditedQuietMs: 0,
                minPostKeyUpChecks: config.requiredSilentPolls
            )
        }
        let floorMs = min(config.minMs, max(0, c.creditedMinMs))
        let effectiveMinMs = max(floorMs, config.minMs - trailingQuietMs)
        let minChecks = min(config.requiredSilentPolls, 2)
        return PreKeyUpCredit(
            effectiveMinMs: effectiveMinMs,
            creditedQuietMs: trailingQuietMs,
            minPostKeyUpChecks: minChecks
        )
    }

    /// Back-dates the start of continuous silence by the already-silent tail
    /// window duration (clamped to `start`) so flushing a 60 ms tail window
    /// does not double-count on top of `quietToStopMs`.
    static func quietStartAfterTailClear(
        now: ContinuousClock.Instant,
        start: ContinuousClock.Instant,
        tailSampleCount: Int,
        sampleRate: Int = 16_000
    ) -> ContinuousClock.Instant {
        let tailNanoseconds = Int64((Double(max(0, tailSampleCount)) / Double(max(1, sampleRate)) * 1_000_000_000).rounded())
        return max(start, now - .nanoseconds(tailNanoseconds))
    }

    /// Effective quiet duration before early exit in trusted rooms: high-SNR
    /// non-Bluetooth captures at deep room floor (`<= highSnrTailPeakCapDb`) can
    /// settle in `highSnrQuietToStopMs` (65 ms) instead of 100 ms.
    static func effectiveQuietToStopMs(
        constants: ExtensionConstants,
        snrDb: Float,
        tailMaxWindowDb: Float,
        isBluetooth: Bool
    ) -> Int {
        guard !isBluetooth,
              snrDb >= constants.highSnrDb,
              tailMaxWindowDb <= constants.highSnrTailPeakCapDb else {
            return constants.quietToStopMs
        }
        return min(constants.quietToStopMs, constants.highSnrQuietToStopMs)
    }

    /// Monotonic continuous quiet duration finish predicate (immune to variable
    /// buffer-arrival intervals vs fixed 15 ms timer ticks).
    static func shouldFinishWithSilenceDuration(
        config: Config,
        segmentEstimateMs: Int,
        snrDb: Float,
        elapsedMs: Int,
        continuousQuietMs: Int,
        postKeyUpQuietChecks: Int,
        tailIsSpeechLike: Bool,
        effectiveMinMs: Int,
        minPostKeyUpChecks: Int,
        tailMaxWindowDb: Float = 0,
        isBluetooth: Bool = false
    ) -> Bool {
        let effectiveMax = effectiveMaxMs(config: config, segmentEstimateMs: segmentEstimateMs, snrDb: snrDb)
        if elapsedMs >= effectiveMax { return true }
        guard elapsedMs >= effectiveMinMs else { return false }
        if tailIsSpeechLike { return false }
        guard postKeyUpQuietChecks >= minPostKeyUpChecks else { return false }
        if case .snrAware(let c) = config.extensionPolicy, snrDb >= c.trustSnrDb {
            let quietTargetMs = effectiveQuietToStopMs(
                constants: c,
                snrDb: snrDb,
                tailMaxWindowDb: tailMaxWindowDb,
                isBluetooth: isBluetooth
            )
            return continuousQuietMs >= quietTargetMs
        }
        return true
    }

    struct TailStatus: Equatable, Sendable {
        let isSilent: Bool
        let isSpeechLike: Bool
        let maxWindowDb: Float
        let floorDb: Float

        init(isSilent: Bool, isSpeechLike: Bool, maxWindowDb: Float = -120, floorDb: Float = -120) {
            self.isSilent = isSilent
            self.isSpeechLike = isSpeechLike
            self.maxWindowDb = maxWindowDb
            self.floorDb = floorDb
        }
    }

    /// Single-pass tail check for SNR-aware polling: computes windowed RMS
    /// energies and the 5th-percentile floor once, returning both the stop
    /// silence predicate (`stopMarginDb`), the stricter speech-like
    /// predicate (`floorMarginDb`), and the peak tail window dBFS.
    static func analyzeTail(
        samples: [Float],
        sampleRate: Int,
        windowMs: Int = 20,
        stopMarginDb: Float = 6,
        floorMarginDb: Float = 5,
        absoluteCapDb: Float = -35
    ) -> TailStatus {
        guard !samples.isEmpty else { return TailStatus(isSilent: true, isSpeechLike: false) }
        let energiesDb = SilenceTrimmer.windowedEnergiesDb(
            samples: samples, sampleRate: sampleRate, windowMs: windowMs)
        guard !energiesDb.isEmpty else { return TailStatus(isSilent: true, isSpeechLike: false) }
        let floorDb = SilenceTrimmer.percentile(energiesDb, p: 0.05)
        let maxWindowDb = energiesDb.max() ?? -120
        let silentThreshold = min(floorDb + stopMarginDb, absoluteCapDb)
        let speechThreshold = min(floorDb + floorMarginDb, absoluteCapDb)
        let isSilent = energiesDb.allSatisfy { $0 <= silentThreshold }
        let isSpeechLike = !energiesDb.allSatisfy { $0 <= speechThreshold }
        return TailStatus(isSilent: isSilent, isSpeechLike: isSpeechLike, maxWindowDb: maxWindowDb, floorDb: floorDb)
    }

    /// Tail-silence verdict for a trailing sample slice (16 kHz mono).
    ///
    /// An EMPTY tail counts as silent (nothing published yet this session is
    /// not speech). Otherwise silent iff EVERY `windowMs` window is at or below BOTH:
    ///  - the slice's own 5th-percentile floor + `stopMarginDb` (relative,
    ///    matching the endpointer's stop margin), AND
    ///  - the `absoluteCapDb` cap — so a uniformly LOUD tail (continuous
    ///    speech) can never self-classify as silent, since its own floor
    ///    would track it under a purely relative rule.
    ///
    /// Known accepted trade-off: a steady very-low-level tone (<= -35 dBFS)
    /// classifies as silent. Harmless: such a tail carries no speech, the
    /// minimum still elapses, and the endpointer would discard it anyway.
    static func tailIsSilent(
        samples: [Float],
        sampleRate: Int,
        windowMs: Int = 20,
        stopMarginDb: Float = 6,
        absoluteCapDb: Float = -35
    ) -> Bool {
        guard !samples.isEmpty else { return true }
        let energiesDb = SilenceTrimmer.windowedEnergiesDb(
            samples: samples, sampleRate: sampleRate, windowMs: windowMs)
        guard !energiesDb.isEmpty else { return true }
        let floorDb = SilenceTrimmer.percentile(energiesDb, p: 0.05)
        let threshold = min(floorDb + stopMarginDb, absoluteCapDb)
        return energiesDb.allSatisfy { $0 <= threshold }
    }
}
