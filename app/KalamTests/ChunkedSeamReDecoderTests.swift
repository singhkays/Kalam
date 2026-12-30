import AppKit
import ApplicationServices
import AVFoundation
@preconcurrency import FluidAudio
import KalamTextEngine
import os
import XCTest
@testable import Kalam_test

@MainActor
final class ChunkedSeamReDecoderTests: XCTestCase {
    private enum TestError: Error {
        case injectedFailure
    }

    nonisolated private static func makeQuality(verdict: Bool) -> SpeechQualityGuard.Diagnostics {
        SpeechQualityGuard.Diagnostics(
            verdict: verdict,
            noiseFloorDb: -70,
            speechThresholdDb: -50,
            peakDb: verdict ? -10 : -68,
            requiredWindows: 3,
            maxRunWindows: verdict ? 20 : 0,
            totalWindows: 40
        )
    }

    private func makeOutcome(text: String, snapshotCount: Int, asrInputMs: Int = 500, asrMs: Int = 20) -> SpeculativeASROutcome {
        SpeculativeASROutcome(
            snapshotSampleCount: snapshotCount,
            padMs: 300,
            originalSampleCount: snapshotCount,
            trimmedSampleCount: snapshotCount,
            trimCompletedAt: .now,
            quality: Self.makeQuality(verdict: true),
            asrInputMs: asrInputMs,
            text: text,
            asrDurationMs: asrMs
        )
    }

    /// Encodes each sample's global index into its Float value so tests can
    /// assert the exact `Range<Int>` sliced from `samples`.
    private func makeIndexedSamples(count: Int) -> [Float] {
        (0..<count).map { Float($0) }
    }

    nonisolated private static func observedRange(of slice: [Float]) -> Range<Int> {
        guard let first = slice.first, let last = slice.last else { return 0..<0 }
        return Int(first.rounded())..<(Int(last.rounded()) + 1)
    }

    nonisolated private static func makePrepared(
        samples: consuming [Float],
        verdict: Bool
    ) -> AudioPreparation.Result {
        var input = consume samples
        var output: [Float] = []
        if verdict {
            swap(&output, &input)
        } else {
            input.secureZero()
        }
        return AudioPreparation.Result(
            originalSampleCount: output.count,
            trimmedSampleCount: output.count,
            trimCompletedAt: .now,
            quality: Self.makeQuality(verdict: verdict),
            samples: consume output
        )
    }

    // MARK: 1. Interior `?` seam repaired

    func testInteriorQuestionSeamIsRedecodedOverExactSpanWithNoExtraTailASR() async {
        let samples = makeIndexedSamples(count: 160_000)
        let transcribedRanges = OSAllocatedUnfairLock(initialState: [Range<Int>]())
        let transcribeReuseNil = OSAllocatedUnfairLock(initialState: [Bool]())
        var enteredTranscribing = 0

        let outcome = await ChunkedSeamReDecoder.finalize(
            samples: samples,
            padMs: 300,
            committedSampleOffset: 160_000,
            sealedChunks: [
                SealedChunkResult(sampleRange: 0..<80_000, result: .transcribed(makeOutcome(text: "Do you know if we should?", snapshotCount: 80_000))),
                SealedChunkResult(sampleRange: 80_000..<160_000, result: .transcribed(makeOutcome(text: "Ship it today.", snapshotCount: 160_000)))
            ],
            pendingTailResult: nil,
            windowReuseContext: nil,
            protectedLeadingWords: [],
            discardPendingTail: { XCTFail("Should not discard tail for interior-only seam") },
            isCurrent: { true },
            enterTranscribing: { enteredTranscribing += 1; return true },
            prepare: { s, _ in Self.makePrepared(samples: consume s, verdict: true) },
            transcribe: { s, reuse in
                var copy = consume s
                defer { copy.secureZero() }
                let range = Self.observedRange(of: copy)
                transcribedRanges.withLock { $0.append(range) }
                let isNil = (reuse == nil)
                transcribeReuseNil.withLock { $0.append(isNil) }
                return ASRTranscript(text: "Do you know if we should ship it today.")
            },
            onAudioPrepMs: { _ in },
            onAsrStageMs: { _ in }
        )

        guard case .assembled(let input, _, _, let ranTailASR, let interiorCount, let tailAbsorbed) = outcome else {
            return XCTFail("Expected .assembled, got \(outcome)")
        }
        XCTAssertEqual(transcribedRanges.withLock { $0 }, [0..<160_000])
        XCTAssertEqual(transcribeReuseNil.withLock { $0 }, [true])
        XCTAssertEqual(input.text, "Do you know if we should ship it today.")
        XCTAssertFalse(ranTailASR)
        XCTAssertEqual(interiorCount, 1)
        XCTAssertFalse(tailAbsorbed)
        XCTAssertEqual(enteredTranscribing, 1)
    }

    // MARK: 2. Last chunk `?` + spoken tail (no pendingTail) merged into ONE ASR call

