import CoreGraphics
import Foundation

/// Pure audio-envelope math behind the recording indicator (Phase 1 extraction;
/// provenance: the AppKit WaveformView/PillLevelGlyphView call sites, deleted
/// at the Phase 4 cutover). Framework-free and deterministic so it stays
/// unit-testable; views translate these values into pixels.
///
/// Scale law (2026-09-12): RMS energy in dBFS against an ABSOLUTE floor
/// (silence always reads 0) and a SLOW-ADAPTIVE ceiling (different mics and
/// voices self-calibrate). The ceiling tracks the session peak PLUS headroom,
/// so sustained speech sits around 0.7 with air above it instead of kissing
/// full-scale: it climbs fast toward louder windows (~2 ticks) and drifts
/// down slowly toward sustained speech-like windows only (tau ~1.6s, gated
/// well above room tone) — so a hot mic, a loud room, or a single door-slam
/// can never permanently peg or squash the meter the way per-tick AGC did.
enum IndicatorWaveformMath {

    // MARK: - Waveform envelope (machined deck bars)

    /// Maximum stored history bars; matches the deck's on-screen bar capacity.
    static let maxHistory = 150

    /// Initial effective floor (matches `effectiveFloorDb(noiseFloorDb: initialNoiseFloorDb)`).
    /// Kept as the default floor for backward-compatible callers like `MicrophoneSetupCheck`.
    static let absoluteFloorDb: CGFloat = -50.5
    /// Lower/initial/upper bounds for the adaptive room noise floor.
    static let minNoiseFloorDb: CGFloat = -62.0
    static let initialNoiseFloorDb: CGFloat = -54.0
    static let maxNoiseFloorDb: CGFloat = -45.0
    /// Margin above the tracked room noise floor kept flat at 0.
    static let noiseFloorMarginDb: CGFloat = 3.5
    /// Hard minimum for the effective floor so near-digital silence can't expose hiss.
    static let minEffectiveFloorDb: CGFloat = -56.0
    /// Only windows within this band above the current noise floor (and <= maxNoiseFloorDb)
    /// may slowly pull the floor up, so speech never drags the floor upward.
    static let noiseFloorUpBandDb: CGFloat = 7.0
    static let noiseFloorDownRate: CGFloat = 0.5
    static let noiseFloorUpRate: CGFloat = 0.12
    /// Ceiling starting point: tuned for monitor-mounted/C920 mics so normal
    /// speech fills the frame immediately while keeping headroom. Adapts from here.
    static let initialCeilingDb: CGFloat = -25.0
    static let curveGamma: CGFloat = 0.52
    /// Headroom kept above the tracked session peak: sustained speech sits tall
    /// with air above while louder moments still have somewhere to go.
    static let ceilingHeadroomDb: CGFloat = 8.0
    /// Speech must sit at least this far above the effective floor to pull the ceiling down.
    static let ceilingAdaptAboveFloorDb: CGFloat = 9.0
    /// Climb rate toward louder windows: converges in ~2 ticks, so onsets
    /// track within ~60ms but single-frame spikes only half-land.
    static let ceilingAttackPerTick: CGFloat = 0.5
    /// Fall rate toward sustained speech-like windows (tau ~1.6s at 30Hz).
    static let ceilingReleasePerTick: CGFloat = 0.02
    /// Only windows within this range below the headroom target may pull the
    /// ceiling down, so post-bang quiet recovers over seconds instead of
    /// sticking high.
    static let ceilingChaseRangeDb: CGFloat = 40.0

    /// Effective display floor derived from the tracked room noise floor.
    static func effectiveFloorDb(noiseFloorDb: CGFloat) -> CGFloat {
        max(minEffectiveFloorDb, noiseFloorDb + noiseFloorMarginDb)
    }

    /// Next-tick room noise floor: drops quickly to quiet room tone, climbs slowly
    /// only on uninterrupted steady room noise within `noiseFloorUpBandDb` (and
    /// capped at `maxNoiseFloorDb`). Speech never lifts the floor.
    static func adaptedNoiseFloor(_ current: CGFloat, windowDb: CGFloat) -> CGFloat {
        if windowDb < current {
            return max(minNoiseFloorDb, current + (windowDb - current) * noiseFloorDownRate)
        }
        if windowDb <= maxNoiseFloorDb, windowDb <= current + noiseFloorUpBandDb {
            return min(maxNoiseFloorDb, current + (windowDb - current) * noiseFloorUpRate)
        }
        return current
    }

    /// dBFS of one tick's RMS energy. Pure helper shared by deck and glyph.
    static func windowDb(rms: CGFloat) -> CGFloat {
        CGFloat(20.0 * log10(max(Double(rms), 1e-5)))
    }

