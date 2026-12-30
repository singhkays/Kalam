import Accelerate
@preconcurrency import FluidAudio
import Foundation
import KalamTextEngine

enum SpeculativeDiagnosticReason: String, Sendable, Equatable {
    case none
    case off
    case hit
    case chunked
    case noTriggerLowSnr = "no-trigger-low-snr"
    case noTriggerNoQuiet = "no-trigger-no-quiet"
    case noTriggerTooShort = "no-trigger-too-short"
    case noTriggerTooLong = "no-trigger-too-long"
    case noTriggerNotReady = "no-trigger-not-ready"
    case cancelledHoldQuiet = "cancelled-hold-quiet"
    case cancelledHoldPeak = "cancelled-hold-peak"
    case rejectSuffixPeak = "reject-suffix-peak"
    case rejectSuffixFloor = "reject-suffix-floor"
    case rejectPadMismatch = "reject-pad-mismatch"
    case decodeFailed = "decode-failed"

    var isNoTrigger: Bool {
        switch self {
        case .noTriggerLowSnr, .noTriggerNoQuiet, .noTriggerTooShort, .noTriggerTooLong, .noTriggerNotReady:
            return true
        default:
            return false
        }
    }
}

/// Pure, conservative impulse-click classifier distinguishing isolated mechanical
/// key-up transients (< 20 ms, e.g. Right Command release clicks around -28..-29 dBFS)
/// from genuine spoken syllables, soft endings, plosives, or resumed speech.
///
/// Safety posture: ending accuracy is sacred. Every criterion must hold simultaneously;
/// any ambiguous, sustained (>= 20 ms), continuous-across-cutoff, or loud (> -21.4 dBFS)
/// signal is rejected so finalization decodes the full drained buffer.
enum KeyUpClickClassifier {
    /// Fine temporal frame width for impulse envelope analysis (2 ms = 32 samples @ 16 kHz).
    static let frameMs = 2
    /// Maximum bounding span of elevated frames (strictly < 20 ms -> <= 18 ms, i.e. <= 9 x 2 ms frames).
    static let maxImpulseSpanMs = 18
    /// Peak amplitude cap (~ -21.4 dBFS): clears mechanical key-up clicks (-28..-29 dBFS)
    /// with ~7 dB headroom while unconditionally rejecting loud speech (>= -20 dBFS).
    static let maxClickPeakAmplitude: Float = 0.085
    /// Quiet separation required immediately before impulse onset (blocks speech
    /// decaying seamlessly across the snapshot boundary from classifying as a click).
    static let minPreImpulseQuietMs = 6
    /// Quiet tail required immediately after impulse offset in a drained suffix
    /// (ensures the suffix returned to quiet and did not end mid-word).
    static let minPostImpulseQuietMs = 20
    /// Quiet separation required before a mechanical click already present near
    /// the trailing edge of the key-up ring.
    static let minPreClickQuietAtKeyUpMs = 10
    /// Minimum quiet trailing margin after a key-up ring click so rising speech
    /// onsets at the final sample are never classified as clicks.
    static let minPostClickQuietAtKeyUpMs = 4
    /// Minimum local 20 ms crest factor (peak / rms_20ms in dB): sharp mechanical
    /// impacts exceed ~9-18 dB, whereas flat tones and steady consonants sit at 3-6 dB.
    static let minCrestFactorDb: Float = 7.5
    /// Fine sub-frame width (1 ms = 16 samples @ 16 kHz) for phase-invariant core
    /// energy concentration analysis across 2 ms frame boundaries.
    static let coreSubFrameMs = 1
    /// Core window width around the peak sub-frame (4 ms = 4 x 1 ms sub-frames)
    /// for energy concentration (rejects spread stop-consonant aspiration tails).
    static let coreWindowMs = 4
    /// Minimum fraction of excess impulse energy concentrated inside `coreWindowMs`
    /// containing the peak sub-frame (rejects flat/aspirated 6-18 ms consonant bursts).
    static let minCoreEnergyRatio: Float = 0.75
    /// Amplitude fraction of peak defining the impulse's high-amplitude plateau.
    static let halfPeakAmplitudeRatio: Float = 0.5
    /// Maximum sample-exact span (ms) between the first and last sample at or above
    /// `halfPeakAmplitudeRatio * peak`. Exponential switch ring-downs up to tau ~ 4 ms
    /// fall below 50% within <= 2.8 ms, while final stop-consonant aspiration bursts
    /// (/t/, /k/) sustain 3.6-6+ ms plateaus.
    static let maxHalfPeakSpanMs: Float = 3.0

    enum RejectionReason: String, Equatable, Sendable {
        case invalidBounds
        case noElevatedEnergy
        case peakTooHigh
        case durationTooLong
        case missingPreQuiet
        case missingPostQuiet
        case crestTooLow
        case energyTooSpread
        case sustainedPlateau
    }

    enum Verdict: Equatable, Sendable {
        case isolatedMechanicalClick(spanMs: Int, peakDb: Int, crestDb: Int)
        case notClick(RejectionReason)

        var isIsolatedMechanicalClick: Bool {
            if case .isolatedMechanicalClick = self { return true }
            return false
        }
    }

    static func isIsolatedMechanicalClick(
        in samples: [Float],
        suffixStart: Int,
        sampleRate: Int = 16_000,
        floorDb: Float,
        quietThresholdDb: Float
    ) -> Bool {
        classifySuffix(
            in: samples,
            suffixStart: suffixStart,
            sampleRate: sampleRate,
            floorDb: floorDb,
            quietThresholdDb: quietThresholdDb
        ).isIsolatedMechanicalClick
    }

    static func classifySuffix(
        in samples: [Float],
        suffixStart: Int,
        sampleRate: Int = 16_000,
        floorDb: Float,
        quietThresholdDb: Float
    ) -> Verdict {
        guard sampleRate > 0, suffixStart > 0, suffixStart < samples.count else {
            return .notClick(.invalidBounds)
        }
        return classifyRegion(
            in: samples,
            regionStart: suffixStart,
            sampleRate: sampleRate,
            floorDb: floorDb,
            quietThresholdDb: quietThresholdDb,
            minPreQuietMs: minPreImpulseQuietMs,
            minPostQuietMs: minPostImpulseQuietMs
        )
    }

    static func isTrailingMechanicalClickAtKeyUp(
        in ringSamples: [Float],
        sampleRate: Int = 16_000,
        floorDb: Float,
        quietThresholdDb: Float
    ) -> Bool {
        classifyTrailingKeyUpRingClick(
            in: ringSamples,
            sampleRate: sampleRate,
            floorDb: floorDb,
            quietThresholdDb: quietThresholdDb
        ).isIsolatedMechanicalClick
    }

    /// Detects an isolated mechanical key-up click that already landed near the
    /// trailing edge of the key-up ring after >= `minPreClickQuietAtKeyUpMs` of
    /// quiet and already decayed back into >= `minPostClickQuietAtKeyUpMs` of quiet.
    static func classifyTrailingKeyUpRingClick(
        in ringSamples: [Float],
        sampleRate: Int = 16_000,
        floorDb: Float,
        quietThresholdDb: Float
    ) -> Verdict {
        guard sampleRate > 0, !ringSamples.isEmpty else {
            return .notClick(.invalidBounds)
        }
        let frameSamples = max(1, (sampleRate * frameMs) / 1000)
        let preQuietFrames = max(1, minPreClickQuietAtKeyUpMs / frameMs)
        let postQuietFrames = max(1, minPostClickQuietAtKeyUpMs / frameMs)
        let maxSpanFrames = max(1, maxImpulseSpanMs / frameMs)
        let totalFrames = ringSamples.count / frameSamples
        guard totalFrames >= preQuietFrames + postQuietFrames + 1 else {
            return .notClick(.invalidBounds)
        }

        // Align frames to the trailing edge of the ring so the newest samples
        // sit in complete 2 ms frames.
        let alignedOrigin = ringSamples.count - totalFrames * frameSamples
        return ringSamples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return .notClick(.invalidBounds) }

            func frameIsElevated(_ frameIndex: Int) -> Bool {
                let start = alignedOrigin + frameIndex * frameSamples
                let stats = scanFrame(base: base, start: start, end: start + frameSamples)
                return stats.db > quietThresholdDb || stats.peak > SpeculativeASRPolicy.suffixPeakQuietCeiling
            }

            // 1. Require trailing quiet frames after the click so a rising speech
            //    onset at the very end of the ring is never misclassified.
            var idx = totalFrames - 1
            var trailingQuiet = 0
            while idx >= 0 && !frameIsElevated(idx) {
                trailingQuiet += 1
                idx -= 1
            }
            guard idx >= 0 else { return .notClick(.noElevatedEnergy) }
            guard trailingQuiet >= postQuietFrames else { return .notClick(.missingPostQuiet) }

            // 2. Walk backwards across the trailing elevated cluster until we see
            //    `preQuietFrames` consecutive quiet frames separating it from speech.
            let lastElevated = idx
            var firstElevated = idx
            var quietRun = 0
            while idx >= 0 {
                if frameIsElevated(idx) {
                    firstElevated = idx
                    quietRun = 0
                    if (lastElevated - firstElevated + 1) > maxSpanFrames {
                        return .notClick(.durationTooLong)
                    }
                } else {
                    quietRun += 1
                    if quietRun >= preQuietFrames {
                        break
                    }
                }
                idx -= 1
            }
            guard quietRun >= preQuietFrames else {
                return .notClick(.missingPreQuiet)
            }