    func testLastChunkQuestionWithSpokenTailMergesIntoSingleASRCall() async {
        let samples = makeIndexedSamples(count: 220_000)
        let preparedRanges = OSAllocatedUnfairLock(initialState: [Range<Int>]())
        let transcribedRanges = OSAllocatedUnfairLock(initialState: [Range<Int>]())
        let reuseWasNil = OSAllocatedUnfairLock(initialState: [Bool]())

        let outcome = await ChunkedSeamReDecoder.finalize(
            samples: samples,
            padMs: 300,
            committedSampleOffset: 160_000,
            sealedChunks: [
                SealedChunkResult(sampleRange: 0..<80_000, result: .transcribed(makeOutcome(text: "Earlier context.", snapshotCount: 80_000))),
                SealedChunkResult(sampleRange: 80_000..<160_000, result: .transcribed(makeOutcome(text: "Should we wait?", snapshotCount: 160_000)))
            ],
            pendingTailResult: nil,
            windowReuseContext: BatchWindowReuseContext(maximumEntries: 4),
            protectedLeadingWords: [],
            discardPendingTail: {},
            isCurrent: { true },
            enterTranscribing: { true },
            prepare: { s, _ in
                var copy = consume s
                let r = Self.observedRange(of: copy)
                preparedRanges.withLock { $0.append(r) }
                return Self.makePrepared(samples: consume copy, verdict: true)
            },
            transcribe: { s, reuse in
                var copy = consume s
                defer { copy.secureZero() }
                let r = Self.observedRange(of: copy)
                transcribedRanges.withLock { $0.append(r) }
                let isNil = (reuse == nil)
                reuseWasNil.withLock { $0.append(isNil) }
                return ASRTranscript(text: "Should we wait until Monday?")
            },
            onAudioPrepMs: { _ in },
            onAsrStageMs: { _ in }
        )

        guard case .assembled(let input, _, _, let ranTailASR, let interiorCount, let tailAbsorbed) = outcome else {
            return XCTFail("Expected .assembled, got \(outcome)")
        }
        // Probe on 160k..<220k, then single merged prepare+transcribe on 80k..<220k.
        XCTAssertEqual(preparedRanges.withLock { $0 }, [160_000..<220_000, 80_000..<220_000])
        XCTAssertEqual(transcribedRanges.withLock { $0 }, [80_000..<220_000])
        XCTAssertEqual(reuseWasNil.withLock { $0 }, [true])
        XCTAssertTrue(ranTailASR)
        XCTAssertEqual(interiorCount, 0)
        XCTAssertTrue(tailAbsorbed)
        XCTAssertEqual(input.text, "Earlier context. Should we wait until Monday?")
    }

    // MARK: 3. Last chunk `?` + silent tail produces zero seam re-decodes

    func testLastChunkQuestionWithSilentTailSkipsSeamRedecode() async {
        let samples = makeIndexedSamples(count: 220_000)

        // (a) Probe verdict is false
        let transcribeCallsA = OSAllocatedUnfairLock(initialState: 0)
        let outcomeA = await ChunkedSeamReDecoder.finalize(
            samples: samples,
            padMs: 300,
            committedSampleOffset: 160_000,
            sealedChunks: [
                SealedChunkResult(sampleRange: 0..<160_000, result: .transcribed(makeOutcome(text: "Is that okay?", snapshotCount: 160_000)))
            ],
            pendingTailResult: nil,
            windowReuseContext: nil,
            protectedLeadingWords: [],
            discardPendingTail: {},
            isCurrent: { true },
            enterTranscribing: { true },
            prepare: { s, _ in Self.makePrepared(samples: consume s, verdict: false) },
            transcribe: { _, _ in
                transcribeCallsA.withLock { $0 += 1 }
                return ASRTranscript(text: "wrong")
            },
            onAudioPrepMs: { _ in },
            onAsrStageMs: { _ in }
        )
        guard case .assembled(let inputA, _, _, let ranTailA, let interiorA, let absorbedA) = outcomeA else {
            return XCTFail("Expected .assembled for silent probe")
        }
        XCTAssertEqual(transcribeCallsA.withLock { $0 }, 0)
        XCTAssertFalse(ranTailA)
        XCTAssertEqual(interiorA, 0)
        XCTAssertFalse(absorbedA)
        XCTAssertEqual(inputA.text, "Is that okay?")

        // (b) pendingTail is already .noSpeech -> skips probe AND skips seam re-decode
        let prepareCallsB = OSAllocatedUnfairLock(initialState: 0)
        let transcribeCallsB = OSAllocatedUnfairLock(initialState: 0)
        let outcomeB = await ChunkedSeamReDecoder.finalize(
            samples: samples,
            padMs: 300,
            committedSampleOffset: 160_000,
            sealedChunks: [
                SealedChunkResult(sampleRange: 0..<160_000, result: .transcribed(makeOutcome(text: "Is that okay?", snapshotCount: 160_000)))
            ],
            pendingTailResult: .noSpeech(originalSampleCount: 60_000, trimmedSampleCount: 0, quality: Self.makeQuality(verdict: false)),
            windowReuseContext: nil,
            protectedLeadingWords: [],
            discardPendingTail: {},
            isCurrent: { true },
            enterTranscribing: { true },
            prepare: { s, _ in
                prepareCallsB.withLock { $0 += 1 }
                return Self.makePrepared(samples: consume s, verdict: false)
            },
            transcribe: { _, _ in
                transcribeCallsB.withLock { $0 += 1 }
                return ASRTranscript(text: "wrong")
            },
            onAudioPrepMs: { _ in },
            onAsrStageMs: { _ in }
        )
        guard case .assembled(let inputB, _, _, let ranTailB, let interiorB, let absorbedB) = outcomeB else {
            return XCTFail("Expected .assembled for noSpeech pending tail")
        }
        XCTAssertEqual(prepareCallsB.withLock { $0 }, 0)
        XCTAssertEqual(transcribeCallsB.withLock { $0 }, 0)
        XCTAssertFalse(ranTailB)
        XCTAssertEqual(interiorB, 0)
        XCTAssertFalse(absorbedB)
        XCTAssertEqual(inputB.text, "Is that okay?")
    }

