@preconcurrency import FluidAudio
import Foundation
import KalamTextEngine

/// Executes chunked finalization, `?` seam window planning, tail speech probing,
/// background pre-decoded seam reuse, interior/tail seam re-decoding, and
/// fail-closed whole-clip fallback matching `app/docs/specs/PauseChunkSeamRedecode.tla`.
///
/// Privacy & memory invariants:
/// - Never logs transcript or audio content.
/// - Every temporary `[Float]` PCM slice and prepared buffer is `secureZero()`'d
///   via `defer` on every exit path (normal, fallback, error, cancellation).
@MainActor
enum ChunkedSeamReDecoder {
    enum Outcome: Sendable {
        case assembled(
            input: TranscriptInput,
            asrInputMs: Int,
            asrMs: Int,
            ranTailASR: Bool,
            interiorSeamsRedecoded: Int,
            tailSeamAbsorbed: Bool
        )
        case fallbackToFullClip
        case cancelled
    }

    private struct SpokenChunk {
        let sampleRange: Range<Int>
        let text: String
        let timings: [TranscriptTiming]
    }

    static func finalize(
        samples: [Float],
        padMs: Int,
        committedSampleOffset: Int,
        sealedChunks: [SealedChunkResult],
        pendingTailResult: SpeculativeASRTaskResult?,
        windowReuseContext: BatchWindowReuseContext?,
        protectedLeadingWords: Set<String>,
        predecodedInteriorSeam: @MainActor (Range<Int>) async -> SpeculativeASRTaskResult? = { _ in nil },
        predecodedTailSeam: @MainActor (Range<Int>) async -> SpeculativeASRTaskResult? = { _ in nil },
        discardPendingTail: @MainActor () -> Void,
        isCurrent: @MainActor () -> Bool,
        enterTranscribing: @MainActor () -> Bool,
        prepare: @Sendable (consuming [Float], Int) async -> AudioPreparation.Result?,
        transcribe: @Sendable (consuming [Float], BatchWindowReuseContext?) async throws -> ASRTranscript,
        onAudioPrepMs: (Int) -> Void,
        onAsrStageMs: (Int) -> Void
    ) async -> Outcome {
        guard !Task.isCancelled, isCurrent() else { return .cancelled }

        // 1. Collect non-empty spoken sealed chunks; any failed chunk falls back.
        var spokenChunks: [SpokenChunk] = []
        spokenChunks.reserveCapacity(sealedChunks.count)
        var totalInputMs = 0
        var totalAsrMs = 0

        for entry in sealedChunks {
            switch entry.result {
            case .transcribed(let outcome):
                let trimmed = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    spokenChunks.append(SpokenChunk(
                        sampleRange: entry.sampleRange,
                        text: outcome.text,
                        timings: outcome.timings
                    ))
                    totalInputMs += outcome.asrInputMs
                    totalAsrMs += outcome.asrDurationMs
                }
            case .noSpeech:
                continue
            case .failedOrCancelled:
                return .fallbackToFullClip
            }
        }

        let descriptors = spokenChunks.map {
            SealedChunkDescriptor(sampleRange: $0.sampleRange, text: $0.text)
        }
        let needsTailProbe = PauseSeamPlanner.needsTailSpeechProbe(
            pieces: descriptors,
            committedSampleOffset: committedSampleOffset,
            clipSampleCount: samples.count
        )

        // 2. Resolve tail speech status (matching TLA+ ResolveTailStatus).
        let hasSpokenTail: Bool
        var tailHandled = false
        var predecodedTail: SpeculativeASROutcome?
        var predecodedExtendedTail: SpeculativeASROutcome?

