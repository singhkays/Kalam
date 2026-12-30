import AppKit
import os
import XCTest
@testable import Kalam_test

/// clipboard restore on failed paste regression tests. The failure-path test fails on the pre-fix code
/// (throw path never restores the clipboard); the rest pin the restore
/// machinery and the change-count guard. pasteboard exposure minimization tests pin per-outcome restore
/// timing; cooperative pasteboard polling tests pin cooperative (non-blocking) commit polling.
/// All tests use an isolated named pasteboard so the user's real clipboard
/// is never touched.
@MainActor
final class PasteServiceTests: XCTestCase {
    func testFailedClipboardWriteRestoresOnlyAnUnchangedEmptyBoard() async throws {
        for externalCopy in [false, true] {
            let board = makeIsolatedPasteboard()
            board.clearContents()
            board.setString("original", forType: .string)
            var s = PasteService.PasteStrategies(activeModifierFlags: { [] })
            s.isProcessTrusted = { true }
            s.postUnicodeText = { _ in false }
            s.postCmdV = { _ in XCTFail("Unexpected paste"); return false }
            s.pasteboard = board
            s.resolveFocusedElement = { _ in .failure(AccessibilityFocusResolutionError(reason: "no field")) }
            s.resolveFocusedElementWithoutDescendantSearch = s.resolveFocusedElement
            s.frontmostPID = { nil }
            s.isSecureEventInputEnabled = { false }
            s.secureInputOwnerPID = { nil }
            s.writeString = { board, _ in
                if externalCopy {
                    board.clearContents()
                    board.setString("external", forType: .string)
                }
                return false
            }
            do {
                try await PasteService(strategies: s).paste("fixture")
                XCTFail("Write failed")
            } catch PasteServiceError.pasteExecutionFailed {}
            XCTAssertEqual(board.string(forType: .string), externalCopy ? "external" : "original")
        }
    }

    func testDescendantFallbackAfterFirstBurstStopsWithoutReplay() async throws {
        let element = AXUIElementCreateSystemWide()
        var s = makeFailingUnicodeStrategies()
        var posts = 0
        var secure = false
        s.axGetPid = { _ in 99 }
        s.activeModifierFlags = { [] }
        s.getElementRole = { _ in "AXTextField" }
        s.getElementSubrole = { _ in nil }
        s.getSelection = { _ in nil }
        s.axSetSelectedText = { _, _ in .attributeUnsupported }
        s.isSecureEventInputEnabled = { secure }
        s.resolveFocusedElement = { _ in
            .success(.init(element: element, appName: "Editor", strategy: "focused window descendant search"))
        }
        s.resolveFocusedElementWithoutDescendantSearch = { _ in .failure(.init(reason: "no direct focus")) }
        s.isElementFocused = { _ in secure = posts > 0; return true }
        s.postUnicodeText = nil
        s.postUnicodeChunk = { _ in posts += 1; return true }
        s.postCmdV = { _ in XCTFail("Replay"); return false }
        do {
            try await PasteService(strategies: s).paste(String(repeating: "a", count: 90), preferPid: 99, pidPostingEnabled: false)
            XCTFail("Expected interrupted delivery")
        } catch PasteServiceError.deliveryUnconfirmed {}
        XCTAssertEqual(posts, 1)
    }


    func testUnicodeEventChunksKeepEmojiTogetherAfter63ASCIIUnits() {
        let prefix = String(repeating: "a", count: 63)
        let text = prefix + "😀"

        assertUnicodeEventChunks(text, lengths: [63, 2])
    }

    func testUnicodeEventChunksSplitASCIIAt64Units() {
        let text = String(repeating: "abcdefghij", count: 13)

        assertUnicodeEventChunks(text, lengths: [64, 64, 2])
    }

    func testUnicodeEventChunksUseThe200UTF16UnitCutoff() {
        let prefix = String(repeating: "a", count: 197)
        assertUnicodeEventChunks(prefix + "😀", lengths: [64, 64, 64, 7])
        assertUnicodeEventChunks(prefix + "a😀", lengths: [64, 64, 64, 8])
        XCTAssertTrue(PasteService.unicodeEventChunks((prefix + "aa😀").utf16).isEmpty)
        XCTAssertTrue(PasteService.unicodeEventChunks("".utf16).isEmpty)
    }

    func testUnicodeEventsClearModifierFlagsAndCarryUTF16Payload() throws {
        let expected = Array("Hello, World! 😀".utf16)
        let events = try XCTUnwrap(PasteService.unicodeEvents(for: expected))

        XCTAssertEqual(events.keyDown.flags, [])
        XCTAssertEqual(events.keyUp.flags, [])
        XCTAssertTrue(events.keyDown.flags.intersection(PasteService.hotkeyModifierMask).isEmpty)
        XCTAssertTrue(events.keyUp.flags.intersection(PasteService.hotkeyModifierMask).isEmpty)

        for event in [events.keyDown, events.keyUp] {
            var actualLength = 0
            var buffer = [UniChar](repeating: 0, count: expected.count + 4)
            event.keyboardGetUnicodeString(
                maxStringLength: buffer.count,
                actualStringLength: &actualLength,
                unicodeString: &buffer
            )
            XCTAssertEqual(Array(buffer.prefix(actualLength)), expected)
        }
    }

