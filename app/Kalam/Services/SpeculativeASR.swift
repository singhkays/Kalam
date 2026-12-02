import Accelerate
import Foundation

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
    /// Minimum trailing quiet windows once key-up occurred to avoid burning ANE
    /// while active trailing phonemes are still arriving.
    static let postKeyUpMinTrailingQuietMs = 20
    /// Peak amplitude ceiling (~ -34 dBFS) for post-snapshot suffix reuse.
    static let suffixPeakQuietCeiling: Float = 0.02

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

    static func postKeyUpDelaySatisfied(elapsedMs: Int, trailingQuietMs: Int) -> Bool {
        if trailingQuietMs >= postKeyUpImmediateQuietMs { return true }
        return elapsedMs >= postKeyUpTriggerDelayMs && trailingQuietMs >= postKeyUpMinTrailingQuietMs
    }

    static func shouldTriggerPostKeyUp(
        uncommittedSamples: Int,
        ringAnalysis: PostRollDecision.KeyUpRingAnalysis,
        trustSnrDb: Float,
        isBluetooth: Bool
    ) -> Bool {
        guard !isBluetooth,
              (minCapturedSamples...maxSpeculativeSamples).contains(uncommittedSamples),
              ringAnalysis.snrDb >= trustSnrDb,
              ringAnalysis.trailingQuietMs >= postKeyUpMinTrailingQuietMs else {
            return false
        }
        return true
    }

    static func canReuse(
        snapshotSampleCount: Int,
        finalSamples: [Float],
        sampleRate: Int = 16_000,
        floorMarginDb: Float = 3,
        absoluteCapDb: Float = -35
    ) -> Bool {
        guard snapshotSampleCount > 0, finalSamples.count >= snapshotSampleCount else {
            return false
        }
        if finalSamples.count == snapshotSampleCount {
            return true
        }
        let suffixCount = finalSamples.count - snapshotSampleCount
        var suffixPeak: Float = 0
        finalSamples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_maxmgv(base.advanced(by: snapshotSampleCount), 1, &suffixPeak, vDSP_Length(suffixCount))
        }
        if suffixPeak > suffixPeakQuietCeiling {
            return false
        }
        let boundaryStart = max(0, snapshotSampleCount - 320)
        var boundarySlice = Array(finalSamples[boundaryStart...])
        defer { boundarySlice.secureZero() }
        if PostRollDecision.tailIsSpeechLike(
            samples: boundarySlice,
            sampleRate: sampleRate,
            floorMarginDb: floorMarginDb,
            absoluteCapDb: absoluteCapDb
        ) {
            return false
        }
        return true
    }
}

struct SpeculativeASROutcome: Sendable {
    let snapshotSampleCount: Int
    let padMs: Int
    let originalSampleCount: Int
    let trimmedSampleCount: Int
    let trimCompletedAt: CFAbsoluteTime
    let quality: SpeechQualityGuard.Diagnostics
    let asrInputMs: Int
    let text: String
    let asrDurationMs: Int
    let postProcessed: TranscriptPostProcessor.Output?

    init(
        snapshotSampleCount: Int,
        padMs: Int,
        originalSampleCount: Int,
        trimmedSampleCount: Int,
        trimCompletedAt: CFAbsoluteTime,
        quality: SpeechQualityGuard.Diagnostics,
        asrInputMs: Int,
        text: String,
        asrDurationMs: Int,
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
        self.postProcessed = postProcessed
    }
}

enum SpeculativeASRTaskResult: Sendable {
    case transcribed(SpeculativeASROutcome)
    case noSpeech(originalSampleCount: Int, trimmedSampleCount: Int, quality: SpeechQualityGuard.Diagnostics?)
    case failedOrCancelled
}

struct PendingSpeculativeASR {
    let generation: Int
    let startSampleOffset: Int
    let snapshotSampleCount: Int
    let padMs: Int
    let task: Task<SpeculativeASRTaskResult, Never>
}

struct SealedChunkASR {
    let generation: Int
    let startSampleOffset: Int
    let endSampleOffset: Int
    let padMs: Int
    let task: Task<SpeculativeASRTaskResult, Never>
}

struct SpeculativeSessionState {
    let generation: Int
    let sealedChunks: [SealedChunkASR]
    let committedSampleOffset: Int
    let pendingTail: PendingSpeculativeASR?

    func cancelAll() {
        for chunk in sealedChunks {
            chunk.task.cancel()
        }
        pendingTail?.task.cancel()
    }
}

/// Pure policy and pause tracking for 1C-2B sentence-pause chunk pipelining
/// on long dictations (`>= 6 s` uncommitted speech followed by a `>= 400 ms` pause,
/// tightening to `>= 160 ms` once uncommitted audio reaches `>= 12 s`).
enum ChunkedASRPolicy {
    static let minChunkSamples = 96_000
    static let maxChunkSamples = SpeculativeASRPolicy.maxSpeculativeSamples
    static let sealPauseMs = 400
    static let longUncommittedSamples = 192_000
    static let longSealPauseMs = 160
    static let splitLeadBackSamples = 1_600
    static let maxSealedChunks = 12

    static func requiredSealPauseMs(uncommittedSamples: Int) -> Int {
        uncommittedSamples >= longUncommittedSamples ? longSealPauseMs : sealPauseMs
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
        let requiredPauseMs = requiredSealPauseMs(uncommittedSamples: uncommitted)
        guard !isBluetooth,
              sealedChunkCount < maxSealedChunks,
              (minChunkSamples...maxChunkSamples).contains(uncommitted),
              ringAnalysis.snrDb >= trustSnrDb,
              ringAnalysis.trailingQuietMs >= SpeculativeASRPolicy.triggerTrailingQuietMs,
              sustainedQuietMs >= requiredPauseMs else {
            return nil
        }
        let splitSample = capturedSamples - splitLeadBackSamples
        guard splitSample > committedOffset else { return nil }
        return splitSample
    }

    static func joinTranscripts(_ parts: [String]) -> String {
        parts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
