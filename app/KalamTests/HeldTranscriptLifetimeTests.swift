import AppKit
import os
import SwiftUI
import XCTest
@testable import Kalam_test

@MainActor
final class HeldTranscriptLifetimeTests: XCTestCase {
    func testFiveMinuteDeadlineWinsEvenIfExpiryTaskHasNotRun() throws {
        let start = ContinuousClock.now
        let time = OSAllocatedUnfairLock(initialState: start)
        let clock = SessionClock(now: { time.withLock { $0 } })
        let vault = HeldTranscriptVault(distributed: NotificationCenter(), workspace: NotificationCenter(),
                                        clock: clock)
        let held = PasteService.HeldTranscript(session: UUID(), text: "fixture", destination: nil)
        XCTAssertTrue(vault.park(held, afterSecurityEpoch: 0))
        time.withLock { $0 = start + .seconds(300) - .nanoseconds(1) }
        let retry = try XCTUnwrap(vault.beginDelivery())
        vault.retryFailed(CancellationError(), attempt: retry)
        time.withLock { $0 += .seconds(300) }
        XCTAssertNil(vault.beginDelivery())
        XCTAssertNil(vault.heldTranscript)
        XCTAssertNil(vault.heldDeliveryID)
    }

    func testRetryCannotBeatAnAlreadyExpiredTimerOnTheSameActorTurn() {
        let runtime = DictationRuntime(paster: makeFailingPaster(), heldTranscriptTimeout: .zero,
                                       distributedNotificationCenter: NotificationCenter(),
                                       workspaceNotificationCenter: NotificationCenter())
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })
        _ = holdTranscriptViaSupersededASR(runtime: runtime, text: "fixture", destination: destination)
        XCTAssertTrue(runtime.hasHeldTranscript)
        // Don't yield to the expiry task. The runtime must clear the notice
        // and refuse to launch a delivery task in this same actor turn.
        runtime.pasteHeldTranscript()
        XCTAssertFalse(runtime.hasHeldTranscript)
        XCTAssertFalse(runtime.overlay.isShowingHeldTranscriptForTesting)
        XCTAssertNil(runtime.heldDeliveryForTesting)
    }

    func testLateSameSessionWarningDoesNotRestartExpiryDuringRetry() {
        let vault = HeldTranscriptVault(distributed: NotificationCenter(), workspace: NotificationCenter())
        var held = PasteService.HeldTranscript(session: UUID(), text: "held", destination: nil)
        XCTAssertTrue(vault.park(held, afterSecurityEpoch: 0))
        guard let old = vault.beginDelivery() else { return XCTFail() }
        XCTAssertNil(vault.beginDelivery())
        let generation = vault.heldTranscriptGeneration
        held.holdReason = .deliveryUnconfirmed
        XCTAssertFalse(vault.park(held, afterSecurityEpoch: 0))
        XCTAssertEqual(vault.heldTranscriptGeneration, generation)
        XCTAssertEqual(vault.heldTranscript?.holdReason, .deliveryUnconfirmed)
        vault.clear()
        XCTAssertNil(vault.heldDeliveryID)
        XCTAssertTrue(vault.park(held, afterSecurityEpoch: 0))
        guard let current = vault.beginDelivery() else { return XCTFail() }
        let replacementGeneration = vault.heldTranscriptGeneration
        vault.retryFailed(CancellationError(), attempt: old)
        vault.finishDelivery(old)
        XCTAssertEqual(vault.heldDeliveryID, current)
        XCTAssertEqual(vault.heldTranscriptGeneration, replacementGeneration)
        vault.retryFailed(CancellationError(), attempt: current)
        XCTAssertNil(vault.heldDeliveryID)
        XCTAssertEqual(vault.heldTranscript?.holdReason, .deliveryUnconfirmed)
    }

    func testVaultRejectsLateParkingAfterSleepEvenAfterAnotherSessionStarts() {
        let center = NotificationCenter()
        let vault = HeldTranscriptVault(distributed: center, workspace: center)
        let before = vault.securityEpoch
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        let current = PasteService.HeldTranscript(session: UUID(), text: "new", destination: nil)
        XCTAssertTrue(vault.park(current, afterSecurityEpoch: vault.securityEpoch))
        XCTAssertFalse(vault.park(.init(session: UUID(), text: "late", destination: nil), afterSecurityEpoch: before))
        XCTAssertEqual(vault.heldTranscript?.session, current.session)
    }

    func testRevokedSessionCannotDeliverFromUncancelledCallback() async {
        let center = NotificationCenter()
        var posts = 0
        let runtime = DictationRuntime(paster: makeRecordingPaster { _ in posts += 1 },
            distributedNotificationCenter: center, workspaceNotificationCenter: center,
            defaults: makeDefaults(escapeCancels: true))
        let dest = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })
        let revoked = runtime.beginDictationForTesting(phase: .transcribing)
        XCTAssertTrue(runtime.acceptTranscribedText("fixture", session: revoked, destination: dest))
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        await runtime.deliverTranscriptForTesting("fixture", session: revoked, destination: dest)
        XCTAssertEqual(posts, 0)
        let next = runtime.beginDictationForTesting(phase: .transcribing)
        XCTAssertTrue(runtime.acceptTranscribedText("next", session: next, destination: dest))
        await runtime.deliverTranscriptForTesting("next", session: next, destination: dest)
        XCTAssertEqual(posts, 1)
        XCTAssertFalse(runtime.hasHeldTranscript)
    }


    func testLockDuringClipboardCommitCancelsPostAndRespectsNewClipboardOwner() async throws {
        for replaced in [true, false] {
            let board = NSPasteboard(name: .init("LockTests.\(UUID().uuidString)"))
            defer { board.releaseGlobally() }
            board.clearContents()
            board.setString("prior", forType: .string)
            var resume: CheckedContinuation<Void, Never>?
            var s = interruptedPasteStrategies(board)
            s.afterClipboardWrite = { await withCheckedContinuation { resume = $0 } }
            let center = NotificationCenter()
            let runtime = DictationRuntime(paster: PasteService(strategies: s), distributedNotificationCenter: center,
                workspaceNotificationCenter: center, defaults: makeDefaults(escapeCancels: true))
            let dest = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })
            let id = runtime.beginDictationForTesting(phase: .transcribing)
            XCTAssertTrue(runtime.acceptTranscribedText("fixture", session: id, destination: dest))
            let task = Task { @MainActor in
                await runtime.deliverTranscriptForTesting("fixture", session: id, destination: dest)
            }
            runtime.setDictationWorkForTesting(session: id, transcription: task)
            try await waitUntil { resume != nil }
            XCTAssertEqual(board.string(forType: .string), "fixture")
            center.post(name: SessionRecoveryPolicy.HeldTranscriptLifetime.screenLockedNotificationName, object: nil)
            if replaced {
                board.clearContents()
                board.setString("new", forType: .string)
            }
            try XCTUnwrap(resume).resume()
            await task.value
            XCTAssertTrue(task.isCancelled)
            XCTAssertNil(runtime.dictationStateForTesting.phase)
            XCTAssertFalse(runtime.hasHeldTranscript)
            XCTAssertFalse(runtime.overlay.isShowingHeldTranscriptForTesting)
            XCTAssertEqual(board.string(forType: .string), replaced ? "new" : "prior")
        }
    }


    func testInterruptedSessionsRespectClipboardOwnershipAcrossRecordings() async throws {
        let board = NSPasteboard(name: .init("Interruptions.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let center = NotificationCenter()
        let boundaries = [
            SessionRecoveryPolicy.HeldTranscriptLifetime.screenLockedNotificationName,
            NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ]
        // A new owner can copy even the exact text we wrote.
        let owners: [String?] = [nil, "external", "fixture"]
        var writes = 0
        var strategies = interruptedPasteStrategies(board)
        strategies.afterClipboardWrite = {
            let index = writes
            writes += 1
            center.post(name: boundaries[(index / owners.count) % boundaries.count], object: nil)
            if let external = owners[index % owners.count] {
                board.clearContents()
                XCTAssertTrue(board.setString(external, forType: .string))
            }
        }
        let runtime = DictationRuntime(
            paster: PasteService(strategies: strategies),
            distributedNotificationCenter: center, workspaceNotificationCenter: center,
            defaults: makeDefaults(escapeCancels: true)
        )
        defer { runtime.terminate() }
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })
        var previous: SessionID?
        for index in 0..<(2 * boundaries.count * owners.count) {
            board.clearContents()
            XCTAssertTrue(board.setString("prior", forType: .string))
            let id = runtime.beginDictationForTesting(phase: .transcribing)
            let transcribing = try XCTUnwrap(runtime.overlayWatchdogForTesting)
            if let previous {
                XCTAssertFalse(runtime.acceptTranscribedText("late", session: previous, destination: destination))
            }
            XCTAssertTrue(runtime.acceptTranscribedText("fixture", session: id, destination: destination))
            let inserting = try XCTUnwrap(runtime.overlayWatchdogForTesting)
            let delivery = Task { @MainActor in
                await runtime.deliverTranscriptForTesting("fixture", session: id, destination: destination)
            }
            runtime.setDictationWorkForTesting(session: id, transcription: delivery)
            await delivery.value
            XCTAssertTrue(delivery.isCancelled)
            XCTAssertTrue(transcribing.isCancelled)
            XCTAssertTrue(inserting.isCancelled)
            XCTAssertEqual(writes, index + 1)
            XCTAssertEqual(board.string(forType: .string), owners[index % owners.count] ?? "prior")
            XCTAssertNil(runtime.dictationStateForTesting.phase)
            XCTAssertNil(runtime.overlayWatchdogForTesting)
            XCTAssertFalse(runtime.hasHeldTranscript)
            XCTAssertFalse(runtime.hasPendingPreservationForTesting)
            previous = id
        }
    }

    func testSecurityBoundaryDiscardsInsertingAndLateResults() async throws {
        for name in [SessionRecoveryPolicy.HeldTranscriptLifetime.screenLockedNotificationName,
                     NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            for success in [true, false] {
                let center = NotificationCenter()
                let runtime = DictationRuntime(paster: makeFailingPaster(), distributedNotificationCenter: center,
                    workspaceNotificationCenter: center, defaults: makeDefaults(escapeCancels: true))
                let dest = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })
                let id = runtime.beginDictationForTesting(phase: .transcribing)
                XCTAssertTrue(runtime.acceptTranscribedText("fixture", session: id, destination: dest))
                var resume: CheckedContinuation<Void, Never>?
                let work = Task { @MainActor in
                    await withCheckedContinuation { resume = $0 }
                    if success {
                        _ = runtime.acceptTranscribedText("late", session: id, destination: dest)
                    } else {
                        await runtime.deliverTranscriptForTesting("fixture", session: id, destination: dest)
                    }
                }
                runtime.setDictationWorkForTesting(session: id, transcription: work)
                try await waitUntil { resume != nil }
                let gate = try XCTUnwrap(resume)
                center.post(name: name, object: nil)
                XCTAssertTrue(work.isCancelled, name.rawValue)
                XCTAssertNil(runtime.dictationStateForTesting.phase)
                gate.resume()
                await work.value
                let next = runtime.beginDictationForTesting(phase: .transcribing)
                XCTAssertTrue(runtime.acceptTranscribedText("next", session: next, destination: dest))
                XCTAssertFalse(runtime.hasHeldTranscript)
                XCTAssertFalse(runtime.hasPendingPreservationForTesting)
                XCTAssertFalse(runtime.overlay.isShowingHeldTranscriptForTesting)
            }
        }
    }

    func testCompletedOldRetryCannotClearNewRetry() async throws {
        var gates: [CheckedContinuation<Bool, Never>] = []
        let waiter = AppActivationWaiter(environment: .init(frontmostPID: { 999 },
            activateApplication: { _ in await withCheckedContinuation { gates.append($0) } },
            observeDidActivate: { _ in .init(raw: NSObject()) }, removeObserver: { _ in }, timeout: .seconds(30)))
        let runtime = DictationRuntime(paster: makeFailingPaster(), activationWaiter: waiter)
        let dest = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })
        func start() throws -> Task<Void, Never> {
            runtime.recordHeldTranscriptForTesting(.init(session: UUID(), text: "sample", destination: dest))
            runtime.pasteHeldTranscript()
            return try XCTUnwrap(runtime.heldDeliveryForTesting)
        }
        let a = try start()
        try await waitUntil { gates.count == 1 }
        let first = try XCTUnwrap(gates.first)
        let b = try start()
        first.resume(returning: false)
        await a.value
        try await waitUntil { gates.count == 2 }
        XCTAssertEqual(runtime.heldDeliveryForTesting, b)
        runtime.pasteHeldTranscript()
        XCTAssertEqual(runtime.heldDeliveryForTesting, b)
        runtime.discardHeldTranscript()
        XCTAssertTrue(b.isCancelled)
        for gate in gates.dropFirst() { gate.resume(returning: false) }
        await b.value
        XCTAssertEqual(gates.count, 2)
    }

    func testInactivityTimeoutExpiryClearsHeldTextAndRecoveryState() async throws {
        let distributedCenter = NotificationCenter()
        let workspaceCenter = NotificationCenter()
        let sleepRecorder = ControllableSleep()
        let ui = RecordingRuntimeUI()
        let destination = PasteService.Destination(pid: 42, name: "TextEdit", isAlive: { true })

        let runtime = DictationRuntime(
            paster: makeFailingPaster(),
            heldTranscriptClock: sleepRecorder.clock,
            distributedNotificationCenter: distributedCenter,
            workspaceNotificationCenter: workspaceCenter
        )
        runtime.ui = ui
        let menu = HeldTranscriptMenuSection(
            onPaste: { runtime.pasteHeldTranscript() },
            onDiscard: { runtime.discardHeldTranscript() }
        )
        ui.onHeldTranscriptStateChanged = {
            menu.update(
                hasHeldTranscript: runtime.hasHeldTranscript,
                destinationName: runtime.heldTranscriptDestinationName
            )
        }

        let session = holdTranscriptViaSupersededASR(runtime: runtime, text: "Secret note", destination: destination)
        XCTAssertEqual(runtime.heldTranscriptForTesting?.session, session)
        XCTAssertTrue(runtime.hasHeldTranscript)
        XCTAssertTrue(runtime.overlay.isShowingHeldTranscriptForTesting)
        XCTAssertFalse(menu.pasteItem.isHidden)
        XCTAssertTrue(menu.pasteItem.isEnabled)
        XCTAssertFalse(menu.discardItem.isHidden)
        XCTAssertTrue(menu.discardItem.isEnabled)

        let timerWaiter = try await sleepRecorder.waitForNextWaiter()
        XCTAssertEqual(timerWaiter.duration, SessionRecoveryPolicy.HeldTranscriptLifetime.defaultInactivityTimeout)

        timerWaiter.resume()
        try await waitUntil { runtime.heldTranscriptForTesting == nil }

        XCTAssertNil(runtime.heldTranscriptForTesting)
        XCTAssertFalse(runtime.hasHeldTranscript)
        XCTAssertFalse(runtime.overlay.isShowingHeldTranscriptForTesting)
        XCTAssertTrue(menu.pasteItem.isHidden)
        XCTAssertFalse(menu.pasteItem.isEnabled)
        XCTAssertTrue(menu.discardItem.isHidden)
        XCTAssertFalse(menu.discardItem.isEnabled)
        XCTAssertTrue(menu.separatorItem.isHidden)

        // Subsequent retry must do nothing and must not crash.
        runtime.pasteHeldTranscript()
        XCTAssertNil(runtime.heldDeliveryForTesting)
    }

    func testInactivityTimeoutWithRealContinuousClockClearsHeldTextQuickly() async throws {
        let runtime = DictationRuntime(
            paster: makeFailingPaster(),
            overlay: DictationOverlayController(frontmostAppSnapshotProvider: { nil }),
            heldTranscriptTimeout: .milliseconds(40),
            distributedNotificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter()
        )
        defer { runtime.terminate() }
        runtime.overlay.prewarm()
        let ui = RecordingRuntimeUI()
        runtime.ui = ui
        let destination = PasteService.Destination(pid: 42, name: "Notes", isAlive: { true })
        _ = holdTranscriptViaSupersededASR(runtime: runtime, text: "Ephemeral text", destination: destination)
        XCTAssertNotNil(runtime.heldTranscriptForTesting)
        XCTAssertTrue(runtime.overlay.isShowingHeldTranscriptForTesting)

        // Measure the clear notification itself. A delayed poll can observe an
        // empty vault after the deadline even if the expiry was too late.
        var clearedAt: ContinuousClock.Instant?
        defer { ui.onHeldTranscriptStateChanged = nil }
        ui.onHeldTranscriptStateChanged = { [weak runtime] in
            if runtime?.heldTranscriptForTesting == nil, clearedAt == nil {
                clearedAt = .now
            }
        }
        let started = ContinuousClock.now
        let limit = Duration.milliseconds(300)
        try await waitUntil(timeout: limit) { clearedAt != nil }
        let elapsed = started.duration(to: clearedAt ?? .now)
        XCTAssertNotNil(clearedAt, "No expiry notification after \(elapsed)")
        XCTAssertLessThanOrEqual(elapsed, limit, "Held text expired late")
        XCTAssertNil(runtime.heldTranscriptForTesting)
        XCTAssertFalse(runtime.overlay.isShowingHeldTranscriptForTesting)
    }

    func testScreenLockNotificationClearsHeldTextAndPendingPreservationImmediately() async throws {
        let distributedCenter = NotificationCenter()
        let workspaceCenter = NotificationCenter()
        let runtime = DictationRuntime(
            paster: makeFailingPaster(),
            heldTranscriptClock: ControllableSleep().clock,
            distributedNotificationCenter: distributedCenter,
            workspaceNotificationCenter: workspaceCenter
        )
        let ui = RecordingRuntimeUI()
        runtime.ui = ui
        let menu = HeldTranscriptMenuSection(
            onPaste: { runtime.pasteHeldTranscript() },
            onDiscard: { runtime.discardHeldTranscript() }
        )
        ui.onHeldTranscriptStateChanged = {
            menu.update(
                hasHeldTranscript: runtime.hasHeldTranscript,
                destinationName: runtime.heldTranscriptDestinationName
            )
        }

        let destination = PasteService.Destination(pid: 42, name: "Notes", isAlive: { true })
        _ = holdTranscriptViaSupersededASR(runtime: runtime, text: "Locked secret", destination: destination)
        XCTAssertNotNil(runtime.heldTranscriptForTesting)
        XCTAssertTrue(runtime.overlay.isShowingHeldTranscriptForTesting)
        XCTAssertFalse(menu.discardItem.isHidden)

        distributedCenter.post(
            name: SessionRecoveryPolicy.HeldTranscriptLifetime.screenLockedNotificationName,
            object: nil
        )

        XCTAssertNil(runtime.heldTranscriptForTesting)
        XCTAssertFalse(runtime.hasHeldTranscript)
        XCTAssertFalse(runtime.overlay.isShowingHeldTranscriptForTesting)
        XCTAssertTrue(menu.pasteItem.isHidden)
        XCTAssertTrue(menu.discardItem.isHidden)

        // Also ensure pending preservation from a superseded ASR cannot materialize after screen lock.
        let older = runtime.beginDictationForTesting(phase: .transcribing)
        _ = runtime.beginDictationForTesting(phase: .recording(locked: false))
        XCTAssertTrue(runtime.hasPendingPreservationForTesting)

        distributedCenter.post(
            name: SessionRecoveryPolicy.HeldTranscriptLifetime.screenLockedNotificationName,
            object: nil
        )
        XCTAssertFalse(runtime.hasPendingPreservationForTesting)
        XCTAssertFalse(runtime.acceptTranscribedText("Late after lock", session: older, destination: destination))
        XCTAssertNil(runtime.heldTranscriptForTesting)
    }

    func testScreensDidSleepNotificationClearsHeldTextImmediately() throws {
        let distributedCenter = NotificationCenter()
        let workspaceCenter = NotificationCenter()
        let runtime = DictationRuntime(
            paster: makeFailingPaster(),
            heldTranscriptClock: ControllableSleep().clock,
            distributedNotificationCenter: distributedCenter,
            workspaceNotificationCenter: workspaceCenter
        )
        let destination = PasteService.Destination(pid: 42, name: "Notes", isAlive: { true })
        _ = holdTranscriptViaSupersededASR(runtime: runtime, text: "Sleep secret", destination: destination)
        XCTAssertNotNil(runtime.heldTranscriptForTesting)
        XCTAssertTrue(runtime.overlay.isShowingHeldTranscriptForTesting)

        workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)

        XCTAssertNil(runtime.heldTranscriptForTesting)
        XCTAssertFalse(runtime.overlay.isShowingHeldTranscriptForTesting)
    }

    func testSessionResignationClearsHeldTextImmediately() throws {
        let distributedCenter = NotificationCenter()
        let workspaceCenter = NotificationCenter()
        let runtime = DictationRuntime(
            paster: makeFailingPaster(),
            heldTranscriptClock: ControllableSleep().clock,
            distributedNotificationCenter: distributedCenter,
            workspaceNotificationCenter: workspaceCenter
        )
        let destination = PasteService.Destination(pid: 42, name: "Notes", isAlive: { true })
        _ = holdTranscriptViaSupersededASR(runtime: runtime, text: "Fast user switch secret", destination: destination)
        XCTAssertNotNil(runtime.heldTranscriptForTesting)
        XCTAssertTrue(runtime.overlay.isShowingHeldTranscriptForTesting)

        workspaceCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)

        XCTAssertNil(runtime.heldTranscriptForTesting)
        XCTAssertFalse(runtime.overlay.isShowingHeldTranscriptForTesting)
    }

    func testManualDiscardClearsHeldTextOverlayAndMenuItemsImmediately() throws {
        var posts: [String] = []
        let destination = PasteService.Destination(pid: 42, name: "Notes", isAlive: { true })
        let runtime = DictationRuntime(
            paster: makeRecordingPaster(posts: { posts.append($0) }),
            heldTranscriptClock: ControllableSleep().clock,
            distributedNotificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter()
        )
        let ui = RecordingRuntimeUI()
        runtime.ui = ui
        let menu = HeldTranscriptMenuSection(
            onPaste: { runtime.pasteHeldTranscript() },
            onDiscard: { runtime.discardHeldTranscript() }
        )
        ui.onHeldTranscriptStateChanged = {
            menu.update(
                hasHeldTranscript: runtime.hasHeldTranscript,
                destinationName: runtime.heldTranscriptDestinationName
            )
        }

        _ = holdTranscriptViaSupersededASR(runtime: runtime, text: "Discard me", destination: destination)
        XCTAssertNotNil(runtime.heldTranscriptForTesting)
        XCTAssertTrue(runtime.overlay.isShowingHeldTranscriptForTesting)
        XCTAssertFalse(menu.discardItem.isHidden)

        // Trigger discard via the menu item action (mirrors user manual discard from menu bar).
        let action = try XCTUnwrap(menu.discardItem.action)
        _ = (menu.discardItem.target as AnyObject?)?.perform(action)

        XCTAssertNil(runtime.heldTranscriptForTesting)
        XCTAssertFalse(runtime.hasHeldTranscript)
        XCTAssertFalse(runtime.overlay.isShowingHeldTranscriptForTesting)
        XCTAssertTrue(menu.pasteItem.isHidden)
        XCTAssertFalse(menu.pasteItem.isEnabled)
        XCTAssertTrue(menu.discardItem.isHidden)
        XCTAssertFalse(menu.discardItem.isEnabled)
        XCTAssertTrue(menu.separatorItem.isHidden)

        runtime.pasteHeldTranscript()
        XCTAssertNil(runtime.heldDeliveryForTesting)
        XCTAssertTrue(posts.isEmpty)
    }

    func testNewHeldTranscriptResetsInactivityTimerAndStaleTimerCannotClearNewerHeldText() async throws {
        let sleepRecorder = ControllableSleep()
        let runtime = DictationRuntime(
            paster: makeFailingPaster(),
            heldTranscriptClock: sleepRecorder.clock,
            distributedNotificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter()
        )
        let destination = PasteService.Destination(pid: 42, name: "Notes", isAlive: { true })

        let first = holdTranscriptViaSupersededASR(runtime: runtime, text: "First held", destination: destination)
        let firstWaiter = try await sleepRecorder.waitForNextWaiter()
        let firstGen = runtime.heldTranscriptGenerationForTesting

        let second = holdTranscriptViaSupersededASR(runtime: runtime, text: "Second held", destination: destination)
        let secondWaiter = try await sleepRecorder.waitForNextWaiter()
        let secondGen = runtime.heldTranscriptGenerationForTesting

        XCTAssertNotEqual(first, second)
        XCTAssertGreaterThan(secondGen, firstGen)
        XCTAssertTrue(firstWaiter.wasCancelled, "Replacing held transcript must cancel earlier timer task")
        XCTAssertEqual(runtime.heldTranscriptForTesting?.session, second)
        XCTAssertEqual(runtime.heldTranscriptForTesting?.text, "Second held")

        // Even if the stale timer's sleep resolves normally (race with cancellation),
        // the generation guard must prevent it from clearing the newer held transcript.
        firstWaiter.forceCompleteWithoutError()
        await Task.yield()

        XCTAssertEqual(runtime.heldTranscriptForTesting?.session, second)
        XCTAssertEqual(runtime.heldTranscriptForTesting?.text, "Second held")
        XCTAssertTrue(runtime.overlay.isShowingHeldTranscriptForTesting)

        // Now complete the second timer; the newer held transcript must expire cleanly.
        secondWaiter.resume()
        try await waitUntil { runtime.heldTranscriptForTesting == nil }

        XCTAssertNil(runtime.heldTranscriptForTesting)
        XCTAssertFalse(runtime.overlay.isShowingHeldTranscriptForTesting)
    }

    func testFailedRetryResetsInactivityTimerAndSuccessfulRetryClearsMenuAndTimer() async throws {
        var destinationAlive = false
        var posts: [String] = []
        let sleepRecorder = ControllableSleep()
        let ui = RecordingRuntimeUI()
        let destination = PasteService.Destination(pid: 42, name: "Notes", isAlive: { destinationAlive })

        var strategies = PasteService.PasteStrategies()
        strategies.frontmostPID = { destination.pid }
        strategies.frontmostBundleID = { nil }
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.activeModifierFlags = { [] }
        strategies.resolveFocusedElement = { _ in .failure(AccessibilityFocusResolutionError(reason: "No focused element")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .failure(AccessibilityFocusResolutionError(reason: "No focused element")) }
        strategies.postUnicodeText = { posts.append($0); return true }

        let runtime = DictationRuntime(
            paster: PasteService(strategies: strategies),
            heldTranscriptClock: sleepRecorder.clock,
            distributedNotificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter()
        )
        runtime.ui = ui
        let menu = HeldTranscriptMenuSection(
            onPaste: { runtime.pasteHeldTranscript() },
            onDiscard: { runtime.discardHeldTranscript() }
        )
        ui.onHeldTranscriptStateChanged = {
            menu.update(
                hasHeldTranscript: runtime.hasHeldTranscript,
                destinationName: runtime.heldTranscriptDestinationName
            )
        }

        let session = holdTranscriptViaSupersededASR(runtime: runtime, text: "Retry me", destination: destination)
        let firstWaiter = try await sleepRecorder.waitForNextWaiter()
        let gen1 = runtime.heldTranscriptGenerationForTesting

        // Failed retry cancels first timer and starts a fresh inactivity window.
        runtime.pasteHeldTranscript()
        let failedTask = try XCTUnwrap(runtime.heldDeliveryForTesting)
        await failedTask.value
        let secondWaiter = try await sleepRecorder.waitForNextWaiter()
        let gen2 = runtime.heldTranscriptGenerationForTesting

        XCTAssertTrue(firstWaiter.wasCancelled)
        XCTAssertGreaterThan(gen2, gen1)
        XCTAssertEqual(runtime.heldTranscriptForTesting?.session, session)

        // Stale timer cannot clear the transcript after retry reset.
        firstWaiter.forceCompleteWithoutError()
        await Task.yield()
        XCTAssertEqual(runtime.heldTranscriptForTesting?.session, session)

        // Successful retry clears held text, cancels timer, hides overlay, and hides menu items.
        destinationAlive = true
        runtime.pasteHeldTranscript()
        let successTask = try XCTUnwrap(runtime.heldDeliveryForTesting)
        await successTask.value
        await Task.yield()

        XCTAssertEqual(posts, ["Retry me"])
        XCTAssertNil(runtime.heldTranscriptForTesting)
        XCTAssertTrue(secondWaiter.wasCancelled)
        XCTAssertFalse(runtime.overlay.isShowingHeldTranscriptForTesting)
        XCTAssertTrue(menu.pasteItem.isHidden)
        XCTAssertTrue(menu.discardItem.isHidden)
    }

    private func heldOverlay(screenWidth: CGFloat) -> DictationOverlayController {
        let frame = CGRect(x: 0, y: 0, width: screenWidth, height: 768)
        let screen = DictationOverlayController.PlacementScreen(id: "test", frame: frame, visibleFrame: frame)
        return DictationOverlayController(screensProvider: { [screen] }, mainScreenProvider: { screen },
                                         frontmostAppSnapshotProvider: { nil })
    }

    func testHeldOverlayWrapsInsteadOfClippingWhenWidthIsCapped() throws {
        let controller = heldOverlay(screenWidth: 640)
        defer { controller.hide() }
        controller.showHeldTranscript(message: "Release the modifier keys, then retry pasting into Visual Studio Code.")
        let size = try XCTUnwrap(controller.windowFrameForTesting).size
        let view = IndicatorCapsuleRootView(state: controller.presentationStateForTesting)
        try attachNotice(view.frame(width: size.width, height: size.height), name: "wrapped")
        XCTAssertLessThanOrEqual(size.width, 448)
        XCTAssertGreaterThan(size.height, IndicatorTokens.compactHeight)
    }

    private func attachNotice(_ view: some View, name: String) throws {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let attachment = XCTAttachment(image: try XCTUnwrap(renderer.nsImage))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testHeldOverlayFitsDestinationAndShowsContrastingPaste() throws {
        let controller = heldOverlay(screenWidth: 1280)
        defer { controller.hide() }
        controller.showHeldTranscript(message: "Release the modifier keys, then retry pasting into Google Chrome.")
        let size = try XCTUnwrap(controller.windowFrameForTesting).size
        for scheme in [ColorScheme.light, .dark] {
            let view = IndicatorCapsuleRootView(state: controller.presentationStateForTesting)
                .environment(\.colorScheme, scheme)
            let ideal = NSHostingView(rootView: view.fixedSize()).fittingSize
            XCTAssertGreaterThanOrEqual(size.width, ideal.width, "Destination must fit at natural width")
            try attachNotice(view.frame(width: size.width, height: size.height), name: String(describing: scheme))
            let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            // Sample the centre of the trailing action, away from the capsule rim.
            var light = 0
            var dark = 0
            for y in (bitmap.pixelsHigh / 2 - 6)..<(bitmap.pixelsHigh / 2 + 6) {
                for x in (bitmap.pixelsWide - 52)..<(bitmap.pixelsWide - 20) {
                    let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.genericGray))
                    if color.whiteComponent > 0.85 { light += 1 }
                    if color.whiteComponent < 0.25 { dark += 1 }
                }
            }
            XCTAssertGreaterThan(light, 190, "Paste needs a visible light fill in both appearances")
            XCTAssertGreaterThan(dark, 15, "Paste needs dark lettering")
        }
    }

    func testHeldOverlayButtonsExposeClearAccessibilityLabels() {
        let controller = DictationOverlayController()
        controller.showHeldTranscript(message: "Transcript ready. Paste into Notes?")
        let presentation = controller.presentationStateForTesting.presentation
        XCTAssertEqual(presentation.primaryActionTitle, "Paste")
        XCTAssertEqual(presentation.secondaryActionTitle, "Discard")
        XCTAssertEqual(presentation.primaryActionAccessibilityLabel, "Paste held transcript")
        XCTAssertEqual(presentation.secondaryActionAccessibilityLabel, "Discard held transcript")
    }

    func testObserversAreRemovedOnTerminateAndDeinit() {
        let distributedCenter = NotificationCenter()
        let workspaceCenter = NotificationCenter()
        var runtime: DictationRuntime? = DictationRuntime(
            paster: makeFailingPaster(),
            heldTranscriptClock: ControllableSleep().clock,
            distributedNotificationCenter: distributedCenter,
            workspaceNotificationCenter: workspaceCenter
        )
        let destination = PasteService.Destination(pid: 42, name: "Notes", isAlive: { true })
        _ = holdTranscriptViaSupersededASR(runtime: runtime!, text: "Teardown test", destination: destination)

        runtime?.terminate()
        XCTAssertNil(runtime?.heldTranscriptForTesting)

        runtime = nil
        // Posting after terminate + deinit must remain safe.
        distributedCenter.post(
            name: SessionRecoveryPolicy.HeldTranscriptLifetime.screenLockedNotificationName,
            object: nil
        )
        workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
    }

    // MARK: - Helpers

    private func holdTranscriptViaSupersededASR(
        runtime: DictationRuntime,
        text: String,
        destination: PasteService.Destination
    ) -> SessionID {
        let older = runtime.beginDictationForTesting(phase: .transcribing)
        let newer = runtime.beginDictationForTesting(phase: .recording(locked: false))
        XCTAssertFalse(runtime.acceptTranscribedText(text, session: older, destination: destination))
        let escape = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 53
        )!
        let defaults = makeDefaults(escapeCancels: true)
        runtime.handleEscapeEvent(escape, defaults: defaults)
        XCTAssertEqual(runtime.dictationStateForTesting, .cancelled(session: newer, reason: .userEsc))
        return older
    }

    private func makeDefaults(escapeCancels: Bool) -> UserDefaults {
        let suite = "HeldTranscriptLifetimeTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(escapeCancels, forKey: GeneralSettingsKeys.escapeCancelsRecording)
        return defaults
    }

    private func interruptedPasteStrategies(_ board: NSPasteboard) -> PasteService.PasteStrategies {
        var strategies = PasteService.PasteStrategies()
        strategies.pasteboard = board
        strategies.frontmostPID = { 42 }
        strategies.frontmostBundleID = { nil }
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.activeModifierFlags = { [] }
        strategies.resolveFocusedElement = { _ in .failure(.init(reason: "partial AX")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = strategies.resolveFocusedElement
        strategies.postUnicodeText = { _ in false }
        strategies.postCmdV = { _ in XCTFail("Posted after interruption"); return true }
        return strategies
    }

    private func makeFailingPaster() -> PasteService {
        var strategies = PasteService.PasteStrategies()
        strategies.frontmostPID = { 999 }
        strategies.isProcessTrusted = { false }
        return PasteService(strategies: strategies)
    }

    private func makeRecordingPaster(posts: @escaping @MainActor (String) -> Void) -> PasteService {
        var strategies = PasteService.PasteStrategies()
        strategies.frontmostPID = { 42 }
        strategies.frontmostBundleID = { nil }
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.activeModifierFlags = { [] }
        strategies.resolveFocusedElement = { _ in .failure(AccessibilityFocusResolutionError(reason: "No focused element")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .failure(AccessibilityFocusResolutionError(reason: "No focused element")) }
        strategies.postUnicodeText = { text in
            posts(text)
            return true
        }
        return PasteService(strategies: strategies)
    }

    private final class RecordingRuntimeUI: DictationRuntimeUI {
        var onHeldTranscriptStateChanged: (() -> Void)?
        func stopMicrophoneCheckForDictation() async {}
        func dictationRequirementsAreMet() -> Bool { true }
        func showDictationSetupRepair() {}
        func dictationReadinessChanged() {}
        func heldTranscriptStateChanged() {
            onHeldTranscriptStateChanged?()
        }
    }

    private final class ControllableSleep: @unchecked Sendable {
        final class Waiter: @unchecked Sendable {
            let duration: Duration
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Error>?
            private(set) var wasCancelled = false
            private var resumed = false

            init(duration: Duration) {
                self.duration = duration
            }

            func setContinuation(_ continuation: CheckedContinuation<Void, Error>) {
                lock.lock()
                self.continuation = continuation
                lock.unlock()
            }

            func cancel() {
                lock.lock()
                wasCancelled = true
                let cont = continuation
                if !resumed {
                    resumed = true
                    continuation = nil
                    lock.unlock()
                    cont?.resume(throwing: CancellationError())
                } else {
                    lock.unlock()
                }
            }

            func resume() {
                lock.lock()
                let cont = continuation
                guard !resumed else {
                    lock.unlock()
                    return
                }
                resumed = true
                continuation = nil
                lock.unlock()
                cont?.resume()
            }

            func forceCompleteWithoutError() {
                lock.lock()
                let cont = continuation
                guard !resumed else {
                    lock.unlock()
                    return
                }
                resumed = true
                continuation = nil
                lock.unlock()
                cont?.resume()
            }
        }

        @MainActor
        func waitForNextWaiter(timeoutSeconds: TimeInterval = 0.3) async throws -> Waiter {
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            while true {
                if let waiter = popNextWaiter() {
                    return waiter
                }
                if Date() >= deadline {
                    throw TimeoutError()
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }

        private func popNextWaiter() -> Waiter? {
            lock.lock()
            defer { lock.unlock() }
            return queued.isEmpty ? nil : queued.removeFirst()
        }

        private struct TimeoutError: Error {}
        private let lock = NSLock()
        private var queued: [Waiter] = []

        var clock: SessionClock {
            let origin = ContinuousClock.now
            let sleep = self.sleep
            return SessionClock(now: { origin }, sleepUntil: { try await sleep(origin.duration(to: $0)) })
        }

        private var sleep: @Sendable (Duration) async throws -> Void {
            { [weak self] duration in
                let waiter = Waiter(duration: duration)
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        waiter.setContinuation(continuation)
                        if let self {
                            self.lock.lock()
                            self.queued.append(waiter)
                            self.lock.unlock()
                        }
                    }
                } onCancel: {
                    waiter.cancel()
                }
            }
        }
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .milliseconds(500),
        condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}