    func testUnicodeDispatchExcludesFocusRechecksAndInterBurstWaits() async throws {
        for units in [48, 72] {
            var now: UInt64 = 0
            let metrics = PasteService.PasteMetricsCollector(nowNanos: { now })
            var strategies = makeFailingUnicodeStrategies()
            strategies.postUnicodeText = nil
            strategies.resolveFocusedElement = { _ in
                now += 10_000_000
                return .failure(AccessibilityFocusResolutionError(reason: "test: no AX element"))
            }
            strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
                now += 20_000_000
                return .failure(AccessibilityFocusResolutionError(reason: "test: no AX element"))
            }
            strategies.postUnicodeChunk = { _ in
                now += 3_000_000
                return true
            }
            var waits: [Int] = []
            strategies.sleepMilliseconds = { requestedMs in
                waits.append(requestedMs)
                now += 7_000_000
            }
            strategies.postCmdV = { _ in XCTFail("unexpected Cmd+V"); return false }

            try await PasteService(strategies: strategies).paste(
                String(repeating: "a", count: units),
                preferPid: 99,
                pidPostingEnabled: false,
                metrics: metrics
            )

            let bursts = units <= 64 ? 1 : 2
            XCTAssertEqual(waits, bursts == 1 ? [] : [4])
            XCTAssertEqual(metrics.axResolveMs, 10 + 20 * bursts)
            XCTAssertEqual(metrics.pasteSettleMs, 7 * (bursts - 1))
            XCTAssertEqual(metrics.dispatchMs, 3 * bursts)
            XCTAssertEqual(metrics.verifiedInsertMs, 0)
            XCTAssertEqual(metrics.pasteLeg, .unicode)
        }
    }

    private func assertUnicodeEventChunks(_ text: String, lengths: [Int]) {
        let chunks = PasteService.unicodeEventChunks(text.utf16)
        XCTAssertEqual(chunks.map(\.count), lengths)
        XCTAssertEqual(chunks.flatMap { $0 }, Array(text.utf16))
        for chunk in chunks {
            XCTAssertEqual(Array(String(decoding: chunk, as: UTF16.self).utf16), chunk,
                           "Every event must carry independently valid UTF-16")
        }
    }

    private func makeIsolatedPasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("KalamPasteTests.\(UUID().uuidString)"))
    }

    func testFailurePathRestoresOriginalClipboard() async throws {
        let pasteboard = makeIsolatedPasteboard()
        pasteboard.clearContents()
        let original = "original-\(UUID().uuidString)"
        pasteboard.setString(original, forType: .string)

        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.postUnicodeText = { _ in false }
        strategies.postCmdV = { _ in false }                                   // Cmd+V fails
        strategies.pasteboard = pasteboard
        strategies.restoreDelay = 0.05
        // Force the clipboard path so failed posting exercises restoration.
        strategies.resolveFocusedElement = { _ in .failure(AccessibilityFocusResolutionError(reason: "test force fallback")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .failure(AccessibilityFocusResolutionError(reason: "test force fallback")) }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.frontmostPID = { nil }
        strategies.axGetPid = { _ in nil }
        strategies.getElementRole = { _ in nil }
        strategies.getElementValue = { _ in nil }
        strategies.axSetSelectedText = { _, _ in .cannotComplete }
        let service = PasteService(strategies: strategies)

        do {
            try await service.paste("transcript-\(UUID().uuidString)")
            XCTFail("paste must throw when every strategy fails")
        } catch PasteServiceError.pasteExecutionFailed {
            // expected — all three strategies failed
        }

        // clipboard restore on failed paste + pasteboard exposure minimization: the failure path restores immediately (no grace delay),
        // so no runloop pumping is needed — assert directly.
        XCTAssertEqual(
            pasteboard.string(forType: .string), original,
            "clipboard restore on failed paste: the throw path must restore the original clipboard content"
        )
    }

    func testSnapshotRoundTripRestoresOriginalContent() {
        let pasteboard = makeIsolatedPasteboard()
        let original = "original-\(UUID().uuidString)"
        pasteboard.clearContents()
        pasteboard.setString(original, forType: .string)

        let snapshot = PasteService.PasteboardSnapshot(pasteboard: pasteboard)

        pasteboard.clearContents()
        pasteboard.setString("transcript-\(UUID().uuidString)", forType: .string)
        XCTAssertNotEqual(pasteboard.string(forType: .string), original)

        snapshot.restore(to: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), original)
    }

    func testRestoreReturnsOriginalWhenPasteboardUnchanged() throws {
        let pasteboard = makeIsolatedPasteboard()
        let original = "original-\(UUID().uuidString)"
        pasteboard.clearContents()
        pasteboard.setString(original, forType: .string)
        let snapshot = PasteService.PasteboardSnapshot(pasteboard: pasteboard)

        let service = PasteService(strategies: PasteService.PasteStrategies(
            pasteboard: pasteboard, restoreDelay: 0.05))
        let inserted = try service.clipboard.writeAndTrackPasteboardState(pasteboard: pasteboard, text: "transcript-\(UUID().uuidString)", snapshot: snapshot)
        XCTAssertTrue(pasteboard.string(forType: .string)?.hasPrefix("transcript-") == true)

        service.clipboard.restoreClipboardIfNeeded(snapshot, insertedState: inserted, outcome: .cmdV)

        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            if pasteboard.string(forType: .string) == original { break }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(pasteboard.string(forType: .string), original)
    }

    func testRestoreSkippedWhenUserCopiesNewContent() throws {
        let pasteboard = makeIsolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
        let snapshot = PasteService.PasteboardSnapshot(pasteboard: pasteboard)

        let service = PasteService(strategies: PasteService.PasteStrategies(
            pasteboard: pasteboard, restoreDelay: 0.05))
        let inserted = try service.clipboard.writeAndTrackPasteboardState(pasteboard: pasteboard, text: "transcript", snapshot: snapshot)

        // User copies something new before the scheduled restore fires.
        pasteboard.clearContents()
        let userCopy = "user-copied-\(UUID().uuidString)"
        pasteboard.setString(userCopy, forType: .string)

        service.clipboard.restoreClipboardIfNeeded(snapshot, insertedState: inserted, outcome: .cmdV)

        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(
            pasteboard.string(forType: .string), userCopy,
            "guard must preserve the user's own new copy over the stale restore"
        )
    }

    /// pasteboard exposure minimization pin: the Cmd+V path keeps a grace delay so the target app can read
    /// the pasteboard. Guards against a future over-correction that restores
    /// immediately on every path.
    func testCmdVPathHonorsGraceDelay() async throws {
        let pasteboard = makeIsolatedPasteboard()
        pasteboard.clearContents()
        let original = "original-\(UUID().uuidString)"
        pasteboard.setString(original, forType: .string)

        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.postUnicodeText = { _ in false }
        strategies.postCmdV = { _ in true }                                     // Cmd+V succeeds
        strategies.pasteboard = pasteboard
        strategies.restoreDelay = 0.3
        strategies.resolveFocusedElement = { _ in .failure(AccessibilityFocusResolutionError(reason: "no field")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .failure(AccessibilityFocusResolutionError(reason: "no field")) }
        strategies.frontmostPID = { nil }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        let service = PasteService(strategies: strategies)

        try await service.paste("transcript-\(UUID().uuidString)")

        // Immediately after paste: the transcript is still on the pasteboard
        // (grace period running — the target app hasn't "read" it yet).
        XCTAssertTrue(
            pasteboard.string(forType: .string)?.hasPrefix("transcript-") == true,
            "Cmd+V path must keep the transcript until the grace delay elapses"
        )

        // Yield to the main runloop past the grace period; restore must have
        // fired (Task.sleep suspends the test, letting the asyncAfter run).
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            if pasteboard.string(forType: .string) == original { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(pasteboard.string(forType: .string), original)
    }

    func testOverlappingClipboardFallbacksKeepEachPayloadThroughItsGracePeriod() async throws {
        try await checkOverlappingClipboardFallbacks(externalCopy: nil)
    }

    func testOverlappingClipboardFallbacksPreserveAnExternalCopyOfTheSameText() async throws {
        try await checkOverlappingClipboardFallbacks(externalCopy: "first transcript")
    }

    private func checkOverlappingClipboardFallbacks(externalCopy: String?) async throws {
        var strategies = makeFailingUnicodeStrategies()
        let pasteboard = strategies.pasteboard
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
        let first = "first transcript"
        let second = "second transcript"
        let secondReachedFallback = expectation(description: "Second paste reached clipboard fallback")
        var restores: [@MainActor () -> Void] = []
        var posted: [String?] = []
        strategies.postUnicodeText = { text in
            if text == second { secondReachedFallback.fulfill() }
            return false
        }
        strategies.postCmdV = { _ in
            posted.append(pasteboard.string(forType: .string))
            return true
        }
        strategies.scheduleClipboardRestore = { _, restore in restores.append(restore) }
        let service = PasteService(strategies: strategies)

        try await service.paste(first)
        let secondPaste = Task { try await service.paste(second) }
        await fulfillment(of: [secondReachedFallback], timeout: 1)
        XCTAssertEqual(posted, [first])
        XCTAssertEqual(pasteboard.string(forType: .string), first)
        XCTAssertEqual(restores.count, 1)

        if let externalCopy {
            pasteboard.clearContents()
            pasteboard.setString(externalCopy, forType: .string)
        }
        while !restores.isEmpty { restores.removeFirst()() }

        try await secondPaste.value
        XCTAssertEqual(posted, [first, second])
        XCTAssertEqual(pasteboard.string(forType: .string), second)
        XCTAssertEqual(restores.count, 1)
        while !restores.isEmpty { restores.removeFirst()() }
        XCTAssertEqual(pasteboard.string(forType: .string), externalCopy ?? "original")
    }

    func testCancelingQueuedClipboardFallbackCompletesDuringFirstGracePeriod() async throws {
        var strategies = makeFailingUnicodeStrategies()
        let pasteboard = strategies.pasteboard
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
        let secondReachedFallback = expectation(description: "Second paste reached clipboard fallback")
        let secondFinished = expectation(description: "Canceled paste finished")
        var restore: (@MainActor () -> Void)?
        var posts = 0
        strategies.postUnicodeText = { text in
            if text == "second" { secondReachedFallback.fulfill() }
            return false
        }
        strategies.postCmdV = { _ in posts += 1; return true }
        strategies.scheduleClipboardRestore = { _, action in restore = action }
        let service = PasteService(strategies: strategies)

        try await service.paste("first")
        let second = Task {
            defer { secondFinished.fulfill() }
            try await service.paste("second")
        }
        await fulfillment(of: [secondReachedFallback], timeout: 1)
        second.cancel()
        await fulfillment(of: [secondFinished], timeout: 1)
        XCTAssertEqual(pasteboard.string(forType: .string), "first")
        try XCTUnwrap(restore)()
        restore = nil
        do {
            try await second.value
            XCTFail("Canceling a queued paste must abort delivery")
        } catch is CancellationError {}
        XCTAssertEqual(posts, 1)
        XCTAssertEqual(pasteboard.string(forType: .string), "original")
    }

    func testQueuedClipboardFallbackRevalidatesDestinationAfterRestore() async throws {
        var strategies = makeFailingUnicodeStrategies()
        let pasteboard = strategies.pasteboard
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
        let secondReachedFallback = expectation(description: "Second paste reached clipboard fallback")
        var frontmost: pid_t = 99
        var restore: (@MainActor () -> Void)?
        var clipboardWrites: [String?] = []
        var postedPIDs: [pid_t] = []
        strategies.frontmostPID = { frontmost }
        strategies.postUnicodeText = { text in
            if text == "second" { secondReachedFallback.fulfill() }
            return false
        }
        strategies.afterClipboardWrite = { clipboardWrites.append(pasteboard.string(forType: .string)) }
        strategies.postCmdV = { _ in postedPIDs.append(frontmost); return true }
        strategies.scheduleClipboardRestore = { _, action in restore = action }
        let service = PasteService(strategies: strategies)

        try await service.paste("first")
        let second = Task { try await service.paste("second", preferPid: 99, pidPostingEnabled: false) }
        await fulfillment(of: [secondReachedFallback], timeout: 1)
        frontmost = 100
        try XCTUnwrap(restore)()
        restore = nil
        do {
            try await second.value
            XCTFail("A queued paste must abort if its destination changed")
        } catch PasteServiceError.frontmostChanged {}
        XCTAssertEqual(clipboardWrites, ["first"])
        XCTAssertEqual(postedPIDs, [99])
        XCTAssertEqual(pasteboard.string(forType: .string), "original")
    }

    /// pasteboard exposure minimization: the AX path never hands the pasteboard to the target app, so the
    /// snapshot restore must be immediate — no grace delay. RED on the pre-fix
    /// code, where every path waits `restoreDelay` (injected 0.3 s here).
    func testAccessibilityPathRestoresImmediately() async throws {
        let pasteboard = makeIsolatedPasteboard()
        pasteboard.clearContents()
        let original = "original-\(UUID().uuidString)"
        pasteboard.setString(original, forType: .string)
        let transcript = "transcript-\(UUID().uuidString)"

        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.postUnicodeText = { _ in false }
        strategies.postCmdV = { _ in false }                                    // Cmd+V fails
        strategies.pasteboard = pasteboard
        strategies.restoreDelay = 0.3                                      // long grace — must NOT apply here
        // Task 5: Tier-1 verified path is now primary; mock it to succeed directly.
        let fakeElement = AXUIElementCreateSystemWide()
        strategies.resolveFocusedElement = { _ in .success(AccessibilityFocusedElementResolution(element: fakeElement, appName: "TestApp", strategy: "test")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .success(AccessibilityFocusedElementResolution(element: fakeElement, appName: "TestApp", strategy: "test")) }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.frontmostPID = { nil }
        strategies.axGetPid = { _ in nil }
        strategies.getElementRole = { _ in "AXTextField" }
        var verifiedValue = ""
        strategies.axSetSelectedText = { _, text in
            verifiedValue = text
            return .success
        }
        strategies.getElementValue = { _ in verifiedValue }
        strategies.setMessagingTimeout = { _, _ in }
        let service = PasteService(strategies: strategies)

        try await service.paste(transcript)

        // No runloop pumping: the restore must already be complete.
        XCTAssertEqual(
            pasteboard.string(forType: .string), original,
            "pasteboard exposure minimization: AX success must restore the clipboard immediately (no grace delay)"
        )
    }

    /// cooperative pasteboard polling: the commit wait must yield the MainActor between polls. A
    /// main-queue sentinel queued before the wait must run *during* it —
    /// impossible while the old usleep loop holds the main thread.
    func testWaitForPasteboardCommitYieldsMainThread() async {
        let pasteboard = makeIsolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("stale", forType: .string)

        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.pasteboard = pasteboard
        let service = PasteService(strategies: strategies)

        // A target changeCount that never arrives → the wait runs its full timeout.
        let unreachableTarget = pasteboard.changeCount + 999
        var sentinelRan = false
        DispatchQueue.main.async { sentinelRan = true }

        let started = Date()
        let committed = await service.clipboard.waitForPasteboardCommit(
            pasteboard: pasteboard,
            targetChangeCount: unreachableTarget,
            timeoutSeconds: 0.1,
            pollIntervalSeconds: 0.005
        )
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertFalse(committed, "unreachable target → timeout")
        XCTAssertGreaterThanOrEqual(elapsed, 0.09, "still bounded by the timeout")
        XCTAssertTrue(sentinelRan,
            "cooperative pasteboard polling: main-queue work must run during the wait (no usleep on the MainActor)")
    }

    /// cooperative pasteboard polling pin: the wait still detects the pasteboard advancing mid-wait.
    /// Sync + runloop pumping: the wait task's MainActor jobs run while the
    /// test pumps. The mid-wait write mirrors writeAndTrackPasteboardState's
    /// shape (clearContents + setString) — on this host clearContents bumps
    /// changeCount synchronously, setString alone may not.
    func testWaitForPasteboardCommitDetectsAdvanceDuringWait() throws {
        let pasteboard = makeIsolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("stale", forType: .string)
        let service = PasteService(strategies: PasteService.PasteStrategies(pasteboard: pasteboard))

        // Let the stale write settle, then target one changeCount beyond it.
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let target = pasteboard.changeCount + 1

        let resultBox = TestBox<Bool>()
        let waitTask = Task { resultBox.value = await service.clipboard.waitForPasteboardCommit(
            pasteboard: pasteboard, targetChangeCount: target,
            timeoutSeconds: 1.0, pollIntervalSeconds: 0.005) }

        // Mid-wait, advance the pasteboard from the main thread.
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        pasteboard.clearContents()
        pasteboard.setString("committed-\(UUID().uuidString)", forType: .string)

        // Pump until the wait finishes (the wait sees the advance mid-poll).
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && resultBox.value == nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(resultBox.value, true,
            "cooperative pasteboard polling: the wait must observe a pasteboard advance that lands mid-wait")
    }

    /// cooperative pasteboard polling: canceling the task mid-wait aborts the polling promptly — the
    /// wait must not run its full timeout after cancellation.
    func testWaitForPasteboardCommitRespondsToCancellation() async throws {
        let pasteboard = makeIsolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("stale", forType: .string)
        let service = PasteService(strategies: PasteService.PasteStrategies(pasteboard: pasteboard))

        // Unreachable target + a long timeout: only cancellation can end this.
        let unreachableTarget = pasteboard.changeCount + 999
        let task = Task { await service.clipboard.waitForPasteboardCommit(
            pasteboard: pasteboard, targetChangeCount: unreachableTarget,
            timeoutSeconds: 5, pollIntervalSeconds: 0.005) }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()

        let started = Date()
        let result = await task.value
        XCTAssertFalse(result, "canceled wait must return false")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0,
            "cooperative pasteboard polling: cancellation must abort the wait promptly, not run the full timeout")
    }

    func testPasteAbortsWhenCanceledAndRestoresClipboard() async throws {
        var strategies = makeFailingUnicodeStrategies()
        let pasteboard = strategies.pasteboard
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
        strategies.postCmdV = { _ in XCTFail("Canceled paste posted Cmd+V"); return true }
        strategies.afterClipboardWrite = {
            XCTAssertEqual(pasteboard.string(forType: .string), "transcript")
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let service = PasteService(strategies: strategies)
        let task = Task { try await service.paste("transcript") }
        do {
            try await task.value
            XCTFail("Cancel after write must abort posting")
        } catch is CancellationError {}
        XCTAssertEqual(pasteboard.string(forType: .string), "original")
    }

    func testTargetSwitchDuringClipboardWaitAbortsAndRestores() async throws {
        var strategies = makeFailingUnicodeStrategies()
        let pasteboard = strategies.pasteboard
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
        var frontmost: pid_t = 99
        var posts = 0
        strategies.frontmostPID = { frontmost }
        strategies.afterClipboardWrite = {
            XCTAssertEqual(pasteboard.string(forType: .string), "private")
            frontmost = 100
        }
        strategies.postCmdV = { _ in posts += 1; return true }
        strategies.postCmdVToPid = { _, _ in posts += 1; return true }
        let service = PasteService(strategies: strategies)
        do {
            try await service.paste("private", preferPid: 99, pidPostingEnabled: true)
            XCTFail("Focus change should abort before a post")
        } catch PasteServiceError.frontmostChanged {}
        XCTAssertEqual(posts, 0)
        XCTAssertEqual(pasteboard.string(forType: .string), "original")
    }

    func testHeldTargetQuitsBeforeRetry() async throws {
        var strategies = makeFailingUnicodeStrategies()
        var posts = 0
        var activations = 0
        strategies.postCmdV = { _ in posts += 1; return true }
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { false })
        let held = PasteService.HeldTranscript(session: UUID(), text: "retained", destination: destination)
        do {
            try await held.deliver(using: PasteService(strategies: strategies)) { _ in
                activations += 1
                return true
            }
            XCTFail("A terminated destination must never receive a paste")
        } catch PasteServiceError.destinationUnavailable {}
        XCTAssertEqual(activations, 0)
        XCTAssertEqual(posts, 0)
        XCTAssertEqual(held.destination?.pid, 42)
        XCTAssertEqual(held.text, "retained")
    }

    func testFailedHeldRetryRetainsOwnerTextAndDestination() async throws {
        var strategies = makeFailingUnicodeStrategies()
        var frontmost: pid_t = 99
        var postedTo: [pid_t] = []
        var attempts: [pid_t] = []
        strategies.frontmostPID = { frontmost }
        strategies.postCmdV = { _ in postedTo.append(frontmost); return postedTo.count == 2 }
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })
        let owner = UUID()
        let held = PasteService.HeldTranscript(session: owner, text: "retained", destination: destination)
        let service = PasteService(strategies: strategies)
        func activate(_ target: PasteService.Destination) async -> Bool {
            attempts.append(target.pid)
            frontmost = target.pid
            return true
        }
        do {
            try await held.deliver(using: service, bringToFront: activate)
            XCTFail("First post was refused")
        } catch PasteServiceError.pasteExecutionFailed {}
        XCTAssertEqual(held.session, owner)
        XCTAssertEqual(held.text, "retained")
        XCTAssertEqual(held.destination?.pid, 42)
        frontmost = 99
        try await held.deliver(using: service, bringToFront: activate)
        XCTAssertEqual(attempts, [42, 42])
        XCTAssertEqual(postedTo, [42, 42])
    }

    // MARK: - record-time paste target capture (captured-element paste + routing)

    func testPasteIntoCapturedElementSucceedsWithoutTouchingPasteboard() async throws {
        let pasteboard = makeIsolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("user-copy-\(UUID().uuidString)", forType: .string)

        let element = AXUIElementCreateSystemWide()
        let insertedElement = TestBox<AXUIElement>()
        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        var document = ""
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.getElementValue = { _ in document }
        strategies.axSetSelectedText = { target, text in
            insertedElement.value = target
            document = text
            return .success
        }
        strategies.pasteboard = pasteboard
        let service = PasteService(strategies: strategies)

        try await service.paste(into: element, text: "transcript-\(UUID().uuidString)")

        XCTAssertNotNil(insertedElement.value, "the captured element must receive the insert")
        XCTAssertTrue(insertedElement.value === element, "insert must target the captured element")
        // The captured path bypasses the pasteboard entirely.
        XCTAssertEqual(
            pasteboard.string(forType: .string)?.hasPrefix("user-copy-"), true,
            "record-time paste target capture: the user's clipboard must be untouched by a captured-element paste"
        )
    }

    func testPasteIntoCapturedElementThrowsOnInsertFailure() async {
        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.axSetSelectedText = { _, _ in .invalidUIElement }
        let service = PasteService(strategies: strategies)

        do {
            try await service.paste(into: AXUIElementCreateSystemWide(), text: "transcript")
            XCTFail("captured-element paste must throw when the insert fails")
        } catch PasteServiceError.pasteExecutionFailed {
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testPasteIntoCapturedElementRequiresTrust() async {
        var insertCalled = false
        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { false }
        strategies.axSetSelectedText = { _, _ in
            insertCalled = true
            return .success
        }
        let service = PasteService(strategies: strategies)

        do {
            try await service.paste(into: AXUIElementCreateSystemWide(), text: "transcript")
            XCTFail("captured-element paste must require AX trust")
        } catch PasteServiceError.accessibilityNotTrusted {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertFalse(insertCalled, "no insert may run without AX trust")
    }

    func testPasteRoutingNoCaptureFallsBackToFrontmost() {
        let element = AXUIElementCreateSystemWide()
        XCTAssertEqual(
            PasteService.PasteRouting.target(capturedPID: nil, capturedElement: element, frontmostPID: 42),
            .frontmost
        )
        XCTAssertEqual(
            PasteService.PasteRouting.target(capturedPID: nil, capturedElement: nil, frontmostPID: 42),
            .frontmost
        )
    }

    func testPasteRoutingSameAppUsesFrontmost() {
        let element = AXUIElementCreateSystemWide()
        XCTAssertEqual(
            PasteService.PasteRouting.target(capturedPID: 7, capturedElement: element, frontmostPID: 7),
            .frontmost
        )
        XCTAssertEqual(
            PasteService.PasteRouting.target(capturedPID: 7, capturedElement: nil, frontmostPID: 7),
            .frontmost
        )
    }

    func testPasteRoutingSwitchedAppTargetsCapturedElement() {
        let element = AXUIElementCreateSystemWide()
        XCTAssertEqual(
            PasteService.PasteRouting.target(capturedPID: 7, capturedElement: element, frontmostPID: 42),
            .capturedElement(element)
        )
    }

    // partial-AX target capture no-op Option A: partial-AX apps yield no element but DO yield a pid —
    // switching away must reactivate-and-paste, not degrade to frontmost-at-paste-time.
    func testPasteRoutingPidOnlySwitchedAppTargetsCapturedApp() {
        XCTAssertEqual(
            PasteService.PasteRouting.target(capturedPID: 7, capturedElement: nil, frontmostPID: 42),
            .capturedApp(7)
        )
    }

    // MARK: K-50 route-conditional settle

    /// Helper forcing the Cmd+V leg (unicode fails) on an isolated pasteboard,
    /// so the user's real clipboard is never touched.
    private func makeFailingUnicodeStrategies() -> PasteService.PasteStrategies {
        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.postUnicodeText = { _ in false }
        strategies.pasteboard = makeIsolatedPasteboard()
        // Task 5: Tier-1 hardening adds a verified AX attempt before global legs.
        // These tests are about the global Cmd+V/PID path, so force the resolver
        // to fail so Tier-1 is skipped (otherwise real AX on the test runner would
        // race the global path and flake). Also neutralize secure/PID checks.
        strategies.resolveFocusedElement = { _ in .failure(AccessibilityFocusResolutionError(reason: "test: force global path")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .failure(AccessibilityFocusResolutionError(reason: "test: force global path")) }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.frontmostPID = { 99 }
        strategies.axGetPid = { _ in nil }
        strategies.getElementRole = { _ in nil }
        strategies.getElementValue = { _ in nil }
        strategies.axSetSelectedText = { _, _ in .cannotComplete }
        return strategies
    }

    func testOnlyFrontmostRouteRequiresSettle() {
        XCTAssertTrue(PasteService.requiresFrontmostSettle(.frontmost))
        let element = AXUIElementCreateSystemWide()
        XCTAssertFalse(PasteService.requiresFrontmostSettle(.capturedElement(element)))
        XCTAssertFalse(PasteService.requiresFrontmostSettle(.capturedApp(42)))
    }

    func testFrontmostSettleDelayAccountsForElapsedTimeSinceKeyUp() {
        XCTAssertEqual(
            PasteService.frontmostSettleDelayMs(target: .frontmost, configuredDelayMs: 80, elapsedSinceKeyUpMs: 30),
            50
        )
        XCTAssertEqual(
            PasteService.frontmostSettleDelayMs(target: .frontmost, configuredDelayMs: 80, elapsedSinceKeyUpMs: 80),
            0
        )
        XCTAssertEqual(
            PasteService.frontmostSettleDelayMs(target: .frontmost, configuredDelayMs: 50, elapsedSinceKeyUpMs: 140),
            0
        )
        let element = AXUIElementCreateSystemWide()
        XCTAssertEqual(
            PasteService.frontmostSettleDelayMs(target: .capturedElement(element), configuredDelayMs: 80, elapsedSinceKeyUpMs: 0),
            0
        )
        XCTAssertEqual(
            PasteService.frontmostSettleDelayMs(target: .capturedApp(42), configuredDelayMs: 80, elapsedSinceKeyUpMs: 0),
            0
        )
    }

    func testUncontendedCmdVFallbackResolvesFocusOnce() async throws {
        // Case 1: focus resolution fails (partial-AX app)
        do {
            var resolveCount = 0
            var strategies = makeFailingUnicodeStrategies()
            strategies.resolveFocusedElement = { _ in
                resolveCount += 1
                return .failure(AccessibilityFocusResolutionError(reason: "no element"))
            }
            strategies.postCmdV = { _ in true }
            let service = PasteService(strategies: strategies)
            try await service.paste("hello", preferPid: 99, pidPostingEnabled: false)
            XCTAssertEqual(resolveCount, 1, "uncontended fallback must resolve focus only once")
        }

        // Case 2: Tier-1 definitively refuses (attributeUnsupported)
        do {
            var resolveCount = 0
            let element = AXUIElementCreateSystemWide()
            var strategies = makeFailingUnicodeStrategies()
            strategies.resolveFocusedElement = { _ in
                resolveCount += 1
                return .success(AccessibilityFocusedElementResolution(element: element, appName: "Editor", strategy: "test"))
            }
            strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
                .success(AccessibilityFocusedElementResolution(element: element, appName: "Editor", strategy: "test"))
            }
            strategies.axGetPid = { _ in 99 }
            strategies.getElementRole = { _ in "AXTextField" }
            strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
            strategies.postCmdV = { _ in true }
            let service = PasteService(strategies: strategies)
            try await service.paste("hello", preferPid: 99, pidPostingEnabled: false)
            XCTAssertEqual(resolveCount, 1, "uncontended Tier-1 refusal fallback must resolve focus only once")
        }
    }

    func testQueuedClipboardFallbackRevalidatesSecureFieldAfterRestore() async throws {
        var strategies = makeFailingUnicodeStrategies()
        let pasteboard = strategies.pasteboard
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
        let element = AXUIElementCreateSystemWide()
        var isSecure = false
        var resolveCount = 0
        let secondReachedFallback = expectation(description: "Second paste reached clipboard fallback")
        var restore: (@MainActor () -> Void)?
        var posts = 0

        strategies.resolveFocusedElement = { _ in
            resolveCount += 1
            return .success(AccessibilityFocusedElementResolution(element: element, appName: "Editor", strategy: "test"))
        }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
            .success(AccessibilityFocusedElementResolution(element: element, appName: "Editor", strategy: "test"))
        }
        strategies.axGetPid = { _ in 99 }
        strategies.getElementRole = { _ in "AXTextField" }
        strategies.getElementSubrole = { _ in isSecure ? kAXSecureTextFieldSubrole : nil }
        strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
        strategies.postUnicodeText = { text in
            if text == "second" { secondReachedFallback.fulfill() }
            return false
        }
        strategies.postCmdV = { _ in posts += 1; return true }
        strategies.scheduleClipboardRestore = { _, action in restore = action }

        let service = PasteService(strategies: strategies)
        try await service.paste("first", preferPid: 99, pidPostingEnabled: false)
        XCTAssertEqual(resolveCount, 1)

        let second = Task { try await service.paste("second", preferPid: 99, pidPostingEnabled: false) }
        await fulfillment(of: [secondReachedFallback], timeout: 1)

        // While queued behind first's grace period, focus moves to a secure field.
        isSecure = true
        try XCTUnwrap(restore)()
        restore = nil

        do {
            try await second.value
            XCTFail("Queued paste must revalidate focus and refuse secure field before touching pasteboard")
        } catch PasteServiceError.secureField {
            // expected
        }
        XCTAssertEqual(resolveCount, 3, "second paste must resolve initially and re-resolve after clipboard wait")
        XCTAssertEqual(posts, 1, "second paste must not post Cmd+V into secure field")
        XCTAssertEqual(pasteboard.string(forType: .string), "original")
    }

    func testSkipDescendantSearchUsesNoCrawlResolverOnPartialAXFrontmost() async throws {
        do {
            var fullResolveCalls = 0
            var noCrawlResolveCalls = 0
            var strategies = makeFailingUnicodeStrategies()
            strategies.restoreDelay = 0
            strategies.resolveFocusedElement = { _ in
                fullResolveCalls += 1
                return .failure(AccessibilityFocusResolutionError(reason: "full walk"))
            }
            strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
                noCrawlResolveCalls += 1
                return .failure(AccessibilityFocusResolutionError(reason: "no crawl"))
            }
            strategies.postCmdV = { _ in true }

            let service = PasteService(strategies: strategies)
            try await service.paste("hello", preferPid: 99, pidPostingEnabled: false, skipDescendantSearch: true)
            XCTAssertEqual(fullResolveCalls, 0)
            XCTAssertEqual(noCrawlResolveCalls, 3)
        }

        do {
            var fullResolveCalls = 0
            var noCrawlResolveCalls = 0
            var strategies = makeFailingUnicodeStrategies()
            strategies.restoreDelay = 0
            strategies.resolveFocusedElement = { _ in
                fullResolveCalls += 1
                return .failure(AccessibilityFocusResolutionError(reason: "full walk"))
            }
            strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
                noCrawlResolveCalls += 1
                return .failure(AccessibilityFocusResolutionError(reason: "no crawl"))
            }
            strategies.postCmdV = { _ in true }

            let service = PasteService(strategies: strategies)
            try await service.paste("hello", preferPid: 99, pidPostingEnabled: false, skipDescendantSearch: false)
            XCTAssertEqual(fullResolveCalls, 1)
            XCTAssertEqual(noCrawlResolveCalls, 2)
        }
    }

    func testPidPostingDisabledGoesStraightToGlobalCmdV() async throws {
        var strategies = makeFailingUnicodeStrategies()
        var pidCalls = 0
        strategies.postCmdVToPid = { _, _ in pidCalls += 1; return true }
        strategies.postCmdV = { _ in true }
        let service = PasteService(strategies: strategies)
        try await service.paste("hello", preferPid: 99, pidPostingEnabled: false)
        XCTAssertEqual(pidCalls, 0)
    }

    func testPidPostingEnabledTargetsPidAndSkipsGlobalPost() async throws {
        var strategies = makeFailingUnicodeStrategies()
        var pidCalls = 0
        var globalCalls = 0
        strategies.postCmdVToPid = { pid, _ in
            pidCalls += 1
            XCTAssertEqual(pid, 99)
            return true
        }
        strategies.postCmdV = { _ in globalCalls += 1; return true }
        let service = PasteService(strategies: strategies)
        try await service.paste("hello", preferPid: 99, pidPostingEnabled: true)
        XCTAssertEqual(pidCalls, 1)
        XCTAssertEqual(globalCalls, 0)
    }

    func testFailedPidPostFallsBackToGlobalCmdVWithSameKey() async throws {
        var strategies = makeFailingUnicodeStrategies()
        var keyCode: CGKeyCode = 47
        var keyReads = 0
        var postedKeys: [CGKeyCode] = []
        strategies.pasteKeyCode = {
            keyReads += 1
            return keyCode
        }
        strategies.postCmdVToPid = { pid, key in
            XCTAssertEqual(pid, 99)
            postedKeys.append(key)
            keyCode = 9
            return false
        }
        strategies.postCmdV = { key in
            postedKeys.append(key)
            return true
        }
        let service = PasteService(strategies: strategies)
        try await service.paste("hello", preferPid: 99, pidPostingEnabled: true)
        XCTAssertEqual(postedKeys, [47, 47])
        XCTAssertEqual(keyReads, 1)
    }

    func testNilPidFallsBackToGlobalCmdV() async throws {
        var strategies = makeFailingUnicodeStrategies()
        var pidCalls = 0
        var globalCalls = 0
        strategies.postCmdVToPid = { _, _ in pidCalls += 1; return true }
        strategies.postCmdV = { _ in globalCalls += 1; return true }
        let service = PasteService(strategies: strategies)
        try await service.paste("hello", preferPid: nil, pidPostingEnabled: true)
        XCTAssertEqual(pidCalls, 0)
        XCTAssertEqual(globalCalls, 1)
    }

    func testShortUnicodeReadsPromisedClipboardOnlyOnFallback() async throws {
        final class Provider: NSObject, NSPasteboardItemDataProvider {
            var reads = 0
            func pasteboard(_ sender: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                reads += 1
                item.setString("original", forType: type)
            }
        }
        for succeeds in [true, false] {
            var strategies = makeFailingUnicodeStrategies()
            let board = strategies.pasteboard
            let provider = Provider()
            let item = NSPasteboardItem()
            item.setDataProvider(provider, forTypes: [.string])
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))
            defer { board.clearContents() }
            strategies.frontmostBundleID = { nil }
            strategies.postUnicodeText = { _ in succeeds }
            strategies.postCmdV = { _ in
                XCTAssertFalse(succeeds)
                XCTAssertEqual(board.string(forType: .string), "short")
                return true
            }
            strategies.restoreDelay = 0
            let service = PasteService(strategies: strategies)
            let snapshot = service.prefetchClipboardSnapshotIfLikelyCmdV(
                textUTF16Count: 5, targetElement: nil, destinationPID: nil
            )
            XCTAssertNil(snapshot)
            try await service.paste("short", preferPid: nil, pidPostingEnabled: false, prefetchedClipboard: snapshot)
            XCTAssertEqual(provider.reads, succeeds ? 0 : 1)
            XCTAssertEqual(board.string(forType: .string), "original")
        }
    }

    func testPrefetchedClipboardSnapshotReusedWhenUnchangedAndDiscardedWhenStale() async throws {
        var strategies = makeFailingUnicodeStrategies()
        let pasteboard = strategies.pasteboard
        pasteboard.clearContents()
        pasteboard.setString("before-prefetch", forType: .string)
        let posted = expectation(description: "cmdV posted")
        strategies.postCmdV = { _ in posted.fulfill(); return true }
        strategies.restoreDelay = 0
        let service = PasteService(strategies: strategies)

        let longText = String(repeating: "a", count: 220)
        let prefetched = try XCTUnwrap(service.prefetchClipboardSnapshotIfLikelyCmdV(
            textUTF16Count: longText.utf16.count,
            targetElement: nil,
            destinationPID: nil
        ))
        XCTAssertNil(service.prefetchClipboardSnapshotIfLikelyCmdV(
            textUTF16Count: 10,
            targetElement: nil,
            destinationPID: nil
        ))

        // Valid prefetch: changeCount unchanged → reused & restored to "before-prefetch".
        try await service.paste(longText, preferPid: nil, pidPostingEnabled: false, prefetchedClipboard: prefetched)
        await fulfillment(of: [posted], timeout: 1.0)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(pasteboard.string(forType: .string), "before-prefetch")

        // Stale prefetch: clipboard mutated afterward → stale snapshot discarded, fresh content preserved.
        pasteboard.clearContents()
        pasteboard.setString("updated-clipboard", forType: .string)
        let posted2 = expectation(description: "cmdV2 posted")
        strategies.postCmdV = { _ in posted2.fulfill(); return true }
        let service2 = PasteService(strategies: strategies)
        try await service2.paste(longText, preferPid: nil, pidPostingEnabled: false, prefetchedClipboard: prefetched)
        await fulfillment(of: [posted2], timeout: 1.0)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(pasteboard.string(forType: .string), "updated-clipboard")
    }

    // MARK: - Proposal 3.1: Same-app target-field guard

    func testSameAppFieldSwitchAfterSettleWaitRefusesUnicodeAndCmdVDelivery() async throws {
        let fieldA = AXUIElementCreateApplication(42)
        let fieldB = AXUIElementCreateApplication(43)
        XCTAssertFalse(CFEqual(fieldA, fieldB))

        for expectedAtStart in [fieldA, nil] as [AXUIElement?] {
            var currentField = fieldA
            var fullResolveCalls = 0
            var noCrawlResolveCalls = 0
            var unicodeCalls = 0
            var cmdVCalls = 0
            let pasteboard = makeIsolatedPasteboard()
            pasteboard.clearContents()
            pasteboard.setString("original", forType: .string)
            let startChangeCount = pasteboard.changeCount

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
            strategies.pasteboard = pasteboard
            var holdingCommand = true
            strategies.activeModifierFlags = { holdingCommand ? .maskCommand : [] }
            strategies.resolveFocusedElement = { _ in
                fullResolveCalls += 1
                return .success(AccessibilityFocusedElementResolution(element: currentField, appName: "Editor", strategy: "test"))
            }
            strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
                noCrawlResolveCalls += 1
                return .success(AccessibilityFocusedElementResolution(element: currentField, appName: "Editor", strategy: "test"))
            }
            strategies.sleepMilliseconds = { _ in
                holdingCommand = false
                // User switches to another field in the same app (same PID 42) during settle wait.
                currentField = fieldB
            }
            strategies.postUnicodeChunk = { _ in
                unicodeCalls += 1
                return true
            }
            strategies.postCmdV = { _ in
                cmdVCalls += 1
                return true
            }

            let service = PasteService(strategies: strategies)
            do {
                try await service.paste(
                    "hello world",
                    preferPid: 42,
                    pidPostingEnabled: false,
                    expectedElement: expectedAtStart,
                    skipDescendantSearch: expectedAtStart == nil,
                    keyEventSettleDelayMs: 40
                )
                XCTFail("Expected frontmostChanged after same-app field switch during settle")
            } catch PasteServiceError.frontmostChanged {}

            XCTAssertEqual(unicodeCalls, 0)
            XCTAssertEqual(cmdVCalls, 0)
            XCTAssertEqual(pasteboard.changeCount, startChangeCount)
            XCTAssertEqual(fullResolveCalls, expectedAtStart == nil ? 0 : 1)
            XCTAssertGreaterThanOrEqual(noCrawlResolveCalls, 1)
        }
    }

    func testSameAppFieldSwitchBeforeCmdVAbortsAndRestoresClipboard() async throws {
        let fieldA = AXUIElementCreateApplication(42)
        let fieldB = AXUIElementCreateApplication(43)
        XCTAssertFalse(CFEqual(fieldA, fieldB))

        var currentField = fieldA
        var cmdVCalls = 0
        var noCrawlResolveCalls = 0
        let pasteboard = makeIsolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)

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
        strategies.pasteboard = pasteboard
        strategies.restoreDelay = 0.2
        strategies.resolveFocusedElement = { _ in
            .success(AccessibilityFocusedElementResolution(element: currentField, appName: "Editor", strategy: "test"))
        }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
            noCrawlResolveCalls += 1
            return .success(AccessibilityFocusedElementResolution(element: currentField, appName: "Editor", strategy: "test"))
        }
        strategies.afterClipboardWrite = {
            currentField = fieldB
        }
        strategies.postCmdV = { _ in
            cmdVCalls += 1
            return true
        }

        let longText = String(repeating: "x", count: 220)
        let service = PasteService(strategies: strategies)
        do {
            try await service.paste(longText, preferPid: 42, pidPostingEnabled: false, expectedElement: fieldA)
            XCTFail("Expected frontmostChanged before Cmd+V when field switched in same app")
        } catch PasteServiceError.frontmostChanged {}

        XCTAssertEqual(cmdVCalls, 0)
        XCTAssertEqual(pasteboard.string(forType: .string), "original")
        XCTAssertGreaterThanOrEqual(noCrawlResolveCalls, 2)
    }

    func testSameAppFieldSwitchBetweenUnicodeBurstsStopsWithDeliveryUnconfirmed() async throws {
        let fieldA = AXUIElementCreateApplication(42)
        let fieldB = AXUIElementCreateApplication(43)
        XCTAssertFalse(CFEqual(fieldA, fieldB))

        var currentField = fieldA
        var sentChunks: [[UInt16]] = []
        var cmdVCalls = 0
        var noCrawlResolveCalls = 0
        let pasteboard = makeIsolatedPasteboard()
        let startChangeCount = pasteboard.changeCount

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
        strategies.pasteboard = pasteboard
        strategies.resolveFocusedElement = { _ in
            .success(AccessibilityFocusedElementResolution(element: currentField, appName: "Editor", strategy: "test"))
        }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
            noCrawlResolveCalls += 1
            return .success(AccessibilityFocusedElementResolution(element: currentField, appName: "Editor", strategy: "test"))
        }
        strategies.postUnicodeChunk = { chunk in
            sentChunks.append(chunk)
            return true
        }
        strategies.sleepMilliseconds = { _ in
            // Switch field in same app between chunk 0 and chunk 1.
            currentField = fieldB
        }
        strategies.postCmdV = { _ in
            cmdVCalls += 1
            return true
        }

        let text = String(repeating: "a", count: 64) + String(repeating: "b", count: 64)
        let service = PasteService(strategies: strategies)
        do {
            try await service.paste(text, preferPid: 42, pidPostingEnabled: false, expectedElement: fieldA)
            XCTFail("Expected deliveryUnconfirmed after mid-burst same-app field switch")
        } catch PasteServiceError.deliveryUnconfirmed {}

        XCTAssertEqual(sentChunks.count, 1, "only chunk 0 may be sent before focus switched")
        XCTAssertEqual(sentChunks[0].count, 64)
        XCTAssertEqual(cmdVCalls, 0, "must not retry via Cmd+V after uncertain partial Unicode write")
        XCTAssertEqual(pasteboard.changeCount, startChangeCount)
        XCTAssertEqual(noCrawlResolveCalls, 2, "must recheck before chunk 0 and before chunk 1 using no-crawl resolver")
    }

    func testSecureFieldSwitchRefusalAfterSettleAndFromUnresolvedInitialTarget() async throws {
        let fieldA = AXUIElementCreateApplication(42)
        let secureField = AXUIElementCreateApplication(43)
        XCTAssertFalse(CFEqual(fieldA, secureField))

        for initialElement in [fieldA, nil] as [AXUIElement?] {
            var currentResolution: AccessibilityFocusedElementResolution? = initialElement.map {
                AccessibilityFocusedElementResolution(element: $0, appName: "Editor", strategy: "test")
            }
            var unicodeCalls = 0
            var cmdVCalls = 0
            let pasteboard = makeIsolatedPasteboard()
            pasteboard.clearContents()
            pasteboard.setString("original", forType: .string)
            let startChangeCount = pasteboard.changeCount

            var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
            strategies.isProcessTrusted = { true }
            strategies.isSecureEventInputEnabled = { false }
            strategies.secureInputOwnerPID = { nil }
            strategies.frontmostPID = { 42 }
            strategies.frontmostBundleID = { nil }
            strategies.axGetPid = { _ in 42 }
            strategies.getElementRole = { _ in "AXTextField" }
            strategies.getElementSubrole = { element in
                CFEqual(element, secureField) ? kAXSecureTextFieldSubrole : nil
            }
            strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
            strategies.pasteboard = pasteboard
            var holdingCommand = true
            strategies.activeModifierFlags = { holdingCommand ? .maskCommand : [] }
            strategies.resolveFocusedElement = { _ in
                if let currentResolution { return .success(currentResolution) }
                return .failure(AccessibilityFocusResolutionError(reason: "unresolved initially"))
            }
            strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
                if let currentResolution { return .success(currentResolution) }
                return .failure(AccessibilityFocusResolutionError(reason: "unresolved initially"))
            }
            strategies.sleepMilliseconds = { _ in
                holdingCommand = false
                currentResolution = AccessibilityFocusedElementResolution(element: secureField, appName: "Editor", strategy: "test")
            }
            strategies.postUnicodeChunk = { _ in
                unicodeCalls += 1
                return true
            }
            strategies.postCmdV = { _ in
                cmdVCalls += 1
                return true
            }

            let service = PasteService(strategies: strategies)
            do {
                try await service.paste(
                    "secret payload",
                    preferPid: 42,
                    pidPostingEnabled: false,
                    expectedElement: initialElement,
                    skipDescendantSearch: initialElement == nil,
                    keyEventSettleDelayMs: 40
                )
                XCTFail("Expected secureField refusal when focus moves to secure field")
            } catch PasteServiceError.secureField {}

            XCTAssertEqual(unicodeCalls, 0)
            XCTAssertEqual(cmdVCalls, 0)
            XCTAssertEqual(pasteboard.changeCount, startChangeCount)
        }
    }

    func testSecureFieldSwitchBetweenUnicodeBurstsStopsWithDeliveryUnconfirmed() async throws {
        let fieldA = AXUIElementCreateApplication(42)
        let secureField = AXUIElementCreateApplication(43)
        var currentField = fieldA
        var sentChunks: [[UInt16]] = []
        var cmdVCalls = 0

        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.frontmostPID = { 42 }
        strategies.frontmostBundleID = { nil }
        strategies.axGetPid = { _ in 42 }
        strategies.getElementRole = { _ in "AXTextField" }
        strategies.getElementSubrole = { element in
            CFEqual(element, secureField) ? kAXSecureTextFieldSubrole : nil
        }
        strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
        strategies.pasteboard = makeIsolatedPasteboard()
        strategies.resolveFocusedElement = { _ in
            .success(AccessibilityFocusedElementResolution(element: currentField, appName: "Editor", strategy: "test"))
        }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
            .success(AccessibilityFocusedElementResolution(element: currentField, appName: "Editor", strategy: "test"))
        }
        strategies.postUnicodeChunk = { chunk in
            sentChunks.append(chunk)
            return true
        }
        strategies.sleepMilliseconds = { _ in
            currentField = secureField
        }
        strategies.postCmdV = { _ in
            cmdVCalls += 1
            return true
        }

        let text = String(repeating: "a", count: 64) + String(repeating: "b", count: 64)
        do {
            try await PasteService(strategies: strategies).paste(text, preferPid: 42, pidPostingEnabled: false, expectedElement: fieldA)
            XCTFail("Expected deliveryUnconfirmed when focus switches to secure field mid-burst")
        } catch PasteServiceError.deliveryUnconfirmed {}

        XCTAssertEqual(sentChunks.count, 1)
        XCTAssertEqual(cmdVCalls, 0)
    }

    func testUnresolvedInitialTargetPreservesPartialAXUnicodeFallbackWithoutDescendantCrawl() async throws {
        var fullResolveCalls = 0
        var noCrawlResolveCalls = 0
        var sentChunks: [[UInt16]] = []

        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.frontmostPID = { 42 }
        strategies.frontmostBundleID = { nil }
        strategies.pasteboard = makeIsolatedPasteboard()
        strategies.resolveFocusedElement = { _ in
            fullResolveCalls += 1
            return .failure(AccessibilityFocusResolutionError(reason: "partial AX"))
        }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
            noCrawlResolveCalls += 1
            return .failure(AccessibilityFocusResolutionError(reason: "partial AX"))
        }
        strategies.postUnicodeChunk = { chunk in
            sentChunks.append(chunk)
            return true
        }
        strategies.sleepMilliseconds = { _ in }

        let text = String(repeating: "a", count: 64) + String(repeating: "b", count: 64)
        try await PasteService(strategies: strategies).paste(
            text,
            preferPid: 42,
            pidPostingEnabled: false,
            expectedElement: nil,
            skipDescendantSearch: true
        )

        XCTAssertEqual(sentChunks.count, 2)
        XCTAssertEqual(fullResolveCalls, 0, "must never run 50ms descendant crawl when target was unresolved")
        XCTAssertEqual(noCrawlResolveCalls, 3, "initial + before chunk 0 + before chunk 1")
    }

    func testAXRecheckLatencyProbeP50P95() {
        let app = NSWorkspace.shared.frontmostApplication ?? NSRunningApplication.current
        let expectedElement = try? AccessibilityFocusResolver.resolveFocusedElement(
            frontmostApp: app,
            allowDescendantSearch: false
        ).get().element

        var samplesMs: [Double] = []
        samplesMs.reserveCapacity(50)
        var resolvedCount = 0
        for _ in 0..<50 {
            let start = CFAbsoluteTimeGetCurrent()
            _ = SecureInput.isSecureEventInputEnabled()
            _ = SecureInput.secureInputOwnerPID()
            if case .success(let resolution) = AccessibilityFocusResolver.resolveFocusedElement(
                frontmostApp: app,
                allowDescendantSearch: false
            ) {
                resolvedCount += 1
                var subroleRef: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(resolution.element, kAXSubroleAttribute as CFString, &subroleRef)
                var pid: pid_t = 0
                _ = AXUIElementGetPid(resolution.element, &pid)
                if let expectedElement {
                    _ = CFEqual(expectedElement, resolution.element)
                }
            }
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            samplesMs.append(elapsedMs)
        }

        let sorted = samplesMs.sorted()
        let p50 = sorted[sorted.count / 2]
        let p95Index = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))
        let p95 = sorted[p95Index]
        print(String(format: "AX_RECHECK_LATENCY samples=%d trusted=%@ resolved=%d p50_ms=%.4f p95_ms=%.4f",
                     sorted.count, AXIsProcessTrusted() ? "true" : "false", resolvedCount, p50, p95))
        XCTAssertGreaterThanOrEqual(p50, 0)
        XCTAssertGreaterThanOrEqual(p95, p50)
    }

    // MARK: - Proposal 3.2: Incomplete / oversized clipboard snapshot protection

    func testDefaultMaxSnapshotBytesIs25MiB() {
        XCTAssertEqual(PasteService.defaultMaxSnapshotBytes, 25 * 1024 * 1024)
    }

    func testNilDataProviderRepresentationAbortsCmdVWithoutClobberingClipboard() async {
        final class NilProvider: NSObject, NSPasteboardItemDataProvider {
            var reads = 0
            func pasteboard(_ sender: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                reads += 1
                // Deliberately fail to materialize data -> item.data(forType:) returns nil.
            }
        }

        var strategies = makeFailingUnicodeStrategies()
        let pasteboard = strategies.pasteboard
        let provider = NilProvider()
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.string])
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))
        defer { pasteboard.clearContents() }

        let beforeChangeCount = pasteboard.changeCount
        var cmdVPosts = 0
        strategies.postCmdV = { _ in cmdVPosts += 1; return true }
        let service = PasteService(strategies: strategies)

        do {
            try await service.paste("transcript-must-hold", preferPid: 99, pidPostingEnabled: false)
            XCTFail("Cmd+V fallback must refuse when clipboard representation returns nil")
        } catch PasteServiceError.clipboardSnapshotUnsafe(.missingRepresentationData) {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertEqual(provider.reads, 1)
        XCTAssertEqual(cmdVPosts, 0)
        XCTAssertEqual(pasteboard.changeCount, beforeChangeCount)
    }

    func testPartialMultiTypeItemWithNilRepresentationAbortsWithoutClobberingClipboard() async {
        final class NilRTFProvider: NSObject, NSPasteboardItemDataProvider {
            func pasteboard(_ sender: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                // Only omit .rtf; .string is already populated directly on the item.
            }
        }

        var strategies = makeFailingUnicodeStrategies()
        let pasteboard = strategies.pasteboard
        let provider = NilRTFProvider()
        let item = NSPasteboardItem()
        item.setString("keep-me", forType: .string)
        item.setDataProvider(provider, forTypes: [.rtf])
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))
        defer { pasteboard.clearContents() }

        let beforeChangeCount = pasteboard.changeCount
        var cmdVPosts = 0
        strategies.postCmdV = { _ in cmdVPosts += 1; return true }
        let service = PasteService(strategies: strategies)

        do {
            try await service.paste("transcript", preferPid: 99, pidPostingEnabled: false)
            XCTFail("Partial snapshot with nil secondary representation must abort")
        } catch PasteServiceError.clipboardSnapshotUnsafe(.missingRepresentationData) {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertEqual(cmdVPosts, 0)
        XCTAssertEqual(pasteboard.changeCount, beforeChangeCount)
        XCTAssertEqual(pasteboard.string(forType: .string), "keep-me")
    }

    func testPromisedFilePasteboardTypesAbortBeforeMaterialization() async {
        final class CountingProvider: NSObject, NSPasteboardItemDataProvider {
            var reads = 0
            func pasteboard(_ sender: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                reads += 1
                item.setString("should-not-read", forType: type)
            }
        }

        let promisedTypes = [
            NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"),
            NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-content-type"),
            NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData")
        ]

        for promisedType in promisedTypes {
            var strategies = makeFailingUnicodeStrategies()
            let pasteboard = strategies.pasteboard
            let provider = CountingProvider()
            let item = NSPasteboardItem()
            item.setString("keep-text", forType: .string)
            item.setDataProvider(provider, forTypes: [promisedType])
            pasteboard.clearContents()
            XCTAssertTrue(pasteboard.writeObjects([item]))
            defer { pasteboard.clearContents() }

            let beforeChangeCount = pasteboard.changeCount
            var cmdVPosts = 0
            strategies.postCmdV = { _ in cmdVPosts += 1; return true }
            let service = PasteService(strategies: strategies)

            XCTAssertEqual(service.capturePasteboardSnapshot(), .failure(.promisedRepresentation))
            XCTAssertEqual(provider.reads, 0, "promised file types must be rejected before materializing")

            do {
                try await service.paste("transcript", preferPid: 99, pidPostingEnabled: false)
                XCTFail("Promised file clipboard must block Cmd+V overwrite")
            } catch PasteServiceError.clipboardSnapshotUnsafe(.promisedRepresentation) {
                // expected
            } catch {
                XCTFail("unexpected error: \(error)")
            }

            XCTAssertEqual(provider.reads, 0)
            XCTAssertEqual(cmdVPosts, 0)
            XCTAssertEqual(pasteboard.changeCount, beforeChangeCount)
            XCTAssertEqual(pasteboard.string(forType: .string), "keep-text")
        }
    }

    func testByteCapExceededAbortsCmdVWithoutClobberingClipboard() async {
        var strategies = makeFailingUnicodeStrategies()
        strategies.maxClipboardSnapshotBytes = 256
        let pasteboard = strategies.pasteboard
        let largePayload = String(repeating: "X", count: 512)
        pasteboard.clearContents()
        pasteboard.setString(largePayload, forType: .string)
        defer { pasteboard.clearContents() }

        let beforeChangeCount = pasteboard.changeCount
        var cmdVPosts = 0
        strategies.postCmdV = { _ in cmdVPosts += 1; return true }
        let service = PasteService(strategies: strategies)

        do {
            try await service.paste("transcript", preferPid: 99, pidPostingEnabled: false)
            XCTFail("Over-budget clipboard must abort Cmd+V fallback")
        } catch PasteServiceError.clipboardSnapshotUnsafe(.byteLimitExceeded(let limit, let observed)) {
            XCTAssertEqual(limit, 256)
            XCTAssertEqual(observed, 512)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertEqual(cmdVPosts, 0)
        XCTAssertEqual(pasteboard.changeCount, beforeChangeCount)
        XCTAssertEqual(pasteboard.string(forType: .string), largePayload)
    }

    func testByteCapStopsReadingSubsequentItemsOnceExceeded() {
        final class ThirdItemProvider: NSObject, NSPasteboardItemDataProvider {
            var reads = 0
            func pasteboard(_ sender: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                reads += 1
                item.setString("third-item", forType: type)
            }
        }

        var strategies = makeFailingUnicodeStrategies()
        strategies.maxClipboardSnapshotBytes = 100
        let pasteboard = strategies.pasteboard

        let item1 = NSPasteboardItem()
        item1.setString(String(repeating: "a", count: 60), forType: .string)
        let item2 = NSPasteboardItem()
        item2.setString(String(repeating: "b", count: 60), forType: .string)
        let thirdProvider = ThirdItemProvider()
        let item3 = NSPasteboardItem()
        item3.setDataProvider(thirdProvider, forTypes: [.string])

        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item1, item2, item3]))
        defer { pasteboard.clearContents() }

        let service = PasteService(strategies: strategies)
        let result = service.capturePasteboardSnapshot()
        XCTAssertEqual(result, .failure(.byteLimitExceeded(limitBytes: 100, observedBytes: 120)))
        XCTAssertEqual(thirdProvider.reads, 0, "snapshot must abort before reading items past the byte limit")
    }

    func testPrefetchedOverLimitSnapshotBlocksCmdVWithoutReReading() async {
        final class CountingLargeProvider: NSObject, NSPasteboardItemDataProvider {
            var reads = 0
            func pasteboard(_ sender: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                reads += 1
                item.setString(String(repeating: "z", count: 150), forType: type)
            }
        }

        var strategies = makeFailingUnicodeStrategies()
        strategies.maxClipboardSnapshotBytes = 100
        let pasteboard = strategies.pasteboard
        let provider = CountingLargeProvider()
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.string])
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))
        defer { pasteboard.clearContents() }

        var cmdVPosts = 0
        strategies.postCmdV = { _ in cmdVPosts += 1; return true }
        let service = PasteService(strategies: strategies)
        let longText = String(repeating: "t", count: 220)

        let prefetched = service.prefetchClipboardSnapshotIfLikelyCmdV(
            textUTF16Count: longText.utf16.count,
            targetElement: nil,
            destinationPID: nil
        )
        XCTAssertNotNil(prefetched)
        XCTAssertEqual(provider.reads, 1)

        do {
            try await service.paste(longText, preferPid: 99, pidPostingEnabled: false, prefetchedClipboard: prefetched)
            XCTFail("Prefetched over-limit snapshot must still block Cmd+V")
        } catch PasteServiceError.clipboardSnapshotUnsafe(.byteLimitExceeded(let limit, let observed)) {
            XCTAssertEqual(limit, 100)
            XCTAssertEqual(observed, 150)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertEqual(provider.reads, 1, "cached snapshot failure should avoid re-reading unchanged oversized clipboard")
        XCTAssertEqual(cmdVPosts, 0)
    }

    func testTier1AXAndUnicodeSucceedWithoutTouchingIncompleteOrOversizedClipboard() async throws {
        final class GuardedProvider: NSObject, NSPasteboardItemDataProvider {
            var reads = 0
            func pasteboard(_ sender: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                reads += 1
                item.setString(String(repeating: "big", count: 100), forType: type)
            }
        }

        // 1. Tier-1 AX delivery leaves promised/oversized clipboard untouched.
        do {
            let pasteboard = makeIsolatedPasteboard()
            let provider = GuardedProvider()
            let item = NSPasteboardItem()
            item.setDataProvider(provider, forTypes: [.string, NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url")])
            pasteboard.clearContents()
            XCTAssertTrue(pasteboard.writeObjects([item]))
            defer { pasteboard.clearContents() }
            let beforeChangeCount = pasteboard.changeCount

            let fakeElement = AXUIElementCreateSystemWide()
            var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
            strategies.isProcessTrusted = { true }
            strategies.pasteboard = pasteboard
            strategies.maxClipboardSnapshotBytes = 10
            strategies.resolveFocusedElement = { _ in
                .success(AccessibilityFocusedElementResolution(element: fakeElement, appName: "Editor", strategy: "test"))
            }
            strategies.isSecureEventInputEnabled = { false }
            strategies.secureInputOwnerPID = { nil }
            strategies.frontmostPID = { 42 }
            strategies.axGetPid = { _ in 42 }
            strategies.getElementRole = { _ in "AXTextField" }
            var document = ""
            strategies.axSetSelectedText = { _, text in document = text; return .success }
            strategies.getElementValue = { _ in document }

            let service = PasteService(strategies: strategies)
            try await service.paste("ax-delivered", preferPid: 42, pidPostingEnabled: false)
            XCTAssertEqual(document, "ax-delivered")
            XCTAssertEqual(provider.reads, 0)
            XCTAssertEqual(pasteboard.changeCount, beforeChangeCount)
        }

        // 2. CGEvent Unicode delivery leaves promised/oversized clipboard untouched.
        do {
            let pasteboard = makeIsolatedPasteboard()
            let provider = GuardedProvider()
            let item = NSPasteboardItem()
            item.setDataProvider(provider, forTypes: [.string, NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url")])
            pasteboard.clearContents()
            XCTAssertTrue(pasteboard.writeObjects([item]))
            defer { pasteboard.clearContents() }
            let beforeChangeCount = pasteboard.changeCount

            var postedUnicode: [String] = []
            var strategies = makeFailingUnicodeStrategies()
            strategies.pasteboard = pasteboard
            strategies.maxClipboardSnapshotBytes = 10
            strategies.postUnicodeText = { postedUnicode.append($0); return true }
            strategies.postCmdV = { _ in XCTFail("Unicode success must not fall back to Cmd+V"); return false }

            let service = PasteService(strategies: strategies)
            try await service.paste("unicode-delivered", preferPid: 99, pidPostingEnabled: false)
            XCTAssertEqual(postedUnicode, ["unicode-delivered"])
            XCTAssertEqual(provider.reads, 0)
            XCTAssertEqual(pasteboard.changeCount, beforeChangeCount)
        }
    }

    func testRestoreFailureReleasesClipboardOwnershipWithoutCorruptingState() async throws {
        var strategies = makeFailingUnicodeStrategies()
        let pasteboard = strategies.pasteboard
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
        defer { pasteboard.clearContents() }

        var shouldFailWrite = true
        var writeAttempts = 0
        strategies.restoreDelay = 0
        strategies.postCmdV = { _ in true }
        strategies.writePasteboardObjects = { pb, objects in
            writeAttempts += 1
            if shouldFailWrite { return false }
            return pb.writeObjects(objects)
        }
        let service = PasteService(strategies: strategies)

        try await service.paste("first", preferPid: 99, pidPostingEnabled: false)
        XCTAssertEqual(writeAttempts, 1)

        // Subsequent paste must not deadlock on clipboardInUse and can restore normally once writes succeed.
        pasteboard.clearContents()
        pasteboard.setString("second-original", forType: .string)
        shouldFailWrite = false
        try await service.paste("second", preferPid: 99, pidPostingEnabled: false)
        XCTAssertEqual(writeAttempts, 2)
        XCTAssertEqual(pasteboard.string(forType: .string), "second-original")
    }

    func testIncompleteSnapshotRefusesToClearClipboardInRestore() {
        final class NilProvider: NSObject, NSPasteboardItemDataProvider {
            func pasteboard(_ sender: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {}
        }

        let pasteboard = makeIsolatedPasteboard()
        let item = NSPasteboardItem()
        item.setString("keep-me", forType: .string)
        item.setDataProvider(NilProvider(), forTypes: [.rtf])
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([item]))
        defer { pasteboard.clearContents() }

        let snapshot = PasteService.PasteboardSnapshot(pasteboard: pasteboard)
        XCTAssertFalse(snapshot.isComplete)
        XCTAssertFalse(snapshot.restore(to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "keep-me")
    }

    func testRestoreSkippedWhenChangeCountChangedEvenWithIdenticalContent() throws {
        let pasteboard = makeIsolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
        defer { pasteboard.clearContents() }
        let snapshot = PasteService.PasteboardSnapshot(pasteboard: pasteboard)

        let service = PasteService(strategies: PasteService.PasteStrategies(
            pasteboard: pasteboard, restoreDelay: 0))
        let inserted = try service.clipboard.writeAndTrackPasteboardState(pasteboard: pasteboard, text: "same-text", snapshot: snapshot)

        // Another app copies the exact same text, advancing changeCount.
        pasteboard.clearContents()
        pasteboard.setString("same-text", forType: .string)

        let completionRan = expectation(description: "restore completion ran")
        service.clipboard.restoreClipboardIfNeeded(snapshot, insertedState: inserted, outcome: .cmdV) {
            completionRan.fulfill()
        }
        wait(for: [completionRan], timeout: 1.0)
        XCTAssertEqual(pasteboard.string(forType: .string), "same-text")
    }

    func testRestoreSkippedWhenContentDiffersEvenIfChangeCountMatches() {
        let pasteboard = makeIsolatedPasteboard()
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
        defer { pasteboard.clearContents() }
        let snapshot = PasteService.PasteboardSnapshot(pasteboard: pasteboard)

        let service = PasteService(strategies: PasteService.PasteStrategies(
            pasteboard: pasteboard, restoreDelay: 0))
        pasteboard.clearContents()
        pasteboard.setString("actual-clipboard-text", forType: .string)
        let mismatchedExpected = ClipboardTransaction.InsertedPasteboardState(
            text: "different-expected-text",
            changeCount: pasteboard.changeCount
        )

        let completionRan = expectation(description: "restore completion ran")
        service.clipboard.restoreClipboardIfNeeded(snapshot, insertedState: mismatchedExpected, outcome: .cmdV) {
            completionRan.fulfill()
        }
        wait(for: [completionRan], timeout: 1.0)
        XCTAssertEqual(pasteboard.string(forType: .string), "actual-clipboard-text")
    }

    func testRecheckFocusForDeliveryFallsBackToCustomResolveFocusedElementWithoutCallingLiveWorker() async throws {
        let workerResolveCalls = OSAllocatedUnfairLock(initialState: 0)
        var backend = AccessibilityWorker.Backend()
        backend.resolveFocusedElement = { _, _ in
            workerResolveCalls.withLock { $0 += 1 }
            return .success(AccessibilityFocusedElementResolution(
                element: AXUIElementCreateSystemWide(),
                appName: "OtherApp",
                strategy: "poison"
            ))
        }
        backend.elementPid = { _ in 999 }
        backend.elementRole = { _ in "AXTextField" }
        backend.elementSubrole = { _ in nil }
        let poisonWorker = AccessibilityWorker(backend: backend, queueLabel: "PasteServiceTests.poisonWorker")

        var posted: [String] = []
        var strategies = PasteService.PasteStrategies(activeModifierFlags: { [] })
        strategies.accessibilityWorker = poisonWorker
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.activeModifierFlags = { [] }
        strategies.frontmostPID = { 42 }
        strategies.frontmostBundleID = { nil }
        strategies.resolveFocusedElement = { _ in
            .failure(AccessibilityFocusResolutionError(reason: "mocked unresolved"))
        }
        // Intentionally leave resolveFocusedElementWithoutDescendantSearch == nil
        strategies.postUnicodeText = {
            posted.append($0)
            return true
        }

        let service = PasteService(strategies: strategies)
        try await service.paste("hello", preferPid: 42, pidPostingEnabled: false)

        XCTAssertEqual(posted, ["hello"])
        XCTAssertEqual(workerResolveCalls.withLock { $0 }, 0)
    }
}

/// Mutable box so a Task closure can hand a result back to a sync test
/// without tripping Swift 6's captured-var concurrency rules.
private final class TestBox<T> {
    var value: T?
}
