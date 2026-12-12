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
    fileprivate static let suffixFloorContextSamples = 4_096
    fileprivate static let maxKeyUpRetrySuffixSamples = 4_096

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
        if suffixExceedsQuietPeak(sampleCount: suffixCount, in: finalSamples) {
            return .rejectedSuffixPeak(peakDb: suffixPeakDb(sampleCount: suffixCount, in: finalSamples))
        }
        let contextStart = max(0, snapshotSampleCount - suffixFloorContextSamples)
        var contextSlice = Array(finalSamples[contextStart...])
        defer { contextSlice.secureZero() }
        let contextEnergies = SilenceTrimmer.windowedEnergiesDb(
            samples: contextSlice,
            sampleRate: sampleRate,
            windowMs: 20
        )
        let floorDb = contextEnergies.isEmpty ? -120 : SilenceTrimmer.percentile(contextEnergies, p: 0.05)
        let quietThreshold = min(floorDb + floorMarginDb, absoluteCapDb)

        var suffixSlice = Array(finalSamples[snapshotSampleCount...])
        defer { suffixSlice.secureZero() }
        let suffixEnergies = SilenceTrimmer.windowedEnergiesDb(
            samples: suffixSlice,
            sampleRate: sampleRate,
            windowMs: 20
        )
        var maxViolatingDb: Float?
        for db in suffixEnergies where db > quietThreshold {
            maxViolatingDb = max(maxViolatingDb ?? db, db)
        }
        if let maxViolatingDb {
            return .rejectedSuffixFloor(
                maxSuffixDb: Int(maxViolatingDb.rounded()),
                thresholdDb: Int(quietThreshold.rounded())
            )
        }
        return .reusable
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

    private struct PendingTail {
        let startSampleOffset: Int
        let snapshotSampleCount: Int
        let padMs: Int
        let task: DecodeTask
    }

    private enum Phase {
        case recording, postRoll, drained, cancelled
    }

    private let generation: Int
    private let capture: any SpeculativeASRCapture
    private let isReady: @MainActor () async -> Bool
    private let decode: Decode
    private let runWindowReusePreview: WindowReusePreview?
    private var phase: Phase = .recording
    private var watcher: Task<Void, Never>?
    private var pendingTail: PendingTail?
    private var checkedKeyUpTail = false
    private var sealedChunks: [DecodeTask] = []
    private(set) var committedSampleOffset = 0
    private(set) var lastDiagnosticReason: SpeculativeDiagnosticReason = .none
    private(set) var lastDetailDb: Int = -120
    private var windowReuseContext: BatchWindowReuseContext?
    private var windowReusePreparation: SilenceTrimmer.WindowReusePreparation?
    private var windowReusePadMs: Int?
    private(set) var windowReusePreviewTask: Task<Void, Never>?
    private var windowReusePreviewCount = 0
    private var lastWindowReusePreviewSamples: Int?

    init(
        generation: Int,
        capture: any SpeculativeASRCapture,
        isReady: @escaping @MainActor () async -> Bool,
        runWindowReusePreview: WindowReusePreview? = nil,
        decode: @escaping Decode
    ) {
        self.generation = generation
        self.capture = capture
        self.isReady = isReady
        self.runWindowReusePreview = runWindowReusePreview
        self.decode = decode
    }

    convenience init(
        generation: Int,
        capture: AudioRecorder,
        preparation: AudioPreparation,
        asr: ASRService,
        recordingModel: ASRService.RecordingModel? = nil
    ) {
        self.init(
            generation: generation,
            capture: capture,
            isReady: {
                if recordingModel != nil { return true }
                return await asr.isReady
            },
            runWindowReusePreview: { samples, context in
                if let recordingModel {
                    await asr.primeWindowReuse(samples: samples, context: context, recordingModel: recordingModel)
                } else {
                    await asr.primeWindowReuse(samples: samples, context: context)
                }
            },
            decode: { samples, totalSnapshotCount, padMs, postProcessor in
                await Self.decode(
                    samples: consume samples, totalSnapshotCount: totalSnapshotCount, padMs: padMs,
                    postProcessor: postProcessor, preparation: preparation, asr: asr, recordingModel: recordingModel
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
                // tail. Inspect only ring PCM captured after the decode snapshot.
                if let existing = self.pendingTail,
                   analysis.trailingQuietMs == 0 || SpeculativeASRPolicy.suffixExceedsQuietPeak(
                       sampleCount: snapshot.capturedSampleCount - existing.snapshotSampleCount,
                       in: snapshot.samples
                   ) {
                    let postSnapshotCount = snapshot.capturedSampleCount - existing.snapshotSampleCount
                    if SpeculativeASRPolicy.suffixExceedsQuietPeak(sampleCount: postSnapshotCount, in: snapshot.samples) {
                        self.lastDiagnosticReason = .cancelledHoldPeak
                        self.lastDetailDb = SpeculativeASRPolicy.suffixPeakDb(sampleCount: postSnapshotCount, in: snapshot.samples)
                    } else {
                        self.lastDiagnosticReason = .cancelledHoldQuiet
                    }
                    existing.task.cancel()
                    self.pendingTail = nil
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
                    let sealedChunk: DecodeTask?
                    if let existing = self.pendingTail,
                       existing.startSampleOffset == committedOffset,
                       existing.padMs == padMs,
                       existing.snapshotSampleCount >= committedOffset + ChunkedASRPolicy.minimumChunkSamples(isBluetooth: isBluetooth) {
                        self.pendingTail = nil
                        sealedChunk = existing.task
                    } else if let chunkSamples = self.capture.snapshotCapturedSamples(
                        expectedGeneration: self.generation,
                        range: committedOffset..<splitSample
                    ) {
                        self.pendingTail?.task.cancel()
                        self.pendingTail = nil
                        sealedChunk = self.startDecode(
                            samples: consume chunkSamples,
                            startSampleOffset: committedOffset,
                            snapshotSampleCount: splitSample,
                            padMs: padMs,
                            postProcessor: nil
                        ).task
                    } else {
                        sealedChunk = nil
                    }
                    if let sealedChunk {
                        self.sealedChunks.append(sealedChunk)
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

                guard self.pendingTail == nil else { continue }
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
                guard !Task.isCancelled,
                      isCurrent(),
                      let snapshot = self.capture.snapshotCapturedSamples(
                          expectedGeneration: self.generation,
                          range: committedOffset..<count
                      ) else {
                    continue
                }
                lastSpeculatedCount = count
                // An unsealed decode from sample zero may become the whole transcript.
                self.pendingTail = self.startDecode(
                    samples: consume snapshot,
                    startSampleOffset: committedOffset,
                    snapshotSampleCount: count,
                    padMs: padMs,
                    postProcessor: committedOffset == 0 ? postProcessor : nil
                )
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

    private func discardFloorRejectedTailAtKeyUp(padMs: Int, floorMarginDb: Float) {
        guard let tail = pendingTail,
              tail.startSampleOffset == committedSampleOffset, tail.padMs == padMs,
              var ring = capture.recentRingSnapshot(expectedGeneration: generation, afterCallbackCount: nil)
        else { return }
        let count = ring.capturedSampleCount
        ring.samples.secureZero()
        let suffixCount = count - tail.snapshotSampleCount
        guard suffixCount > 0, suffixCount <= SpeculativeASRPolicy.maxKeyUpRetrySuffixSamples,
              count - committedSampleOffset <= SpeculativeASRPolicy.maxSpeculativeSamples else { return }

        // Use the same context and window alignment as final validation, with
        // at most 256 ms of new PCM. Finalization still checks the drained clip.
        let start = max(0, tail.snapshotSampleCount - SpeculativeASRPolicy.suffixFloorContextSamples)
        guard var samples = capture.snapshotCapturedSamples(
            expectedGeneration: generation, range: start..<count
        ) else { return }
        defer { samples.secureZero() }
        guard case .rejectedSuffixFloor(let maxSuffixDb, _) = SpeculativeASRPolicy.evaluateReuse(
            snapshotSampleCount: tail.snapshotSampleCount - start,
            finalSamples: samples,
            floorMarginDb: floorMarginDb
        ) else { return }

        tail.task.cancel()
        pendingTail = nil
        lastDiagnosticReason = .rejectSuffixFloor
        lastDetailDb = maxSuffixDb
    }

    func watchPostRoll(
        enabled: Bool,
        keyUpTailRetryEnabled: Bool = false,
        isBluetooth: Bool,
        padMs: Int,
        snrConstants: PostRollDecision.ExtensionConstants,
        keyUpStartedAt: ContinuousClock.Instant,
        postProcessor: TranscriptPostProcessor,
        isCurrent: @escaping @MainActor () -> Bool
    ) {
        guard phase == .postRoll, watcher == nil else { return }
        if enabled, keyUpTailRetryEnabled, !isBluetooth, !checkedKeyUpTail,
           pendingTail != nil, isCurrent() {
            checkedKeyUpTail = true
            discardFloorRejectedTailAtKeyUp(padMs: padMs, floorMarginDb: snrConstants.floorMarginDb)
        }
        guard pendingTail == nil else { return }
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
            while !Task.isCancelled, isCurrent() {
                if let lastCallbacks {
                    await self.capture.waitForNextBufferOrTimeout(
                        afterCallbackCount: lastCallbacks,
                        timeoutNanoseconds: 15_000_000
                    )
                }
                guard !Task.isCancelled, isCurrent() else { return }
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
                snapshot.samples.secureZero()
                let count = snapshot.capturedSampleCount
                let uncommitted = count - committedOffset
                if uncommitted > SpeculativeASRPolicy.maxSpeculativeSamples {
                    self.lastDiagnosticReason = .noTriggerTooLong
                    return
                }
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
                guard await self.isReady() else {
                    if self.lastDiagnosticReason == .none || self.lastDiagnosticReason.isNoTrigger {
                        self.lastDiagnosticReason = .noTriggerNotReady
                    }
                    continue
                }
                do {
                    guard !Task.isCancelled,
                          isCurrent(),
                          let snapshot = self.capture.snapshotCapturedSamples(
                              expectedGeneration: self.generation,
                              range: committedOffset..<count
                          ) else {
                        return
                    }
                    self.pendingTail = self.startDecode(
                        samples: consume snapshot,
                        startSampleOffset: committedOffset,
                        snapshotSampleCount: count,
                        padMs: padMs,
                        postProcessor: committedOffset == 0 ? postProcessor : nil
                    )
                    return
                }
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

    func sealedResults() async -> [SpeculativeASRTaskResult]? {
        guard phase == .drained, !sealedChunks.isEmpty else { return nil }
        var results: [SpeculativeASRTaskResult] = []
        for chunk in sealedChunks {
            let result = await awaitResult(chunk)
            if case .failedOrCancelled = result {
                lastDiagnosticReason = .decodeFailed
                cancel()
                return nil
            }
            results.append(result)
        }
        lastDiagnosticReason = .chunked
        return results
    }

    func tailResult(
        finalSamples: [Float],
        padMs: Int,
        floorMarginDb: Float
    ) async -> SpeculativeASRTaskResult? {
        guard phase == .drained, let tail = pendingTail else { return nil }
        guard tail.startSampleOffset == committedSampleOffset, tail.padMs == padMs else {
            lastDiagnosticReason = .rejectPadMismatch
            tail.task.cancel()
            pendingTail = nil
            return nil
        }
        let verdict = SpeculativeASRPolicy.evaluateReuse(
            snapshotSampleCount: tail.snapshotSampleCount,
            finalSamples: finalSamples,
            floorMarginDb: floorMarginDb
        )
        switch verdict {
        case .reusable:
            let result = await awaitResult(tail.task)
            switch result {
            case .transcribed, .noSpeech:
                lastDiagnosticReason = .hit
            case .failedOrCancelled:
                lastDiagnosticReason = .decodeFailed
            }
            return result
        case .rejectedEmpty:
            lastDiagnosticReason = .decodeFailed
        case .rejectedSuffixPeak(let peakDb):
            lastDiagnosticReason = .rejectSuffixPeak
            lastDetailDb = peakDb
        case .rejectedSuffixFloor(let maxSuffixDb, _):
            lastDiagnosticReason = .rejectSuffixFloor
            lastDetailDb = maxSuffixDb
        }
        tail.task.cancel()
        pendingTail = nil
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
        for chunk in sealedChunks { chunk.cancel() }
        sealedChunks.removeAll()
        committedSampleOffset = 0
    }

    private func awaitResult(_ task: DecodeTask) async -> SpeculativeASRTaskResult {
        let chunks = sealedChunks
        let tail = pendingTail?.task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            for chunk in chunks { chunk.cancel() }
            tail?.cancel()
        }
        guard phase == .drained, !Task.isCancelled else { return .failedOrCancelled }
        return result
    }

    private func startDecode(
        samples: consuming [Float],
        startSampleOffset: Int,
        snapshotSampleCount: Int,
        padMs: Int,
        postProcessor: TranscriptPostProcessor?
    ) -> PendingTail {
        lastDiagnosticReason = .none
        lastDetailDb = -120
        let captured = CapturedPCM(consume samples)
        let task = Task(priority: .userInitiated) { [decode] in
            defer { captured.discard() }
            var input = captured.take()
            defer { input.secureZero() }
            guard !Task.isCancelled else { return SpeculativeASRTaskResult.failedOrCancelled }
            var decodeInput: [Float] = []
            swap(&decodeInput, &input)
            return await decode(consume decodeInput, snapshotSampleCount, padMs, postProcessor)
        }
        return PendingTail(
            startSampleOffset: startSampleOffset,
            snapshotSampleCount: snapshotSampleCount,
            padMs: padMs,
            task: task
        )
    }

    private static func decode(
        samples: consuming [Float],
        totalSnapshotCount: Int,
        padMs: Int,
        postProcessor: TranscriptPostProcessor?,
        preparation: AudioPreparation,
        asr: ASRService,
        recordingModel: ASRService.RecordingModel? = nil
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
                transcript = try await asr.transcribe(samples: consume normalized, recordingModel: recordingModel)
            } else {
                transcript = try await asr.transcribe(samples: consume normalized)
            }
            guard !Task.isCancelled else { return .failedOrCancelled }
            let asrDurationMs = Int(asrStart.duration(to: .now).millisecondsDouble)
            let preProcessed: TranscriptPostProcessor.Output?
            if let postProcessor {
                let trimmed = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
                preProcessed = trimmed.isEmpty
                    ? nil
                    : await postProcessor.processOffMain(trimmed, timings: transcript.timings)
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
