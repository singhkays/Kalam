import Foundation
import XCTest
@testable import Kalam_test

final class AudioPrepareOffMainTests: XCTestCase {
    private enum SyntheticError: Error, Equatable {
        case boom
    }

    @MainActor
    func testRunOnEngineOpQueueExecutesOffMainThreadAndReleasesSynchronously() async {
        let recorder = AudioRecorder()
        let result = await recorder.runOnEngineOpQueue(deadline: .now + .seconds(2)) {
            XCTAssertFalse(Thread.isMainThread, "prepare work must execute off the main thread")
            return "bound-mic"
        }

        if case .completed(let value) = result {
            XCTAssertEqual(value, "bound-mic")
        } else {
            XCTFail("Expected .completed(\"bound-mic\"), got \(result)")
        }
        XCTAssertFalse(recorder.engineIsBusy, "engineIsBusy must be cleared synchronously on normal completion")
    }

    @MainActor
    func testRunOnEngineOpQueuePropagatesThrownErrorAndReleasesSynchronously() async {
        let recorder = AudioRecorder()
        let result: AudioRecorder.PrepareOffMainResult<Int> = await recorder.runOnEngineOpQueue(
            deadline: .now + .seconds(2)
        ) {
            throw SyntheticError.boom
        }

        if case .failed(let error) = result {
            XCTAssertEqual(error as? SyntheticError, .boom)
        } else {
            XCTFail("Expected .failed(SyntheticError.boom), got \(result)")
        }
        XCTAssertFalse(recorder.engineIsBusy, "engineIsBusy must be cleared synchronously on failure")
    }

    @MainActor
    func testRunOnEngineOpQueueTimesOutWithoutBlockingMainActorAndKeepsEngineBusyUntilWorkerReturns() async {
        let recorder = AudioRecorder()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)

        let result = await recorder.runOnEngineOpQueue(deadline: .now + .milliseconds(50)) {
            entered.signal()
            _ = release.wait(timeout: .now() + 2.0)
            return 42
        }

        if case .timedOut = result {
            // expected
        } else {
            release.signal()
            XCTFail("Expected .timedOut, got \(result)")
            return
        }

        XCTAssertEqual(entered.wait(timeout: .now() + 1.0), .success)
        XCTAssertTrue(recorder.engineIsBusy, "engineIsBusy must remain true while blocked worker owns engineOpQueue")

        let busyResult = await recorder.runOnEngineOpQueue(deadline: .now + .seconds(1)) { 7 }
        if case .busy = busyResult {
            // expected
        } else {
            XCTFail("Expected .busy while previous worker is still blocked, got \(busyResult)")
        }

        release.signal()
        let slotFree = await recorder.waitForStartSlot(until: .now + .seconds(2))
        XCTAssertTrue(slotFree, "waitForStartSlot must wake and succeed once blocked worker returns")
        XCTAssertFalse(recorder.engineIsBusy)
    }

    @MainActor
    func testRunOnEngineOpQueueCancellationReturnsPromptlyAndReleasesAfterWorkerReturns() async {
        let recorder = AudioRecorder()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)

        let task = Task { @MainActor in
            await recorder.runOnEngineOpQueue(deadline: .now + .seconds(5)) {
                entered.signal()
                _ = release.wait(timeout: .now() + 2.0)
                return 99
            }
        }

        let didEnter = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: entered.wait(timeout: .now() + 1.0) == .success)
            }
        }
        XCTAssertTrue(didEnter, "worker must enter before cancellation")
        task.cancel()
        let result = await task.value

        if case .cancelled = result {
            // expected
        } else {
            release.signal()
            XCTFail("Expected .cancelled, got \(result)")
            return
        }

        XCTAssertTrue(recorder.engineIsBusy, "engineIsBusy must remain true until cancelled worker actually exits")
        release.signal()
        let slotFree = await recorder.waitForStartSlot(until: .now + .seconds(2))
        XCTAssertTrue(slotFree, "engineIsBusy must clear after cancelled worker returns")
        XCTAssertFalse(recorder.engineIsBusy)
    }
}