    /// 0...1 meter level for a window against a floor and ceiling.
    static func level(windowDb: CGFloat, ceilingDb: CGFloat, floorDb: CGFloat = absoluteFloorDb) -> CGFloat {
        let norm = max(0.0, min(1.0, (windowDb - floorDb) / max(1.0, ceilingDb - floorDb)))
        return pow(norm, curveGamma)
    }

    /// Next-tick ceiling: it tracks the session peak plus `ceilingHeadroomDb`
    /// — instant-ish up, slow gated down. Deterministic in (current, window, effectiveFloor)
    /// so the whole meter stays headless-testable.
    static func adaptedCeiling(
        _ current: CGFloat,
        windowDb: CGFloat,
        effectiveFloorDb: CGFloat = absoluteFloorDb
    ) -> CGFloat {
        let target = windowDb + ceilingHeadroomDb
        if target > current {
            return current + (target - current) * ceilingAttackPerTick
        }
        guard windowDb > effectiveFloorDb + ceilingAdaptAboveFloorDb,
              current - target < ceilingChaseRangeDb else { return current }
        return current + (target - current) * ceilingReleasePerTick
    }

    /// RMS energy of a sample buffer. Non-finite so callers can quarantine it.
    static func rms(_ samples: [Float]) -> CGFloat {
        rms(samples[...])
    }

    private static func rms(_ samples: ArraySlice<Float>) -> CGFloat {
        var sum: CGFloat = 0
        for s in samples {
            let v = CGFloat(s)
            sum += v * v
        }
        return sqrt(sum / CGFloat(max(1, samples.count)))
    }

    /// 2nd-order Butterworth high-pass RMS (`fc = 180 Hz`, `fs = 16 kHz`, `Q = 1/sqrt(2)`).
    /// Display-only: attenuates footsteps/desk thumps (40 Hz ≈ -25 dB, 80 Hz ≈ -14 dB)
    /// while leaving speech (300–4000 Hz) effectively untouched. Buffers shorter than
    /// 8 samples skip filtering since they carry no sub-200 Hz frequency information.
    static func speechBandRms(_ samples: ArraySlice<Float>) -> CGFloat {
        guard samples.count >= 8 else { return rms(samples) }
        guard let first = samples.first, first.isFinite else { return .nan }
        let b0 = 0.9512454212
        let b1 = -1.9024908424
        let b2 = 0.9512454212
        let a1 = -1.9001124192
        let a2 = 0.9048692656
        // Initialize prior input state to DC steady state so mid-cycle snapshots
        // and constant offsets produce zero startup step transient.
        var x1 = Double(first)
        var x2 = x1
        var y1 = 0.0
        var y2 = 0.0
        var sumSq = 0.0
        for s in samples {
            let x0 = Double(s)
            guard x0.isFinite else { return .nan }
            let y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            sumSq += y0 * y0
            x2 = x1
            x1 = x0
            y2 = y1
            y1 = y0
        }
        return CGFloat(sqrt(sumSq / Double(samples.count)))
    }

    /// Session level state carried between waveform ticks. `ceilingDb` is the
    /// slow adaptive ceiling (see `adaptedCeiling`); it starts at
    /// `initialCeilingDb` so the first syllable already reads near-final.
    struct Envelope {
        var smoothedAmp: CGFloat = 0.0
        var history: [CGFloat] = []
        var ceilingDb: CGFloat = initialCeilingDb
        var noiseFloorDb: CGFloat = initialNoiseFloorDb
    }

    /// Ingests one buffer and pushes exactly one history bar. Inactive ticks,
    /// empty buffers, and non-finite energy (defensive: a NaN must decay, not
    /// poison the meter to full-scale forever) fall back toward silence.
    static func ingest(samples: [Float], active: Bool, adaptCeiling: Bool = true, into envelope: inout Envelope) {
        guard active, !samples.isEmpty else {
            envelope.smoothedAmp *= 0.82
            push(into: &envelope, amp: envelope.smoothedAmp)
            return
        }

        let energy = speechBandRms(samples[...])
        guard energy.isFinite else {
            envelope.smoothedAmp *= 0.82
            push(into: &envelope, amp: envelope.smoothedAmp)
            return
        }
        let db = windowDb(rms: energy)
        envelope.noiseFloorDb = adaptedNoiseFloor(envelope.noiseFloorDb, windowDb: db)
        let floorDb = effectiveFloorDb(noiseFloorDb: envelope.noiseFloorDb)
        if adaptCeiling {
            envelope.ceilingDb = adaptedCeiling(envelope.ceilingDb, windowDb: db, effectiveFloorDb: floorDb)
        }
        let target = level(windowDb: db, ceilingDb: envelope.ceilingDb, floorDb: floorDb)

        // Fast attack, slow release: transients pop but the meter falls naturally.
        let coeff: CGFloat = target > envelope.smoothedAmp ? 0.65 : 0.18
        envelope.smoothedAmp += (target - envelope.smoothedAmp) * coeff

        push(into: &envelope, amp: envelope.smoothedAmp)
    }

