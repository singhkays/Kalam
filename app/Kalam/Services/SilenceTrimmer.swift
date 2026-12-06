import Accelerate
import Darwin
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

    /// Shared linear gain computation (retains the legacy within-5% skip).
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
        samples.withUnsafeMutableBufferPointer { applyNormalization($0, scale: scale) }
        return scale
    }

    private static func applyNormalization(_ buffer: UnsafeMutableBufferPointer<Float>, scale: Float) {
        guard scale != 1, let base = buffer.baseAddress, !buffer.isEmpty else { return }
        let count = vDSP_Length(buffer.count)
        var gain = scale
        vDSP_vsmul(base, 1, &gain, base, 1, count)
        var lo: Float = -1
        var hi: Float = 1
        vDSP_vclip(base, 1, &lo, &hi, base, 1, count)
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
                rmsValues.append(rms(base.advanced(by: i), count: end - i))
                i = end
            }
        }
        return rmsValues
    }

    private static func rms(_ base: UnsafePointer<Float>, count: Int) -> Float {
        var sum: Float = 0
        vDSP_svesq(base, 1, &sum, vDSP_Length(count))
        return sqrt(sum / Float(count))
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

extension SilenceTrimmer {
    /// The sample positions and gain of a preview are derived from the same adaptive
    /// recipe as final preparation. Only statistics for complete 20 ms windows are
    /// durable. The next snapshot rereads any partial window (at most 319 samples).
    actor WindowReusePreparation {
        static let windowSamples = 320

        struct Work: Sendable {
            let reusedSamples: Int
            let normalizedSamples: Int
            let retainedCapacity: Int
            let submitted: Bool
        }

        private struct Window {
            let rms: Float
            let db: Float
            let peak: Float
        }

        private struct Layout {
            let ranges: [Range<Int>]
            let scale: Float
            let accepted: Bool
        }

        private let padMs: Int
        private var windows: [Window] = []
        private var sampleCount = 0
        private var prepared: [Float] = []
        private var previousLayout: Layout?
        private var running = false
        private var stopped = false

        init(padMs: Int) {
            self.padMs = padMs
        }

        deinit { prepared.secureZero() }

        nonisolated static func nextSnapshotStart(after sampleCount: Int) -> Int {
            sampleCount - sampleCount % windowSamples
        }

        /// Retains one prepared allocation. FluidAudio borrows it for the duration
        /// of the call. The caller cancels and drops this actor at handoff, so final
        /// preparation can run on its own actor without waiting for the preview.
        func preview(
            samples: consuming [Float],
            from start: Int,
            snapshotEarlier: @MainActor @Sendable (Range<Int>) -> [Float]?,
            decode: @Sendable ([Float]) async -> Void
        ) async -> Work? {
            var delta = consume samples
            defer { delta.secureZero() }
            guard !stopped, !Task.isCancelled else {
                if !running { discardPrepared() }
                return nil
            }
            guard !running,
                  start == Self.nextSnapshotStart(after: sampleCount),
                  start + delta.count > sampleCount else { return nil }
            running = true
            defer {
                running = false
                if stopped || Task.isCancelled { discardPrepared() }
            }

            appendStatistics(delta, from: start)
            let layout = adaptiveLayout()
            guard layout.accepted else {
                discardPrepared()
                return nil
            }

            let reused = reusablePrefix(in: layout)
            let additions = Self.suffix(of: layout.ranges, dropping: reused)
            var earlier: [Float] = []
            defer { earlier.secureZero() }
            let earliestMissing = additions.first?.lowerBound ?? start
            if let last = additions.last, earliestMissing < start {
                // A changed floor, trimming decision or gain can expose old PCM.
                // The capture owns that PCM. Fetch only the span needed for repair.
                let range = earliestMissing..<min(start, last.upperBound)
                guard !Task.isCancelled,
                      let snapshot = await snapshotEarlier(range) else { return nil }
                earlier = consume snapshot
                guard earlier.count == range.count else { return nil }
            }
            guard !stopped, !Task.isCancelled else { return nil }

            let addedCount = additions.reduce(0) { $0 + $1.count }
            keepPreparedPrefix(reused, capacityFor: reused + addedCount)
            for range in additions {
                if range.lowerBound < start {
                    let lower = range.lowerBound - earliestMissing
                    let upper = min(start, range.upperBound) - earliestMissing
                    prepared.append(contentsOf: earlier[lower..<upper])
                }
                if range.upperBound > start {
                    prepared.append(contentsOf: delta[(max(start, range.lowerBound) - start)..<(range.upperBound - start)])
                }
            }
            prepared.withUnsafeMutableBufferPointer {
                SilenceTrimmer.applyNormalization(
                    UnsafeMutableBufferPointer(rebasing: $0[reused...]), scale: layout.scale
                )
            }
            previousLayout = layout
            earlier.secureZero()
            earlier.removeAll()
            delta.secureZero()
            delta.removeAll()
            let submitted = !Task.isCancelled && prepared.count > 240_000
            if submitted { await decode(prepared) }
            return Work(
                reusedSamples: reused, normalizedSamples: addedCount,
                retainedCapacity: prepared.capacity, submitted: submitted
            )
        }

        func stop() {
            stopped = true
            // A suspended decode still borrows the array. Its defer wipes it.
            if !running { discardPrepared() }
        }

        private func appendStatistics(_ delta: [Float], from start: Int) {
            let complete = start / Self.windowSamples
            windows.removeLast(windows.count - complete)
            delta.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                for index in stride(from: 0, to: buffer.count, by: Self.windowSamples) {
                    let count = min(Self.windowSamples, buffer.count - index)
                    let first = base.advanced(by: index)
                    let rms = SilenceTrimmer.rms(first, count: count)
                    var peak: Float = 0
                    vDSP_maxmgv(first, 1, &peak, vDSP_Length(count))
                    windows.append(Window(rms: rms, db: rmsToClampedDb(rms), peak: peak))
                }
            }
            sampleCount = start + delta.count
        }

        private func adaptiveLayout() -> Layout {
            let empty = Layout(ranges: [], scale: 1, accepted: false)
            guard windows.allSatisfy({ $0.rms.isFinite && $0.peak.isFinite }),
                  let peak = windows.map(\.peak).max(), peak >= 0.00001,
                  let plan = SilenceTrimmer.planSegments(
                      sampleCount: sampleCount, sampleRate: 16_000, maxAmplitude: peak,
                      energiesDb: windows.map(\.db), windowMs: 20, padMs: padMs,
                      startMarginDb: 10, stopMarginDb: 6, hangoverMs: 300,
                      fallbackMinSeconds: 4, fallbackMinKeepRatio: 0.8
                  ) else { return empty }

            let ranges = plan.fellBack ? [0..<sampleCount] : plan.ranges
            let keptWindows = plan.fellBack ? [0...(windows.count - 1)] : plan.windowRanges
            var keptPeak: Float = 0
            for range in keptWindows {
                for index in range {
                    keptPeak = max(keptPeak, windows[index].peak)
                }
            }
            let scale = normalizationScale(forPeak: keptPeak, targetDbFS: -3)
            let energies = keptWindows.flatMap { range in
                windows[range].map { scale == 1 ? $0.db : rmsToClampedDb($0.rms * scale) }
            }
            return Layout(
                ranges: ranges, scale: scale, accepted: SpeechQualityGuard.diagnose(energiesDb: energies).verdict
            )
        }

        private func reusablePrefix(in layout: Layout) -> Int {
            guard let previousLayout, previousLayout.scale == layout.scale else { return 0 }
            var count = 0
            for (old, new) in zip(previousLayout.ranges, layout.ranges) {
                guard old.lowerBound == new.lowerBound else { break }
                count += min(old.count, new.count)
                if old.upperBound != new.upperBound { break }
            }
            return count
        }

        private static func suffix(of ranges: [Range<Int>], dropping count: Int) -> [Range<Int>] {
            var remaining = count
            return ranges.compactMap { range in
                if remaining >= range.count {
                    remaining -= range.count
                    return nil
                }
                let start = range.lowerBound + remaining
                remaining = 0
                return start..<range.upperBound
            }
        }

        private func keepPreparedPrefix(_ count: Int, capacityFor total: Int) {
            if total > prepared.capacity {
                var grown: [Float] = []
                grown.reserveCapacity(max(total, prepared.capacity * 2))
                grown.append(contentsOf: prepared.prefix(count))
                prepared.secureZero()
                swap(&grown, &prepared)
                return
            }
            guard count < prepared.count else { return }
            prepared.withUnsafeMutableBufferPointer { buffer in
                let byteCount = (buffer.count - count) * MemoryLayout<Float>.stride
                if byteCount > 0 {
                    _ = memset_s(buffer.baseAddress!.advanced(by: count), byteCount, 0, byteCount)
                }
            }
            prepared.removeLast(prepared.count - count)
        }

        private func discardPrepared() {
            prepared.secureZero()
            prepared.removeAll()
            previousLayout = nil
        }

        #if DEBUG
        var hasNonZeroPreparedSamplesForTesting: Bool {
            prepared.contains { $0 != 0 }
        }
        #endif
    }
}