    // MARK: 4. Last chunk `?` + pre-decoded spoken pendingTail discards pendingTail

    func testLastChunkQuestionDiscardsPredecodedPendingTailAndRedecodesMergedSpan() async {
        let samples = makeIndexedSamples(count: 220_000)
        var discardedCount = 0
        let transcribedRanges = OSAllocatedUnfairLock(initialState: [Range<Int>]())
        let sawNilReuse = OSAllocatedUnfairLock(initialState: true)

        let outcome = await ChunkedSeamReDecoder.finalize(
            samples: samples,
            padMs: 300,
            committedSampleOffset: 160_000,
            sealedChunks: [
                SealedChunkResult(sampleRange: 0..<160_000, result: .transcribed(makeOutcome(text: "Could we ship?", snapshotCount: 160_000)))
            ],
            pendingTailResult: .transcribed(makeOutcome(text: "Stale tail text.", snapshotCount: 220_000)),
            windowReuseContext: BatchWindowReuseContext(maximumEntries: 4),
            protectedLeadingWords: [],
            discardPendingTail: { discardedCount += 1 },
            isCurrent: { true },
            enterTranscribing: { true },
            prepare: { s, _ in Self.makePrepared(samples: consume s, verdict: true) },
            transcribe: { s, reuse in
                var copy = consume s
                defer { copy.secureZero() }
                if reuse != nil { sawNilReuse.withLock { $0 = false } }
                let r = Self.observedRange(of: copy)
                transcribedRanges.withLock { $0.append(r) }
                return ASRTranscript(text: "Could we ship on Friday?")
            },
            onAudioPrepMs: { _ in },
            onAsrStageMs: { _ in }
        )

        guard case .assembled(let input, _, _, let ranTail, _, let absorbed) = outcome else {
            return XCTFail("Expected .assembled")
        }
        XCTAssertGreaterThanOrEqual(discardedCount, 1)
        XCTAssertTrue(sawNilReuse.withLock { $0 })
        XCTAssertEqual(transcribedRanges.withLock { $0 }, [0..<220_000])
        XCTAssertTrue(ranTail)
        XCTAssertTrue(absorbed)
        XCTAssertEqual(input.text, "Could we ship on Friday?")
    }

    // MARK: 5. Interior `?` seam + non-`?` last chunk + spoken pendingTail reuses pendingTail

    func testInteriorQuestionSeamStillReusesUnrelatedSpokenPendingTail() async {
        let samples = makeIndexedSamples(count: 220_000)
        let transcribedRanges = OSAllocatedUnfairLock(initialState: [Range<Int>]())
        var discardedCount = 0

        let outcome = await ChunkedSeamReDecoder.finalize(
            samples: samples,
            padMs: 300,
            committedSampleOffset: 160_000,
            sealedChunks: [
                SealedChunkResult(sampleRange: 0..<80_000, result: .transcribed(makeOutcome(text: "Wait a second?", snapshotCount: 80_000))),
                SealedChunkResult(sampleRange: 80_000..<160_000, result: .transcribed(makeOutcome(text: "Keep the plan.", snapshotCount: 160_000)))
            ],
            pendingTailResult: .transcribed(makeOutcome(text: "Final words.", snapshotCount: 220_000)),
            windowReuseContext: nil,
            protectedLeadingWords: [],
            discardPendingTail: { discardedCount += 1 },
            isCurrent: { true },
            enterTranscribing: { true },
            prepare: { s, _ in Self.makePrepared(samples: consume s, verdict: true) },
            transcribe: { s, _ in
                var copy = consume s
                defer { copy.secureZero() }
                let r = Self.observedRange(of: copy)
                transcribedRanges.withLock { $0.append(r) }
                return ASRTranscript(text: "Wait a second, keep the plan.")
            },
            onAudioPrepMs: { _ in },
            onAsrStageMs: { _ in }
        )

        guard case .assembled(let input, _, _, let ranTail, let interiorCount, let absorbed) = outcome else {
            return XCTFail("Expected .assembled")
        }
        XCTAssertEqual(discardedCount, 0)
        XCTAssertEqual(transcribedRanges.withLock { $0 }, [0..<160_000])
        XCTAssertFalse(ranTail)
        XCTAssertEqual(interiorCount, 1)
        XCTAssertFalse(absorbed)
        XCTAssertEqual(input.text, "Wait a second, keep the plan. Final words.")
    }