            let regionStart = alignedOrigin + firstElevated * frameSamples
            return classifyRegion(
                in: ringSamples,
                regionStart: regionStart,
                sampleRate: sampleRate,
                floorDb: floorDb,
                quietThresholdDb: quietThresholdDb,
                minPreQuietMs: minPreClickQuietAtKeyUpMs,
                minPostQuietMs: minPostClickQuietAtKeyUpMs
            )
        }
    }

    private struct FrameStats {
        let meanSq: Float
        let db: Float
        let peak: Float
        let peakIndex: Int
    }

    private static func scanFrame(
        base: UnsafePointer<Float>,
        start: Int,
        end: Int
    ) -> FrameStats {
        let count = max(1, end - start)
        var sumSq: Float = 0
        var peak: Float = 0
        var peakIndex = start
        for i in start..<end {
            let s = base[i]
            sumSq += s * s
            let a = abs(s)
            if a > peak {
                peak = a
                peakIndex = i
            }
        }
        let meanSq = sumSq / Float(count)
        let rms = sqrt(meanSq)
        let db = max(-60.0, min(0.0, 20.0 * log10f(max(rms, 1e-6))))
        return FrameStats(meanSq: meanSq, db: db, peak: peak, peakIndex: peakIndex)
    }

    private static func classifyRegion(
        in samples: [Float],
        regionStart: Int,
        sampleRate: Int,
        floorDb: Float,
        quietThresholdDb: Float,
        minPreQuietMs: Int,
        minPostQuietMs: Int
    ) -> Verdict {
        let frameSamples = max(1, (sampleRate * frameMs) / 1000)
        let minPreSamples = (sampleRate * minPreQuietMs) / 1000
        let minPostSamples = (sampleRate * minPostQuietMs) / 1000
        let regionCount = samples.count - regionStart
        guard regionCount >= minPostSamples + 1 else {
            return .notClick(.missingPostQuiet)
        }

        return samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return .notClick(.invalidBounds) }

            let frameCount = (regionCount + frameSamples - 1) / frameSamples
            var overallPeak: Float = 0
            var overallPeakIndex = regionStart
            var firstElevated: Int?
            var lastElevated: Int?

            for frameIdx in 0..<frameCount {
                let start = regionStart + frameIdx * frameSamples
                let end = min(buffer.count, start + frameSamples)
                let stats = scanFrame(base: base, start: start, end: end)

                if stats.peak > overallPeak {
                    overallPeak = stats.peak
                    overallPeakIndex = stats.peakIndex
                }
                if overallPeak > maxClickPeakAmplitude {
                    return .notClick(.peakTooHigh)
                }

                let isElevated = stats.db > quietThresholdDb || stats.peak > SpeculativeASRPolicy.suffixPeakQuietCeiling
                if isElevated {
                    if firstElevated == nil { firstElevated = frameIdx }
                    lastElevated = frameIdx
                }
            }

            guard let first = firstElevated, let last = lastElevated else {
                return .notClick(.noElevatedEnergy)
            }

            let spanFrames = last - first + 1
            let spanMs = spanFrames * frameMs
            guard spanMs <= maxImpulseSpanMs else {
                return .notClick(.durationTooLong)
            }

            let elevatedEndSample = min(buffer.count, regionStart + (last + 1) * frameSamples)
            guard (buffer.count - elevatedEndSample) >= minPostSamples else {
                return .notClick(.missingPostQuiet)
            }

            // Verify quiet separation immediately preceding onset across the
            // cutoff boundary so trailing speech decaying past cutoff is never
            // mistaken for an isolated mechanical click.
            let elevatedStartSample = regionStart + first * frameSamples
            let preQuietFrameCount = max(1, minPreQuietMs / frameMs)
            guard elevatedStartSample >= preQuietFrameCount * frameSamples else {
                return .notClick(.missingPreQuiet)
            }
            for step in 1...preQuietFrameCount {
                let end = elevatedStartSample - (step - 1) * frameSamples
                let start = end - frameSamples
                let preStats = scanFrame(base: base, start: start, end: end)
                if preStats.db > quietThresholdDb || preStats.peak > SpeculativeASRPolicy.suffixPeakQuietCeiling {
                    return .notClick(.missingPreQuiet)
                }
            }

            // Local 20 ms crest factor centered on the peak sample within a
            // quiet-bounded window so pre-cutoff speech cannot distort the ratio.
            let crestWinSamples = max(1, (sampleRate * 20) / 1000)
            let crestWindowFloor = max(0, elevatedStartSample - minPreSamples)
            let crestOrigin = minPostQuietMs >= 20 ? regionStart : crestWindowFloor
            let maxStart = max(crestOrigin, buffer.count - crestWinSamples)
            let crestStart = max(crestOrigin, min(overallPeakIndex - crestWinSamples / 2, maxStart))
            let crestEnd = min(buffer.count, crestStart + crestWinSamples)
            let crestStats = scanFrame(base: base, start: crestStart, end: crestEnd)
            let crestRms = sqrt(crestStats.meanSq)
            let crestDb = 20.0 * log10f(max(overallPeak, 1e-6) / max(crestRms, 1e-6))
            guard crestDb >= minCrestFactorDb else {
                return .notClick(.crestTooLow)
            }

            // Excess impulse energy must be tightly concentrated within a narrow
            // 4 ms core (1 ms sub-frames, phase-invariant across 2 ms grid boundaries)
            // containing the peak sub-frame (rejects stop-consonant aspiration tails).
            let floorPower: Float = floorDb <= -100 ? 0 : powf(10.0, floorDb / 10.0)
            let subFrameSamples = max(1, (sampleRate * coreSubFrameMs) / 1000)
            let elevatedSampleCount = max(1, elevatedEndSample - elevatedStartSample)
            let subFrameCount = (elevatedSampleCount + subFrameSamples - 1) / subFrameSamples
            let coreSubFrames = max(1, coreWindowMs / coreSubFrameMs)
            if subFrameCount > coreSubFrames {
                var subMeanSq = [Float]()
                subMeanSq.reserveCapacity(subFrameCount)
                var totalExcess: Float = 0
                var totalRaw: Float = 0
                for idx in 0..<subFrameCount {
                    let s = elevatedStartSample + idx * subFrameSamples
                    let e = min(elevatedEndSample, s + subFrameSamples)
                    let subStats = scanFrame(base: base, start: s, end: e)
                    subMeanSq.append(subStats.meanSq)
                    totalExcess += max(0, subStats.meanSq - floorPower)
                    totalRaw += subStats.meanSq
                }
                let useRaw = totalExcess <= 1e-12
                let totalEnergy = useRaw ? totalRaw : totalExcess
                guard totalEnergy > 0 else { return .notClick(.energyTooSpread) }

                let rawPeakSub = (overallPeakIndex - elevatedStartSample) / subFrameSamples
                let peakSub = max(0, min(subFrameCount - 1, rawPeakSub))
                let minWindowStart = max(0, peakSub - coreSubFrames + 1)
                let maxWindowStart = min(peakSub, subFrameCount - coreSubFrames)
                var bestCoreEnergy: Float = 0
                if minWindowStart <= maxWindowStart {
                    for wStart in minWindowStart...maxWindowStart {
                        var sum: Float = 0
                        for idx in wStart..<(wStart + coreSubFrames) {
                            sum += useRaw ? subMeanSq[idx] : max(0, subMeanSq[idx] - floorPower)
                        }
                        if sum > bestCoreEnergy { bestCoreEnergy = sum }
                    }
                }
                let coreRatio = bestCoreEnergy / totalEnergy
                guard coreRatio >= minCoreEnergyRatio else {
                    return .notClick(.energyTooSpread)
                }
            }

            // Sample-exact half-amplitude plateau bound: mechanical switch impacts
            // peak instantaneously and decay exponentially (< 3 ms above 50% peak),
            // whereas final stop-consonant bursts (/t/, /k/) sustain 3.6-6+ ms plateaus.
            let halfPeakThreshold = overallPeak * halfPeakAmplitudeRatio
            var firstHalfPeakIndex = overallPeakIndex
            var lastHalfPeakIndex = overallPeakIndex
            var foundHalfPeak = false
            for i in elevatedStartSample..<elevatedEndSample {
                if abs(base[i]) >= halfPeakThreshold {
                    if !foundHalfPeak {
                        firstHalfPeakIndex = i
                        foundHalfPeak = true
                    }
                    lastHalfPeakIndex = i
                }
            }
            let maxHalfPeakSpanSamples = max(1, Int((Float(sampleRate) * maxHalfPeakSpanMs / 1000.0).rounded()))
            guard (lastHalfPeakIndex - firstHalfPeakIndex) <= maxHalfPeakSpanSamples else {
                return .notClick(.sustainedPlateau)
            }

            let peakDb = overallPeak > 0 ? Int((20.0 * log10(Double(overallPeak))).rounded()) : -120
            return .isolatedMechanicalClick(
                spanMs: spanMs,
                peakDb: peakDb,
                crestDb: Int(crestDb.rounded())
            )
        }
    }
}

/// Pure policy and payload types for 1C-2A speculative end-of-utterance ASR.
///
/// While PTT is still held in a trusted, non-Bluetooth room, once the trailing
/// waveform ring shows sustained silence (`>= 120 ms`) after at least 0.5 s of
/// captured speech, Kalam snapshots the buffer and begins preparation + ASR
/// speculatively. At key-up, if no new speech arrived after the snapshot, the
/// pre-decoded result is reused immediately.
enum SpeculativeASRPolicy {
    /// Minimum captured 16 kHz audio before speculative pre-decode starts (0.5 s).
    static let minCapturedSamples = 8_000
    /// Maximum captured 16 kHz audio for single-window speculative pre-decode (15.0 s).
    static let maxSpeculativeSamples = 240_000
    /// Trailing quiet duration required while PTT is still held (80 ms).
    static let triggerTrailingQuietMs = 80
    /// Post-key-up speculative trigger delay (1E-1) after PTT release when no
    /// pre-release speculative decode is running.
    static let postKeyUpTriggerDelayMs = 15
    /// Immediate t=0 speculative trigger threshold when trailing quiet already
    /// spans >= 40 ms at PTT key-up.
    static let postKeyUpImmediateQuietMs = 40
    /// Optimistic falling-energy speculative trigger delay (1F-1) when trailing
    /// energy drops sharply (`>= 12 dB` below prior ring peak) and finishes
    /// below `-40 dBFS`.
    static let postKeyUpFallingDelayMs = 5
    /// Minimum trailing energy drop (dB) below prior ring peak for falling-energy trigger.
    static let postKeyUpFallingDropDb: Float = 12
    /// Maximum latest-window RMS (dBFS) required for falling-energy trigger.
    static let postKeyUpFallingCeilingDb: Float = -40
    /// Conservative Bluetooth/HFP post-key-up overlap delay (1F-3) to stay
    /// safely behind Bluetooth SCO codec drain before snapshotting.
    static let bluetoothPostKeyUpTriggerDelayMs = 90
    /// Minimum contiguous quiet windows required for Bluetooth/HFP key-up overlap.
    static let bluetoothPostKeyUpMinTrailingQuietMs = 40
    /// Minimum trailing quiet windows once key-up occurred to avoid burning ANE
    /// while active trailing phonemes are still arriving.
    static let postKeyUpMinTrailingQuietMs = 20
    /// Peak amplitude ceiling (~ -24.4 dBFS) for post-snapshot suffix reuse;
    /// clears -43 dBFS ambient crest peaks (-33 dBFS) and mechanical key-up clicks (-28 dBFS).
    static let suffixPeakQuietCeiling: Float = 0.06
    /// Trailing fine sub-window (10 ms) inspected at key-up to detect clean immediate
    /// releases where speech ended < 20 ms before key-up without firing mid-word.
    static let immediateKeyUpTrailingSubwindowMs = 10

    enum MidHoldPostSnapshotVerdict: Equatable, Sendable {
        case quiet
        case parkedTransientBlip
        case cancelPeak(peakDb: Int)
        case cancelSustainedSpeech(maxDb: Int)
    }

