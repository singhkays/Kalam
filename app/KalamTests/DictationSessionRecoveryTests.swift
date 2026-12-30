import AppKit
import XCTest
@testable import Kalam_test

@MainActor
final class DictationSessionRecoveryTests: XCTestCase {
    func testRejectedSecondResultCannotRedirectCommittedRecovery() {
        let runtime = DictationRuntime()
        let session = runtime.beginDictationForTesting(phase: .transcribing)
        let original = PasteService.Destination(pid: 42, name: "Original", isAlive: { true })
        let other = PasteService.Destination(pid: 43, name: "Other", isAlive: { true })
        XCTAssertTrue(runtime.acceptTranscribedText("first", session: session, destination: original))
        XCTAssertFalse(runtime.acceptTranscribedText("late", session: session, destination: other))
        _ = runtime.beginDictationForTesting(phase: .recording(locked: false))
        XCTAssertEqual(runtime.heldTranscriptForTesting?.text, "first")
        XCTAssertEqual(runtime.heldTranscriptForTesting?.destination?.pid, original.pid)
    }

    func testReplacingPendingPreservationCancelsOldWork() {
        let runtime = DictationRuntime()
        let a = runtime.beginDictationForTesting(phase: .transcribing)
        let old = Task<Void, Never> {}
        runtime.setDictationWorkForTesting(session: a, transcription: old)
        _ = runtime.beginDictationForTesting(phase: .transcribing)
        XCTAssertFalse(old.isCancelled)
        _ = runtime.beginDictationForTesting(phase: .transcribing)
        XCTAssertTrue(old.isCancelled)
    }