    // MARK: 6. Consecutive `?` chunks merge into ONE re-decode

    func testConsecutiveQuestionChunksMergeIntoOneRedecode() async {
        let samples = makeIndexedSamples(count: 240_000)
        let transcribedRanges = OSAllocatedUnfairLock(initialState: [Range<Int>]())

        let outcome = await ChunkedSeamReDecoder.finalize(
            samples: samples,
            padMs: 300,
            committedSampleOffset: 240_000,
            sealedChunks: [
                SealedChunkResult(sampleRange: 0..<80_000, result: .transcribed(makeOutcome(text: "First?", snapshotCount: 80_000))),
                SealedChunkResult(sampleRange: 80_000..<160_000, result: .transcribed(makeOutcome(text: "Second?", snapshotCount: 160_000))),
                SealedChunkResult(sampleRange: 160_000..<240_000, result: .transcribed(makeOutcome(text: "Third.", snapshotCount: 240_000)))
            ],
            pendingTailResult: nil,
            windowReuseContext: nil,
            protectedLeadingWords: [],
            discardPendingTail: {},
            isCurrent: { true },
            enterTranscribing: { true },
            prepare: { s, _ in Self.makePrepared(samples: consume s, verdict: true) },
            transcribe: { s, _ in
                var copy = consume s
                defer { copy.secureZero() }
                let r = Self.observedRange(of: copy)
                transcribedRanges.withLock { $0.append(r) }
                return ASRTranscript(text: "First, second, third.")
            },
            onAudioPrepMs: { _ in },
            onAsrStageMs: { _ in }
        )

        guard case .assembled(let input, _, _, _, let interiorCount, _) = outcome else {
            return XCTFail("Expected .assembled")
        }
        XCTAssertEqual(transcribedRanges.withLock { $0 }, [0..<240_000])
        XCTAssertEqual(interiorCount, 1)
        XCTAssertEqual(input.text, "First, second, third.")
    }

    // MARK: 7. `.noSpeech` chunk between `?` chunk and next spoken chunk breaks contiguity

    func testNoSpeechChunkPreventsMergingAcrossDeadAir() async {
        let samples = makeIndexedSamples(count: 240_000)
        let transcribeCalls = OSAllocatedUnfairLock(initialState: 0)

        let outcome = await ChunkedSeamReDecoder.finalize(
            samples: samples,
            padMs: 300,
            committedSampleOffset: 240_000,
            sealedChunks: [
                SealedChunkResult(sampleRange: 0..<80_000, result: .transcribed(makeOutcome(text: "Are you there?", snapshotCount: 80_000))),
                SealedChunkResult(sampleRange: 80_000..<160_000, result: .noSpeech(originalSampleCount: 80_000, trimmedSampleCount: 0, quality: Self.makeQuality(verdict: false))),
                SealedChunkResult(sampleRange: 160_000..<240_000, result: .transcribed(makeOutcome(text: "Okay moving on.", snapshotCount: 240_000)))
            ],
            pendingTailResult: nil,
            windowReuseContext: nil,
            protectedLeadingWords: [],
            discardPendingTail: {},
            isCurrent: { true },
            enterTranscribing: { true },
            prepare: { s, _ in Self.makePrepared(samples: consume s, verdict: true) },
            transcribe: { _, _ in
                transcribeCalls.withLock { $0 += 1 }
                return ASRTranscript(text: "should not run")
            },
            onAudioPrepMs: { _ in },
            onAsrStageMs: { _ in }
        )

        guard case .assembled(let input, _, _, _, let interiorCount, let absorbed) = outcome else {
            return XCTFail("Expected .assembled")
        }
        XCTAssertEqual(transcribeCalls.withLock { $0 }, 0)
        XCTAssertEqual(interiorCount, 0)
        XCTAssertFalse(absorbed)
        XCTAssertEqual(input.text, "Are you there? Okay moving on.")
    }

    // MARK: 8. Empty / `.noSpeech` / throwing seam re-decode falls back to full clip