    /// Evaluates ring PCM arriving after a speculative snapshot during hold or at
    /// key-up handoff. Definite loud speech (> `maxClickPeakAmplitude`) or sustained
    /// speech (>= 20 ms elevated) invalidates; brief (< 20 ms) non-loud partial-window
    /// spikes and isolated clicks are parked non-destructively until complete drain.
    static func evaluateMidHoldPostSnapshot(
        ringSamples: [Float],
        postSnapshotCount: Int,
        sampleRate: Int = 16_000,
        floorMarginDb: Float = 5,
        absoluteCapDb: Float = -35
    ) -> MidHoldPostSnapshotVerdict {
        guard postSnapshotCount > 0, !ringSamples.isEmpty, sampleRate > 0 else {
            return .quiet
        }
        let inspectedCount = min(postSnapshotCount, ringSamples.count)
        let suffixStart = ringSamples.count - inspectedCount

        let peak = suffixPeakAmplitude(sampleCount: inspectedCount, in: ringSamples)
        if peak > KeyUpClickClassifier.maxClickPeakAmplitude {
            let peakDb = peak > 0 ? Int((20.0 * log10(Double(peak))).rounded()) : -120
            return .cancelPeak(peakDb: peakDb)
        }

        let winSamples = max(1, (sampleRate * 20) / 1000)
        let remainder = ringSamples.count >= winSamples ? (ringSamples.count % winSamples) : 0
        let energiesDb = SilenceTrimmer.windowedEnergiesDb(
            samples: ringSamples,
            sampleRate: sampleRate,
            windowMs: 20,
            droppingLeadingSamples: remainder
        )
        let floorDb = energiesDb.isEmpty ? -120 : SilenceTrimmer.percentile(energiesDb, p: 0.05)
        let quietThreshold = min(floorDb + floorMarginDb, absoluteCapDb)

        // Fast path matching `evaluateReuse`: if neither peak nor any 20 ms (or
        // partial) post-snapshot window exceeds the quiet threshold, treat the
        // suffix as quiet without letting 2 ms colored-noise crests misfire.
        let suffixEnergies = SilenceTrimmer.windowedEnergiesDb(
            samples: ringSamples,
            sampleRate: sampleRate,
            windowMs: 20,
            droppingLeadingSamples: suffixStart
        )
        let hasWindowFloorViolation = suffixEnergies.contains { $0 > quietThreshold }
        if peak <= suffixPeakQuietCeiling && !hasWindowFloorViolation {
            return .quiet
        }

        let frameSamples = max(1, (sampleRate * KeyUpClickClassifier.frameMs) / 1000)
        return ringSamples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return .quiet }
            let frameCount = (inspectedCount + frameSamples - 1) / frameSamples
            var firstElevated: Int?
            var lastElevated: Int?
            var maxElevatedDb: Float = -120

            for frameIdx in 0..<frameCount {
                let start = suffixStart + frameIdx * frameSamples
                let end = min(buffer.count, start + frameSamples)
                let count = max(1, end - start)
                var sumSq: Float = 0
                var framePeak: Float = 0
                for i in start..<end {
                    let s = base[i]
                    sumSq += s * s
                    let a = abs(s)
                    if a > framePeak { framePeak = a }
                }
                let rms = sqrt(sumSq / Float(count))
                let db = max(-60.0, min(0.0, 20.0 * log10f(max(rms, 1e-6))))
                if db > quietThreshold || framePeak > suffixPeakQuietCeiling {
                    if firstElevated == nil { firstElevated = frameIdx }
                    lastElevated = frameIdx
                    if db > maxElevatedDb { maxElevatedDb = db }
                }
            }

            guard let first = firstElevated, let last = lastElevated else {
                return .quiet
            }
            let spanMs = (last - first + 1) * KeyUpClickClassifier.frameMs
            if spanMs <= KeyUpClickClassifier.maxImpulseSpanMs {
                return .parkedTransientBlip
            }
            return .cancelSustainedSpeech(maxDb: Int(maxElevatedDb.rounded()))
        }
    }

    /// Decides whether non-Bluetooth key-up may launch an overlapping speculative
    /// decode immediately (t = 0) in parallel with post-roll drain.
    /// Guards against wasting ANE on active mid-word speech, noisy rooms, or
    /// Bluetooth, while enabling immediate overlap on clean releases (>= 10 ms quiet
    /// or sharp energy decay) and isolated trailing mechanical key-up clicks.
    static func shouldTriggerImmediateKeyUpOverlap(
        uncommittedSamples: Int,
        ringSamples: [Float],
        ringAnalysis: PostRollDecision.KeyUpRingAnalysis,
        trustSnrDb: Float,
        floorMarginDb: Float = 5,
        absoluteCapDb: Float = -35,
        sessionPeakDb: Float? = nil,
        sampleRate: Int = 16_000,
        isBluetooth: Bool
    ) -> Bool {
        guard !isBluetooth,
              (minCapturedSamples...maxSpeculativeSamples).contains(uncommittedSamples) else {
            return false
        }
        if ringAnalysis.snrDb >= trustSnrDb,
           ringAnalysis.trailingQuietMs >= postKeyUpMinTrailingQuietMs {
            return true
        }
        guard !ringSamples.isEmpty, sampleRate > 0 else { return false }

        let winSamples = max(1, (sampleRate * 20) / 1000)
        let remainder = ringSamples.count >= winSamples ? (ringSamples.count % winSamples) : 0
        let energiesDb = SilenceTrimmer.windowedEnergiesDb(
            samples: ringSamples,
            sampleRate: sampleRate,
            windowMs: 20,
            droppingLeadingSamples: remainder
        )
        guard !energiesDb.isEmpty else { return false }
        let floorDb = SilenceTrimmer.percentile(energiesDb, p: 0.05)
        let quietThreshold = min(floorDb + floorMarginDb, absoluteCapDb)
        // Measure trailing drop against the ring-local peak ONLY (never stale
        // `sessionPeakDb` from seconds earlier, which is already reflected in
        // `ringAnalysis.snrDb`) so steady attenuated soft endings do not
        // masquerade as a sharp drop into quiet.
        let ringPriorPeakDb = energiesDb.count > 1 ? (energiesDb.dropLast().max() ?? -120) : (energiesDb.last ?? -120)

        // Check trailing 10 ms sub-window for clean immediate releases (where speech
        // finished 10-19 ms before key-up, or a continuous final word filled the
        // 256 ms ring so p05 had not yet seen two full 20 ms quiet windows).
        // Require BOTH a sharp ring-local drop (`>= requiredDropDb`) AND quietness
        // at or below both `quietThreshold` and `postKeyUpFallingCeilingDb` (-40 dBFS)
        // so brief stop-closure dips and soft ongoing speech wait for post-roll.
        let subSamples = max(1, (sampleRate * immediateKeyUpTrailingSubwindowMs) / 1000)
        if ringSamples.count >= subSamples {
            let tailStart = ringSamples.count - subSamples
            let (tailDb, tailPeak) = sliceEnergyDbAndPeak(in: ringSamples, range: tailStart..<ringSamples.count)
            let requiredDropDb = max(trustSnrDb, postKeyUpFallingDropDb)
            if tailPeak <= suffixPeakQuietCeiling,
               tailDb <= quietThreshold,
               tailDb <= postKeyUpFallingCeilingDb,
               (ringPriorPeakDb - tailDb) >= requiredDropDb {
                return true
            }
        }

        // If an isolated mechanical key-up click already landed at the trailing edge
        // of an otherwise quiet trusted ring, do not let it block key-up overlap.
        if ringAnalysis.snrDb >= trustSnrDb,
           KeyUpClickClassifier.isTrailingMechanicalClickAtKeyUp(
               in: ringSamples,
               sampleRate: sampleRate,
               floorDb: floorDb,
               quietThresholdDb: quietThreshold
           ) {
            return true
        }
        return false
    }

    private static func sliceEnergyDbAndPeak(in samples: [Float], range: Range<Int>) -> (db: Float, peak: Float) {
        guard !range.isEmpty else { return (-120, 0) }
        return samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return (-120, 0) }
            var sumSq: Float = 0
            var peak: Float = 0
            for i in range {
                let s = base[i]
                sumSq += s * s
                let a = abs(s)
                if a > peak { peak = a }
            }
            let rms = sqrt(sumSq / Float(range.count))
            let db = max(-60.0, min(0.0, 20.0 * log10f(max(rms, 1e-6))))
            return (db, peak)
        }
    }

    static func shouldTrigger(
        capturedSamples: Int,
        lastSpeculatedSampleCount: Int?,
        ringAnalysis: PostRollDecision.KeyUpRingAnalysis,
        trustSnrDb: Float,
        isBluetooth: Bool
    ) -> Bool {
        guard !isBluetooth,
              (minCapturedSamples...maxSpeculativeSamples).contains(capturedSamples),
              ringAnalysis.snrDb >= trustSnrDb,
              ringAnalysis.trailingQuietMs >= triggerTrailingQuietMs,
              lastSpeculatedSampleCount != capturedSamples else {
            return false
        }
        return true
    }

    static func postKeyUpDelaySatisfied(
        elapsedMs: Int,
        trailingQuietMs: Int,
        trailingEnergyDropDb: Float = 0,
        lastWindowDb: Float = 0,
        isBluetooth: Bool = false
    ) -> Bool {
        if isBluetooth {
            return elapsedMs >= bluetoothPostKeyUpTriggerDelayMs &&
                trailingQuietMs >= bluetoothPostKeyUpMinTrailingQuietMs
        }
        if trailingQuietMs >= postKeyUpImmediateQuietMs { return true }
        if elapsedMs >= postKeyUpFallingDelayMs,
           trailingEnergyDropDb >= postKeyUpFallingDropDb,
           lastWindowDb <= postKeyUpFallingCeilingDb {
            return true
        }
        return elapsedMs >= postKeyUpTriggerDelayMs && trailingQuietMs >= postKeyUpMinTrailingQuietMs
    }

    static func shouldTriggerPostKeyUp(
        uncommittedSamples: Int,
        ringAnalysis: PostRollDecision.KeyUpRingAnalysis,
        trustSnrDb: Float,
        isBluetooth: Bool
    ) -> Bool {
        guard (minCapturedSamples...maxSpeculativeSamples).contains(uncommittedSamples),
              ringAnalysis.snrDb >= trustSnrDb else {
            return false
        }
        if isBluetooth {
            return ringAnalysis.trailingQuietMs >= bluetoothPostKeyUpMinTrailingQuietMs
        }
        if ringAnalysis.trailingQuietMs >= postKeyUpMinTrailingQuietMs {
            return true
        }
        return ringAnalysis.trailingEnergyDropDb >= postKeyUpFallingDropDb &&
            ringAnalysis.lastWindowDb <= postKeyUpFallingCeilingDb
    }

    enum ReuseVerdict: Equatable, Sendable {
        case reusable
        case rejectedEmpty
        case rejectedSuffixPeak(peakDb: Int)
        case rejectedSuffixFloor(maxSuffixDb: Int, thresholdDb: Int)
    }

    static func evaluateReuse(
        snapshotSampleCount: Int,
        finalSamples: [Float],
        sampleRate: Int = 16_000,
        floorMarginDb: Float = 5,
        absoluteCapDb: Float = -35
    ) -> ReuseVerdict {
        guard snapshotSampleCount > 0, finalSamples.count >= snapshotSampleCount else {
            return .rejectedEmpty
        }
        if finalSamples.count == snapshotSampleCount {
            return .reusable
        }
        let suffixCount = finalSamples.count - snapshotSampleCount
        let peakExceeded = suffixExceedsQuietPeak(sampleCount: suffixCount, in: finalSamples)
        let peakDb = peakExceeded ? suffixPeakDb(sampleCount: suffixCount, in: finalSamples) : -120

        let contextStart = max(0, snapshotSampleCount - 4_096)
        let contextEnergies = SilenceTrimmer.windowedEnergiesDb(
            samples: finalSamples,
            sampleRate: sampleRate,
            windowMs: 20,
            droppingLeadingSamples: contextStart
        )
        let floorDb = contextEnergies.isEmpty ? -120 : SilenceTrimmer.percentile(contextEnergies, p: 0.05)
        let quietThreshold = min(floorDb + floorMarginDb, absoluteCapDb)

        let suffixEnergies = SilenceTrimmer.windowedEnergiesDb(
            samples: finalSamples,
            sampleRate: sampleRate,
            windowMs: 20,
            droppingLeadingSamples: snapshotSampleCount
        )
        var maxViolatingDb: Float?
        for db in suffixEnergies where db > quietThreshold {
            maxViolatingDb = max(maxViolatingDb ?? db, db)
        }
        if !peakExceeded && maxViolatingDb == nil {
            return .reusable
        }
        if KeyUpClickClassifier.isIsolatedMechanicalClick(
            in: finalSamples,
            suffixStart: snapshotSampleCount,
            sampleRate: sampleRate,
            floorDb: floorDb,
            quietThresholdDb: quietThreshold
        ) {
            return .reusable
        }
        if peakExceeded {
            return .rejectedSuffixPeak(peakDb: peakDb)
        }
        return .rejectedSuffixFloor(
            maxSuffixDb: Int((maxViolatingDb ?? quietThreshold).rounded()),
            thresholdDb: Int(quietThreshold.rounded())
        )
    }

    static func canReuse(
        snapshotSampleCount: Int,
        finalSamples: [Float],
        sampleRate: Int = 16_000,
        floorMarginDb: Float = 5,
        absoluteCapDb: Float = -35
    ) -> Bool {
        evaluateReuse(
            snapshotSampleCount: snapshotSampleCount,
            finalSamples: finalSamples,
            sampleRate: sampleRate,
            floorMarginDb: floorMarginDb,
            absoluteCapDb: absoluteCapDb
        ) == .reusable
    }

    fileprivate static func suffixExceedsQuietPeak(sampleCount: Int, in samples: [Float]) -> Bool {
        suffixPeakAmplitude(sampleCount: sampleCount, in: samples) > suffixPeakQuietCeiling
    }

    fileprivate static func suffixExceedsClickPeak(sampleCount: Int, in samples: [Float]) -> Bool {
        suffixPeakAmplitude(sampleCount: sampleCount, in: samples) > KeyUpClickClassifier.maxClickPeakAmplitude
    }

    fileprivate static func suffixPeakDb(sampleCount: Int, in samples: [Float]) -> Int {
        let peak = suffixPeakAmplitude(sampleCount: sampleCount, in: samples)
        guard peak > 0 else { return -120 }
        return Int((20 * log10(Double(peak))).rounded())
    }

    private static func suffixPeakAmplitude(sampleCount: Int, in samples: [Float]) -> Float {
        let count = min(sampleCount, samples.count)
        guard count > 0 else { return 0 }
        var peak: Float = 0
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_maxmgv(base.advanced(by: buffer.count - count), 1, &peak, vDSP_Length(count))
        }
        return peak
    }

    static func holdTriggerBlocker(
        capturedSamples: Int,
        ringAnalysis: PostRollDecision.KeyUpRingAnalysis,
        trustSnrDb: Float
    ) -> SpeculativeDiagnosticReason {
        if capturedSamples < minCapturedSamples { return .noTriggerTooShort }
        if capturedSamples > maxSpeculativeSamples { return .noTriggerTooLong }
        if ringAnalysis.snrDb < trustSnrDb { return .noTriggerLowSnr }
        return .noTriggerNoQuiet
    }

    static func postKeyUpTriggerBlocker(
        uncommittedSamples: Int,
        ringAnalysis: PostRollDecision.KeyUpRingAnalysis,
        trustSnrDb: Float
    ) -> SpeculativeDiagnosticReason {
        if uncommittedSamples < minCapturedSamples { return .noTriggerTooShort }
        if uncommittedSamples > maxSpeculativeSamples { return .noTriggerTooLong }
        if ringAnalysis.snrDb < trustSnrDb { return .noTriggerLowSnr }
        return .noTriggerNoQuiet
    }
}

