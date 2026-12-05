import Accelerate
import Foundation
import OSLog

// MARK: - Silence Trimmer (robust energy-based endpointer with hysteresis)

enum SilenceTrimmer {
    private static let logger = Logger(subsystem: "singhkays.Kalam", category: "SilenceTrimmer")

    /// Shared endpointer core result (K-51): segmentation + fallback decision.
    /// `fellBack == true` means the caller must use the FULL input
    /// (conservative fallback); otherwise `ranges` lists the kept
    /// sample-index ranges and `windowRanges` lists the corresponding window
    /// index ranges in order.
    fileprivate struct Plan {
        let ranges: [Range<Int>]
        let windowRanges: [ClosedRange<Int>]
        let fellBack: Bool
    }

    struct TrimmedNormalizedResult: Sendable {
        var samples: [Float]
        let energiesDb: [Float]
    }

    /// Prefix-locked trimming/scaling parameters computed once on the first
    /// `> 15 s` window-reuse preview so later growing snapshots preserve
    /// bit-identical prefix PCM for `BatchWindowReuseContext` cache hits.
    struct WindowReuseAnchor: Sendable, Equatable {
        let startSampleOffset: Int
        let leadingTrimStart: Int
        let scale: Float
        let padMs: Int
    }

    // Main entry. Defaults tuned for dense speech with very little silence.
    static func trim(
        samples: [Float],
        sampleRate: Int,
        windowMs: Int = 20,
        padMs: Int = 300,              // Increased for conservative padding
        startMarginDb: Float = 10,     // Lowered for tighter adaptation
        stopMarginDb: Float = 6,       // Lowered for tighter adaptation
        hangoverMs: Int = 300,         // Increased for longer speech tails
        fallbackMinSeconds: Double = 4.0,  // Baseline guardrail for short clips
        fallbackMinKeepRatio: Double = 0.8  // Baseline guardrail for short clips
    ) -> [Float] {
        guard !samples.isEmpty else { return samples }

        var maxAmplitude: Float = 0
        vDSP_maxmgv(samples, 1, &maxAmplitude, vDSP_Length(samples.count))
        if KalamDiagnosticFlags.verboseAudio { logger.debug("Trimming audio maxAmplitude=\(maxAmplitude, privacy: .public)") }

        if maxAmplitude < 0.00001 {
            if KalamDiagnosticFlags.verboseAudio { logger.debug("Audio is silent below amplitude threshold") }
            return []
        }

        let energiesDb = windowedEnergiesDb(samples: samples, sampleRate: sampleRate, windowMs: windowMs)
        guard let plan = planSegments(
            sampleCount: samples.count, sampleRate: sampleRate, maxAmplitude: maxAmplitude,
            energiesDb: energiesDb,
            windowMs: windowMs, padMs: padMs, startMarginDb: startMarginDb,
            stopMarginDb: stopMarginDb, hangoverMs: hangoverMs,
            fallbackMinSeconds: fallbackMinSeconds, fallbackMinKeepRatio: fallbackMinKeepRatio
        ) else { return [] }

        if plan.fellBack { return samples }
        var out: [Float] = []
        out.reserveCapacity(plan.ranges.reduce(0) { $0 + $1.count })
        for r in plan.ranges { out.append(contentsOf: samples[r]) }
        return out
    }