    func testSeamRedecodeSpeechLossOrErrorTriggersFullClipFallback() async {
        let samples = makeIndexedSamples(count: 160_000)
        let chunks = [
            SealedChunkResult(sampleRange: 0..<80_000, result: .transcribed(makeOutcome(text: "Why?", snapshotCount: 80_000))),
            SealedChunkResult(sampleRange: 80_000..<160_000, result: .transcribed(makeOutcome(text: "Because.", snapshotCount: 160_000)))
        ]

        // (a) Empty trimmed text
        let emptyOutcome = await ChunkedSeamReDecoder.finalize(
            samples: samples, padMs: 300, committedSampleOffset: 160_000,
            sealedChunks: chunks, pendingTailResult: nil, windowReuseContext: nil,
            protectedLeadingWords: [], discardPendingTail: {}, isCurrent: { true }, enterTranscribing: { true },
            prepare: { s, _ in Self.makePrepared(samples: consume s, verdict: true) },
            transcribe: { _, _ in ASRTranscript(text: "   ") },
            onAudioPrepMs: { _ in }, onAsrStageMs: { _ in }
        )
        guard case .fallbackToFullClip = emptyOutcome else {
            return XCTFail("Expected .fallbackToFullClip for empty seam transcript")
        }

        // (b) Prepare returns noSpeech verdict
        let noSpeechOutcome = await ChunkedSeamReDecoder.finalize(
            samples: samples, padMs: 300, committedSampleOffset: 160_000,
            sealedChunks: chunks, pendingTailResult: nil, windowReuseContext: nil,
            protectedLeadingWords: [], discardPendingTail: {}, isCurrent: { true }, enterTranscribing: { true },
            prepare: { s, _ in Self.makePrepared(samples: consume s, verdict: false) },
            transcribe: { _, _ in ASRTranscript(text: "should-not-run") },
            onAudioPrepMs: { _ in }, onAsrStageMs: { _ in }
        )
        guard case .fallbackToFullClip = noSpeechOutcome else {
            return XCTFail("Expected .fallbackToFullClip for noSpeech seam prepare")
        }

        // (c) Transcribe throws non-cancellation error
        let throwOutcome = await ChunkedSeamReDecoder.finalize(
            samples: samples, padMs: 300, committedSampleOffset: 160_000,
            sealedChunks: chunks, pendingTailResult: nil, windowReuseContext: nil,
            protectedLeadingWords: [], discardPendingTail: {}, isCurrent: { true }, enterTranscribing: { true },
            prepare: { s, _ in Self.makePrepared(samples: consume s, verdict: true) },
            transcribe: { _, _ in throw TestError.injectedFailure },
            onAudioPrepMs: { _ in }, onAsrStageMs: { _ in }
        )
        guard case .fallbackToFullClip = throwOutcome else {
            return XCTFail("Expected .fallbackToFullClip for throwing seam transcribe")
        }
    }

    // MARK: 9. Cancellation during probe, interior seam, and merged tail

    func testCancellationDuringProbeInteriorAndMergedTailReturnsCancelled() async {
        let samples = makeIndexedSamples(count: 220_000)

        // (a) Cancelled during tail probe
        let currentA = OSAllocatedUnfairLock(initialState: true)
        let cancelledProbe = await ChunkedSeamReDecoder.finalize(
            samples: samples, padMs: 300, committedSampleOffset: 160_000,
            sealedChunks: [
                SealedChunkResult(sampleRange: 0..<160_000, result: .transcribed(makeOutcome(text: "Check?", snapshotCount: 160_000)))
            ],
            pendingTailResult: nil, windowReuseContext: nil, protectedLeadingWords: [],
            discardPendingTail: {}, isCurrent: { currentA.withLock { $0 } }, enterTranscribing: { true },
            prepare: { s, _ in
                currentA.withLock { $0 = false }
                return Self.makePrepared(samples: consume s, verdict: true)
            },
            transcribe: { _, _ in ASRTranscript(text: "should-not-run") },
            onAudioPrepMs: { _ in }, onAsrStageMs: { _ in }
        )
        guard case .cancelled = cancelledProbe else { return XCTFail("Expected .cancelled during probe") }

        // (b) Cancelled during interior seam transcribe
        let currentB = OSAllocatedUnfairLock(initialState: true)
        let cancelledInterior = await ChunkedSeamReDecoder.finalize(
            samples: samples, padMs: 300, committedSampleOffset: 160_000,
            sealedChunks: [
                SealedChunkResult(sampleRange: 0..<80_000, result: .transcribed(makeOutcome(text: "Check?", snapshotCount: 80_000))),
                SealedChunkResult(sampleRange: 80_000..<160_000, result: .transcribed(makeOutcome(text: "This.", snapshotCount: 160_000)))
            ],
            pendingTailResult: nil, windowReuseContext: nil, protectedLeadingWords: [],
            discardPendingTail: {}, isCurrent: { currentB.withLock { $0 } }, enterTranscribing: { true },
            prepare: { s, _ in Self.makePrepared(samples: consume s, verdict: true) },
            transcribe: { _, _ in
                currentB.withLock { $0 = false }
                throw CancellationError()
            },
            onAudioPrepMs: { _ in }, onAsrStageMs: { _ in }
        )
        guard case .cancelled = cancelledInterior else { return XCTFail("Expected .cancelled during interior seam") }

        // (c) Cancelled during merged tail transcribe
        let currentC = OSAllocatedUnfairLock(initialState: true)
        let cancelledTail = await ChunkedSeamReDecoder.finalize(
            samples: samples, padMs: 300, committedSampleOffset: 160_000,
            sealedChunks: [
                SealedChunkResult(sampleRange: 0..<160_000, result: .transcribed(makeOutcome(text: "Check?", snapshotCount: 160_000)))
            ],
            pendingTailResult: .transcribed(makeOutcome(text: "Tail.", snapshotCount: 220_000)),
            windowReuseContext: nil, protectedLeadingWords: [],
            discardPendingTail: {}, isCurrent: { currentC.withLock { $0 } }, enterTranscribing: { true },
            prepare: { s, _ in Self.makePrepared(samples: consume s, verdict: true) },
            transcribe: { _, _ in
                currentC.withLock { $0 = false }
                return ASRTranscript(text: "ignored")
            },
            onAudioPrepMs: { _ in }, onAsrStageMs: { _ in }
        )
        guard case .cancelled = cancelledTail else { return XCTFail("Expected .cancelled during merged tail") }
    }