struct SpeculativeASROutcome: Sendable {
    let snapshotSampleCount: Int
    let padMs: Int
    let originalSampleCount: Int
    let trimmedSampleCount: Int
    let trimCompletedAt: ContinuousClock.Instant
    let quality: SpeechQualityGuard.Diagnostics
    let asrInputMs: Int
    let text: String
    let timings: [TranscriptTiming]
    let asrDurationMs: Int
    let postProcessed: TranscriptPostProcessor.Output?

    init(
        snapshotSampleCount: Int,
        padMs: Int,
        originalSampleCount: Int,
        trimmedSampleCount: Int,
        trimCompletedAt: ContinuousClock.Instant,
        quality: SpeechQualityGuard.Diagnostics,
        asrInputMs: Int,
        text: String,
        asrDurationMs: Int,
        timings: [TranscriptTiming] = [],
        postProcessed: TranscriptPostProcessor.Output? = nil
    ) {
        self.snapshotSampleCount = snapshotSampleCount
        self.padMs = padMs
        self.originalSampleCount = originalSampleCount
        self.trimmedSampleCount = trimmedSampleCount
        self.trimCompletedAt = trimCompletedAt
        self.quality = quality
        self.asrInputMs = asrInputMs
        self.text = text
        self.asrDurationMs = asrDurationMs
        self.timings = timings
        self.postProcessed = postProcessed
    }
}

struct SealedChunkResult: Sendable {
    let sampleRange: Range<Int>
    let result: SpeculativeASRTaskResult
}

enum SpeculativeASRTaskResult: Sendable {
    case transcribed(SpeculativeASROutcome)
    case noSpeech(originalSampleCount: Int, trimmedSampleCount: Int, quality: SpeechQualityGuard.Diagnostics?)
    case failedOrCancelled
}

@MainActor
protocol SpeculativeASRCapture {
    func publishedCallbackCount() -> Int
    func waitForNextBufferOrTimeout(afterCallbackCount: Int, timeoutNanoseconds: UInt64) async
    func recentRingSnapshot(expectedGeneration: Int, afterCallbackCount: Int?) -> AudioCaptureExchange.WaveformSnapshot?
    func snapshotCapturedSamples(expectedGeneration: Int, range: Range<Int>) -> [Float]?
}

extension AudioRecorder: SpeculativeASRCapture {}

enum BatchWindowReusePolicy {
    /// Minimum uncommitted 16 kHz capture before launching a `BatchWindowReuseContext`
    /// preview (16.0 s so FluidAudio's first `0..<238_080` window is complete with `isLastChunk == false`).
    static let firstPreviewMinUncommittedSamples = 256_000
    /// Sample stride between successive `BatchWindowReuseContext` previews (13.0 s, matching one window stride).
    static let nextPreviewStrideSamples = 208_000
    /// Maximum number of mid-hold previews per recording (bounded to FluidAudio's 16-entry cache).
    static let maxPreviewCount = 12

    static func shouldSchedulePreview(
        uncommittedSamples: Int,
        lastPreviewSampleCount: Int?,
        previewCount: Int
    ) -> Bool {
        guard previewCount < maxPreviewCount,
              uncommittedSamples >= firstPreviewMinUncommittedSamples else {
            return false
        }
        guard let lastPreviewSampleCount else { return true }
        return (uncommittedSamples - lastPreviewSampleCount) >= nextPreviewStrideSamples
    }
}

/// Owns speculative work for one capture generation. Key-up transfers this
/// session to finalization, so late cleanup can only touch its own tasks.
@MainActor
final class SpeculativeASRSession {
    typealias Decode = @MainActor (consuming [Float], Int, Int, TranscriptPostProcessor?) async -> SpeculativeASRTaskResult
    typealias WindowReusePreview = @MainActor @Sendable ([Float], BatchWindowReuseContext) async -> Void
    private typealias DecodeTask = Task<SpeculativeASRTaskResult, Never>

    enum TriggerSource: Equatable, Sendable {
        case none
        case hold
        case immediateKeyUpOverlap
        case postRoll
    }

    private struct PendingTail {
        let startSampleOffset: Int
        let snapshotSampleCount: Int
        let padMs: Int
        let triggerSource: TriggerSource
        let task: DecodeTask
        let request: InferenceRequest
        let quietThresholdDb: Float
        var hasPostSnapshotBlip = false
    }

    private struct SealedChunkEntry {
        let sampleRange: Range<Int>
        let padMs: Int
        let task: DecodeTask
        var completedResult: SpeculativeASRTaskResult?
    }

    private struct PredecodedSeamEntry {
        let sampleRange: Range<Int>
        let padMs: Int
        let task: DecodeTask
    }

    private enum Phase {
        case recording, postRoll, drained, cancelled
    }

    private static let maxPredecodedSeams = 6