    func testAudioPreparationFollowsDeliveryAndSkipsPendingPress() async throws {
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })
        var events: [String] = []
        var strategies = PasteService.PasteStrategies()
        strategies.frontmostPID = { destination.pid }
        strategies.frontmostBundleID = { nil }
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.activeModifierFlags = { [] }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
            .failure(AccessibilityFocusResolutionError(reason: "No focused element"))
        }
        strategies.resolveFocusedElement = strategies.resolveFocusedElementWithoutDescendantSearch
        strategies.postUnicodeText = { _ in
            events.append("delivered")
            return true
        }
        let runtime = DictationRuntime(paster: PasteService(strategies: strategies))
        runtime.onDeliveryPreparationForTesting = { events.append("prepare") }

        for pending in [false, true] {
            events.removeAll()
            let id = runtime.beginDictationForTesting(phase: .transcribing)
            XCTAssertTrue(runtime.acceptTranscribedText("Example", session: id, destination: destination))
            if pending { runtime.setPendingStartForTesting(Task {}) }
            await runtime.deliverTranscriptForTesting("Example", session: id, destination: destination)
            await runtime.deliveryPreparationForTesting?.value
            XCTAssertEqual(events, pending ? ["delivered"] : ["delivered", "prepare"])
        }
        runtime.cancelPendingStartIfActive(reason: "test")

        events.removeAll()
        var alive = false
        let unavailable = PasteService.Destination(pid: 42, name: "Editor", isAlive: { alive })
        let id = runtime.beginDictationForTesting(phase: .transcribing)
        XCTAssertTrue(runtime.acceptTranscribedText("Example", session: id, destination: unavailable))
        await runtime.deliverTranscriptForTesting("Example", session: id, destination: unavailable)
        await runtime.deliveryPreparationForTesting?.value
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(runtime.heldTranscriptForTesting?.session, id)

        alive = true
        runtime.pasteHeldTranscript()
        await runtime.heldDeliveryForTesting?.value
        await runtime.deliveryPreparationForTesting?.value
        XCTAssertEqual(events, ["delivered", "prepare"])
    }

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
        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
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

    func testIncompleteClipboardHoldsTranscriptWithoutClobberingAndAllowsRetry() async throws {
        final class NilRTFProvider: NSObject, NSPasteboardItemDataProvider {
            func pasteboard(_ sender: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {}
        }

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("KalamRecoveryTests.\(UUID().uuidString)"))
        let item = NSPasteboardItem()
        item.setString("important-keep", forType: .string)
        item.setDataProvider(NilRTFProvider(), forTypes: [.rtf])
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))
        defer { pasteboard.clearContents() }
        let beforeChangeCount = pasteboard.changeCount

        var cmdVPayload: [String?] = []
        let destination = PasteService.Destination(pid: 42, name: "Recorded Editor", isAlive: { true })
        var strategies = PasteService.PasteStrategies()
        strategies.pasteboard = pasteboard
        strategies.restoreDelay = 0
        strategies.frontmostPID = { destination.pid }
        strategies.frontmostBundleID = { nil }
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.activeModifierFlags = { [] }
        strategies.resolveFocusedElement = { _ in .failure(AccessibilityFocusResolutionError(reason: "No focused element")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .failure(AccessibilityFocusResolutionError(reason: "No focused element")) }
        strategies.postUnicodeText = { _ in false }
        strategies.postCmdV = { _ in cmdVPayload.append(pasteboard.string(forType: .string)); return true }

        let runtime = DictationRuntime(paster: PasteService(strategies: strategies))
        let session = runtime.beginDictationForTesting(phase: .transcribing)
        XCTAssertTrue(runtime.acceptTranscribedText("Transcript to recover", session: session, destination: destination))

        await runtime.deliverTranscriptForTesting("Transcript to recover", session: session, destination: destination)

        XCTAssertTrue(cmdVPayload.isEmpty)
        XCTAssertEqual(pasteboard.changeCount, beforeChangeCount)
        XCTAssertEqual(pasteboard.string(forType: .string), "important-keep")
        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: session, outcome: .held))
        XCTAssertEqual(runtime.heldTranscriptForTesting?.text, "Transcript to recover")
        XCTAssertEqual(runtime.heldTranscriptForTesting?.holdReason, .clipboardIncomplete)
        XCTAssertEqual(runtime.overlayMessageForTesting, "Clipboard item couldn't be saved. Paste into Recorded Editor?")

        // Once the user replaces the clipboard with safe content, retry succeeds and restores it.
        pasteboard.clearContents()
        pasteboard.setString("safe-clipboard", forType: .string)
        runtime.pasteHeldTranscript()
        let retry = try XCTUnwrap(runtime.heldDeliveryForTesting)
        await retry.value

        XCTAssertEqual(cmdVPayload, ["Transcript to recover"])
        XCTAssertEqual(pasteboard.string(forType: .string), "safe-clipboard")
        XCTAssertNil(runtime.heldTranscriptForTesting)
    }

    func testOversizedClipboardHoldsTranscriptWithSizeReasonWithoutClobbering() async throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("KalamRecoveryTests.\(UUID().uuidString)"))
        let largeClipboard = String(repeating: "L", count: 128)
        pasteboard.clearContents()
        pasteboard.setString(largeClipboard, forType: .string)
        defer { pasteboard.clearContents() }
        let beforeChangeCount = pasteboard.changeCount

        var cmdVPosts = 0
        let destination = PasteService.Destination(pid: 42, name: "Recorded Editor", isAlive: { true })
        var strategies = PasteService.PasteStrategies()
        strategies.pasteboard = pasteboard
        strategies.maxClipboardSnapshotBytes = 64
        strategies.restoreDelay = 0
        strategies.frontmostPID = { destination.pid }
        strategies.frontmostBundleID = { nil }
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.activeModifierFlags = { [] }
        strategies.resolveFocusedElement = { _ in .failure(AccessibilityFocusResolutionError(reason: "No focused element")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .failure(AccessibilityFocusResolutionError(reason: "No focused element")) }
        strategies.postUnicodeText = { _ in false }
        strategies.postCmdV = { _ in cmdVPosts += 1; return true }

        let runtime = DictationRuntime(paster: PasteService(strategies: strategies))
        let session = runtime.beginDictationForTesting(phase: .transcribing)
        XCTAssertTrue(runtime.acceptTranscribedText("Transcript too big clip", session: session, destination: destination))

        await runtime.deliverTranscriptForTesting("Transcript too big clip", session: session, destination: destination)

        XCTAssertEqual(cmdVPosts, 0)
        XCTAssertEqual(pasteboard.changeCount, beforeChangeCount)
        XCTAssertEqual(pasteboard.string(forType: .string), largeClipboard)
        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: session, outcome: .held))
        XCTAssertEqual(runtime.heldTranscriptForTesting?.text, "Transcript too big clip")
        XCTAssertEqual(runtime.heldTranscriptForTesting?.holdReason, .clipboardTooLarge)
        XCTAssertEqual(runtime.overlayMessageForTesting, "Clipboard is too large to save. Paste into Recorded Editor?")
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
