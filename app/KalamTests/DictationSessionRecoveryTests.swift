import AppKit
import XCTest
@testable import Kalam_test

@MainActor
final class DictationSessionRecoveryTests: XCTestCase {
    func testLateASRCanBeRetriedForItsDestinationAfterANewerInterruptedStop() async throws {
        var destinationAlive = false
        var posts: [String] = []
        let destination = PasteService.Destination(pid: 42, name: "Recorded Editor", isAlive: { destinationAlive })
        var strategies = PasteService.PasteStrategies()
        strategies.frontmostPID = { destination.pid }
        strategies.frontmostBundleID = { nil }
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.activeModifierFlags = { [] }
        strategies.resolveFocusedElement = { _ in .failure(AccessibilityFocusResolutionError(reason: "No focused element")) }
        strategies.postUnicodeText = { posts.append($0); return true }
        let runtime = DictationRuntime(paster: PasteService(strategies: strategies))

        let older = runtime.beginDictationForTesting(phase: .transcribing)
        let (newer, work) = runtime.releaseRecordingForTesting(interrupted: true)
        let finalizer = try XCTUnwrap(work)

        XCTAssertFalse(runtime.acceptTranscribedText("Earlier transcript", session: older, destination: destination))
        XCTAssertEqual(runtime.dictationStateForTesting, .finalizing(session: newer))
        XCTAssertEqual(runtime.overlayMessageForTesting, "Transcribing…")
        XCTAssertTrue(posts.isEmpty)

        await finalizer.value
        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: newer, outcome: .empty))
        XCTAssertEqual(runtime.heldTranscriptForTesting?.session, older)
        XCTAssertEqual(runtime.overlayMessageForTesting, "Transcript held. The original app is unavailable.")

        runtime.pasteHeldTranscript()
        let failedRetry = try XCTUnwrap(runtime.heldDeliveryForTesting)
        await failedRetry.value
        XCTAssertTrue(posts.isEmpty)
        XCTAssertEqual(runtime.heldTranscriptForTesting?.destination?.pid, destination.pid)

        destinationAlive = true
        runtime.pasteHeldTranscript()
        runtime.pasteHeldTranscript()
        let successfulRetry = try XCTUnwrap(runtime.heldDeliveryForTesting)
        await successfulRetry.value
        XCTAssertEqual(posts, ["Earlier transcript"])
        XCTAssertNil(runtime.heldTranscriptForTesting)
    }

    func testAbandonedPendingPressCannotClearTheNextPendingPress() async throws {
        let runtime = DictationRuntime()
        let ui = SuspendedMicrophoneCheck()
        runtime.ui = ui
        var checks = ui.checks.makeAsyncIterator()

        runtime.handleHotkeyEvent(isDown: true, configuredMode: .hold)
        let firstWork = try XCTUnwrap(runtime.startWorkForTesting)
        let firstCheck = await checks.next()
        let first = try XCTUnwrap(firstCheck)
        runtime.handleHotkeyEvent(isDown: false, configuredMode: .hold)

        runtime.handleHotkeyEvent(isDown: true, configuredMode: .hold)
        let secondWork = try XCTUnwrap(runtime.startWorkForTesting)
        let secondCheck = await checks.next()
        let second = try XCTUnwrap(secondCheck)

        first.resume()
        await firstWork.value
        XCTAssertTrue(firstWork.isCancelled)
        XCTAssertFalse(runtime.canStartMicrophoneCheck)
        XCTAssertFalse(secondWork.isCancelled)

        second.resume()
        await secondWork.value
        XCTAssertTrue(runtime.canStartMicrophoneCheck)
        XCTAssertEqual(runtime.overlayMessageForTesting, "Microphone not ready")
    }

    private final class SuspendedMicrophoneCheck: DictationRuntimeUI {
        let (checks, suspensions) = AsyncStream.makeStream(of: CheckedContinuation<Void, Never>.self)

        func stopMicrophoneCheckForDictation() async {
            await withCheckedContinuation { suspensions.yield($0) }
        }

        func dictationRequirementsAreMet() -> Bool { true }
        func showDictationSetupRepair() {}
        func dictationReadinessChanged() {}
    }
}
