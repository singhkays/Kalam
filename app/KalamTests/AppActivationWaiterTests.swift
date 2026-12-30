import AppKit
import Foundation
import os
import XCTest
@testable import Kalam_test

private let testActivationPIDKey = "AppActivationWaiterTests.pid"

@MainActor
final class AppActivationWaiterTests: XCTestCase {
    func testSuspendedActivationReleasesPasteQueueOnTimeoutOrCancellation() async throws {
        for cancel in [false, true] {
            let harness = Harness(frontmostPID: 100)
            harness.useControlledSleep = true
            var activation: CheckedContinuation<Bool, Never>?
            harness.activateResult = { _ in await withCheckedContinuation { activation = $0 } }
            let waiter = harness.makeWaiter()
            var s = PasteService.PasteStrategies()
            s.frontmostPID = { 100 }
            s.isProcessTrusted = { false }
            let service = PasteService(strategies: s)
            let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })
            let first = Task {
                try await service.pasteAfterActivation("first", destination: destination, bringToFront: waiter.bringToFront)
            }
            for _ in 0..<1000 where activation == nil || harness.sleepDurations.isEmpty { await Task.yield() }
            let gate = try XCTUnwrap(activation)
            var acquired = false
            let next = Task {
                do { try await service.paste("second") }
                catch PasteServiceError.accessibilityNotTrusted { acquired = true }
            }
            if cancel { first.cancel() } else { harness.triggerTimeout() }
            for _ in 0..<1000 where !acquired { await Task.yield() }
            XCTAssertTrue(acquired, "Queued paste must run before activation returns")
            XCTAssertEqual(harness.stats.activeCount, 0)
            gate.resume(returning: false)
            do { try await first.value; XCTFail("Unexpected delivery") }
            catch is CancellationError { XCTAssertTrue(cancel) }
            catch PasteServiceError.destinationUnavailable { XCTAssertFalse(cancel) }
            try await next.value
            XCTAssertEqual(harness.stats.removedCount, 1)
        }
    }


    private final class ObserverStats: @unchecked Sendable {
        private struct Counts {
            var active = 0
            var added = 0
            var removed = 0
        }

        private let counts = OSAllocatedUnfairLock(initialState: Counts())

        func didAdd() {
            counts.withLock {
                $0.active += 1
                $0.added += 1
            }
        }

        func didRemove() {
            counts.withLock {
                $0.active -= 1
                $0.removed += 1
            }
        }

        var activeCount: Int { counts.withLock { $0.active } }
        var addedCount: Int { counts.withLock { $0.added } }
        var removedCount: Int { counts.withLock { $0.removed } }
    }

    @MainActor
    private final class Harness {
        let center = NotificationCenter()
        let stats = ObserverStats()
        var frontmostPID: pid_t?
        var activateCalls: [pid_t] = []
        var activateResult: (PasteService.Destination) async -> Bool = { _ in true }
        var sleepDurations: [Duration] = []
        var timeout: Duration = .seconds(1)
        private let clockLock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)

        var currentTime: ContinuousClock.Instant {
            get { clockLock.withLock { $0 } }
            set { clockLock.withLock { $0 = newValue } }
        }

        private final class ControlledSleepGate: @unchecked Sendable {
            private struct State: Sendable {
                var continuation: CheckedContinuation<Void, any Error>?
                var resolved: Result<Void, any Error>?
            }

            private let state = OSAllocatedUnfairLock(initialState: State())

            func wait() async throws {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                        let immediate = state.withLock { s -> Result<Void, any Error>? in
                            if let existing = s.resolved { return existing }
                            if Task.isCancelled {
                                let res: Result<Void, any Error> = .failure(CancellationError())
                                s.resolved = res
                                return res
                            }
                            s.continuation = continuation
                            return nil
                        }
                        if let immediate {
                            continuation.resume(with: immediate)
                        }
                    }
                } onCancel: {
                    cancel()
                }
            }

            func fire() {
                resolve(with: .success(()))
            }

            func cancel() {
                resolve(with: .failure(CancellationError()))
            }

            private func resolve(with result: Result<Void, any Error>) {
                let continuation = state.withLock { s -> CheckedContinuation<Void, any Error>? in
                    guard s.resolved == nil else { return nil }
                    s.resolved = result
                    let c = s.continuation
                    s.continuation = nil
                    return c
                }
                continuation?.resume(with: result)
            }
        }

        private var waitArmedContinuations: [CheckedContinuation<Void, Never>] = []
        private var armedCount = 0
        private var consumedArmedCount = 0
        private var sleepGate = ControlledSleepGate()
        var useControlledSleep = false

        init(frontmostPID: pid_t? = nil) {
            self.frontmostPID = frontmostPID
        }

        func makeEnvironment() -> AppActivationWaiter.Environment {
            let (baseObserve, baseRemove) = AppActivationWaiter.Environment.makeWorkspaceNotificationObserver(
                center: center,
                extractPID: { notification in
                    notification.userInfo?[testActivationPIDKey] as? pid_t
                }
            )
            let stats = self.stats
            let clockLock = self.clockLock
            return AppActivationWaiter.Environment(
                frontmostPID: { [weak self] in self?.frontmostPID },
                activateApplication: { [weak self] destination in
                    guard let self else { return false }
                    self.activateCalls.append(destination.pid)
                    return await self.activateResult(destination)
                },
                observeDidActivate: { handler in
                    let token = baseObserve(handler)
                    stats.didAdd()
                    return token
                },
                removeObserver: { token in
                    baseRemove(token)
                    stats.didRemove()
                },
                sleep: { [weak self] duration in
                    guard let self else { return }
                    try await self.performSleep(duration)
                },
                now: {
                    clockLock.withLock { $0 }
                },
                timeout: timeout
            )
        }

        private func performSleep(_ duration: Duration) async throws {
            sleepDurations.append(duration)
            if useControlledSleep {
                let gate = ControlledSleepGate()
                sleepGate = gate
                armedCount += 1
                signalWaitArmed()
                try await gate.wait()
            } else {
                armedCount += 1
                signalWaitArmed()
                try await Task.sleep(for: duration)
            }
        }

        func makeWaiter() -> AppActivationWaiter {
            AppActivationWaiter(environment: makeEnvironment())
        }

        func waitUntilArmed() async {
            if armedCount > consumedArmedCount {
                consumedArmedCount += 1
                return
            }
            await withCheckedContinuation { continuation in
                waitArmedContinuations.append(continuation)
            }
            consumedArmedCount += 1
        }

        private func signalWaitArmed() {
            let waiting = waitArmedContinuations
            waitArmedContinuations.removeAll()
            waiting.forEach { $0.resume() }
        }

        func postActivation(pid: pid_t, updateFrontmost: Bool = true) {
            if updateFrontmost {
                frontmostPID = pid
            }
            center.post(
                name: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                userInfo: [testActivationPIDKey: pid]
            )
        }

        func triggerTimeout() {
            sleepGate.fire()
        }
    }

    func testImmediateFrontmostHitSkipsActivationAndObserver() async {
        let harness = Harness(frontmostPID: 42)
        let waiter = harness.makeWaiter()
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })

        let activated = await waiter.bringToFront(destination)

        XCTAssertTrue(activated)
        XCTAssertTrue(harness.activateCalls.isEmpty, "Already-frontmost app must not invoke activate")
        XCTAssertEqual(harness.stats.addedCount, 0, "Already-frontmost app must not register an observer")
        XCTAssertEqual(harness.stats.activeCount, 0)
        XCTAssertTrue(harness.sleepDurations.isEmpty)
    }

    func testNotificationTriggeredActivationWakesImmediatelyAndRemovesObserver() async {
        let harness = Harness(frontmostPID: 100)
        harness.useControlledSleep = true
        let waiter = harness.makeWaiter()
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })

        let task = Task { @MainActor in
            await waiter.bringToFront(destination)
        }

        await harness.waitUntilArmed()
        XCTAssertEqual(harness.activateCalls, [42])
        XCTAssertEqual(harness.stats.activeCount, 1)

        let postedAt = ContinuousClock.now
        harness.postActivation(pid: 42)
        let result = await task.value
        let wakeupLatency = postedAt.duration(to: .now)

        XCTAssertTrue(result)
        XCTAssertEqual(harness.stats.addedCount, 1)
        XCTAssertEqual(harness.stats.removedCount, 1)
        XCTAssertEqual(harness.stats.activeCount, 0)
        XCTAssertLessThan(
            wakeupLatency,
            .milliseconds(25),
            "Event-driven wakeup must complete well under the old 50 ms polling interval (actual: \(wakeupLatency))"
        )
    }

    func testIgnoresUnrelatedAppActivationUntilTargetPIDActivates() async {
        let harness = Harness(frontmostPID: 100)
        harness.useControlledSleep = true
        let waiter = harness.makeWaiter()
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })

        let task = Task { @MainActor in
            await waiter.bringToFront(destination)
        }

        await harness.waitUntilArmed()
        XCTAssertEqual(harness.stats.activeCount, 1)

        // Unrelated app activations must keep the waiter suspended with its observer intact.
        harness.postActivation(pid: 777)
        await Task.yield()
        harness.postActivation(pid: 888)
        await Task.yield()
        XCTAssertEqual(harness.stats.activeCount, 1, "Wrong-app activations must not remove the observer")
        XCTAssertEqual(harness.stats.removedCount, 0)

        harness.postActivation(pid: 42)
        let result = await task.value

        XCTAssertTrue(result)
        XCTAssertEqual(harness.stats.activeCount, 0)
        XCTAssertEqual(harness.stats.removedCount, 1)
    }

    func testBoundedTimeoutReturnsFalseAndCleansUpObserver() async {
        let harness = Harness(frontmostPID: 100)
        harness.timeout = .milliseconds(30)
        harness.useControlledSleep = true
        let waiter = harness.makeWaiter()
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })

        let task = Task { @MainActor in
            await waiter.bringToFront(destination)
        }

        await harness.waitUntilArmed()
        XCTAssertEqual(harness.sleepDurations, [.milliseconds(30)])
        XCTAssertEqual(harness.stats.activeCount, 1)

        // Unrelated activation does not satisfy the waiter; timeout completes cleanly.
        harness.postActivation(pid: 555)
        harness.triggerTimeout()
        let result = await task.value

        XCTAssertFalse(result)
        XCTAssertEqual(harness.stats.activeCount, 0)
        XCTAssertEqual(harness.stats.removedCount, 1)
    }

    func testTaskCancellationUnblocksImmediatelyAndRemovesObserver() async {
        let harness = Harness(frontmostPID: 100)
        harness.timeout = .seconds(30)
        let waiter = harness.makeWaiter()
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })

        let task = Task { @MainActor in
            await waiter.bringToFront(destination)
        }

        await harness.waitUntilArmed()
        XCTAssertEqual(harness.stats.activeCount, 1)

        let cancelStarted = ContinuousClock.now
        task.cancel()
        let result = await task.value
        let cancelElapsed = cancelStarted.duration(to: .now)

        XCTAssertFalse(result)
        XCTAssertEqual(harness.stats.activeCount, 0)
        XCTAssertEqual(harness.stats.removedCount, 1)
        XCTAssertLessThan(cancelElapsed, .milliseconds(100), "Cancellation must unblock immediately without waiting for timeout")
    }

    func testTaskCancellationDuringActivateApplicationRemovesObserver() async {
        let harness = Harness(frontmostPID: 100)
        var activateEntered: CheckedContinuation<Void, Never>?
        var activateResume: CheckedContinuation<Bool, Never>?
        harness.activateResult = { _ in
            activateEntered?.resume()
            activateEntered = nil
            return await withCheckedContinuation { continuation in
                activateResume = continuation
            }
        }
        let waiter = harness.makeWaiter()
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })

        let task = Task { @MainActor in
            await waiter.bringToFront(destination)
        }

        await withCheckedContinuation { continuation in
            activateEntered = continuation
        }
        XCTAssertEqual(harness.stats.activeCount, 1)

        task.cancel()
        XCTAssertEqual(harness.stats.activeCount, 0, "onCancel must remove observer immediately even during async activation")
        activateResume?.resume(returning: true)
        let result = await task.value

        XCTAssertFalse(result)
        XCTAssertEqual(harness.stats.activeCount, 0)
        XCTAssertEqual(harness.stats.removedCount, 1)
    }

    func testFinalDestinationValidationRejectsFocusStealAndDeadDestinationAfterActivation() async {
        // Case 1: Target notification arrives, but another app holds frontmostPID at final validation.
        do {
            let harness = Harness(frontmostPID: 100)
            harness.useControlledSleep = true
            let waiter = harness.makeWaiter()
            let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })

            let task = Task { @MainActor in
                await waiter.bringToFront(destination)
            }
            await harness.waitUntilArmed()

            // Post target PID notification while frontmostPID was stolen by PID 999.
            harness.frontmostPID = 999
            harness.postActivation(pid: 42, updateFrontmost: false)
            let result = await task.value

            XCTAssertFalse(result, "Final validation must reject activation when another app is frontmost")
            XCTAssertEqual(harness.stats.activeCount, 0)
        }

        // Case 2: Target notification arrives and frontmost matches, but destination terminated.
        do {
            let harness = Harness(frontmostPID: 100)
            harness.useControlledSleep = true
            var alive = true
            let waiter = harness.makeWaiter()
            let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { alive })

            let task = Task { @MainActor in
                await waiter.bringToFront(destination)
            }
            await harness.waitUntilArmed()

            alive = false
            harness.postActivation(pid: 42)
            let result = await task.value

            XCTAssertFalse(result, "Final validation must reject a destination that terminated")
            XCTAssertEqual(harness.stats.activeCount, 0)
        }
    }

    func testRuntimeIntegrationWithPasteAfterActivationAndFinalPIDGuard() async throws {
        let harness = Harness(frontmostPID: 100)
        harness.useControlledSleep = true

        var strategies = PasteService.PasteStrategies()
        var postedTexts: [String] = []
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.activeModifierFlags = { [] }
        strategies.frontmostPID = { harness.frontmostPID }
        strategies.frontmostBundleID = { nil }
        strategies.resolveFocusedElement = { _ in .failure(AccessibilityFocusResolutionError(reason: "test")) }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in .failure(AccessibilityFocusResolutionError(reason: "test")) }
        strategies.postUnicodeText = { text in
            postedTexts.append(text)
            return true
        }

        let paster = PasteService(strategies: strategies)
        let runtime = DictationRuntime(paster: paster, activationWaiter: harness.makeWaiter())
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })

        // Case 1: Successful notification wakeup delivers text via PasteService.
        let held = PasteService.HeldTranscript(session: UUID(), text: "hello world", destination: destination)
        let deliverTask = Task { @MainActor in
            try await held.deliver(using: paster) { target in
                await runtime.bringDestinationToFrontForTesting(target)
            }
        }

        await harness.waitUntilArmed()
        harness.postActivation(pid: 42)
        try await deliverTask.value
        XCTAssertEqual(postedTexts, ["hello world"])
        XCTAssertEqual(harness.stats.activeCount, 0)

        // Case 2: Timeout during reactivation refuses delivery with destinationUnavailable.
        harness.frontmostPID = 100
        let timeoutTask = Task { @MainActor in
            try await held.deliver(using: paster) { target in
                await runtime.bringDestinationToFrontForTesting(target)
            }
        }
        await harness.waitUntilArmed()
        harness.triggerTimeout()
        do {
            try await timeoutTask.value
            XCTFail("Timed-out reactivation must throw destinationUnavailable")
        } catch PasteServiceError.destinationUnavailable {}
        XCTAssertEqual(postedTexts, ["hello world"])
        XCTAssertEqual(harness.stats.activeCount, 0)
    }

    func testDefaultWorkspaceNotificationExtractorParsesRunningApplication() async {
        let center = NotificationCenter()
        let stats = ObserverStats()
        let (observe, remove) = AppActivationWaiter.Environment.makeWorkspaceNotificationObserver(center: center)
        let currentPID = NSRunningApplication.current.processIdentifier
        var frontmost: pid_t? = currentPID + 1
        let armedGate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)

        let env = AppActivationWaiter.Environment(
            frontmostPID: { frontmost },
            activateApplication: { _ in true },
            observeDidActivate: { handler in
                let token = observe(handler)
                stats.didAdd()
                return token
            },
            removeObserver: { token in
                remove(token)
                stats.didRemove()
            },
            sleep: { duration in
                let continuation = armedGate.withLock { box -> CheckedContinuation<Void, Never>? in
                    let c = box
                    box = nil
                    return c
                }
                continuation?.resume()
                try await Task.sleep(for: duration)
            },
            timeout: .seconds(5)
        )
        let waiter = AppActivationWaiter(environment: env)
        let destination = PasteService.Destination(pid: currentPID, name: "Self", isAlive: { true })

        let task = Task { @MainActor in
            await waiter.bringToFront(destination)
        }
        await withCheckedContinuation { continuation in
            armedGate.withLock { $0 = continuation }
        }

        // Notification missing applicationUserInfoKey must be ignored safely.
        center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil, userInfo: nil)
        await Task.yield()
        XCTAssertEqual(stats.activeCount, 1)

        // Notification carrying NSRunningApplication.current wakes the waiter.
        frontmost = currentPID
        center.post(
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            userInfo: [NSWorkspace.applicationUserInfoKey: NSRunningApplication.current]
        )
        let result = await task.value

        XCTAssertTrue(result)
        XCTAssertEqual(stats.activeCount, 0)
    }

    func testNotificationWakeupLatencyComparedAgainst50msPollingBaseline() async {
        let targetPID: pid_t = 42
        let activationDelay = Duration.milliseconds(2)

        // Keep the activation request pending so only the notification can win.
        let harness = Harness(frontmostPID: 100)
        harness.timeout = .seconds(1)
        let (reply, completion) = AsyncStream<Bool>.makeStream()
        harness.activateResult = { _ in
            var iterator = reply.makeAsyncIterator()
            return await iterator.next() ?? false
        }
        let waiter = harness.makeWaiter()
        let destination = PasteService.Destination(pid: targetPID, name: "Editor", isAlive: { true })

        let eventStarted = ContinuousClock.now
        let eventTask = Task { @MainActor in
            await waiter.bringToFront(destination)
        }
        await harness.waitUntilArmed()
        // Charge exactly 2 ms for the simulated app switch. A real fixture
        // sleep can overrun the entire budget before it posts the notification.
        harness.currentTime += activationDelay
        let notificationPostedAt = ContinuousClock.now
        harness.postActivation(pid: targetPID)
        let eventSucceeded = await eventTask.value
        let eventFinished = ContinuousClock.now
        completion.finish()
        let eventTotalElapsed = eventStarted.duration(to: eventFinished) + activationDelay
        let notifyToWakeupElapsed = notificationPostedAt.duration(to: eventFinished)

        // Sample the same simulated switch at t=0 and after each real poll.
        // The first miss cannot race a second task changing the frontmost PID.
        let pollStarted = ContinuousClock.now
        var pollElapsed = Duration.zero
        var pollSucceeded = false
        for _ in 0..<20 {
            let polledFrontmost: pid_t = pollElapsed >= activationDelay ? targetPID : 100
            if polledFrontmost == targetPID {
                pollSucceeded = true
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
            pollElapsed = pollStarted.duration(to: .now)
        }

        let toMs: (Duration) -> Double = { d in
            let c = d.components
            return Double(c.seconds) * 1000.0 + Double(c.attoseconds) / 1e15
        }
        print(
            String(
                format: "ActivationWakeupMeasurement eventTotalMs=%.3f notifyToWakeupMs=%.3f polling50msMs=%.3f",
                toMs(eventTotalElapsed),
                toMs(notifyToWakeupElapsed),
                toMs(pollElapsed)
            )
        )

        XCTAssertTrue(eventSucceeded)
        XCTAssertEqual(harness.stats.removedCount, 1)
        XCTAssertEqual(harness.stats.activeCount, 0)
        XCTAssertTrue(pollSucceeded)
        XCTAssertLessThan(eventTotalElapsed, .milliseconds(25), "Event-driven path took \(eventTotalElapsed)")
        XCTAssertGreaterThanOrEqual(pollElapsed, .milliseconds(45), "50 ms polling baseline took \(pollElapsed)")
        XCTAssertLessThan(eventTotalElapsed, pollElapsed, "Event-driven (\(eventTotalElapsed)) must beat 50 ms polling (\(pollElapsed))")
    }

    func testActivateApplicationFailureCleansUpObserverAndReturnsFalse() async {
        let harness = Harness(frontmostPID: 100)
        harness.activateResult = { _ in false }
        let waiter = harness.makeWaiter()
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })

        let result = await waiter.bringToFront(destination)

        XCTAssertFalse(result)
        XCTAssertEqual(harness.activateCalls, [42])
        XCTAssertEqual(harness.stats.activeCount, 0)
        XCTAssertEqual(harness.stats.addedCount, harness.stats.removedCount)
        XCTAssertTrue(harness.sleepDurations.isEmpty)
    }

    func testDeadDestinationReturnsFalseWithoutActivatingOrObserving() async {
        let harness = Harness(frontmostPID: 100)
        let waiter = harness.makeWaiter()
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { false })

        let result = await waiter.bringToFront(destination)

        XCTAssertFalse(result)
        XCTAssertTrue(harness.activateCalls.isEmpty)
        XCTAssertEqual(harness.stats.addedCount, 0)
        XCTAssertEqual(harness.stats.activeCount, 0)
    }

    func testFrontmostHitAfterActivateReturnsImmediatelyAndRemovesObserver() async {
        let harness = Harness(frontmostPID: 100)
        harness.activateResult = { _ in
            harness.frontmostPID = 42
            return true
        }
        let waiter = harness.makeWaiter()
        let destination = PasteService.Destination(pid: 42, name: "Editor", isAlive: { true })

        let result = await waiter.bringToFront(destination)

        XCTAssertTrue(result)
        XCTAssertEqual(harness.activateCalls, [42])
        XCTAssertEqual(harness.stats.activeCount, 0)
        XCTAssertEqual(harness.stats.addedCount, 1)
        XCTAssertEqual(harness.stats.removedCount, 1)
        XCTAssertTrue(harness.sleepDurations.isEmpty)
    }
}