    // MARK: 10. Mid-sentence chunk-start casing + protectedLeadingWords

    func testMidSentenceChunkStartCasingRespectsProtectedLeadingWords() async {
        let samples = makeIndexedSamples(count: 160_000)

        let outcome = await ChunkedSeamReDecoder.finalize(
            samples: samples, padMs: 300, committedSampleOffset: 160_000,
            sealedChunks: [
                SealedChunkResult(sampleRange: 0..<80_000, result: .transcribed(makeOutcome(text: "along the lines that they", snapshotCount: 80_000))),
                SealedChunkResult(sampleRange: 80_000..<160_000, result: .transcribed(makeOutcome(text: "No longer use", snapshotCount: 160_000))),
                SealedChunkResult(sampleRange: 160_000..<160_000, result: .noSpeech(originalSampleCount: 0, trimmedSampleCount: 0, quality: nil))
            ],
            pendingTailResult: .transcribed(makeOutcome(text: "Mint API keys.", snapshotCount: 160_000)),
            windowReuseContext: nil,
            protectedLeadingWords: ["mint"],
            discardPendingTail: {},
            isCurrent: { true },
            enterTranscribing: { true },
            prepare: { s, _ in Self.makePrepared(samples: consume s, verdict: true) },
            transcribe: { _, _ in ASRTranscript(text: "should-not-run") },
            onAudioPrepMs: { _ in },
            onAsrStageMs: { _ in }
        )

        guard case .assembled(let input, _, _, _, let interiorCount, let absorbed) = outcome else {
            return XCTFail("Expected .assembled")
        }
        XCTAssertEqual(interiorCount, 0)
        XCTAssertFalse(absorbed)
        XCTAssertEqual(input.text, "along the lines that they no longer use Mint API keys.")
    }

    // MARK: 11. 90 s synthetic pause-heavy multi-chunk fixture

    func testNinetySecondPauseHeavyFixtureRepairsBothQuestionSeamsAndChunkStartCasing() async {
        let chunkLen = 160_000 // 10 s at 16 kHz -> any 2-chunk seam is 320k <= 480k
        let committedEnd = chunkLen * 8
        let totalSamples = chunkLen * 9 // 90 s
        let samples = makeIndexedSamples(count: totalSamples)

        let sealed: [SealedChunkResult] = [
            SealedChunkResult(sampleRange: (0 * chunkLen)..<(1 * chunkLen), result: .transcribed(makeOutcome(text: "We talked about the roadmap and", snapshotCount: 1 * chunkLen))),
            SealedChunkResult(sampleRange: (1 * chunkLen)..<(2 * chunkLen), result: .transcribed(makeOutcome(text: "Maybe we should also update", snapshotCount: 2 * chunkLen))),
            SealedChunkResult(sampleRange: (2 * chunkLen)..<(3 * chunkLen), result: .transcribed(makeOutcome(text: "API docs for", snapshotCount: 3 * chunkLen))),
            SealedChunkResult(sampleRange: (3 * chunkLen)..<(4 * chunkLen), result: .transcribed(makeOutcome(text: "Alice before we know whether we should?", snapshotCount: 4 * chunkLen))),
            SealedChunkResult(sampleRange: (4 * chunkLen)..<(5 * chunkLen), result: .transcribed(makeOutcome(text: "Ship the release today.", snapshotCount: 5 * chunkLen))),
            SealedChunkResult(sampleRange: (5 * chunkLen)..<(6 * chunkLen), result: .transcribed(makeOutcome(text: "Then I want to check", snapshotCount: 6 * chunkLen))),
            SealedChunkResult(sampleRange: (6 * chunkLen)..<(7 * chunkLen), result: .transcribed(makeOutcome(text: "Kalam latency on USB.", snapshotCount: 7 * chunkLen))),
            SealedChunkResult(sampleRange: (7 * chunkLen)..<(8 * chunkLen), result: .transcribed(makeOutcome(text: "Can you verify if Mint?", snapshotCount: 8 * chunkLen)))
        ]

        let transcribedRanges = OSAllocatedUnfairLock(initialState: [Range<Int>]())
        let sawNilReuse = OSAllocatedUnfairLock(initialState: true)
        var discarded = false

        let outcome = await ChunkedSeamReDecoder.finalize(
            samples: samples,
            padMs: 300,
            committedSampleOffset: committedEnd,
            sealedChunks: sealed,
            pendingTailResult: .transcribed(makeOutcome(text: "Works with the new build.", snapshotCount: totalSamples)),
            windowReuseContext: nil,
            protectedLeadingWords: ["mint"],
            discardPendingTail: { discarded = true },
            isCurrent: { true },
            enterTranscribing: { true },
            prepare: { s, _ in Self.makePrepared(samples: consume s, verdict: true) },
            transcribe: { s, reuse in
                var copy = consume s
                defer { copy.secureZero() }
                if reuse != nil { sawNilReuse.withLock { $0 = false } }
                let range = Self.observedRange(of: copy)
                transcribedRanges.withLock { $0.append(range) }
                if range == (3 * chunkLen)..<(5 * chunkLen) {
                    return ASRTranscript(text: "Alice before we know whether we should ship the release today.")
                }
                return ASRTranscript(text: "Can you verify if Mint works with the new build.")
            },
            onAudioPrepMs: { _ in },
            onAsrStageMs: { _ in }
        )

        guard case .assembled(let input, _, _, let ranTail, let interiorCount, let tailAbsorbed) = outcome else {
            return XCTFail("Expected .assembled")
        }
        XCTAssertTrue(discarded)
        XCTAssertTrue(sawNilReuse.withLock { $0 })
        XCTAssertTrue(ranTail)
        XCTAssertEqual(interiorCount, 1)
        XCTAssertTrue(tailAbsorbed)
        XCTAssertEqual(transcribedRanges.withLock { $0 }, [
            (3 * chunkLen)..<(5 * chunkLen),
            (7 * chunkLen)..<totalSamples
        ])
        XCTAssertEqual(
            input.text,
            "We talked about the roadmap and maybe we should also update API docs for Alice before we know whether we should ship the release today. Then I want to check Kalam latency on USB. Can you verify if Mint works with the new build."
        )
    }