    private let generation: Int
    private let capture: any SpeculativeASRCapture
    private let isReady: @MainActor () async -> Bool
    private typealias ScheduledDecode = @MainActor (
        consuming [Float], Int, Int, TranscriptPostProcessor?, InferenceRequest
    ) async -> SpeculativeASRTaskResult
    private let decode: ScheduledDecode
    private let inferenceSession: InferenceSession
    private let runWindowReusePreview: WindowReusePreview?
    private var phase: Phase = .recording
    private var watcher: Task<Void, Never>?
    #if DEBUG
    private(set) var recordingWatcherArmedForTesting = false
    private(set) var keyUpInspectedForTesting = false
    #endif
    private var pendingTail: PendingTail?
    /// `?`-extended speculative tail starting at the last sealed `?` chunk's lower bound.
    /// Kept separate from `pendingTail` / `parkedTails` so it can never be reused as a plain tail.
    private var extendedPendingTail: PendingTail?
    /// Non-destructively parked prior candidates kept until complete post-roll
    /// drain validation (bounded to 1 parked entry so at most 2 tails exist).
    private var parkedTails: [PendingTail] = []
    private var sealedChunks: [SealedChunkEntry] = []
    private var chunkObserverTasks: [Task<Void, Never>] = []
    private var predecodedSeams: [Range<Int>: PredecodedSeamEntry] = [:]
    private(set) var committedSampleOffset = 0
    private(set) var lastDiagnosticReason: SpeculativeDiagnosticReason = .none
    private(set) var lastDetailDb: Int = -120
    private(set) var lastTriggerSource: TriggerSource = .none
    private var windowReuseContext: BatchWindowReuseContext?
    private var windowReusePreparation: SilenceTrimmer.WindowReusePreparation?
    private var windowReusePadMs: Int?
    private(set) var windowReusePreviewTask: Task<Void, Never>?
    private var windowReusePreviewCount = 0
    private var lastWindowReusePreviewSamples: Int?

    #if DEBUG
    var hasWindowReusePreviewRunnerForTesting: Bool { runWindowReusePreview != nil }
    var hasPendingTailForTesting: Bool { pendingTail != nil }
    var parkedTailCountForTesting: Int { parkedTails.count }
    #endif

    convenience init(
        generation: Int,
        capture: any SpeculativeASRCapture,
        isReady: @escaping @MainActor () async -> Bool,
        runWindowReusePreview: WindowReusePreview? = nil,
        decode: @escaping Decode
    ) {
        self.init(generation: generation, capture: capture, isReady: isReady,
                  runWindowReusePreview: runWindowReusePreview, inferenceSession: InferenceSession()) {
            samples, count, pad, processor, _ in
            await decode(consume samples, count, pad, processor)
        }
    }

    private init(
        generation: Int,
        capture: any SpeculativeASRCapture,
        isReady: @escaping @MainActor () async -> Bool,
        runWindowReusePreview: WindowReusePreview?,
        inferenceSession: InferenceSession,
        decode: @escaping ScheduledDecode
    ) {
        self.inferenceSession = inferenceSession
        self.generation = generation
        self.capture = capture
        self.isReady = isReady
        self.runWindowReusePreview = runWindowReusePreview
        self.decode = decode
    }

    convenience init(
        generation: Int,
        capture: any SpeculativeASRCapture,
        preparation: AudioPreparation,
        asr: ASRService,
        recordingModel: ASRService.RecordingModel? = nil,
        asrOptions: ASRTranscriptionOptions = .default,
        inferenceSession: InferenceSession = InferenceSession(),
        vocabulary: @escaping @MainActor () -> (settled: Bool, snapshot: ScreenVocabularySnapshot?) = { (true, nil) }
    ) {
        let allowsWindowReuse = recordingModel?.selection.version.supportsBatchWindowReuse ?? true
        let previewRunner: WindowReusePreview?
        if allowsWindowReuse {
            previewRunner = { samples, context in
                if let recordingModel {
                    await asr.primeWindowReuse(samples: samples, context: context, recordingModel: recordingModel, session: inferenceSession)
                } else {
                    await asr.primeWindowReuse(samples: samples, context: context, session: inferenceSession)
                }
            }
        } else {
            previewRunner = nil
        }
        self.init(
            generation: generation,
            capture: capture,
            isReady: {
                if recordingModel != nil { return true }
                return await asr.isReady
            },
            runWindowReusePreview: previewRunner,
            inferenceSession: inferenceSession,
            decode: { samples, totalSnapshotCount, padMs, postProcessor, request in
                await Self.decode(
                    samples: consume samples, totalSnapshotCount: totalSnapshotCount, padMs: padMs,
                    postProcessor: postProcessor, preparation: preparation, asr: asr, request: request,
                    recordingModel: recordingModel, asrOptions: asrOptions, vocabulary: vocabulary
                )
            }
        )
    }

    func watchRecording(
        enabled: Bool,
        isBluetooth: Bool,
        padMs: Int,
        snrConstants: PostRollDecision.ExtensionConstants,
        isCurrent: @escaping @MainActor () -> Bool,
        postProcessor: TranscriptPostProcessor
    ) {
        guard phase == .recording, watcher == nil else { return }
        guard enabled else {
            lastDiagnosticReason = .off
            return
        }
        watcher = Task { [weak self] in
            guard let self else { return }
            var lastCallbacks = self.capture.publishedCallbackCount()
            var lastAnalyzedCallbacks = lastCallbacks
            var lastSpeculatedCount: Int?
            var pauseTracker = ChunkedASRPolicy.PauseTracker()
            #if DEBUG
            self.recordingWatcherArmedForTesting = true
            #endif
            while !Task.isCancelled,
                  isCurrent() {
                await self.capture.waitForNextBufferOrTimeout(
                    afterCallbackCount: lastCallbacks,
                    timeoutNanoseconds: 40_000_000
                )
                guard !Task.isCancelled,
                      isCurrent() else { return }
                lastCallbacks = self.capture.publishedCallbackCount()

                guard var snapshot = self.capture.recentRingSnapshot(
                    expectedGeneration: self.generation, afterCallbackCount: lastAnalyzedCallbacks
                ) else { continue }
                lastAnalyzedCallbacks = snapshot.callbackCount
                let analysis = PostRollDecision.analyzeRingAtKeyUp(
                    samples: snapshot.samples,
                    sampleRate: 16_000,
                    floorMarginDb: snrConstants.floorMarginDb,
                    sessionPeakDb: snapshot.sessionPeakDb
                )
                // One callback can contain both resumed speech and a new quiet
                // tail. Inspect only ring PCM captured after the decode snapshot,
                // parking brief (< 20 ms) partial-window blips/clicks instead of
                // prematurely discarding candidates before complete drain.
                if let existing = self.pendingTail {
                    let postSnapshotCount = snapshot.capturedSampleCount - existing.snapshotSampleCount
                    switch SpeculativeASRPolicy.evaluateMidHoldPostSnapshot(
                        ringSamples: snapshot.samples,
                        postSnapshotCount: postSnapshotCount,
                        floorMarginDb: snrConstants.floorMarginDb
                    ) {
                    case .quiet:
                        break
                    case .parkedTransientBlip:
                        self.pendingTail?.hasPostSnapshotBlip = true
                    case .cancelPeak(let peakDb):
                        self.lastDiagnosticReason = .cancelledHoldPeak
                        self.lastDetailDb = peakDb
                        existing.task.cancel()
                        self.pendingTail = nil
                        self.cancelParkedTails()
                    case .cancelSustainedSpeech(let maxDb):
                        self.lastDiagnosticReason = .cancelledHoldQuiet
                        self.lastDetailDb = maxDb
                        self.parkCandidate(existing)
                        self.pendingTail = nil
                    }
                } else if let existingExtended = self.extendedPendingTail {
                    let postSnapshotCount = snapshot.capturedSampleCount - existingExtended.snapshotSampleCount
                    switch SpeculativeASRPolicy.evaluateMidHoldPostSnapshot(
                        ringSamples: snapshot.samples,
                        postSnapshotCount: postSnapshotCount,
                        floorMarginDb: snrConstants.floorMarginDb
                    ) {
                    case .quiet, .parkedTransientBlip:
                        break
                    case .cancelPeak(let peakDb):
                        self.lastDiagnosticReason = .cancelledHoldPeak
                        self.lastDetailDb = peakDb
                        existingExtended.task.cancel()
                        self.extendedPendingTail = nil
                    case .cancelSustainedSpeech(let maxDb):
                        self.lastDiagnosticReason = .cancelledHoldQuiet
                        self.lastDetailDb = maxDb
                        existingExtended.task.cancel()
                        self.extendedPendingTail = nil
                    }
                } else if !self.parkedTails.isEmpty {
                    self.cancelParkedTailsInvalidatedByPeak(
                        ringSamples: snapshot.samples,
                        capturedSampleCount: snapshot.capturedSampleCount
                    )
                }
                snapshot.samples.secureZero()

                let count = snapshot.capturedSampleCount
                let committedOffset = self.committedSampleOffset
                let sustainedQuietMs = pauseTracker.observe(
                    capturedSamples: count,
                    committedOffset: committedOffset,
                    trailingQuietMs: analysis.trailingQuietMs
                )

                // Seal sustained pauses mid-hold using the thresholds for the capture transport.
                if let splitSample = ChunkedASRPolicy.shouldSealChunk(
                    committedOffset: committedOffset,
                    capturedSamples: count,
                    sustainedQuietMs: sustainedQuietMs,
                    ringAnalysis: analysis,
                    trustSnrDb: snrConstants.trustSnrDb,
                    isBluetooth: isBluetooth,
                    sealedChunkCount: self.sealedChunks.count
                ),
                await self.isReady() {
                    guard !Task.isCancelled,
                          isCurrent() else { return }
                    // A ring snapshot can miss an entire word during a delayed poll.
                    // Never reuse audio past the split or assume an unobserved gap is quiet.
                    @MainActor func verifiedGap(after tail: PendingTail) -> Bool {
                        guard tail.snapshotSampleCount <= splitSample,
                              count - tail.snapshotSampleCount <= snapshot.samples.count else { return false }
                        let gap = tail.snapshotSampleCount..<splitSample
                        if gap.isEmpty { return true }
                        guard var pcm = self.capture.snapshotCapturedSamples(
                            expectedGeneration: self.generation, range: gap
                        ) else { return false }
                        defer { pcm.secureZero() }
                        guard pcm.count == gap.count else { return false }
                        // A delayed poll can put every complete ring window
                        // above the earlier noise floor. The gap must be quiet
                        // against both its own floor and the original snapshot.
                        if case .quiet = SpeculativeASRPolicy.evaluateMidHoldPostSnapshot(
                            ringSamples: pcm, postSnapshotCount: pcm.count,
                            floorMarginDb: snrConstants.floorMarginDb,
                            absoluteCapDb: tail.quietThresholdDb
                        ) { return true }
                        return false
                    }
                    let sealedChunk: DecodeTask?
                    if let existing = self.pendingTail,
                       !existing.hasPostSnapshotBlip,
                       existing.startSampleOffset == committedOffset,
                       existing.padMs == padMs,
                       existing.snapshotSampleCount >= committedOffset + ChunkedASRPolicy.minimumChunkSamples(isBluetooth: isBluetooth),
                       verifiedGap(after: existing) {
                        self.pendingTail = nil
                        self.cancelParkedTails()
                        existing.request.promoteToChunk()
                        sealedChunk = existing.task
                    } else if let chunkSamples = self.capture.snapshotCapturedSamples(
                        expectedGeneration: self.generation,
                        range: committedOffset..<splitSample
                    ) {
                        self.pendingTail?.task.cancel()
                        self.pendingTail = nil
                        self.cancelParkedTails()
                        sealedChunk = self.startDecode(
                            samples: consume chunkSamples,
                            startSampleOffset: committedOffset,
                            snapshotSampleCount: splitSample,
                            padMs: padMs,
                            triggerSource: .hold,
                            priority: .chunk,
                            postProcessor: nil
                        ).task
                    } else {
                        sealedChunk = nil
                    }
                    if let sealedChunk {
                        let newIndex = self.sealedChunks.count
                        let chunkRange = committedOffset..<splitSample
                        self.sealedChunks.append(SealedChunkEntry(
                            sampleRange: chunkRange,
                            padMs: padMs,
                            task: sealedChunk,
                            completedResult: nil
                        ))
                        self.extendedPendingTail?.task.cancel()
                        self.extendedPendingTail = nil
                        self.observeSealedChunk(at: newIndex, task: sealedChunk)
                        self.maybeScheduleBackgroundInteriorSeam(aroundChunkIndex: newIndex - 1)
                        self.committedSampleOffset = splitSample
                        lastSpeculatedCount = nil
                        pauseTracker.reset()
                        self.stopWindowReusePreparation()
                        self.windowReuseContext = nil
                        self.windowReusePadMs = nil
                        self.lastWindowReusePreviewSamples = nil
                    }
                    continue
                }

                let uncommittedCount = count - committedOffset
                if uncommittedCount > SpeculativeASRPolicy.maxSpeculativeSamples {
                    if let previewRunner = self.runWindowReusePreview,
                       self.windowReusePreviewTask == nil,
                       BatchWindowReusePolicy.shouldSchedulePreview(
                           uncommittedSamples: uncommittedCount,
                           lastPreviewSampleCount: self.lastWindowReusePreviewSamples,
                           previewCount: self.windowReusePreviewCount
                       ),
                       await self.isReady() {
                        guard !Task.isCancelled,
                              isCurrent(),
                              self.phase == .recording,
                              self.committedSampleOffset == committedOffset,
                              self.windowReusePreviewTask == nil else { continue }
                        let start = SilenceTrimmer.WindowReusePreparation.nextSnapshotStart(
                            after: self.lastWindowReusePreviewSamples ?? 0
                        )
                        guard let snapshot = self.capture.snapshotCapturedSamples(
                            expectedGeneration: self.generation,
                            range: (committedOffset + start)..<count
                        ) else { continue }

                        let context = self.windowReuseContext ?? BatchWindowReuseContext(maximumEntries: 16)
                        let preparation = self.windowReusePreparation ?? SilenceTrimmer.WindowReusePreparation(padMs: padMs)
                        self.windowReuseContext = context
                        self.windowReusePreparation = preparation
                        self.windowReusePreviewCount += 1
                        self.lastWindowReusePreviewSamples = uncommittedCount
                        let capturedPreview = CapturedPCM(consume snapshot)
                        self.windowReusePreviewTask = Task(priority: .utility) { [weak self] in
                            defer { capturedPreview.discard() }
                            guard !Task.isCancelled else { return }
                            let work = await preparation.preview(
                                samples: capturedPreview.take(),
                                from: start,
                                snapshotEarlier: { [weak self] range in
                                    guard let self, self.phase == .recording,
                                          self.windowReusePreparation === preparation else { return nil }
                                    return self.capture.snapshotCapturedSamples(
                                        expectedGeneration: self.generation,
                                        range: (committedOffset + range.lowerBound)..<(committedOffset + range.upperBound)
                                    )
                                },
                                decode: { samples in await previewRunner(samples, context) }
                            )
                            guard let self, self.windowReusePreparation === preparation else { return }
                            if work?.submitted == true { self.windowReusePadMs = padMs }
                            self.windowReusePreviewTask = nil
                        }
                    }
                    continue
                }

                guard self.pendingTail == nil && self.extendedPendingTail == nil else { continue }
                let triggerAllowed = SpeculativeASRPolicy.shouldTrigger(
                    capturedSamples: uncommittedCount,
                    lastSpeculatedSampleCount: lastSpeculatedCount.map { $0 - committedOffset },
                    ringAnalysis: analysis,
                    trustSnrDb: snrConstants.trustSnrDb,
                    isBluetooth: isBluetooth
                )
                guard triggerAllowed else {
                    if self.lastDiagnosticReason == .none || self.lastDiagnosticReason.isNoTrigger {
                        self.lastDiagnosticReason = SpeculativeASRPolicy.holdTriggerBlocker(
                            capturedSamples: uncommittedCount,
                            ringAnalysis: analysis,
                            trustSnrDb: snrConstants.trustSnrDb
                        )
                    }
                    continue
                }
                guard await self.isReady() else {
                    if self.lastDiagnosticReason == .none || self.lastDiagnosticReason.isNoTrigger {
                        self.lastDiagnosticReason = .noTriggerNotReady
                    }
                    continue
                }
                let startOffset = self.tailStartOffsetForSpeculation(
                    committedOffset: committedOffset,
                    targetEnd: count
                )
                guard !Task.isCancelled,
                      isCurrent(),
                      let snapshot = self.capture.snapshotCapturedSamples(
                          expectedGeneration: self.generation,
                          range: startOffset..<count
                      ) else {
                    continue
                }
                lastSpeculatedCount = count
                let decoded = self.startDecode(
                    samples: consume snapshot,
                    startSampleOffset: startOffset,
                    snapshotSampleCount: count,
                    padMs: padMs,
                    triggerSource: .hold,
                    quietThresholdDb: analysis.quietThresholdDb,
                    postProcessor: startOffset == 0 && committedOffset == 0 ? postProcessor : nil
                )
                if startOffset < committedOffset {
                    self.extendedPendingTail = decoded
                } else {
                    // An unsealed decode from sample zero may become the whole transcript.
                    self.pendingTail = decoded
                }
            }
        }
    }

