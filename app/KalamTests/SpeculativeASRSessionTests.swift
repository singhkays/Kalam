import XCTest
import AVFoundation
import KalamTextEngine
@testable import Kalam_test

@MainActor
final class SpeculativeASRSessionTests: XCTestCase {
    func testDelayedPollSealsSoftVoicedGapUsingActualRingAndCapturePCM() async throws {
        // 12 seconds permits sealing at 160 ms. A stale poll can straddle
        // a quiet vowel and the 100 ms of trailing audio reserved for the tail.
        let initial = 192_000
        var cases: [(Int, Int, Float, Float)] = [
            (240, 240, 0, 0), (240, 160, 0.012, 0), (300, 160, 0.012, 0),
            (240, 100, 0.012, 0), (240, 160, 0.009, 0.006)
        ]
        var speech: [Float] = []
        defer { speech.secureZero() }
        if let path = ProcessInfo.processInfo.environment["KALAM_SOFT_SUFFIX_WAV"] {
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
            let count = 140 * 16
            XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)))
            try file.read(into: buffer)
            guard buffer.frameLength == count, let data = buffer.floatChannelData?[0] else { return XCTFail() }
            defer { data.update(repeating: 0, count: count) }
            speech = Array(UnsafeBufferPointer(start: data, count: count))
            cases.append((240, 100, 0.025, 0.006))
        }
        for (delay, quiet, level, floor) in cases {
            let spoken = quiet == 100 && floor > 0
            let end = initial + delay * 16
            let split = end - ChunkedASRPolicy.splitLeadBackSamples
            let capture = Capture(generation: 1, callbacks: [(initial, 100)])
            capture.makeSnapshot = { range in
                range.map { i -> Float in
                    if i < initial - 1_600 { return 0.25 }
                    // The last delayed poll also covers a rise in background
                    // level. All complete ring windows then see the new floor.
                    let background: Float = i >= initial ? (i.isMultiple(of: 2) ? floor : -floor) : 0
                    if (initial..<(end - quiet * 16)).contains(i) {
                        if spoken { return background + level * speech[i - initial] }
                        return background + level * sin(Float(i - initial) * 2 * .pi * 200 / 16_000)
                    }
                    return background
                }
            }
            capture.ringFromSnapshot = true
            // A decoder marker lets the real finalizer expose an omission
            // without depending on a speech model's word choice.
            let session = SpeculativeASRSession(generation: 1, capture: capture, isReady: { true }) { samples, total, pad, _ in
                var pcm = consume samples
                defer { pcm.secureZero() }
                guard pcm.count >= initial else {
                    return .noSpeech(originalSampleCount: pcm.count, trimmedSampleCount: 0, quality: nil)
                }
                let heard = pcm.dropFirst(initial).contains { abs($0) > floor + 0.001 }
                return .transcribed(SpeculativeASROutcome(
                    snapshotSampleCount: total, padMs: pad, originalSampleCount: pcm.count,
                    trimmedSampleCount: pcm.count, trimCompletedAt: .now,
                    quality: .init(verdict: true, noiseFloorDb: -60, speechThresholdDb: -50,
                                   peakDb: -12, requiredWindows: 3, maxRunWindows: 20, totalWindows: 40),
                    asrInputMs: pcm.count / 16, text: heard ? "Keep ending." : "Keep.", asrDurationMs: 0
                ))
            }
            defer { session.cancel() }
            let first = expectation(description: "first speculative snapshot")
            capture.onIdle = { first.fulfill() }
            watchRecording(session)
            await fulfillment(of: [first], timeout: 2)
            XCTAssertTrue(session.hasPendingTailForTesting)
            let sealed = expectation(description: "processed delayed callback")
            capture.onIdle = { sealed.fulfill() }
            capture.push(end, quietMs: quiet)
            await fulfillment(of: [sealed], timeout: 2)
            session.handoff(expectedGeneration: 1)
            let stopped = try XCTUnwrap(capture.makeSnapshot?(0..<end))
            let audio = await session.finishCapture(after: Task { CapturedPCM(stopped) })
            var final = audio.take()
            defer { final.secureZero() }
            if level > 0, case .reusable = SpeculativeASRPolicy.evaluateReuse(
                snapshotSampleCount: initial, finalSamples: final
            ) { XCTFail("Final validation must hear the added suffix") }
            let chunks = await session.sealedChunkResults()
            if quiet < ChunkedASRPolicy.longSealPauseMs && !spoken {
                XCTAssertTrue(chunks?.isEmpty ?? true)
                let tail = await session.tailResult(finalSamples: final, padMs: 300, floorMarginDb: 5)
                if case .transcribed(let outcome) = tail { XCTAssertEqual(outcome.text, "Keep ending.") }
                continue
            }
            let firstChunk = try XCTUnwrap(chunks?.first, "delay=\(delay) quiet=\(quiet)")
            XCTAssertEqual(firstChunk.sampleRange, 0..<split)
            guard case .transcribed(let decoded) = firstChunk.result else { return XCTFail("Missing decode") }
            XCTAssertEqual(decoded.originalSampleCount, level == 0 ? initial : split)
            let preparation = AudioPreparation()
            let result = await ChunkedSeamReDecoder.finalize(
                samples: final, padMs: 300, committedSampleOffset: session.committedSampleOffset,
                sealedChunks: chunks ?? [], pendingTailResult: nil, windowReuseContext: nil,
                protectedLeadingWords: [], discardPendingTail: { session.discardPendingTail() },
                isCurrent: { true }, enterTranscribing: { true },
                prepare: { samples, pad in await preparation.prepare(samples: consume samples, padMs: pad) },
                transcribe: { samples, _ in
                    var pcm = consume samples
                    defer { pcm.secureZero() }
                    XCTFail("Only quiet remains after the split")
                    return ASRTranscript(text: "")
                }, onAudioPrepMs: { _ in }, onAsrStageMs: { _ in }
            )
            guard case .assembled(let input, _, _, _, _, _) = result else { return XCTFail("Missing assembly") }
            XCTAssertEqual(input.text, level == 0 ? "Keep." : "Keep ending.")
        }
    }

    func testChunkSealRejectsOverlapMissedRingAndSpeechInGap() async throws {
        for end in [193_280, 202_000, 194_560] {
            let done = expectation(description: "seal")
            let capture = Capture(generation: 1, callbacks: [(192_000, 100), (end, end == 202_000 ? 250 : 180)])
            capture.onIdle = { done.fulfill() }
            capture.makeSnapshot = { range in
                range.map { (192_100..<192_850).contains($0) ? 0.4 : 0 }
            }
            let session = makeSession(capture)
            defer { session.cancel() }
            watchRecording(session)
            await fulfillment(of: [done], timeout: 2)
            session.handoff(expectedGeneration: 1)
            var pcm = await session.finishCapture(after: Task { CapturedPCM(Array(repeating: 0, count: end)) }).take()
            pcm.secureZero()
            let chunks = await session.sealedChunkResults()
            let first = try XCTUnwrap(chunks?.first)
            XCTAssertEqual(first.sampleRange, 0..<(end - 1_600))
            assertNoSpeech(first.result, sampleCount: first.sampleRange.count)
        }
    }

    func testResumedSpeechFollowedByQuietInOneCallbackReplacesTail() async {
        let capture = Capture(generation: 1, callbacks: [(12_000, 100)])
        let oldDecode = Gate()
        let started = expectation(description: "original tail enters the decoder")
        let analyzed = expectation(description: "watcher analyzes the callback with resumed speech")
        let session = SpeculativeASRSession(generation: 1, capture: capture, isReady: { true }) {
            samples, count, _, _ in
            var samples = consume samples
            defer { samples.secureZero() }
            if count == 12_000 {
                started.fulfill()
                await oldDecode.wait()
                XCTAssertTrue(Task.isCancelled)
                return .failedOrCancelled
            }
            return .noSpeech(originalSampleCount: samples.count, trimmedSampleCount: 0, quality: nil)
        }
        defer {
            session.cancel()
            oldDecode.open()
        }

        watchRecording(session)
        await fulfillment(of: [started], timeout: 2)
        // The next 120 ms includes 40 ms above the final suffix peak limit
        // followed by 80 ms of quiet. The latest window alone is quiet.
        capture.onIdle = { analyzed.fulfill() }
        capture.push(13_920, quietMs: 80)
        await fulfillment(of: [analyzed], timeout: 2)
        XCTAssertEqual(capture.requestedRanges, [0..<12_000, 0..<13_920])
        session.handoff(expectedGeneration: 1)
        oldDecode.open()
        var final = await session.finishCapture(after: Task { CapturedPCM(Array(repeating: 0, count: 13_920)) }).take()
        defer { final.secureZero() }
        let reusable = await session.tailResult(finalSamples: final, padMs: 300, floorMarginDb: 3)
        assertNoSpeech(reusable, sampleCount: 13_920)
    }

    func testKeyUpKeepsPromotedChunkAndPendingTail() async {
        let exhausted = expectation(description: "recording watcher consumes all callbacks")
        let capture = Capture(generation: 1, callbacks: [
            (192_000, 100), (194_560, 180), (202_000, 100)
        ])
        capture.onIdle = { exhausted.fulfill() }
        let session = makeSession(capture)
        defer { session.cancel() }

        watchRecording(session)
        await fulfillment(of: [exhausted], timeout: 2)
        session.handoff(expectedGeneration: 1)
        watchPostRoll(session)
        var samples = await session.finishCapture(after: Task { CapturedPCM(Array(repeating: 0, count: 202_000)) }).take()
        defer { samples.secureZero() }

        XCTAssertEqual(session.committedSampleOffset, 192_960)
        XCTAssertEqual(capture.requestedRanges, [0..<192_000, 192_000..<192_960, 192_960..<202_000])
        let sealed = await session.sealedResults()
        XCTAssertEqual(sealed?.count, 1)
        assertNoSpeech(sealed?.first, sampleCount: 192_000)
        let tail = await session.tailResult(finalSamples: samples, padMs: 300, floorMarginDb: 3)
        assertNoSpeech(tail, sampleCount: 9_040)
    }

    func testFinishingOldPostRollFencesSuspendedReadinessWithoutAffectingNewSession() async {
        let readiness = Gate()
        let entered = expectation(description: "old watcher awaits ASR readiness")
        let cancelled = expectation(description: "drain cancels old watcher")
        let oldCapture = Capture(generation: 1, initial: (12_000, 100))
        let oldSession = makeSession(oldCapture, isReady: {
            await withTaskCancellationHandler {
                entered.fulfill()
                await readiness.wait()
                return true
            } onCancel: {
                cancelled.fulfill()
            }
        })
        defer { oldSession.cancel() }
        oldSession.handoff(expectedGeneration: 1)
        watchPostRoll(oldSession)
        await fulfillment(of: [entered], timeout: 2)

        let oldDrain = Task { await oldSession.finishCapture(after: Task { CapturedPCM([]) }) }
        await fulfillment(of: [cancelled], timeout: 2)

        let newDecode = expectation(description: "new generation starts its own decode")
        let newCapture = Capture(generation: 2, initial: (16_000, 100))
        let newSession = makeSession(newCapture, onDecode: { newDecode.fulfill() })
        defer { newSession.cancel() }
        newSession.handoff(expectedGeneration: 2)
        watchPostRoll(newSession)
        await fulfillment(of: [newDecode], timeout: 2)

        readiness.open()
        _ = await oldDrain.value
        oldSession.cancel()
        XCTAssertTrue(oldCapture.requestedRanges.isEmpty)

        var samples = await newSession.finishCapture(after: Task { CapturedPCM(Array(repeating: 0, count: 16_000)) }).take()
        defer { samples.secureZero() }
        let newTail = await newSession.tailResult(finalSamples: samples, padMs: 300, floorMarginDb: 3)
        assertNoSpeech(newTail, sampleCount: 16_000)
    }

    func testCancellingFinalizationCancelsDecodeBeforeIndependentDrainCompletes() async {
        let decode = Gate()
        let drain = Gate()
        let decoding = expectation(description: "pending decode starts")
        let decodeCancelled = expectation(description: "pending decode receives cancellation")
        let draining = expectation(description: "finalization is waiting on the recorder")
        let capture = Capture(generation: 1, initial: (12_000, 100))
        let session = SpeculativeASRSession(generation: 1, capture: capture, isReady: { true }) {
            samples, _, _, _ in
            var samples = consume samples
            defer { samples.secureZero() }
            return await withTaskCancellationHandler {
                decoding.fulfill()
                await decode.wait()
                return .failedOrCancelled
            } onCancel: {
                decodeCancelled.fulfill()
            }
        }
        defer { session.cancel() }

        session.handoff(expectedGeneration: 1)
        watchPostRoll(session)
        await fulfillment(of: [decoding], timeout: 2)
        let stopTask = Task {
            draining.fulfill()
            await drain.wait()
            XCTAssertFalse(Task.isCancelled)
            return CapturedPCM([0.25])
        }
        let finalizing = Task { await session.finishCapture(after: stopTask) }
        await fulfillment(of: [draining], timeout: 2)
        finalizing.cancel()
        await fulfillment(of: [decodeCancelled], timeout: 2)
        decode.open()
        drain.open()
        var samples = await finalizing.value.take()
        defer { samples.secureZero() }
        XCTAssertEqual(samples, [0.25])
        let tail = await session.tailResult(finalSamples: samples, padMs: 300, floorMarginDb: 3)
        XCTAssertNil(tail)
    }

    func testWrongGenerationDiscardsRecordingWorkAtKeyUp() async {
        let exhausted = expectation(description: "watcher snapshots generation one")
        let capture = Capture(generation: 1, callbacks: [(12_000, 100)])
        capture.onIdle = { exhausted.fulfill() }
        let session = makeSession(capture)
        defer { session.cancel() }

        watchRecording(session)
        await fulfillment(of: [exhausted], timeout: 2)
        session.handoff(expectedGeneration: 2)
        watchPostRoll(session)
        var samples = await session.finishCapture(after: Task { CapturedPCM(Array(repeating: 0, count: 12_000)) }).take()
        defer { samples.secureZero() }

        XCTAssertEqual(capture.requestedRanges, [0..<12_000])
        let tail = await session.tailResult(finalSamples: samples, padMs: 300, floorMarginDb: 3)
        XCTAssertNil(tail)
    }

    func testWindowReuseFollowsCommittedChunkAndCancelsWithoutDelayingFinalization() async {
        let firstReturned = expectation(description: "window reuse preview finishes at 16s")
        let secondStarted = expectation(description: "second window reuse preview starts at 29s")
        let previewCancelled = expectation(description: "second preview cancels at handoff")
        let gate = Gate()
        var previewCounts: [Int] = []
        let committed = 192_960
        let capture = Capture(generation: 1, callbacks: [(192_000, 100), (194_560, 180), (committed + 256_003, 0)])
        capture.makeSnapshot = { range in
            if range == 192_000..<committed { return Array(repeating: 0, count: range.count) }
            // 160 ms high / 40 ms low. The shared endpointer keeps the full
            // segment and the quality guard sees a sustained run above floor.
            return range.map { $0 % 3200 < 2560 ? 0.2 : 0.01 }
        }
        let session = SpeculativeASRSession(
            generation: 1,
            capture: capture,
            isReady: { true },
            runWindowReusePreview: { samples, _ in
                previewCounts.append(samples.count)
                if previewCounts.count == 1 {
                    firstReturned.fulfill()
                    return
                }
                secondStarted.fulfill()
                await withTaskCancellationHandler {
                    await gate.wait()
                } onCancel: {
                    previewCancelled.fulfill()
                }
            },
            decode: { samples, _, _, _ in
                var s = consume samples
                defer { s.secureZero() }
                return .noSpeech(originalSampleCount: s.count, trimmedSampleCount: 0, quality: nil)
            }
        )

        defer {
            session.cancel()
            gate.open()
        }
        watchRecording(session)
        await fulfillment(of: [firstReturned], timeout: 2)
        await session.windowReusePreviewTask?.value
        capture.push(committed + 464_010, quietMs: 0)
        await fulfillment(of: [secondStarted], timeout: 2)
        session.handoff(expectedGeneration: 1)
        await fulfillment(of: [previewCancelled], timeout: 2)
        // Finalization must be able to drain while FluidAudio is still unwinding.
        let stopped = await session.finishCapture(after: Task { CapturedPCM(Array(repeating: 0, count: committed + 470_000)) })
        var finalSamples = stopped.take()
        XCTAssertEqual(finalSamples.count, committed + 470_000)
        finalSamples.secureZero()
        XCTAssertEqual(previewCounts, [256_003, 464_010])
        XCTAssertEqual(session.committedSampleOffset, committed)
        XCTAssertEqual(capture.requestedRanges, [
            0..<192_000, 192_000..<committed, committed..<(committed + 256_003), (committed + 256_000)..<(committed + 464_010)
        ])
        XCTAssertNotNil(session.windowReuseContext(for: 300, startSampleOffset: committed))
        XCTAssertNil(session.windowReuseContext(for: 1000, startSampleOffset: committed))
        XCTAssertNil(session.windowReuseContext(for: 300, startSampleOffset: 0))

        session.cancel()
        XCTAssertNil(session.windowReuseContext(for: 300, startSampleOffset: committed))
    }

    func testCohereRecordingModelDisablesWindowReusePreviewRunner() async throws {
        let cohereSelection = ASRModelSelection(version: .cohere2Nano, library: nil, ultraAlternateChunking: false)
        let cohereASR = ASRService(testingSelection: cohereSelection) { _, _ in ASRTranscript(text: "") }
        guard case .ready(let cohereModel) = await cohereASR.recordingAvailability(for: cohereSelection) else {
            return XCTFail("Expected ready Cohere testing model")
        }
        let cohereSession = SpeculativeASRSession(
            generation: 1,
            capture: AudioRecorder(),
            preparation: AudioPreparation(),
            asr: cohereASR,
            recordingModel: cohereModel
        )
        XCTAssertFalse(cohereSession.hasWindowReusePreviewRunnerForTesting)

        let parakeetSelection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let parakeetASR = ASRService(testingSelection: parakeetSelection) { _, _ in ASRTranscript(text: "") }
        guard case .ready(let parakeetModel) = await parakeetASR.recordingAvailability(for: parakeetSelection) else {
            return XCTFail("Expected ready Parakeet testing model")
        }
        let parakeetSession = SpeculativeASRSession(
            generation: 2,
            capture: AudioRecorder(),
            preparation: AudioPreparation(),
            asr: parakeetASR,
            recordingModel: parakeetModel
        )
        XCTAssertTrue(parakeetSession.hasWindowReusePreviewRunnerForTesting)
    }

    func testSealedChunkResultsPreserveContiguousSampleSpansAcrossPromotedAndFreshChunks() async throws {
        let exhausted = expectation(description: "recording watcher seals promoted and fresh chunks")
        let capture = Capture(generation: 1, callbacks: [
            (192_000, 100),  // starts pendingTail 0..<192_000
            (194_560, 180),  // promotes chunk 1 (0..<192_960)
            (242_960, 100),  // starts short pendingTail 192_960..<242_960 (< 64k min)
            (384_960, 180)   // fresh chunk 2 (192_960..<383_360)
        ])
        capture.onIdle = { exhausted.fulfill() }
        let session = makeSession(capture)
        defer { session.cancel() }

        watchRecording(session)
        await fulfillment(of: [exhausted], timeout: 2)
        session.handoff(expectedGeneration: 1)
        var samples = await session.finishCapture(after: Task { CapturedPCM(Array(repeating: 0, count: 400_000)) }).take()
        defer { samples.secureZero() }

        let sealedOpt = await session.sealedChunkResults()
        let sealed = try XCTUnwrap(sealedOpt)
        XCTAssertEqual(sealed.count, 2)
        XCTAssertEqual(sealed[0].sampleRange, 0..<192_960)
        XCTAssertEqual(sealed[1].sampleRange, 192_960..<383_360)
        XCTAssertEqual(sealed[1].sampleRange.upperBound, session.committedSampleOffset)
        assertNoSpeech(sealed[0].result, sampleCount: 192_000)
        assertNoSpeech(sealed[1].result, sampleCount: 190_400)
    }

    func testDiscardPendingTailCancelsActiveAndParkedTailsWithoutInvalidatingSealedChunks() async throws {
        let exhausted = expectation(description: "recording watcher seals chunk and starts pending tail")
        let capture = Capture(generation: 1, callbacks: [
            (192_000, 100),
            (194_560, 180),
            (204_000, 100)
        ])
        capture.onIdle = { exhausted.fulfill() }
        let session = makeSession(capture)
        defer { session.cancel() }

        watchRecording(session)
        await fulfillment(of: [exhausted], timeout: 2)
        session.handoff(expectedGeneration: 1)
        var samples = await session.finishCapture(after: Task { CapturedPCM(Array(repeating: 0, count: 204_000)) }).take()
        defer { samples.secureZero() }

        session.discardPendingTail()
        let tail = await session.tailResult(finalSamples: samples, padMs: 300, floorMarginDb: 3)
        XCTAssertNil(tail)

        let sealedOpt = await session.sealedChunkResults()
        let sealed = try XCTUnwrap(sealedOpt)
        XCTAssertEqual(sealed.count, 1)
        XCTAssertEqual(sealed[0].sampleRange, 0..<192_960)
        assertNoSpeech(sealed[0].result, sampleCount: 192_000)
    }

    func testBackgroundInteriorQuestionSeamPredecodesDuringHoldAndReusesAtFinalization() async throws {
        let chunk0Done = expectation(description: "chunk 0 seals as question")
        let chunk1Done = expectation(description: "chunk 1 seals")
        let seamPredecoded = expectation(description: "background interior question seam pre-decodes during hold")
        let seamRange = 0..<383_360
        let capture = Capture(generation: 1, callbacks: [
            (192_000, 100),
            (194_560, 180),
            (242_960, 100),
            (384_960, 180)
        ])
        var seenCount = 0
        let diag = SpeechQualityGuard.Diagnostics(
            verdict: true, noiseFloorDb: -70, speechThresholdDb: -50, peakDb: -10,
            requiredWindows: 3, maxRunWindows: 20, totalWindows: 40
        )
        let session = SpeculativeASRSession(generation: 1, capture: capture, isReady: { true }) { samples, total, _, _ in
            var s = consume samples
            let len = s.count
            defer { s.secureZero() }
            if len == 383_360 && total == 383_360 {
                seamPredecoded.fulfill()
                return .transcribed(SpeculativeASROutcome(
                    snapshotSampleCount: total, padMs: 300, originalSampleCount: len,
                    trimmedSampleCount: len, trimCompletedAt: .now, quality: diag,
                    asrInputMs: len / 16, text: "Should we ship it today.", asrDurationMs: 25
                ))
            }
            seenCount += 1
            if seenCount == 1 {
                chunk0Done.fulfill()
                return .transcribed(SpeculativeASROutcome(
                    snapshotSampleCount: total, padMs: 300, originalSampleCount: len,
                    trimmedSampleCount: len, trimCompletedAt: .now, quality: diag,
                    asrInputMs: len / 16, text: "Should we?", asrDurationMs: 10
                ))
            }
            chunk1Done.fulfill()
            return .transcribed(SpeculativeASROutcome(
                snapshotSampleCount: total, padMs: 300, originalSampleCount: len,
                trimmedSampleCount: len, trimCompletedAt: .now, quality: diag,
                asrInputMs: len / 16, text: "Ship it today.", asrDurationMs: 10
            ))
        }
        defer { session.cancel() }

        watchRecording(session)
        await fulfillment(of: [chunk0Done, chunk1Done, seamPredecoded], timeout: 3)
        session.handoff(expectedGeneration: 1)
        var final = await session.finishCapture(after: Task { CapturedPCM(Array(repeating: 0, count: 384_960)) }).take()
        defer { final.secureZero() }

        let predecoded = await session.predecodedSeamResult(for: seamRange, padMs: 300)
        guard case .transcribed(let outcome) = predecoded else {
            return XCTFail("Expected predecoded interior seam result")
        }
        XCTAssertEqual(outcome.text, "Should we ship it today.")
        let secondRead = await session.predecodedSeamResult(for: seamRange, padMs: 300)
        XCTAssertNil(secondRead, "Predecoded seam should be consumed once")
    }

    func testQuestionExtendedPendingTailStartsAtLastChunkAndNeverMatchesPlainTail() async throws {
        let chunk0Done = expectation(description: "chunk 0 decoded as question")
        let exhausted = expectation(description: "callbacks exhausted")
        let capture = Capture(generation: 1, callbacks: [
            (192_000, 100),
            (194_560, 180)
        ])
        capture.onIdle = { exhausted.fulfill() }
        let diag = SpeechQualityGuard.Diagnostics(
            verdict: true, noiseFloorDb: -70, speechThresholdDb: -50, peakDb: -10,
            requiredWindows: 3, maxRunWindows: 20, totalWindows: 40
        )
        var decodedRanges: [(Int, Int)] = []
        let session = SpeculativeASRSession(generation: 1, capture: capture, isReady: { true }) { samples, total, _, _ in
            var s = consume samples
            let len = s.count
            defer { s.secureZero() }
            decodedRanges.append((len, total))
            if len == 192_000 {
                chunk0Done.fulfill()
                return .transcribed(SpeculativeASROutcome(
                    snapshotSampleCount: total, padMs: 300, originalSampleCount: len,
                    trimmedSampleCount: len, trimCompletedAt: .now, quality: diag,
                    asrInputMs: len / 16, text: "Prior to cutting it?", asrDurationMs: 12
                ))
            }
            return .transcribed(SpeculativeASROutcome(
                snapshotSampleCount: total, padMs: 300, originalSampleCount: len,
                trimmedSampleCount: len, trimCompletedAt: .now, quality: diag,
                asrInputMs: len / 16, text: "Prior to cutting a release?", asrDurationMs: 15
            ))
        }
        defer { session.cancel() }

        watchRecording(session)
        await fulfillment(of: [chunk0Done, exhausted], timeout: 2)
        // Wait briefly for observer task to record chunk 0's completedResult.
        try await Task.sleep(for: .milliseconds(20))

        // Push a quiet-ending tail after the `?` chunk (committedOffset == 192_960).
        let tailTriggered = expectation(description: "extended tail callback processed")
        capture.onIdle = { tailTriggered.fulfill() }
        capture.push(210_000, quietMs: 100)
        await fulfillment(of: [tailTriggered], timeout: 2)
        session.handoff(expectedGeneration: 1)

        var final = await session.finishCapture(after: Task { CapturedPCM(Array(repeating: 0, count: 210_000)) }).take()
        defer { final.secureZero() }

        // Plain tailResult MUST NOT return the extended `?` tail (NoDoubleCoverage!).
        let plainTail = await session.tailResult(finalSamples: final, padMs: 300, floorMarginDb: 3)
        XCTAssertNil(plainTail)

        // extendedTailResult MUST return the merged 0..<210_000 decode!
        let extended = await session.extendedTailResult(
            for: 0..<210_000,
            finalSamples: final,
            padMs: 300,
            floorMarginDb: 3
        )
        guard case .transcribed(let outcome) = extended else {
            return XCTFail("Expected extended `?` tail result for 0..<210_000")
        }
        XCTAssertEqual(outcome.text, "Prior to cutting a release?")
    }

    private var processor: TranscriptPostProcessor {
        TranscriptPostProcessor(
            cleanupConfig: .defaults,
            dictionaryEngine: ReplacementCompiler.compile(entries: [])
        )
    }

    private func makeSession(
        _ capture: Capture,
        isReady: @escaping @MainActor () async -> Bool = { true },
        onDecode: @escaping @MainActor () -> Void = {}
    ) -> SpeculativeASRSession {
        SpeculativeASRSession(generation: capture.generation, capture: capture, isReady: isReady) { samples, _, _, _ in
            var samples = consume samples
            defer { samples.secureZero() }
            onDecode()
            return .noSpeech(originalSampleCount: samples.count, trimmedSampleCount: 0, quality: nil)
        }
    }

    private func watchRecording(_ session: SpeculativeASRSession) {
        let processor = processor
        session.watchRecording(
            enabled: true, isBluetooth: false, padMs: 300, snrConstants: .init(),
            isCurrent: { true }, postProcessor: processor
        )
    }

    private func watchPostRoll(_ session: SpeculativeASRSession) {
        session.watchPostRoll(
            enabled: true, isBluetooth: false, padMs: 300, snrConstants: .init(),
            keyUpStartedAt: .now, postProcessor: processor, isCurrent: { true }
        )
    }

    private func assertNoSpeech(
        _ result: SpeculativeASRTaskResult?, sampleCount: Int,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard case .noSpeech(let count, _, _) = result else {
            XCTFail("Expected a completed no-speech decode", file: file, line: line)
            return
        }
        XCTAssertEqual(count, sampleCount, file: file, line: line)
    }

    @MainActor
    private final class Gate {
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?

        func wait() async {
            if !isOpen { await withCheckedContinuation { waiter = $0 } }
        }

        func open() {
            isOpen = true
            waiter?.resume()
            waiter = nil
        }
    }

    private final class Capture: SpeculativeASRCapture {
        let generation: Int
        private var callbacks: [(Int, Int)]
        private var frame: (count: Int, quietMs: Int)?
        private var callbackCount = 0
        private let idle = AsyncStream<Void>.makeStream()
        private(set) var requestedRanges: [Range<Int>] = []
        var onIdle: (() -> Void)?
        var ringFromSnapshot = false
        var makeSnapshot: ((Range<Int>) -> [Float])?

        init(generation: Int, initial: (Int, Int)? = nil, callbacks: [(Int, Int)] = []) {
            self.generation = generation
            self.callbacks = callbacks
            self.frame = initial
        }

        func publishedCallbackCount() -> Int { callbackCount }

        func push(_ count: Int, quietMs: Int) {
            callbacks.append((count, quietMs))
            idle.continuation.yield()
        }

        func waitForNextBufferOrTimeout(afterCallbackCount: Int, timeoutNanoseconds: UInt64) async {
            if !callbacks.isEmpty {
                frame = callbacks.removeFirst()
                callbackCount += 1
            } else {
                onIdle?()
                onIdle = nil
                var iterator = idle.stream.makeAsyncIterator()
                _ = await iterator.next()
                if !callbacks.isEmpty {
                    frame = callbacks.removeFirst()
                    callbackCount += 1
                }
            }
        }

        func recentRingSnapshot(
            expectedGeneration: Int, afterCallbackCount: Int?
        ) -> AudioCaptureExchange.WaveformSnapshot? {
            guard expectedGeneration == generation, let frame,
                  afterCallbackCount.map({ callbackCount > $0 }) ?? true else { return nil }
            if ringFromSnapshot, let makeSnapshot {
                let samples = makeSnapshot(max(0, frame.count - 4_096)..<frame.count)
                return .init(samples: samples, callbackCount: callbackCount, capturedSampleCount: frame.count, sessionPeakDb: -12)
            }
            let quietSamples = frame.quietMs * 16
            let ring = Array(repeating: Float(0.25), count: 4_000 - quietSamples)
                + Array(repeating: Float(0), count: quietSamples)
            return .init(samples: ring, callbackCount: callbackCount, capturedSampleCount: frame.count, sessionPeakDb: -12)
        }

        func snapshotCapturedSamples(expectedGeneration: Int, range: Range<Int>) -> [Float]? {
            guard expectedGeneration == generation, let frame, range.upperBound <= frame.count else { return nil }
            requestedRanges.append(range)
            return makeSnapshot?(range) ?? Array(repeating: 0, count: range.count)
        }
    }
}
