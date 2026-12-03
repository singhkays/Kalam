import XCTest
import KalamTextEngine
@testable import Kalam_test

@MainActor
final class SpeculativeASRSessionTests: XCTestCase {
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
            isCurrent: { true }, makePostProcessor: { processor }
        )
    }

    private func watchPostRoll(_ session: SpeculativeASRSession) {
        session.watchPostRoll(
            enabled: true, isBluetooth: false, padMs: 300, snrConstants: .init(),
            keyUpStartedAt: CFAbsoluteTimeGetCurrent(), postProcessor: processor, isCurrent: { true }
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

        init(generation: Int, initial: (Int, Int)? = nil, callbacks: [(Int, Int)] = []) {
            self.generation = generation
            self.callbacks = callbacks
            self.frame = initial
        }

        func publishedCallbackCount() -> Int { callbackCount }

        func waitForNextBufferOrTimeout(afterCallbackCount: Int, timeoutNanoseconds: UInt64) async {
            if !callbacks.isEmpty {
                frame = callbacks.removeFirst()
                callbackCount += 1
            } else {
                onIdle?()
                onIdle = nil
                var iterator = idle.stream.makeAsyncIterator()
                _ = await iterator.next()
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
            return Array(repeating: 0, count: range.count)
        }
    }
}