    /// Shared endpointer core (K-51): segmentation + fallback decision,
    /// extracted verbatim from `trim`. Returns nil only when the caller must
    /// produce an EMPTY clip (silent input, or no speech detected on a quiet
    /// clip); `fellBack == true` means the caller must use the FULL input
    /// (conservative fallback), otherwise `ranges` lists the kept sample-index
    /// ranges in order.
    private static func planSegments(
        sampleCount: Int, sampleRate: Int, maxAmplitude: Float,
        energiesDb: [Float],
        windowMs: Int, padMs: Int, startMarginDb: Float, stopMarginDb: Float,
        hangoverMs: Int, fallbackMinSeconds: Double, fallbackMinKeepRatio: Double
    ) -> Plan? {
        let winSamples = max(1, (sampleRate * windowMs) / 1000)

        guard !energiesDb.isEmpty else { return Plan(ranges: [], windowRanges: [], fellBack: true) }

        // Estimate noise floor using 5th percentile (more conservative for dense speech with less noise variability)
        let noiseFloorDb = percentile(energiesDb, p: 0.05)
        let startThresholdDb = noiseFloorDb + startMarginDb
        let stopThresholdDb = noiseFloorDb + stopMarginDb
        if KalamDiagnosticFlags.verboseAudio { logger.debug("Silence thresholds noiseFloorDb=\(noiseFloorDb, privacy: .public) startThresholdDb=\(startThresholdDb, privacy: .public) stopThresholdDb=\(stopThresholdDb, privacy: .public)") }

        // Scan the buffer to extract multiple speech segments, dropping long silences
        let padWins = max(0, (padMs + windowMs - 1) / windowMs)
        let hangoverWins = max(1, (hangoverMs + windowMs - 1) / windowMs)

        var segments: [(start: Int, end: Int)] = []

        var inSpeech = false
        var startWin = 0
        var belowCount = 0
        var lastSpeechWin = -1

        for (idx, db) in energiesDb.enumerated() {
            if !inSpeech {
                if db >= startThresholdDb {
                    inSpeech = true
                    startWin = idx
                    lastSpeechWin = idx
                    belowCount = 0
                }
            } else {
                if db >= stopThresholdDb {
                    lastSpeechWin = idx
                    belowCount = 0
                } else {
                    belowCount += 1
                    if belowCount >= hangoverWins {
                        segments.append((start: startWin, end: lastSpeechWin))
                        inSpeech = false
                    }
                }
            }
        }

        if inSpeech {
            segments.append((start: startWin, end: lastSpeechWin))
        }

        if segments.isEmpty {
            if KalamDiagnosticFlags.verboseAudio { logger.debug("No speech detected after endpointing") }
            // Conservative fallback: send full audio if it looks speech-y
            if maxAmplitude > 0.001 {
                if KalamDiagnosticFlags.verboseAudio { logger.debug("Returning full audio for ASR fallback") }
                return Plan(ranges: [], windowRanges: [], fellBack: true)
            }
            return nil
        }

        // Pad and merge overlapping segments
        var paddedSegments: [(start: Int, end: Int)] = []
        for seg in segments {
            let paddedStart = max(0, seg.start - padWins)
            let paddedEnd = min(energiesDb.count - 1, seg.end + padWins)

            if let last = paddedSegments.last, last.end >= paddedStart {
                paddedSegments[paddedSegments.count - 1] = (start: last.start, end: max(last.end, paddedEnd))
            } else {
                paddedSegments.append((start: paddedStart, end: paddedEnd))
            }
        }

        var keptRanges: [Range<Int>] = []
        var keptWindowRanges: [ClosedRange<Int>] = []
        var trimmedCount = 0

        for seg in paddedSegments {
            let startIndex = seg.start * winSamples
            let endIndex = min(sampleCount, (seg.end + 1) * winSamples)
            if endIndex > startIndex {
                keptRanges.append(startIndex..<endIndex)
                keptWindowRanges.append(seg.start...seg.end)
                trimmedCount += (endIndex - startIndex)
            }
        }

        // Fallback policy if the trim looks too aggressive
        let originalDur = Double(sampleCount) / Double(sampleRate)
        let trimmedDur = Double(trimmedCount) / Double(sampleRate)
        let keepRatio = Double(trimmedCount) / Double(sampleCount)

        // Duration-aware fallback:
        // - Short clips remain conservative to avoid clipped utterances.
        // - Long clips allow more aggressive trimming to reduce ASR latency on trailing silence.
        let dynamicMinSeconds: Double
        let dynamicMinKeepRatio: Double
        if originalDur >= 12.0 {
            dynamicMinSeconds = 0.7
            dynamicMinKeepRatio = 0.08
        } else if originalDur >= 8.0 {
            dynamicMinSeconds = 0.9
            dynamicMinKeepRatio = 0.12
        } else if originalDur >= 5.0 {
            dynamicMinSeconds = 1.1
            dynamicMinKeepRatio = 0.18
        } else if originalDur >= 2.5 {
            dynamicMinSeconds = 1.2
            dynamicMinKeepRatio = 0.35
        } else {
            dynamicMinSeconds = fallbackMinSeconds
            dynamicMinKeepRatio = fallbackMinKeepRatio
        }

        if KalamDiagnosticFlags.verboseAudio { logger.debug("Trim decision segments=\(segments.count, privacy: .public) padWins=\(padWins, privacy: .public) keptSamples=\(trimmedCount, privacy: .public) trimmedMs=\(Int(trimmedDur * 1000), privacy: .public) originalMs=\(Int(originalDur * 1000), privacy: .public) keepRatioPercent=\(Int(keepRatio * 100), privacy: .public)") }
        if KalamDiagnosticFlags.verboseAudio { logger.debug("Trim fallback thresholds minMs=\(Int(dynamicMinSeconds * 1000), privacy: .public) minKeepRatioPercent=\(Int(dynamicMinKeepRatio * 100), privacy: .public)") }

        let shouldFallback =
        (originalDur >= 1.2 && trimmedDur < dynamicMinSeconds) ||
        (keepRatio < dynamicMinKeepRatio)

        if trimmedCount <= 0 || shouldFallback {
            if KalamDiagnosticFlags.verboseAudio { logger.debug("Falling back to full audio clip") }
            return Plan(ranges: [], windowRanges: [], fellBack: true)
        }

        return Plan(ranges: keptRanges, windowRanges: keptWindowRanges, fellBack: false)
    }

