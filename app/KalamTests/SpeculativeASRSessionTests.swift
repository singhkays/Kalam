import XCTest
import KalamTextEngine
@testable import Kalam_test

@MainActor
final class SpeculativeASRSessionTests: XCTestCase {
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

    func testKeyUpReplacesFloorRejectedTailOnlyOnce() async {
        await checkKeyUpTail(suffix: Array(repeating: 0.02, count: 640) + Array(repeating: 0, count: 1_280),
                             expected: .replacement)
    }

    func testKeyUpRetryStillRejectsSpeechArrivingDuringPostRoll() async {
        await checkKeyUpTail(suffix: Array(repeating: 0.02, count: 640) + Array(repeating: 0, count: 1_280),
                             postRoll: Array(repeating: 0.2, count: 640), expected: .rejectedReplacement)
    }

    func testKeyUpRetryCancelsReplacementWithSession() async {
        await checkKeyUpTail(suffix: Array(repeating: 0.02, count: 640) + Array(repeating: 0, count: 1_280),
                             expected: .cancelledReplacement)
    }

    func testKeyUpRetryLeavesValidOrIneligibleTailsForFinalValidation() async {
        await checkKeyUpTail(suffix: [], expected: .original)
        await checkKeyUpTail(suffix: [0.02] + Array(repeating: 0, count: 1_919), expected: .original)
        await checkKeyUpTail(suffix: [0.2] + Array(repeating: 0, count: 1_919), expected: .fallback)
        let floorRejected = Array(repeating: Float(0.02), count: 640) + Array(repeating: 0, count: 1_280)
        await checkKeyUpTail(suffix: floorRejected + Array(repeating: 0, count: 2_176), expected: .replacement)
        await checkKeyUpTail(suffix: floorRejected, retryEnabled: false, expected: .fallback)
        await checkKeyUpTail(suffix: floorRejected, isBluetooth: true, expected: .fallback)
        await checkKeyUpTail(suffix: floorRejected + Array(repeating: 0, count: 2_177), expected: .fallback)
    }

    private enum KeyUpOutcome {
        case original, fallback, replacement, rejectedReplacement, cancelledReplacement

        var startsReplacement: Bool {
            self == .replacement || self == .rejectedReplacement || self == .cancelledReplacement
        }
    }