        switch pendingTailResult {
        case .noSpeech:
            hasSpokenTail = false
            tailHandled = true

        case .transcribed(let tailOutcome):
            let trimmedTail = tailOutcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedTail.isEmpty {
                hasSpokenTail = false
                tailHandled = true
            } else if needsTailProbe {
                // Discard stale pendingTail so the merged `?` seam decodes once.
                discardPendingTail()
                hasSpokenTail = true
                tailHandled = false
            } else {
                hasSpokenTail = true
                tailHandled = true
                predecodedTail = tailOutcome
            }

        case .failedOrCancelled, .none:
            if samples.count > committedSampleOffset {
                if needsTailProbe {
                    let candidateTailRange = PauseSeamPlanner.plan(
                        pieces: descriptors,
                        committedSampleOffset: committedSampleOffset,
                        clipSampleCount: samples.count,
                        hasSpokenTail: true
                    ).tailWindow?.sampleRange

                    if let candidateTailRange,
                       case .transcribed(let extendedOutcome)? = await predecodedTailSeam(candidateTailRange),
                       !extendedOutcome.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        hasSpokenTail = true
                        tailHandled = true
                        predecodedExtendedTail = extendedOutcome
                    } else {
                        guard !Task.isCancelled, isCurrent() else { return .cancelled }
                        var probeSlice = Array(samples[committedSampleOffset...])
                        var probeInput: [Float] = []
                        swap(&probeInput, &probeSlice)
                        defer { probeSlice.secureZero() }

                        let probeStart = ContinuousClock.now
                        guard var probePrepared = await prepare(consume probeInput, padMs) else {
                            onAudioPrepMs(elapsedMs(from: probeStart, to: .now))
                            if Task.isCancelled || !isCurrent() { return .cancelled }
                            return .fallbackToFullClip
                        }
                        onAudioPrepMs(elapsedMs(from: probeStart, to: probePrepared.trimCompletedAt))
                        let probeVerdict = probePrepared.quality?.verdict == true
                        probePrepared.samples.secureZero()
                        guard !Task.isCancelled, isCurrent() else { return .cancelled }

                        if probeVerdict {
                            hasSpokenTail = true
                            tailHandled = false
                        } else {
                            hasSpokenTail = false
                            tailHandled = true
                        }
                    }
                } else {
                    hasSpokenTail = false
                    tailHandled = false
                }
            } else {
                hasSpokenTail = false
                tailHandled = true
            }
        }

        // 3. Plan disjoint, bounded `?` seam windows.
        let seamPlan = PauseSeamPlanner.plan(
            pieces: descriptors,
            committedSampleOffset: committedSampleOffset,
            clipSampleCount: samples.count,
            hasSpokenTail: hasSpokenTail
        )

        // 4. Emit prefix chunks and re-decode (or reuse pre-decoded) interior `?` seam windows in order.
        var finalParts: [(text: String, timings: [TranscriptTiming])] = []
        finalParts.reserveCapacity(spokenChunks.count + 1)
        var pieceCursor = 0
        var interiorSeamsRedecoded = 0

        for window in seamPlan.interiorWindows {
            while pieceCursor < window.pieceIndices.lowerBound {
                let chunk = spokenChunks[pieceCursor]
                finalParts.append((chunk.text, chunk.timings))
                pieceCursor += 1
            }

            if case .transcribed(let predecoded)? = await predecodedInteriorSeam(window.sampleRange),
               !predecoded.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard !Task.isCancelled, isCurrent() else { return .cancelled }
                finalParts.append((predecoded.text, predecoded.timings))
                totalInputMs += predecoded.asrInputMs
                totalAsrMs += predecoded.asrDurationMs
                interiorSeamsRedecoded += 1
                pieceCursor = window.pieceIndices.upperBound
                continue
            }
            guard !Task.isCancelled, isCurrent() else { return .cancelled }

            guard enterTranscribing() else { return .cancelled }
            let redecode = await decodeSpan(
                samples: samples,
                range: window.sampleRange,
                padMs: padMs,
                reuse: nil,
                isCurrent: isCurrent,
                prepare: prepare,
                transcribe: transcribe,
                onAudioPrepMs: onAudioPrepMs,
                onAsrStageMs: onAsrStageMs
            )
            switch redecode {
            case .transcribed(let transcript, let inputMs, let asrElapsed):
                let trimmed = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return .fallbackToFullClip }
                finalParts.append((transcript.text, transcript.timings))
                totalInputMs += inputMs
                totalAsrMs += asrElapsed
                interiorSeamsRedecoded += 1
                pieceCursor = window.pieceIndices.upperBound
            case .noSpeech, .failed:
                return .fallbackToFullClip
            case .cancelled:
                return .cancelled
            }
        }

        while pieceCursor < seamPlan.prefixPieceCount {
            let chunk = spokenChunks[pieceCursor]
            finalParts.append((chunk.text, chunk.timings))
            pieceCursor += 1
        }

        // 5. Handle tail (pre-decoded extended seam, merged seam window, reused pendingTail, normal tail, or skip).
        var ranTailASR = false
        var tailSeamAbsorbed = false

        if let tailWindow = seamPlan.tailWindow {
            discardPendingTail()
            if let predecodedExtendedTail {
                finalParts.append((predecodedExtendedTail.text, predecodedExtendedTail.timings))
                totalInputMs += predecodedExtendedTail.asrInputMs
                totalAsrMs += predecodedExtendedTail.asrDurationMs
                ranTailASR = false
                tailSeamAbsorbed = true
            } else {
                guard enterTranscribing() else { return .cancelled }
                let redecode = await decodeSpan(
                    samples: samples,
                    range: tailWindow.sampleRange,
                    padMs: padMs,
                    reuse: nil,
                    isCurrent: isCurrent,
                    prepare: prepare,
                    transcribe: transcribe,
                    onAudioPrepMs: onAudioPrepMs,
                    onAsrStageMs: onAsrStageMs
                )
                switch redecode {
                case .transcribed(let transcript, let inputMs, let asrElapsed):
                    let trimmed = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return .fallbackToFullClip }
                    finalParts.append((transcript.text, transcript.timings))
                    totalInputMs += inputMs
                    totalAsrMs += asrElapsed
                    ranTailASR = true
                    tailSeamAbsorbed = true
                case .noSpeech, .failed:
                    return .fallbackToFullClip
                case .cancelled:
                    return .cancelled
                }
            }
        } else if let predecodedTail {
            finalParts.append((predecodedTail.text, predecodedTail.timings))
            totalInputMs += predecodedTail.asrInputMs
            totalAsrMs += predecodedTail.asrDurationMs
        } else if !tailHandled && samples.count > committedSampleOffset {
            let normalTail = await decodeSpan(
                samples: samples,
                range: committedSampleOffset..<samples.count,
                padMs: padMs,
                reuse: windowReuseContext,
                isCurrent: isCurrent,
                prepare: prepare,
                transcribe: transcribe,
                onAudioPrepMs: onAudioPrepMs,
                onAsrStageMs: onAsrStageMs,
                needsEnterTranscribingBeforeASR: true,
                enterTranscribing: enterTranscribing
            )
            switch normalTail {
            case .transcribed(let transcript, let inputMs, let asrElapsed):
                ranTailASR = true
                finalParts.append((transcript.text, transcript.timings))
                totalInputMs += inputMs
                totalAsrMs += asrElapsed
            case .noSpeech:
                break
            case .failed:
                return .fallbackToFullClip
            case .cancelled:
                return .cancelled
            }
        }

        guard !Task.isCancelled, isCurrent() else { return .cancelled }
        let input = TranscriptInput(
            chunks: finalParts,
            protectedLeadingWords: protectedLeadingWords
        )
        return .assembled(
            input: input,
            asrInputMs: totalInputMs,
            asrMs: totalAsrMs,
            ranTailASR: ranTailASR,
            interiorSeamsRedecoded: interiorSeamsRedecoded,
            tailSeamAbsorbed: tailSeamAbsorbed
        )
    }

    private enum SpanDecodeResult {
        case transcribed(ASRTranscript, inputMs: Int, asrMs: Int)
        case noSpeech
        case failed
        case cancelled
    }

    private static func decodeSpan(
        samples: [Float],
        range: Range<Int>,
        padMs: Int,
        reuse: BatchWindowReuseContext?,
        isCurrent: @MainActor () -> Bool,
        prepare: @Sendable (consuming [Float], Int) async -> AudioPreparation.Result?,
        transcribe: @Sendable (consuming [Float], BatchWindowReuseContext?) async throws -> ASRTranscript,
        onAudioPrepMs: (Int) -> Void,
        onAsrStageMs: (Int) -> Void,
        needsEnterTranscribingBeforeASR: Bool = false,
        enterTranscribing: @MainActor () -> Bool = { true }
    ) async -> SpanDecodeResult {
        guard range.lowerBound >= 0,
              range.upperBound <= samples.count,
              range.lowerBound < range.upperBound else {
            return .failed
        }

        var slice = Array(samples[range])
        var prepInput: [Float] = []
        swap(&prepInput, &slice)
        defer { slice.secureZero() }

        let prepStart = ContinuousClock.now
        guard var prepared = await prepare(consume prepInput, padMs) else {
            onAudioPrepMs(elapsedMs(from: prepStart, to: .now))
            if Task.isCancelled || !isCurrent() { return .cancelled }
            return .failed
        }
        onAudioPrepMs(elapsedMs(from: prepStart, to: prepared.trimCompletedAt))
        defer { prepared.samples.secureZero() }
        guard !Task.isCancelled, isCurrent() else { return .cancelled }

        guard let diag = prepared.quality, diag.verdict else {
            return .noSpeech
        }

        if needsEnterTranscribingBeforeASR, !enterTranscribing() {
            return .cancelled
        }

        var norm: [Float] = []
        swap(&norm, &prepared.samples)
        let inputMs = Int(Double(norm.count) / 16_000.0 * 1000)
        let asrStart = ContinuousClock.now
        do {
            let transcript = try await transcribe(consume norm, reuse)
            let asrElapsed = elapsedMs(from: asrStart, to: .now)
            onAsrStageMs(asrElapsed)
            guard !Task.isCancelled, isCurrent() else { return .cancelled }
            return .transcribed(transcript, inputMs: inputMs, asrMs: asrElapsed)
        } catch is CancellationError {
            return .cancelled
        } catch {
            if Task.isCancelled || !isCurrent() { return .cancelled }
            return .failed
        }
    }

    private static func elapsedMs(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Int {
        max(0, Int(start.duration(to: end).millisecondsDouble))
    }
}