    /// K-51 / 1C-4a: endpointing + peak normalization + post-normalization
    /// per-window dB energies in ONE pass so `SpeechQualityGuard` reuses the
    /// RMS energies instead of scanning the trimmed buffer a second time.
    static func trimAndNormalizeWithEnergies(
        samples: [Float],
        sampleRate: Int,
        targetDbFS: Float = -3.0,
        windowMs: Int = 20,
        padMs: Int = 300,
        startMarginDb: Float = 10,
        stopMarginDb: Float = 6,
        hangoverMs: Int = 300,
        fallbackMinSeconds: Double = 4.0,
        fallbackMinKeepRatio: Double = 0.8
    ) -> TrimmedNormalizedResult {
        guard !samples.isEmpty else { return TrimmedNormalizedResult(samples: samples, energiesDb: []) }

        var maxAmplitude: Float = 0
        vDSP_maxmgv(samples, 1, &maxAmplitude, vDSP_Length(samples.count))
        if KalamDiagnosticFlags.verboseAudio { logger.debug("Trimming audio maxAmplitude=\(maxAmplitude, privacy: .public)") }

        if maxAmplitude < 0.00001 {
            if KalamDiagnosticFlags.verboseAudio { logger.debug("Audio is silent below amplitude threshold") }
            return TrimmedNormalizedResult(samples: [], energiesDb: [])
        }

        let rawRms = windowedRms(samples: samples, sampleRate: sampleRate, windowMs: windowMs)
        let rawEnergiesDb = rawRms.map(rmsToClampedDb)
        guard let plan = planSegments(
            sampleCount: samples.count, sampleRate: sampleRate, maxAmplitude: maxAmplitude,
            energiesDb: rawEnergiesDb,
            windowMs: windowMs, padMs: padMs, startMarginDb: startMarginDb,
            stopMarginDb: stopMarginDb, hangoverMs: hangoverMs,
            fallbackMinSeconds: fallbackMinSeconds, fallbackMinKeepRatio: fallbackMinKeepRatio
        ) else {
            return TrimmedNormalizedResult(samples: [], energiesDb: [])
        }

        var out: [Float]
        if plan.fellBack {
            out = samples
        } else {
            out = []
            out.reserveCapacity(plan.ranges.reduce(0) { $0 + $1.count })
            for r in plan.ranges { out.append(contentsOf: samples[r]) }
        }
        let scale = normalizeInPlace(&out, targetDbFS: targetDbFS)
        guard !out.isEmpty else {
            return TrimmedNormalizedResult(samples: [], energiesDb: [])
        }

        let trimmedEnergiesDb: [Float]
        if pow(10.0, targetDbFS / 20.0) > 1.0 {
            trimmedEnergiesDb = windowedEnergiesDb(samples: out, sampleRate: sampleRate, windowMs: windowMs)
        } else if plan.fellBack {
            trimmedEnergiesDb = scale == 1.0 ? rawEnergiesDb : rawRms.map { rmsToClampedDb($0 * scale) }
        } else {
            var derived: [Float] = []
            derived.reserveCapacity(plan.windowRanges.reduce(0) { $0 + $1.count })
            for winRange in plan.windowRanges {
                if scale == 1.0 {
                    derived.append(contentsOf: rawEnergiesDb[winRange])
                } else {
                    for rms in rawRms[winRange] {
                        derived.append(rmsToClampedDb(rms * scale))
                    }
                }
            }
            trimmedEnergiesDb = derived
        }
        return TrimmedNormalizedResult(samples: out, energiesDb: trimmedEnergiesDb)
    }