    private func checkKeyUpTail(
        suffix: [Float],
        postRoll: [Float] = [],
        retryEnabled: Bool = true,
        isBluetooth: Bool = false,
        expected: KeyUpOutcome
    ) async {
        let originalCount = 12_000
        let keyUpCount = originalCount + suffix.count
        let capture = Capture(generation: 1, callbacks: [(originalCount, 100)])
        capture.makeSnapshot = { range in
            range.map { $0 < originalCount ? 0 : suffix[$0 - originalCount] }
        }

        let originalStarted = expectation(description: "original decode is pending")
        let originalGate = Gate()
        let retryStarted = expected.startsReplacement ? expectation(description: "replacement starts") : nil
        let retryCancelled = expected == .cancelledReplacement ? expectation(description: "replacement is cancelled") : nil
        let retryGate = Gate()
        var decodeCounts: [Int] = []
        var originalCancelled: Bool?
        let session = SpeculativeASRSession(generation: 1, capture: capture, isReady: { true }) {
            samples, count, _, _ in
            var samples = consume samples
            defer { samples.secureZero() }
            decodeCounts.append(count)
            if count == originalCount {
                originalStarted.fulfill()
                await originalGate.wait()
                originalCancelled = Task.isCancelled
            } else {
                retryStarted?.fulfill()
                if let retryCancelled {
                    await withTaskCancellationHandler {
                        await retryGate.wait()
                    } onCancel: {
                        retryCancelled.fulfill()
                    }
                }
            }
            return .noSpeech(originalSampleCount: samples.count, trimmedSampleCount: 0, quality: nil)
        }
        defer {
            session.cancel()
            originalGate.open()
            retryGate.open()
        }

        watchRecording(session)
        await fulfillment(of: [originalStarted], timeout: 2)
        // Publish after handoff. The held watcher cannot observe this callback.
        session.handoff(expectedGeneration: 1)
        capture.publishAtHandoff(keyUpCount, quietMs: 80)
        watchPostRoll(session, retryEnabled: retryEnabled, isBluetooth: isBluetooth)
        watchPostRoll(session, retryEnabled: retryEnabled, isBluetooth: isBluetooth)
        originalGate.open()
        if let retryStarted { await fulfillment(of: [retryStarted], timeout: 2) }
        if let retryCancelled {
            session.cancel()
            retryGate.open()
            await fulfillment(of: [retryCancelled], timeout: 2)
        }

        let stop = Task { CapturedPCM(Array(repeating: Float(0), count: originalCount) + suffix + postRoll) }
        var drained = await session.finishCapture(after: stop).take()
        defer { drained.secureZero() }
        let result = await session.tailResult(finalSamples: drained, padMs: 300, floorMarginDb: 3)

        switch expected {
        case .original:
            let inspection = suffix.isEmpty ? [] : [(originalCount - 4_096)..<keyUpCount]
            XCTAssertEqual(capture.requestedRanges, [0..<originalCount] + inspection)
            assertNoSpeech(result, sampleCount: originalCount)
            XCTAssertEqual(originalCancelled, false)
        case .replacement:
            assertNoSpeech(result, sampleCount: keyUpCount)
        case .fallback, .rejectedReplacement, .cancelledReplacement:
            XCTAssertNil(result)
        }
        if expected == .rejectedReplacement {
            XCTAssertEqual(session.lastDiagnosticReason, .rejectSuffixPeak)
        }
        if expected.startsReplacement {
            XCTAssertEqual(originalCancelled, true)
            XCTAssertEqual(capture.requestedRanges, [0..<originalCount, (originalCount - 4_096)..<keyUpCount, 0..<keyUpCount])
        }
        XCTAssertEqual(decodeCounts, expected.startsReplacement ? [originalCount, keyUpCount] : [originalCount])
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
        XCTAssertEqual(capture.requestedRanges, [0..<192_000, 192_960..<202_000])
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
            // 160 ms high / 40 ms low. The shared endpointer keeps the full
            // segment and the quality guard sees a sustained run above floor.
            range.map { $0 % 3200 < 2560 ? 0.2 : 0.01 }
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
            0..<192_000, committed..<(committed + 256_003), (committed + 256_000)..<(committed + 464_010)
        ])
        XCTAssertNotNil(session.windowReuseContext(for: 300, startSampleOffset: committed))
        XCTAssertNil(session.windowReuseContext(for: 1000, startSampleOffset: committed))
        XCTAssertNil(session.windowReuseContext(for: 300, startSampleOffset: 0))

        session.cancel()
        XCTAssertNil(session.windowReuseContext(for: 300, startSampleOffset: committed))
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

    private func watchPostRoll(
        _ session: SpeculativeASRSession,
        retryEnabled: Bool = false,
        isBluetooth: Bool = false
    ) {
        session.watchPostRoll(
            enabled: true, keyUpTailRetryEnabled: retryEnabled, isBluetooth: isBluetooth, padMs: 300, snrConstants: .init(),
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
        var makeSnapshot: ((Range<Int>) -> [Float])?

        init(generation: Int, initial: (Int, Int)? = nil, callbacks: [(Int, Int)] = []) {
            self.generation = generation
            self.callbacks = callbacks
            self.frame = initial
        }

        func publishedCallbackCount() -> Int { callbackCount }

        func publishAtHandoff(_ count: Int, quietMs: Int) {
            frame = (count, quietMs)
            callbackCount += 1
        }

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
            let quietSamples = frame.quietMs * 16
            let ring = Array(repeating: Float(0.25), count: 4_000 - quietSamples)
                + Array(repeating: Float(0), count: quietSamples)
            return .init(samples: ring, callbackCount: callbackCount, capturedSampleCount: frame.count)
        }

        func snapshotCapturedSamples(expectedGeneration: Int, range: Range<Int>) -> [Float]? {
            guard expectedGeneration == generation, let frame, range.upperBound <= frame.count else { return nil }
            requestedRanges.append(range)
            return makeSnapshot?(range) ?? Array(repeating: 0, count: range.count)
        }
    }
}
