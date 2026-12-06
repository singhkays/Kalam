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
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .failure(AccessibilityFocusResolutionError(reason: "No focused element")) }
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

    func testMidBurstUnicodeFieldSwitchHoldsUncertainDeliveryWithoutRetry() async throws {
        let fieldA = AXUIElementCreateApplication(42)
        let fieldB = AXUIElementCreateApplication(43)
        XCTAssertFalse(CFEqual(fieldA, fieldB))

        var currentField = fieldA
        var sentChunks: [[UInt16]] = []
        var cmdVPosts = 0
        var strategies = PasteService.PasteStrategies()
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.frontmostPID = { 42 }
        strategies.frontmostBundleID = { nil }
        strategies.axGetPid = { _ in 42 }
        strategies.getElementRole = { _ in "AXTextField" }
        strategies.getElementSubrole = { _ in nil }
        strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
        strategies.pasteboard = NSPasteboard(name: NSPasteboard.Name("RecoveryTests.\(UUID().uuidString)"))
        strategies.resolveFocusedElement = { _ in
            .success(AccessibilityFocusedElementResolution(element: currentField, appName: "Recorded Editor", strategy: "test"))
        }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
            .success(AccessibilityFocusedElementResolution(element: currentField, appName: "Recorded Editor", strategy: "test"))
        }
        strategies.postUnicodeChunk = { chunk in
            sentChunks.append(chunk)
            return true
        }
        strategies.sleepMilliseconds = { _ in
            // Switch focus to a different field in the same app between chunk 0 and chunk 1.
            currentField = fieldB
        }
        strategies.postCmdV = { _ in
            cmdVPosts += 1
            return true
        }

        let destination = PasteService.Destination(pid: 42, name: "Recorded Editor", isAlive: { true })
        let runtime = DictationRuntime(paster: PasteService(strategies: strategies))
        let session = SessionID()
        let text = String(repeating: "a", count: 64) + String(repeating: "b", count: 64)
        let held = PasteService.HeldTranscript(session: session, text: text, destination: destination)
        runtime.recordHeldTranscriptForTesting(held)
        runtime.pasteHeldTranscript()

        let delivery = try XCTUnwrap(runtime.heldDeliveryForTesting)
        await delivery.value

        XCTAssertEqual(sentChunks.count, 1, "must stop immediately after chunk 0 without retrying")
        XCTAssertEqual(cmdVPosts, 0)
        XCTAssertEqual(runtime.heldTranscriptForTesting?.deliveryUnconfirmed, true)
        XCTAssertEqual(runtime.overlayMessageForTesting, "Check Recorded Editor for the transcript before retrying.")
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