    /// Clears the envelope so the next recording starts from silence.
    static func reset(_ envelope: inout Envelope) {
        envelope = Envelope()
    }

    /// Per-bar smoothing carried between glyph ticks. One glyph surface is
    /// live at a time, so one carrier suffices. `ceilingDb` tracks the deck's
    /// adaptive ceiling on the same audio, so the pill never disagrees with
    /// the bars about how loud "loud" is.
    struct GlyphEnvelope {
        var smoothed: [CGFloat] = [0.0, 0.0, 0.0]
        var ceilingDb: CGFloat = initialCeilingDb
        var noiseFloorDb: CGFloat = initialNoiseFloorDb

        mutating func ingest(_ samples: [Float], adaptCeiling: Bool = true) {
            _ = glyphLevels(
                samples: samples,
                smoothed: &smoothed,
                ceilingDb: &ceilingDb,
                noiseFloorDb: &noiseFloorDb,
                adaptCeiling: adaptCeiling
            )
        }
    }

    private static func push(into envelope: inout Envelope, amp: CGFloat) {
        envelope.history.append(max(0.0, min(1.0, amp)))
        if envelope.history.count > maxHistory {
            envelope.history.removeFirst(envelope.history.count - maxHistory)
        }
    }

    // MARK: - Level glyph (three-bar whisper glyph)

    /// Computes 3 normalized levels [0.0...1.0] from PCM audio samples with
    /// the shared adaptive scale per time slice and attack/release smoothing.
    /// `smoothed` carries bar state and `ceilingDb` the adaptive ceiling
    /// between ticks, both mutated in place. The ceiling adapts once per
    /// frame on the loudest slice (peak-following), then all three bars map
    /// against it.
    @discardableResult
    static func glyphLevels(
        samples: [Float],
        smoothed: inout [CGFloat],
        ceilingDb: inout CGFloat,
        adaptCeiling: Bool = true
    ) -> [CGFloat] {
        var noiseFloorDb = initialNoiseFloorDb
        return glyphLevels(
            samples: samples,
            smoothed: &smoothed,
            ceilingDb: &ceilingDb,
            noiseFloorDb: &noiseFloorDb,
            adaptCeiling: adaptCeiling
        )
    }

    @discardableResult
    static func glyphLevels(
        samples: [Float],
        smoothed: inout [CGFloat],
        ceilingDb: inout CGFloat,
        noiseFloorDb: inout CGFloat,
        adaptCeiling: Bool = true
    ) -> [CGFloat] {
        guard !samples.isEmpty else {
            for i in 0..<3 {
                smoothed[i] *= 0.75
            }
            return smoothed
        }

        // Divide samples into 3 time slices, one RMS level each.
        let count = samples.count
        let chunkSize = max(1, count / 3)

        var sliceDb: [CGFloat] = [0, 0, 0]
        var validMinDb: CGFloat?
        for i in 0..<3 {
            let start = min(count, i * chunkSize)
            let end = (i == 2) ? count : min(count, (i + 1) * chunkSize)
            let sliceRms = start < end ? speechBandRms(samples[start..<end]) : 0
            let db = sliceRms.isFinite ? windowDb(rms: sliceRms) : absoluteFloorDb
            sliceDb[i] = db
            if start < end, sliceRms.isFinite {
                validMinDb = validMinDb.map { min($0, db) } ?? db
            }
        }
        if let validMinDb {
            noiseFloorDb = adaptedNoiseFloor(noiseFloorDb, windowDb: validMinDb)
        }
        let floorDb = effectiveFloorDb(noiseFloorDb: noiseFloorDb)
        if adaptCeiling {
            ceilingDb = adaptedCeiling(ceilingDb, windowDb: sliceDb.max() ?? floorDb, effectiveFloorDb: floorDb)
        }

        for i in 0..<3 {
            let target = level(windowDb: sliceDb[i], ceilingDb: ceilingDb, floorDb: floorDb)

            // Fast attack (0.65), smooth decay (0.22)
            let coeff: CGFloat = target > smoothed[i] ? 0.65 : 0.22
            smoothed[i] += (target - smoothed[i]) * coeff
        }

        return smoothed
    }
}