    func handoff(expectedGeneration: Int) {
        guard phase == .recording else { return }
        guard generation == expectedGeneration else {
            cancel()
            return
        }
        phase = .postRoll
        watcher?.cancel()
        watcher = nil
        stopWindowReusePreparation()
    }

    private func stopWindowReusePreparation() {
        windowReusePreviewTask?.cancel()
        windowReusePreviewTask = nil
        if let preparation = windowReusePreparation {
            windowReusePreparation = nil
            Task(priority: .utility) { await preparation.stop() }
        }
    }

    func watchPostRoll(
        enabled: Bool,
        isBluetooth: Bool,
        padMs: Int,
        snrConstants: PostRollDecision.ExtensionConstants,
        keyUpStartedAt: ContinuousClock.Instant,
        postProcessor: TranscriptPostProcessor,
        isCurrent: @escaping @MainActor () -> Bool
    ) {
        guard phase == .postRoll, watcher == nil else { return }
        guard enabled else {
            lastDiagnosticReason = .off
            return
        }
        let committedOffset = committedSampleOffset
        watcher = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            var lastCallbacks: Int?
            var lastAnalyzedCallbacks: Int?
            let minDelayMs = isBluetooth
                ? SpeculativeASRPolicy.bluetoothPostKeyUpTriggerDelayMs
                : SpeculativeASRPolicy.postKeyUpTriggerDelayMs
            let minQuietMs = isBluetooth
                ? SpeculativeASRPolicy.bluetoothPostKeyUpMinTrailingQuietMs
                : SpeculativeASRPolicy.postKeyUpMinTrailingQuietMs
            while !Task.isCancelled, isCurrent(), self.phase == .postRoll {
                if let lastCallbacks {
                    await self.capture.waitForNextBufferOrTimeout(
                        afterCallbackCount: lastCallbacks,
                        timeoutNanoseconds: 15_000_000
                    )
                }
                guard !Task.isCancelled, isCurrent(), self.phase == .postRoll else { return }
                lastCallbacks = self.capture.publishedCallbackCount()
                guard var snapshot = self.capture.recentRingSnapshot(
                    expectedGeneration: self.generation, afterCallbackCount: lastAnalyzedCallbacks
                ) else {
                    if self.pendingTail != nil || self.extendedPendingTail != nil { return }
                    continue
                }
                defer { snapshot.samples.secureZero() }
                #if DEBUG
                self.keyUpInspectedForTesting = true
                #endif
                let isInitialKeyUpSnapshot = (lastAnalyzedCallbacks == nil)
                lastAnalyzedCallbacks = snapshot.callbackCount
                let count = snapshot.capturedSampleCount

                // Non-destructive candidate parking at key-up: never discard an
                // in-flight or completed speculative candidate on quiet/partial-window/click
                // suffixes. Only allow a replacement overlap if unambiguous speech
                // raced the recording watcher right before key-up.
                if let existing = self.pendingTail {
                    let postSnapshotCount = count - existing.snapshotSampleCount
                    switch SpeculativeASRPolicy.evaluateMidHoldPostSnapshot(
                        ringSamples: snapshot.samples,
                        postSnapshotCount: postSnapshotCount,
                        floorMarginDb: snrConstants.floorMarginDb
                    ) {
                    case .quiet, .parkedTransientBlip:
                        // Candidate already covers key-up (or has only a brief < 20 ms
                        // blip/click that must be judged against the complete drain).
                        return
                    case .cancelPeak(let peakDb):
                        // Loud speech (> maxClickPeakAmplitude) already arrived before
                        // key-up and cannot reverse to reusable after drain; free ANE.
                        self.lastDiagnosticReason = .cancelledHoldPeak
                        self.lastDetailDb = peakDb
                        existing.task.cancel()
                        self.pendingTail = nil
                        self.cancelParkedTails()
                    case .cancelSustainedSpeech:
                        // Park the earlier candidate non-destructively so complete-drain
                        // validation still sees it if no newer overlap succeeds.
                        self.parkCandidate(existing)
                        self.pendingTail = nil
                    }
                } else if let existingExtended = self.extendedPendingTail {
                    let postSnapshotCount = snapshot.capturedSampleCount - existingExtended.snapshotSampleCount
                    switch SpeculativeASRPolicy.evaluateMidHoldPostSnapshot(
                        ringSamples: snapshot.samples,
                        postSnapshotCount: postSnapshotCount,
                        floorMarginDb: snrConstants.floorMarginDb
                    ) {
                    case .quiet, .parkedTransientBlip:
                        // Extended `?` candidate already covers key-up; keep it alive
                        // so drain validation (`evaluateReuse`) can reuse it with zero
                        // extra key-up ASR work.
                        return
                    case .cancelPeak(let peakDb):
                        self.lastDiagnosticReason = .cancelledHoldPeak
                        self.lastDetailDb = peakDb
                        existingExtended.task.cancel()
                        self.extendedPendingTail = nil
                    case .cancelSustainedSpeech(let maxDb):
                        self.lastDiagnosticReason = .cancelledHoldQuiet
                        self.lastDetailDb = maxDb
                        existingExtended.task.cancel()
                        self.extendedPendingTail = nil
                    }
                } else if !self.parkedTails.isEmpty {
                    self.cancelParkedTailsInvalidatedByPeak(
                        ringSamples: snapshot.samples,
                        capturedSampleCount: count
                    )
                }

                let analysis = PostRollDecision.analyzeRingAtKeyUp(
                    samples: snapshot.samples,
                    sampleRate: 16_000,
                    floorMarginDb: snrConstants.floorMarginDb,
                    sessionPeakDb: snapshot.sessionPeakDb
                )
                let uncommitted = count - committedOffset
                if uncommitted > SpeculativeASRPolicy.maxSpeculativeSamples {
                    self.lastDiagnosticReason = .noTriggerTooLong
                    return
                }
                let immediateOverlapAllowed = isInitialKeyUpSnapshot &&
                    SpeculativeASRPolicy.shouldTriggerImmediateKeyUpOverlap(
                        uncommittedSamples: uncommitted,
                        ringSamples: snapshot.samples,
                        ringAnalysis: analysis,
                        trustSnrDb: snrConstants.trustSnrDb,
                        floorMarginDb: snrConstants.floorMarginDb,
                        sessionPeakDb: snapshot.sessionPeakDb,
                        isBluetooth: isBluetooth
                    )
                let triggerSource: TriggerSource
                if immediateOverlapAllowed {
                    triggerSource = .immediateKeyUpOverlap
                } else {
                    let elapsedMs = Int(keyUpStartedAt.duration(to: .now).millisecondsDouble)
                    if elapsedMs >= minDelayMs,
                       analysis.trailingQuietMs >= minQuietMs,
                       analysis.snrDb < snrConstants.trustSnrDb {
                        if self.lastDiagnosticReason == .none || self.lastDiagnosticReason.isNoTrigger {
                            self.lastDiagnosticReason = .noTriggerLowSnr
                        }
                        return
                    }
                    let delayMet = SpeculativeASRPolicy.postKeyUpDelaySatisfied(
                        elapsedMs: elapsedMs,
                        trailingQuietMs: analysis.trailingQuietMs,
                        trailingEnergyDropDb: analysis.trailingEnergyDropDb,
                        lastWindowDb: analysis.lastWindowDb,
                        isBluetooth: isBluetooth
                    )
                    let postKeyUpAllowed = SpeculativeASRPolicy.shouldTriggerPostKeyUp(
                        uncommittedSamples: uncommitted,
                        ringAnalysis: analysis,
                        trustSnrDb: snrConstants.trustSnrDb,
                        isBluetooth: isBluetooth
                    )
                    guard delayMet && postKeyUpAllowed else {
                        if self.lastDiagnosticReason == .none || self.lastDiagnosticReason.isNoTrigger {
                            self.lastDiagnosticReason = SpeculativeASRPolicy.postKeyUpTriggerBlocker(
                                uncommittedSamples: uncommitted,
                                ringAnalysis: analysis,
                                trustSnrDb: snrConstants.trustSnrDb
                            )
                        }
                        continue
                    }
                    triggerSource = .postRoll
                }
                // Wipe ring samples before awaiting readiness so no PCM lingers across suspension.
                snapshot.samples.secureZero()
                guard await self.isReady() else {
                    if self.lastDiagnosticReason == .none || self.lastDiagnosticReason.isNoTrigger {
                        self.lastDiagnosticReason = .noTriggerNotReady
                    }
                    continue
                }
                let startOffset = self.tailStartOffsetForSpeculation(
                    committedOffset: committedOffset,
                    targetEnd: count
                )
                guard !Task.isCancelled,
                      isCurrent(),
                      self.phase == .postRoll,
                      let capturedSnapshot = self.capture.snapshotCapturedSamples(
                          expectedGeneration: self.generation,
                          range: startOffset..<count
                      ) else {
                    return
                }
                let decoded = self.startDecode(
                    samples: consume capturedSnapshot,
                    startSampleOffset: startOffset,
                    snapshotSampleCount: count,
                    padMs: padMs,
                    triggerSource: triggerSource,
                    postProcessor: startOffset == 0 && committedOffset == 0 ? postProcessor : nil
                )
                if startOffset < committedOffset {
                    self.extendedPendingTail?.task.cancel()
                    self.extendedPendingTail = decoded
                } else {
                    self.pendingTail = decoded
                }
                return
            }
        }
    }

    func finishCapture(after stopTask: Task<CapturedPCM, Never>) async -> CapturedPCM {
        await withTaskCancellationHandler {
            let audio = await stopTask.value
            if phase == .postRoll { phase = .drained }
            let postRollWatcher = watcher
            watcher = nil
            postRollWatcher?.cancel()
            await postRollWatcher?.value
            return audio
        } onCancel: {
            // The recorder's stop task still owns drain and teardown.
            Task { @MainActor in self.cancel() }
        }
    }

    func sealedChunkResults() async -> [SealedChunkResult]? {
        guard phase == .drained, !sealedChunks.isEmpty else { return nil }
        let entries = sealedChunks
        var results: [SealedChunkResult] = []
        results.reserveCapacity(entries.count)
        for entry in entries {
            let result = await awaitResult(entry.task)
            if case .failedOrCancelled = result {
                lastDiagnosticReason = .decodeFailed
                cancel()
                return nil
            }
            results.append(SealedChunkResult(sampleRange: entry.sampleRange, result: result))
        }
        lastDiagnosticReason = .chunked
        return results
    }

    func sealedResults() async -> [SpeculativeASRTaskResult]? {
        await sealedChunkResults()?.map(\.result)
    }

    func predecodedSeamResult(for sampleRange: Range<Int>, padMs: Int) async -> SpeculativeASRTaskResult? {
        guard phase == .drained, let entry = predecodedSeams.removeValue(forKey: sampleRange) else {
            return nil
        }
        guard entry.padMs == padMs else {
            entry.task.cancel()
            return nil
        }
        let result = await awaitResult(entry.task)
        if case .transcribed = result { return result }
        return nil
    }

    func extendedTailResult(
        for sampleRange: Range<Int>,
        finalSamples: [Float],
        padMs: Int,
        floorMarginDb: Float
    ) async -> SpeculativeASRTaskResult? {
        guard phase == .drained, let candidate = extendedPendingTail else { return nil }
        extendedPendingTail = nil
        guard candidate.startSampleOffset == sampleRange.lowerBound,
              sampleRange.upperBound == finalSamples.count,
              candidate.padMs == padMs else {
            candidate.task.cancel()
            return nil
        }
        let verdict = SpeculativeASRPolicy.evaluateReuse(
            snapshotSampleCount: candidate.snapshotSampleCount,
            finalSamples: finalSamples,
            floorMarginDb: floorMarginDb
        )
        guard verdict == .reusable else {
            candidate.task.cancel()
            return nil
        }
        let result = await awaitResult(candidate.task)
        if case .transcribed = result {
            lastDiagnosticReason = .hit
            lastTriggerSource = candidate.triggerSource
            return result
        }
        return nil
    }

    func discardPendingTail() {
        pendingTail?.task.cancel()
        pendingTail = nil
        extendedPendingTail?.task.cancel()
        extendedPendingTail = nil
        cancelParkedTails()
    }

    func tailResult(
        finalSamples: [Float],
        padMs: Int,
        floorMarginDb: Float
    ) async -> SpeculativeASRTaskResult? {
        guard phase == .drained else { return nil }
        var candidates: [PendingTail] = []
        if let active = pendingTail {
            candidates.append(active)
        }
        if !parkedTails.isEmpty {
            candidates.append(contentsOf: parkedTails.reversed())
        }
        guard !candidates.isEmpty else { return nil }
        pendingTail = nil
        parkedTails.removeAll()

        var primaryRejectionReason: SpeculativeDiagnosticReason?
        var primaryRejectionDb = -120

        for index in candidates.indices {
            let candidate = candidates[index]
            guard candidate.startSampleOffset == committedSampleOffset, candidate.padMs == padMs else {
                if primaryRejectionReason == nil {
                    primaryRejectionReason = .rejectPadMismatch
                }
                candidate.task.cancel()
                continue
            }
            let verdict = SpeculativeASRPolicy.evaluateReuse(
                snapshotSampleCount: candidate.snapshotSampleCount,
                finalSamples: finalSamples,
                floorMarginDb: floorMarginDb
            )
            switch verdict {
            case .reusable:
                // Cancel any remaining non-selected candidates before awaiting the winner.
                for otherIndex in candidates.indices where otherIndex != index {
                    candidates[otherIndex].task.cancel()
                }
                pendingTail = candidate
                let result = await awaitResult(candidate.task)
                switch result {
                case .transcribed, .noSpeech:
                    lastDiagnosticReason = .hit
                    lastTriggerSource = candidate.triggerSource
                case .failedOrCancelled:
                    lastDiagnosticReason = .decodeFailed
                }
                return result
            case .rejectedEmpty:
                if primaryRejectionReason == nil {
                    primaryRejectionReason = .decodeFailed
                }
            case .rejectedSuffixPeak(let peakDb):
                if primaryRejectionReason == nil {
                    primaryRejectionReason = .rejectSuffixPeak
                    primaryRejectionDb = peakDb
                }
            case .rejectedSuffixFloor(let maxSuffixDb, _):
                if primaryRejectionReason == nil {
                    primaryRejectionReason = .rejectSuffixFloor
                    primaryRejectionDb = maxSuffixDb
                }
            }
            candidate.task.cancel()
        }

        if let reason = primaryRejectionReason {
            lastDiagnosticReason = reason
            lastDetailDb = primaryRejectionDb
        }
        return nil
    }

    func windowReuseContext(for padMs: Int, startSampleOffset: Int) -> BatchWindowReuseContext? {
        guard phase == .drained, windowReusePadMs == padMs,
              committedSampleOffset == startSampleOffset else { return nil }
        return windowReuseContext
    }

    func cancel() {
        phase = .cancelled
        watcher?.cancel()
        watcher = nil
        stopWindowReusePreparation()
        windowReuseContext = nil
        windowReusePadMs = nil
        pendingTail?.task.cancel()
        pendingTail = nil
        extendedPendingTail?.task.cancel()
        extendedPendingTail = nil
        cancelParkedTails()
        for entry in predecodedSeams.values { entry.task.cancel() }
        predecodedSeams.removeAll()
        for observer in chunkObserverTasks { observer.cancel() }
        chunkObserverTasks.removeAll()
        for entry in sealedChunks { entry.task.cancel() }
        sealedChunks.removeAll()
        committedSampleOffset = 0
    }

    private func observeSealedChunk(at index: Int, task: DecodeTask) {
        let observer = Task { [weak self] in
            let result = await task.value
            guard let self,
                  !Task.isCancelled,
                  self.phase != .cancelled,
                  index < self.sealedChunks.count,
                  self.sealedChunks[index].task == task else {
                return
            }
            self.sealedChunks[index].completedResult = result
            self.maybeScheduleBackgroundInteriorSeam(aroundChunkIndex: index)
        }
        chunkObserverTasks.append(observer)
    }

    private func maybeScheduleBackgroundInteriorSeam(aroundChunkIndex index: Int) {
        guard phase == .recording,
              index >= 0,
              index + 1 < sealedChunks.count,
              predecodedSeams.count < Self.maxPredecodedSeams else {
            return
        }
        let left = sealedChunks[index]
        let right = sealedChunks[index + 1]
        guard case .transcribed(let outcome) = left.completedResult,
              PauseSeamPlanner.endsInQuestion(outcome.text),
              left.padMs == right.padMs,
              left.sampleRange.upperBound == right.sampleRange.lowerBound else {
            return
        }
        let span = left.sampleRange.lowerBound..<right.sampleRange.upperBound
        guard span.count > 0,
              span.count <= PauseSeamPlanner.defaultMaxSeamSamples,
              predecodedSeams[span] == nil else {
            return
        }
        guard let seamSamples = capture.snapshotCapturedSamples(
            expectedGeneration: generation,
            range: span
        ) else {
            return
        }
        let request = InferenceRequest(.chunk, session: inferenceSession)
        let captured = CapturedPCM(consume seamSamples)
        let task = Task(priority: .utility) { [decode] in
            defer { captured.discard() }
            var input = captured.take()
            defer { input.secureZero() }
            guard !Task.isCancelled else { return SpeculativeASRTaskResult.failedOrCancelled }
            var decodeInput: [Float] = []
            swap(&decodeInput, &input)
            return await decode(consume decodeInput, span.upperBound, left.padMs, nil, request)
        }
        predecodedSeams[span] = PredecodedSeamEntry(
            sampleRange: span,
            padMs: left.padMs,
            task: task
        )
    }

    private func tailStartOffsetForSpeculation(committedOffset: Int, targetEnd: Int) -> Int {
        guard let last = sealedChunks.last,
              last.sampleRange.upperBound == committedOffset,
              case .transcribed(let outcome) = last.completedResult,
              PauseSeamPlanner.endsInQuestion(outcome.text),
              targetEnd > last.sampleRange.lowerBound,
              (targetEnd - last.sampleRange.lowerBound) <= PauseSeamPlanner.defaultMaxSeamSamples else {
            return committedOffset
        }
        return last.sampleRange.lowerBound
    }

    private func parkCandidate(_ tail: PendingTail) {
        if parkedTails.count >= 1 {
            let evicted = parkedTails.removeFirst()
            evicted.task.cancel()
        }
        parkedTails.append(tail)
    }

    private func cancelParkedTails() {
        for parked in parkedTails { parked.task.cancel() }
        parkedTails.removeAll()
    }

    private func cancelParkedTailsInvalidatedByPeak(ringSamples: [Float], capturedSampleCount: Int) {
        guard !parkedTails.isEmpty, !ringSamples.isEmpty else { return }
        var remaining: [PendingTail] = []
        remaining.reserveCapacity(parkedTails.count)
        for parked in parkedTails {
            let postCount = capturedSampleCount - parked.snapshotSampleCount
            if postCount > 0,
               SpeculativeASRPolicy.suffixExceedsClickPeak(sampleCount: postCount, in: ringSamples) {
                parked.task.cancel()
            } else {
                remaining.append(parked)
            }
        }
        parkedTails = remaining
    }

    private func awaitResult(_ task: DecodeTask) async -> SpeculativeASRTaskResult {
        let chunks = sealedChunks.map(\.task)
        let tail = pendingTail?.task
        let extended = extendedPendingTail?.task
        let parked = parkedTails.map(\.task)
        let seams = predecodedSeams.values.map(\.task)
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            for chunk in chunks { chunk.cancel() }
            tail?.cancel()
            extended?.cancel()
            for candidate in parked { candidate.cancel() }
            for seam in seams { seam.cancel() }
            task.cancel()
        }
        guard phase == .drained, !Task.isCancelled else { return .failedOrCancelled }
        return result
    }

    private func startDecode(
        samples: consuming [Float],
        startSampleOffset: Int,
        snapshotSampleCount: Int,
        padMs: Int,
        triggerSource: TriggerSource,
        priority: InferencePriority = .speculative,
        quietThresholdDb: Float = -35,
        postProcessor: TranscriptPostProcessor?
    ) -> PendingTail {
        let request = InferenceRequest(priority, session: inferenceSession)
        lastDiagnosticReason = .none
        lastDetailDb = -120
        lastTriggerSource = triggerSource
        let captured = CapturedPCM(consume samples)
        let task = Task(priority: .userInitiated) { [decode] in
            defer { captured.discard() }
            var input = captured.take()
            defer { input.secureZero() }
            guard !Task.isCancelled else { return SpeculativeASRTaskResult.failedOrCancelled }
            var decodeInput: [Float] = []
            swap(&decodeInput, &input)
            return await decode(consume decodeInput, snapshotSampleCount, padMs, postProcessor, request)
        }
        return PendingTail(
            startSampleOffset: startSampleOffset,
            snapshotSampleCount: snapshotSampleCount,
            padMs: padMs,
            triggerSource: triggerSource,
            task: task,
            request: request,
            quietThresholdDb: quietThresholdDb
        )
    }

    private static func decode(
        samples: consuming [Float],
        totalSnapshotCount: Int,
        padMs: Int,
        postProcessor: TranscriptPostProcessor?,
        preparation: AudioPreparation,
        asr: ASRService,
        request: InferenceRequest,
        recordingModel: ASRService.RecordingModel? = nil,
        asrOptions: ASRTranscriptionOptions = .default,
        vocabulary: @MainActor () -> (settled: Bool, snapshot: ScreenVocabularySnapshot?)
    ) async -> SpeculativeASRTaskResult {
        guard var prepared = await preparation.prepare(samples: consume samples, padMs: padMs) else {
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
        let asrStart = ContinuousClock.now
        do {
            let transcript: ASRTranscript
            if let recordingModel {
                transcript = try await asr.transcribe(
                    samples: consume normalized,
                    recordingModel: recordingModel,
                    options: asrOptions, request: request
                )
            } else {
                transcript = try await asr.transcribe(samples: consume normalized, request: request)
            }
            guard !Task.isCancelled else { return .failedOrCancelled }
            let asrDurationMs = Int(asrStart.duration(to: .now).millisecondsDouble)
            let preProcessed: TranscriptPostProcessor.Output?
            let context = vocabulary()
            if let postProcessor, context.settled {
                let trimmed = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
                preProcessed = trimmed.isEmpty
                    ? nil
                    : await postProcessor.processOffMain(trimmed, timings: transcript.timings, screenVocabulary: context.snapshot)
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
                text: transcript.text,
                asrDurationMs: asrDurationMs,
                timings: transcript.timings,
                postProcessed: preProcessed
            ))
        } catch {
            return .failedOrCancelled
        }
    }
}