    // MARK: 12. Short (<4 s) unchunked dictation non-regression via DictationRuntime

    func testShortUnchunkedDictationBypassesChunkedSeamPath() async throws {
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 6012
        var currentDocument = ""

        var strategies = PasteService.PasteStrategies()
        strategies.pasteboard = NSPasteboard(name: NSPasteboard.Name("SeamShort.\(UUID().uuidString)"))
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.activeModifierFlags = { [] }
        strategies.frontmostPID = { pid }
        strategies.frontmostBundleID = { "com.example.ShortEditor" }
        strategies.bundleIDForPID = { _ in "com.example.ShortEditor" }
        strategies.axGetPid = { _ in pid }
        strategies.getElementRole = { _ in kAXTextAreaRole as String }
        strategies.getElementSubrole = { _ in nil }
        strategies.getElementValue = { _ in currentDocument }
        strategies.getSelection = { _ in NSRange(location: currentDocument.utf16.count, length: 0) }
        strategies.axSetSelectedText = { _, inserted in
            currentDocument += inserted
            return .success
        }
        strategies.resolveFocusedElement = { _ in
            .success(AccessibilityFocusedElementResolution(element: element, appName: "ShortEditor", strategy: "test"))
        }
        strategies.resolveFocusedElementWithoutDescendantSearch = strategies.resolveFocusedElement
        strategies.sleepMilliseconds = { ms in try await Task.sleep(for: .milliseconds(ms)) }

        let suite = "ChunkedSeamReDecoderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "internal.latency.enableStageTiming")
        defaults.set(true, forKey: "internal.latency.speculativeAsrEnabled")
        defaults.set(true, forKey: "internal.latency.snrAwareEnabled")
        defaults.set(false, forKey: GeneralSettingsKeys.muteWhileRecording)
        defaults.set(true, forKey: "textCleanup.enabled")
        defaults.set(false, forKey: "internal.itn.enabled")

        let asrCalls = OSAllocatedUnfairLock(initialState: 0)
        let asr = ASRService(testingSelection: selection) { _, _ in
            asrCalls.withLock { $0 += 1 }
            return ASRTranscript(text: "Are you sure?")
        }
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: defaults
        )
        runtime.frontmostPIDOverrideForTesting = { pid }

        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let totalFrames = 16_000
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames))!
        buffer.frameLength = AVAudioFrameCount(totalFrames)
        let ch = buffer.floatChannelData![0]
        for i in 0..<totalFrames {
            let amp: Float = (i < 2_400 || i >= totalFrames - 2_400) ? 0.001 : 0.35
            ch[i] = amp * sin((Float(i) / 16_000) * 2 * Float.pi * 220)
        }

        let destination = PasteService.Destination(pid: pid, name: "ShortEditor", isAlive: { true })
        let (_, work) = runtime.releaseRecordingForTesting(
            buffer: buffer,
            destination: destination,
            targetElement: element,
            transportTag: "builtin"
        )
        let task = try XCTUnwrap(work)
        await task.value

        XCTAssertEqual(asrCalls.withLock { $0 }, 1)
        XCTAssertEqual(currentDocument, "Are you sure?")
        XCTAssertNotEqual(runtime.lastInteractionStageMetrics?.speculative, .chunked)
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.outcome, .pasted)
    }

    // MARK: 13. Pre-decoded background interior `?` seam reused with zero key-up ASR

    func testPredecodedInteriorQuestionSeamReusesBackgroundDecodeWithZeroKeyUpASR() async {
        let samples = makeIndexedSamples(count: 160_000)
        let prepareCalls = OSAllocatedUnfairLock(initialState: 0)
        let transcribeCalls = OSAllocatedUnfairLock(initialState: 0)
        var queriedRanges: [Range<Int>] = []
        var enteredTranscribing = 0

        let outcome = await ChunkedSeamReDecoder.finalize(
            samples: samples,
            padMs: 300,
            committedSampleOffset: 160_000,
            sealedChunks: [
                SealedChunkResult(sampleRange: 0..<80_000, result: .transcribed(makeOutcome(text: "Do you know if we should?", snapshotCount: 80_000))),
                SealedChunkResult(sampleRange: 80_000..<160_000, result: .transcribed(makeOutcome(text: "Ship it today.", snapshotCount: 160_000)))
            ],
            pendingTailResult: nil,
            windowReuseContext: nil,
            protectedLeadingWords: [],
            predecodedInteriorSeam: { range in
                queriedRanges.append(range)
                guard range == 0..<160_000 else { return nil }
                return .transcribed(self.makeOutcome(text: "Do you know if we should ship it today.", snapshotCount: 160_000, asrInputMs: 1000, asrMs: 120))
            },
            discardPendingTail: { XCTFail("Should not discard tail for interior-only seam") },
            isCurrent: { true },
            enterTranscribing: { enteredTranscribing += 1; return true },
            prepare: { s, _ in
                prepareCalls.withLock { $0 += 1 }
                return Self.makePrepared(samples: consume s, verdict: true)
            },
            transcribe: { _, _ in
                transcribeCalls.withLock { $0 += 1 }
                return ASRTranscript(text: "should-not-run")
            },
            onAudioPrepMs: { _ in },
            onAsrStageMs: { _ in }
        )

        guard case .assembled(let input, _, _, let ranTailASR, let interiorCount, let tailAbsorbed) = outcome else {
            return XCTFail("Expected .assembled, got \(outcome)")
        }
        XCTAssertEqual(queriedRanges, [0..<160_000])
        XCTAssertEqual(prepareCalls.withLock { $0 }, 0)
        XCTAssertEqual(transcribeCalls.withLock { $0 }, 0)
        XCTAssertEqual(enteredTranscribing, 0)
        XCTAssertFalse(ranTailASR)
        XCTAssertEqual(interiorCount, 1)
        XCTAssertFalse(tailAbsorbed)
        XCTAssertEqual(input.text, "Do you know if we should ship it today.")
    }

    // MARK: 14. Pre-decoded `?`-extended tail seam skips probe and key-up ASR

    func testPredecodedExtendedTailSeamReusesBackgroundDecodeWithZeroKeyUpASR() async {
        let samples = makeIndexedSamples(count: 220_000)
        let prepareCalls = OSAllocatedUnfairLock(initialState: 0)
        let transcribeCalls = OSAllocatedUnfairLock(initialState: 0)
        var queriedRanges: [Range<Int>] = []
        var discardedCount = 0

        let outcome = await ChunkedSeamReDecoder.finalize(
            samples: samples,
            padMs: 300,
            committedSampleOffset: 160_000,
            sealedChunks: [
                SealedChunkResult(sampleRange: 0..<80_000, result: .transcribed(makeOutcome(text: "Earlier context.", snapshotCount: 80_000))),
                SealedChunkResult(sampleRange: 80_000..<160_000, result: .transcribed(makeOutcome(text: "Should we wait?", snapshotCount: 160_000)))
            ],
            pendingTailResult: nil,
            windowReuseContext: BatchWindowReuseContext(maximumEntries: 4),
            protectedLeadingWords: [],
            predecodedTailSeam: { range in
                queriedRanges.append(range)
                guard range == 80_000..<220_000 else { return nil }
                return .transcribed(self.makeOutcome(text: "Should we wait until Monday?", snapshotCount: 220_000, asrInputMs: 8750, asrMs: 90))
            },
            discardPendingTail: { discardedCount += 1 },
            isCurrent: { true },
            enterTranscribing: { true },
            prepare: { s, _ in
                prepareCalls.withLock { $0 += 1 }
                return Self.makePrepared(samples: consume s, verdict: true)
            },
            transcribe: { _, _ in
                transcribeCalls.withLock { $0 += 1 }
                return ASRTranscript(text: "should-not-run")
            },
            onAudioPrepMs: { _ in },
            onAsrStageMs: { _ in }
        )

        guard case .assembled(let input, _, _, let ranTailASR, let interiorCount, let tailAbsorbed) = outcome else {
            return XCTFail("Expected .assembled, got \(outcome)")
        }
        XCTAssertEqual(queriedRanges, [80_000..<220_000])
        XCTAssertEqual(prepareCalls.withLock { $0 }, 0)
        XCTAssertEqual(transcribeCalls.withLock { $0 }, 0)
        XCTAssertGreaterThanOrEqual(discardedCount, 1)
        XCTAssertFalse(ranTailASR)
        XCTAssertEqual(interiorCount, 0)
        XCTAssertTrue(tailAbsorbed)
        XCTAssertEqual(input.text, "Earlier context. Should we wait until Monday?")
    }
}