    /// Computes a prefix-locked trim start and linear gain scale from an
    /// uncommitted buffer (`>= 16 s`) so subsequent growing snapshots keep
    /// byte-identical earlier 15 s windows for `BatchWindowReuseContext`.
    static func computeWindowReuseAnchor(
        samples: [Float],
        sampleRate: Int,
        startSampleOffset: Int,
        padMs: Int,
        targetDbFS: Float = -3.0,
        windowMs: Int = 20,
        startMarginDb: Float = 10,
        stopMarginDb: Float = 6,
        hangoverMs: Int = 300,
        fallbackMinSeconds: Double = 4.0,
        fallbackMinKeepRatio: Double = 0.8
    ) -> WindowReuseAnchor? {
        guard !samples.isEmpty else { return nil }
        var maxAmplitude: Float = 0
        vDSP_maxmgv(samples, 1, &maxAmplitude, vDSP_Length(samples.count))
        guard maxAmplitude >= 0.00001 else { return nil }

        let rawRms = windowedRms(samples: samples, sampleRate: sampleRate, windowMs: windowMs)
        let rawEnergiesDb = rawRms.map(rmsToClampedDb)
        guard let plan = planSegments(
            sampleCount: samples.count, sampleRate: sampleRate, maxAmplitude: maxAmplitude,
            energiesDb: rawEnergiesDb,
            windowMs: windowMs, padMs: padMs, startMarginDb: startMarginDb,
            stopMarginDb: stopMarginDb, hangoverMs: hangoverMs,
            fallbackMinSeconds: fallbackMinSeconds, fallbackMinKeepRatio: fallbackMinKeepRatio
        ) else {
            return nil
        }

        let leadingTrimStart = plan.fellBack ? 0 : (plan.ranges.first?.lowerBound ?? 0)
        guard leadingTrimStart < samples.count else { return nil }
        var prefixPeak: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_maxmgv(
                base.advanced(by: leadingTrimStart),
                1,
                &prefixPeak,
                vDSP_Length(samples.count - leadingTrimStart)
            )
        }
        let scale = normalizationScale(forPeak: prefixPeak, targetDbFS: targetDbFS)
        return WindowReuseAnchor(
            startSampleOffset: startSampleOffset,
            leadingTrimStart: leadingTrimStart,
            scale: scale,
            padMs: padMs
        )
    }

    /// Prepares a growing capture using a previously locked `WindowReuseAnchor`,
    /// preserving the exact sample values of completed earlier windows. Returns
    /// `nil` when subsequent audio introduces a large peak (`maxAbs * scale > maxClipCeiling`)
    /// so the caller falls back to full adaptive trimming/normalization.
    static func prepareWithLockedAnchor(
        samples: [Float],
        anchor: WindowReuseAnchor,
        sampleRate: Int,
        windowMs: Int = 20,
        maxClipCeiling: Float = 1.25
    ) -> TrimmedNormalizedResult? {
        guard anchor.leadingTrimStart >= 0, samples.count > anchor.leadingTrimStart else {
            return nil
        }
        let sliceCount = samples.count - anchor.leadingTrimStart
        var maxAbs: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_maxmgv(
                base.advanced(by: anchor.leadingTrimStart),
                1,
                &maxAbs,
                vDSP_Length(sliceCount)
            )
        }
        let peakScaled = maxAbs * anchor.scale
        guard maxAbs >= 0.00001, peakScaled <= maxClipCeiling else {
            return nil
        }

        var out = Array(samples[anchor.leadingTrimStart...])
        if anchor.scale != 1.0 {
            out.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                var s = anchor.scale
                vDSP_vsmul(base, 1, &s, base, 1, vDSP_Length(buf.count))
                if peakScaled > 1.0 {
                    var lo: Float = -1.0
                    var hi: Float = 1.0
                    vDSP_vclip(base, 1, &lo, &hi, base, 1, vDSP_Length(buf.count))
                }
            }
        }
        let energiesDb = windowedEnergiesDb(samples: out, sampleRate: sampleRate, windowMs: windowMs)
        return TrimmedNormalizedResult(samples: out, energiesDb: energiesDb)
    }

    /// K-51: endpointing + peak normalization in ONE output pass. Semantically
    /// identical to `normalizePeak(trim(samples:))` (parity-pinned).
    static func trimAndNormalize(
        samples: [Float],
        sampleRate: Int,
        targetDbFS: Float = -3.0,
        windowMs: Int = 20,
        padMs: Int = 300,
        startMarginDb: Float = 10,
        stopMarginDb: Float = 6,
        hangoverMs: Int = 300,
        fallbackMinSeconds: Double = 4.0,
        fallbackMinKeepRatio: Double = 0.8
    ) -> [Float] {
        trimAndNormalizeWithEnergies(
            samples: samples,
            sampleRate: sampleRate,
            targetDbFS: targetDbFS,
            windowMs: windowMs,
            padMs: padMs,
            startMarginDb: startMarginDb,
            stopMarginDb: stopMarginDb,
            hangoverMs: hangoverMs,
            fallbackMinSeconds: fallbackMinSeconds,
            fallbackMinKeepRatio: fallbackMinKeepRatio
        ).samples
    }

    /// Shared linear gain computation for `normalizeInPlace`, `normalizePeak`,
    /// and `computeWindowReuseAnchor` (retains the legacy within-5% skip).
    private static func normalizationScale(forPeak maxAbs: Float, targetDbFS: Float) -> Float {
        guard maxAbs >= 1e-6 else { return 1.0 }
        let targetAmp = pow(10.0, targetDbFS / 20.0)
        let scale = targetAmp / maxAbs
        return abs(scale - 1.0) >= 0.05 ? scale : 1.0
    }

    /// In-place twin of `normalizePeak`'s math via vDSP (single traversal).
    /// Returns the applied linear scale factor (`1.0` when normalization was skipped).
    private static func normalizeInPlace(_ samples: inout [Float], targetDbFS: Float) -> Float {
        guard !samples.isEmpty else { return 1.0 }
        var maxAbs: Float = 0
        samples.withUnsafeMutableBufferPointer { buf in
            vDSP_maxmgv(buf.baseAddress!, 1, &maxAbs, vDSP_Length(buf.count))
        }
        let scale = normalizationScale(forPeak: maxAbs, targetDbFS: targetDbFS)
        guard scale != 1.0 else { return 1.0 }
        samples.withUnsafeMutableBufferPointer { buf in
            var s = scale
            vDSP_vsmul(buf.baseAddress!, 1, &s, buf.baseAddress!, 1, vDSP_Length(buf.count))
            var lo: Float = -1.0
            var hi: Float = 1.0
            vDSP_vclip(buf.baseAddress!, 1, &lo, &hi, buf.baseAddress!, 1, vDSP_Length(buf.count))
        }
        return scale
    }

    // Peak normalize to target dBFS (default -3 dBFS), clamped to [-1, 1].
    static func normalizePeak(_ samples: [Float], targetDbFS: Float = -3.0) -> [Float] {
        guard !samples.isEmpty else { return samples }
        let maxAbs = samples.map { abs($0) }.max() ?? 0
        if maxAbs < 1e-6 { return samples }
        let targetAmp = pow(10.0, targetDbFS / 20.0) // -3 dBFS ≈ 0.7079
        // Only scale if we would not clip badly; allow small attenuation or boost.
        let scale = targetAmp / maxAbs
        if abs(scale - 1.0) < 0.05 { // within 5%, skip
            return samples
        }
        return samples.map { min(max($0 * scale, -1.0), 1.0) }
    }

    // MARK: - Energy analysis (shared with SpeechQualityGuard, noise-clip ASR rejection)

    private static func rmsToClampedDb(_ rms: Float) -> Float {
        let eps: Float = 1e-6  // Epsilon for RMS to avoid log(0); yields ~ -120 dB floor before clamp
        let db = 20.0 * log10(max(rms, eps))
        // Clamp to [-60, 0] dB: -60 floor avoids overestimating silence in low-level speech; 0 caps peaks
        return max(-60.0, min(0.0, db))
    }

    private static func windowedRms(
        samples: [Float], sampleRate: Int, windowMs: Int = 20, droppingLeadingSamples: Int = 0
    ) -> [Float] {
        let winSamples = max(1, (sampleRate * windowMs) / 1000)
        var rmsValues: [Float] = []
        rmsValues.reserveCapacity((samples.count - droppingLeadingSamples) / winSamples + 1)

        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var i = droppingLeadingSamples
            while i < buffer.count {
                let end = min(i + winSamples, buffer.count)
                let countInt = end - i
                var sum: Float = 0
                vDSP_svesq(base.advanced(by: i), 1, &sum, vDSP_Length(countInt))
                let meanSquare = sum / Float(countInt)
                rmsValues.append(sqrt(meanSquare))
                i = end
            }
        }
        return rmsValues
    }

    /// Per-window RMS energy in clamped dB ([-60, 0]). Extracted verbatim
    /// from `trim` so the speech-quality guard and the endpointer agree.
    static func windowedEnergiesDb(
        samples: [Float], sampleRate: Int, windowMs: Int = 20, droppingLeadingSamples: Int = 0
    ) -> [Float] {
        windowedRms(
            samples: samples, sampleRate: sampleRate, windowMs: windowMs,
            droppingLeadingSamples: droppingLeadingSamples
        ).map(rmsToClampedDb)
    }

    static func percentile(_ xs: [Float], p: Float) -> Float {
        percentile(inSorted: xs.sorted(), p: p)
    }

    static func percentile(inSorted sorted: [Float], p: Float) -> Float {
        if sorted.isEmpty { return -120.0 }
        let pClamped = max(0.0, min(1.0, p))
        let idx = Int(round(pClamped * Float(sorted.count - 1)))
        return sorted[idx]
    }
}