/// Pure policy and pause tracking for 1C-2B / 1F-1 / 1F-3 sentence-pause chunk
/// pipelining on long dictations (`>= 4 s` uncommitted speech followed by a
/// `>= 320 ms` pause on wired/built-in mics, tightening to `>= 160 ms` once
/// uncommitted audio reaches `>= 12 s`; conservative `>= 6 s` / `>= 600 ms` with
/// `>= 160 ms` trailing quiet on Bluetooth/HFP, tightening to `>= 320 ms` at `>= 12 s`).
enum ChunkedASRPolicy {
    static let minChunkSamples = 64_000
    static let bluetoothMinChunkSamples = 96_000
    static let maxChunkSamples = SpeculativeASRPolicy.maxSpeculativeSamples
    static let sealPauseMs = 320
    static let bluetoothSealPauseMs = 600
    static let longUncommittedSamples = 192_000
    static let longSealPauseMs = 160
    static let bluetoothLongSealPauseMs = 320
    static let bluetoothMinTrailingQuietMs = 160
    static let splitLeadBackSamples = 1_600
    static let maxSealedChunks = 12

    static func minimumChunkSamples(isBluetooth: Bool) -> Int {
        isBluetooth ? bluetoothMinChunkSamples : minChunkSamples
    }

    static func requiredSealPauseMs(uncommittedSamples: Int, isBluetooth: Bool = false) -> Int {
        if isBluetooth {
            return uncommittedSamples >= longUncommittedSamples ? bluetoothLongSealPauseMs : bluetoothSealPauseMs
        }
        return uncommittedSamples >= longUncommittedSamples ? longSealPauseMs : sealPauseMs
    }

    struct PauseTracker: Equatable, Sendable {
        private(set) var quietTailStartSample: Int?

        mutating func reset() {
            quietTailStartSample = nil
        }

        /// Estimates contiguous trailing quiet duration (in ms) beyond the
        /// 256 ms waveform ring by anchoring `quietTailStartSample` when silence
        /// starts and preserving that anchor across full-ring quiet polls.
        mutating func observe(
            capturedSamples: Int,
            committedOffset: Int,
            trailingQuietMs: Int,
            ringFullQuietThresholdMs: Int = 240
        ) -> Int {
            guard trailingQuietMs > 0 else {
                quietTailStartSample = nil
                return 0
            }
            if quietTailStartSample == nil || trailingQuietMs < ringFullQuietThresholdMs {
                quietTailStartSample = max(committedOffset, capturedSamples - trailingQuietMs * 16)
            }
            guard let start = quietTailStartSample else { return 0 }
            return max(0, (capturedSamples - start) / 16)
        }
    }

    static func shouldSealChunk(
        committedOffset: Int,
        capturedSamples: Int,
        sustainedQuietMs: Int,
        ringAnalysis: PostRollDecision.KeyUpRingAnalysis,
        trustSnrDb: Float,
        isBluetooth: Bool,
        sealedChunkCount: Int
    ) -> Int? {
        let uncommitted = capturedSamples - committedOffset
        let minSamples = minimumChunkSamples(isBluetooth: isBluetooth)
        let requiredPauseMs = requiredSealPauseMs(uncommittedSamples: uncommitted, isBluetooth: isBluetooth)
        let requiredTrailingQuietMs = isBluetooth
            ? bluetoothMinTrailingQuietMs
            : SpeculativeASRPolicy.triggerTrailingQuietMs
        guard sealedChunkCount < maxSealedChunks,
              (minSamples...maxChunkSamples).contains(uncommitted),
              ringAnalysis.snrDb >= trustSnrDb,
              ringAnalysis.trailingQuietMs >= requiredTrailingQuietMs,
              sustainedQuietMs >= requiredPauseMs else {
            return nil
        }
        let splitSample = capturedSamples - splitLeadBackSamples
        guard splitSample > committedOffset else { return nil }
        return splitSample
    }
}
