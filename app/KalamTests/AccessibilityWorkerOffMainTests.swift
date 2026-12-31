import AppKit
import ApplicationServices
import XCTest
@testable import Kalam_test

@MainActor
final class AccessibilityWorkerOffMainTests: XCTestCase {
    func testRefusedPhaseTimeoutPreventsCaretAndWriteIPC() async {
        let token = AXElementToken(AXUIElementCreateSystemWide())
        var backend = AccessibilityWorker.Backend()
        backend.setMessagingTimeout = { _, _ in false }
        backend.stringForRange = { _, _ in XCTFail("Unbounded prefix read"); return "a" }
        backend.setSelectedText = { _, _ in XCTFail("Unbounded write"); return .success }
        let worker = AccessibilityWorker(backend: backend)
        let prefix = await worker.caretPrefix(token, selection: NSRange(location: 1, length: 0))
        XCTAssertNil(prefix)
        let write = await worker.setSelectedText(token: token, text: "fixture")
        XCTAssertNotEqual(write, .success)
    }

    func testClassificationDoesNotShortenInsertionTimeout() async {
        let clock = LockedState(ContinuousClock.now)
        let limit = LockedState(Float.zero)
        let token = AXElementToken(AXUIElementCreateSystemWide())
        let parent = AXElementToken(AXUIElementCreateApplication(123))
        var backend = AccessibilityWorker.Backend()
        backend.now = { clock.withLock { $0 } }
        backend.setMessagingTimeout = { node, seconds in
            if node == token { limit.withLock { $0 = seconds } }
            return true
        }
        backend.attributeNames = { _ in clock.withLock { $0 += .milliseconds(745) }; return [] }
        backend.elementRole = { $0 == token ? "AXTextArea" : "AXWindow" }
        backend.parent = { _ in parent }
        backend.elementValue = { _ in
            XCTAssertEqual(limit.withLock { $0 }, 0.75, accuracy: 0.001)
            return "before"
        }
        backend.elementSelection = { _ in nil }
        let worker = AccessibilityWorker(backend: backend)
        let kind = await worker.classify(token)
        XCTAssertEqual(kind, .native)
        XCTAssertEqual(limit.withLock { $0 }, 0.75, accuracy: 0.001)
        _ = await worker.prepareInsert(token: token, timeoutOverrideSeconds: nil)
    }

    func testRefusedInsertTimeoutStopsBeforeReadingAXValueOrSelection() async {
        var backend = AccessibilityWorker.Backend()
        backend.setMessagingTimeout = { _, _ in false }
        backend.elementValue = { _ in XCTFail("Unbounded value lookup"); return nil }
        backend.elementSelection = { _ in XCTFail("Unbounded selection lookup"); return nil }
        let worker = AccessibilityWorker(backend: backend)
        let baseline = await worker.prepareInsert(token: AXElementToken(AXUIElementCreateSystemWide()),
                                                  timeoutOverrideSeconds: 0.1)
        XCTAssertNil(baseline)
    }

    func testNoLookupWhenAXRefusesMessageTimeout() async {
        var backend = AccessibilityWorker.Backend()
        backend.setMessagingTimeout = { _, _ in false }
        backend.attributeNames = { _ in XCTFail("Unbounded lookup"); return nil }
        let token = AXElementToken(AXUIElementCreateSystemWide())
        let kind = await AccessibilityWorker(backend: backend).classify(token)
        XCTAssertEqual(kind, .uncertain)
    }


    func testNoLookupIfDeadlineExpiresSettingTimeout() async {
        let time = LockedState(ContinuousClock.now)
        var backend = AccessibilityWorker.Backend()
        backend.now = { time.withLock { $0 } }
        backend.setMessagingTimeout = { _, _ in
            time.withLock { $0 += .milliseconds(51) }
            return true
        }
        backend.attributeNames = { _ in XCTFail("Lookup started past deadline"); return [] }
        let token = AXElementToken(AXUIElementCreateSystemWide())
        let kind = await AccessibilityWorker(backend: backend).classify(token, budget: .milliseconds(50))
        XCTAssertEqual(kind, .uncertain)
    }


    func testWebClassificationChargesFirstLookupAndParentWalkToOneDeadline() async {
        for expireAt in ["attributes", "parent", "never"] {
            let state = LockedState((now: ContinuousClock.now, calls: [String](), limits: [Float]()))
            let token = AXElementToken(AXUIElementCreateSystemWide())
            let parent = AXElementToken(AXUIElementCreateApplication(123))
            var backend = AccessibilityWorker.Backend()
            backend.now = { state.withLock { $0.now } }
            backend.setMessagingTimeout = { _, timeout in
                state.withLock { $0.limits.append(timeout) }
                return true
            }
            backend.attributeNames = { _ in
                state.withLock {
                    $0.calls.append("names")
                    $0.now += .milliseconds(expireAt == "attributes" ? 51 : 10)
                }
                return []
            }
            backend.elementRole = { node in
                state.withLock { $0.calls.append("role") }
                return node == token ? "AXTextArea" : "AXWebArea"
            }
            backend.parent = { _ in
                state.withLock {
                    $0.calls.append("parent")
                    if expireAt == "parent" { $0.now += .milliseconds(41) }
                }
                return parent
            }
            let kind = await AccessibilityWorker(backend: backend).classify(token, budget: .milliseconds(50))
            XCTAssertEqual(kind, expireAt == "never" ? .web : .uncertain)
            let result = state.withLock { $0 }
            let expected = expireAt == "attributes" ? ["names"] : ["names", "role", "parent"]
            XCTAssertEqual(result.calls, expected + (expireAt == "never" ? ["role"] : []))
            XCTAssertEqual(result.limits.last, 0.75)
            XCTAssertEqual(result.limits.dropLast().count, result.calls.count)
            XCTAssertEqual(result.limits.first ?? 0, 0.05, accuracy: 0.0001)
            XCTAssertTrue(result.limits.dropLast().dropFirst().allSatisfy { $0 <= 0.0401 && $0 > 0 })
        }
    }


    private final class LockedState<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value

        init(_ initial: Value) {
            self.storage = initial
        }

        func withLock<R>(_ body: (inout Value) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&storage)
        }
    }

    private func makeEscapeKeyDown() throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 53
        ))
    }

    private func makeDefaults(escapeCancels: Bool = true) -> UserDefaults {
        let suite = "AccessibilityWorkerOffMainTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(escapeCancels, forKey: GeneralSettingsKeys.escapeCancelsRecording)
        return defaults
    }

    func testMainThreadMetricsIncludeTheFinalGapWithoutAnotherTimerFire() async throws {
        let time = LockedState(ContinuousClock.now)
        let metrics = try await measureMainThreadTicks(now: { time.withLock { $0 } }) {
            time.withLock { $0 += .milliseconds(75) }
        }
        XCTAssertEqual(metrics.maxGapMs, 75, accuracy: 0.001)
    }

    private func measureMainThreadTicks(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        while running: @MainActor () async throws -> Void
    ) async throws -> (ticks: Int, maxGapMs: Double) {
        var ticks = 0
        var lastTick = now()
        var maxGapMs = 0.0
        var active = true

        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            guard active else { return }
            let tick = now()
            maxGapMs = max(maxGapMs, lastTick.duration(to: tick).millisecondsDouble)
            lastTick = tick
            ticks += 1
        }
        RunLoop.main.add(timer, forMode: .common)
        defer {
            active = false
            timer.invalidate()
        }

        try await running()
        // The measured operation may finish before the overdue timer gets another turn.
        let finalGapMs = lastTick.duration(to: now()).millisecondsDouble
        return (ticks, max(maxGapMs, finalGapMs))
    }

    func testStalledAXResolveAndReadKeepMainActorResponsiveAndRespectEscape() async throws {
        let fakeToken = AXElementToken(AXUIElementCreateSystemWide())
        let state = LockedState((
            document: "before",
            setCalls: 0,
            ranOffMain: true,
            onResolveEnter: (@Sendable () -> Void)?(nil)
        ))

        var backend = AccessibilityWorker.Backend()
        backend.isProcessTrusted = { true }
        backend.resolveFocusedElement = { snapshot, _ in
            if Thread.isMainThread {
                state.withLock { $0.ranOffMain = false }
            }
            let callback = state.withLock { $0.onResolveEnter }
            callback?()
            Thread.sleep(forTimeInterval: 0.45)
            return .success(AccessibilityFocusedElementResolution(
                element: fakeToken.element,
                appName: snapshot?.localizedName ?? "StalledEditor",
                strategy: "test-stalled"
            ))
        }
        backend.setMessagingTimeout = { _, _ in true }
        backend.attributeNames = { _ in [] }
        backend.parent = { _ in AXElementToken(AXUIElementCreateApplication(42)) }
        backend.elementPid = { _ in
            if Thread.isMainThread { state.withLock { $0.ranOffMain = false } }
            return 42
        }
        backend.elementRole = { node in
            if node != fakeToken { return "AXWindow" }
            if Thread.isMainThread { state.withLock { $0.ranOffMain = false } }
            return "AXTextField"
        }
        backend.elementSubrole = { _ in nil }
        backend.elementValue = { _ in
            if Thread.isMainThread { state.withLock { $0.ranOffMain = false } }
            Thread.sleep(forTimeInterval: 0.15)
            return state.withLock { $0.document }
        }
        backend.elementSelection = { _ in NSRange(location: 6, length: 0) }
        backend.setSelectedText = { _, text in
            if Thread.isMainThread { state.withLock { $0.ranOffMain = false } }
            state.withLock {
                $0.setCalls += 1
                $0.document += text
            }
            return .success
        }

        let worker = AccessibilityWorker(backend: backend, queueLabel: "test.ax.stalled.paste")
        var strategies = PasteService.PasteStrategies()
        strategies.accessibilityWorker = worker
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.frontmostPID = { 42 }
        strategies.frontmostBundleID = { nil }
        strategies.frontmostAppSnapshot = { AccessibilityAppSnapshot(pid: 42, localizedName: "StalledEditor") }
        strategies.postUnicodeText = { _ in XCTFail("Should succeed via AX"); return false }
        strategies.postCmdV = { _ in XCTFail("Should succeed via AX"); return false }

        let paster = PasteService(strategies: strategies)
        let metrics = try await measureMainThreadTicks {
            try await paster.paste(" world", preferPid: 42, pidPostingEnabled: false)
        }
        print("[1.2-Metric] paste-stalled-ax ticks=\(metrics.ticks) maxMainGapMs=\(String(format: "%.2f", metrics.maxGapMs))")

        let snapshot = state.withLock { $0 }
        XCTAssertTrue(snapshot.ranOffMain, "All AX IPC backend calls must execute off the main thread")
        XCTAssertEqual(snapshot.setCalls, 1)
        XCTAssertEqual(snapshot.document, "before world")
        XCTAssertGreaterThanOrEqual(metrics.ticks, 15, "MainActor runloop must stay responsive while AX IPC blocks for 600ms")
        XCTAssertLessThan(metrics.maxGapMs, 100.0, "MainActor must not experience the 450ms AX IPC stall")

        // Now verify Escape cancellation during an in-flight stalled AX resolve (< 25ms response).
        let (enteredStream, enteredContinuation) = AsyncStream<ContinuousClock.Instant>.makeStream()
        let pasteErrorBox = LockedState<Error?>(nil)
        state.withLock {
            $0.document = "before"
            $0.setCalls = 0
            $0.onResolveEnter = { enteredContinuation.yield(.now) }
        }
        let runtime = DictationRuntime(paster: paster, overlay: makeSessionOverlay(), accessibilityWorker: worker)
        defer { runtime.overlay.hide() }
        runtime.overlay.prewarm()
        let defaults = makeDefaults(escapeCancels: true)
        let session = runtime.beginDictationForTesting(phase: .transcribing)
        runtime.overlay.showTranscribing()
        let destination = PasteService.Destination(pid: 42, name: "StalledEditor", isAlive: { true })
        XCTAssertTrue(runtime.acceptTranscribedText("Dictated text", session: session, destination: destination))

        let transcription = Task {
            do {
                try await paster.paste("Dictated text", preferPid: 42, pidPostingEnabled: false)
            } catch {
                pasteErrorBox.withLock { $0 = error }
            }
        }
        runtime.setDictationWorkForTesting(session: session, transcription: transcription)

        var enteredIterator = enteredStream.makeAsyncIterator()
        let maybeEnteredAt = await enteredIterator.next()
        let axEnteredAt = try XCTUnwrap(maybeEnteredAt)

        XCTAssertTrue(runtime.overlay.isWindowVisibleForTesting)
        XCTAssertEqual(runtime.overlay.presentationStateForTesting.presentation.canonicalState, .transcribing)
        let escStart = ContinuousClock.now
        runtime.handleEscapeEvent(try makeEscapeKeyDown(), defaults: defaults)
        let escNow = ContinuousClock.now
        let escElapsedMs = escStart.duration(to: escNow).millisecondsDouble
        let sinceAXEnterMs = axEnteredAt.duration(to: escNow).millisecondsDouble
        print("[1.2-Metric] paste-escape-latencyMs=\(String(format: "%.2f", escElapsedMs)) sinceAXEnterMs=\(String(format: "%.2f", sinceAXEnterMs))")

        XCTAssertLessThan(escElapsedMs, 25.0, "Escape handling on @MainActor must complete promptly without waiting for stalled AX IPC")
        XCTAssertLessThan(sinceAXEnterMs, 100.0, "Escape must run while the 450ms AX IPC is still blocked, not after it unblocks")
        XCTAssertTrue(transcription.isCancelled)
        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: session, outcome: .held))
        XCTAssertEqual(runtime.heldTranscriptForTesting?.text, "Dictated text")
        XCTAssertEqual(runtime.overlayMessageForTesting, "Transcript ready. Paste into StalledEditor?")

        await transcription.value
        let caughtError = pasteErrorBox.withLock { $0 }
        XCTAssertTrue(caughtError is CancellationError, "Cancelled paste must throw CancellationError before writing (got \(String(describing: caughtError)))")
        XCTAssertEqual(state.withLock { $0.setCalls }, 0, "Cancelled paste must not write to stalled editor")
    }

    // A real session presents its indicator before Escape. Prewarming alone
    // leaves the first window presentation inside the timed cancellation.
    // Don't let window placement trigger the simulated session's AX stall.
    private func makeSessionOverlay() -> DictationOverlayController {
        var placement = AccessibilityWorker.Backend()
        placement.isProcessTrusted = { false }
        let worker = AccessibilityWorker(backend: placement, queueLabel: "test.ax.overlay.placement")
        return DictationOverlayController(accessibilityWorker: worker, frontmostAppSnapshotProvider: { nil })
    }

    func testStalledRecordingFocusCaptureDoesNotBlockMainActorOrEscape() async throws {
        let (enteredStream, enteredContinuation) = AsyncStream<ContinuousClock.Instant>.makeStream()
        let ranOffMain = LockedState(true)

        var backend = AccessibilityWorker.Backend()
        backend.resolveFocusedElement = { snapshot, _ in
            if Thread.isMainThread { ranOffMain.withLock { $0 = false } }
            enteredContinuation.yield(.now)
            Thread.sleep(forTimeInterval: 0.45)
            return .success(AccessibilityFocusedElementResolution(
                element: AXUIElementCreateSystemWide(),
                appName: snapshot?.localizedName ?? "StalledEditor",
                strategy: "test-stalled"
            ))
        }

        let worker = AccessibilityWorker(backend: backend, queueLabel: "test.ax.stalled.recording")
        let runtime = DictationRuntime(overlay: makeSessionOverlay(), accessibilityWorker: worker)
        defer { runtime.overlay.hide() }
        runtime.overlay.prewarm()
        let defaults = makeDefaults(escapeCancels: true)
        let session = runtime.beginDictationForTesting(phase: .recording(locked: false))
        runtime.overlay.showRecording(isHoldMode: true)

        runtime.beginRecordingFocusCaptureForTesting(
            session: session,
            appSnapshot: AccessibilityAppSnapshot(pid: 42, localizedName: "StalledEditor")
        )
        let focusTask = try XCTUnwrap(runtime.focusCaptureForTesting)

        var iterator = enteredStream.makeAsyncIterator()
        let maybeEnteredAt = await iterator.next()
        let axEnteredAt = try XCTUnwrap(maybeEnteredAt)

        let observationStart = ContinuousClock.now
        let metrics = try await measureMainThreadTicks {
            try await Task.sleep(for: .milliseconds(120))
        }
        let observed = ContinuousClock.now
        // Snapshot before Escape. Reporting a failed assertion here can itself stall the main actor.
        let wasVisible = runtime.overlay.isWindowVisibleForTesting
        let state = runtime.overlay.presentationStateForTesting.presentation.canonicalState
        let escStart = ContinuousClock.now
        runtime.handleEscapeEvent(try makeEscapeKeyDown(), defaults: defaults)
        let escNow = ContinuousClock.now
        let escElapsedMs = escStart.duration(to: escNow).millisecondsDouble
        let sinceAXEnterMs = axEnteredAt.duration(to: escNow).millisecondsDouble
        let detail = "ticks=\(metrics.ticks) maxMainGapMs=\(metrics.maxGapMs) " +
            "resumeMs=\(axEnteredAt.duration(to: observationStart).millisecondsDouble) " +
            "observeMs=\(observationStart.duration(to: observed).millisecondsDouble) " +
            "snapshotMs=\(observed.duration(to: escStart).millisecondsDouble) " +
            "escapeMs=\(escElapsedMs) sinceAXEnterMs=\(sinceAXEnterMs)"
        print("[1.2-Metric] recording-focus-stalled-ax \(detail)")
        XCTAssertGreaterThanOrEqual(metrics.ticks, 5, detail)
        XCTAssertLessThan(metrics.maxGapMs, 50.0, detail)
        XCTAssertTrue(wasVisible)
        XCTAssertEqual(state, .listening)
        XCTAssertLessThan(escElapsedMs, 25.0, detail)
        XCTAssertLessThan(sinceAXEnterMs, 250.0, detail)
        XCTAssertEqual(runtime.dictationStateForTesting, .cancelled(session: session, reason: .userEsc))
        XCTAssertEqual(runtime.overlayMessageForTesting, "Recording canceled")
        XCTAssertTrue(focusTask.isCancelled)

        await focusTask.value
        XCTAssertTrue(ranOffMain.withLock { $0 })
        XCTAssertNil(runtime.targetElementForTesting, "Cancelled focus capture must not populate targetElement")
    }

    func testSequentialPasteRequestsPreserveStrictFIFOOrdering() async throws {
        let fakeToken = AXElementToken(AXUIElementCreateSystemWide())
        let (firstEnteredStream, firstEnteredContinuation) = AsyncStream<Void>.makeStream()
        let state = LockedState((document: "", insertedOrder: [String](), firstEnteredSent: false))

        var backend = AccessibilityWorker.Backend()
        backend.isProcessTrusted = { true }
        backend.resolveFocusedElement = { snapshot, _ in
            if !state.withLock({ let was = $0.firstEnteredSent; $0.firstEnteredSent = true; return was }) {
                firstEnteredContinuation.yield()
                Thread.sleep(forTimeInterval: 0.25)
            } else {
                Thread.sleep(forTimeInterval: 0.01)
            }
            return .success(AccessibilityFocusedElementResolution(
                element: fakeToken.element,
                appName: snapshot?.localizedName ?? "Editor",
                strategy: "test-fifo"
            ))
        }
        backend.setMessagingTimeout = { _, _ in true }
        backend.attributeNames = { _ in [] }
        backend.parent = { _ in AXElementToken(AXUIElementCreateApplication(42)) }
        backend.elementPid = { _ in 42 }
        backend.elementRole = { $0 == fakeToken ? "AXTextField" : "AXWindow" }
        backend.elementSubrole = { _ in nil }
        backend.elementValue = { _ in state.withLock { $0.document } }
        backend.elementSelection = { _ in
            let len = state.withLock { $0.document.utf16.count }
            return NSRange(location: len, length: 0)
        }
        backend.setSelectedText = { _, text in
            state.withLock {
                $0.insertedOrder.append(text)
                $0.document += text
            }
            return .success
        }

        let worker = AccessibilityWorker(backend: backend, queueLabel: "test.ax.fifo")
        var strategies = PasteService.PasteStrategies()
        strategies.accessibilityWorker = worker
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.frontmostPID = { 42 }
        strategies.frontmostAppSnapshot = { AccessibilityAppSnapshot(pid: 42, localizedName: "Editor") }
        strategies.postUnicodeText = { _ in false }
        strategies.postCmdV = { _ in false }

        let paster = PasteService(strategies: strategies)

        let first = Task { try await paster.paste("first|", preferPid: 42, pidPostingEnabled: false) }
        var iterator = firstEnteredStream.makeAsyncIterator()
        await iterator.next()

        // Submit second and third while first is blocked in AX; FIFO turn order must prevail.
        let second = Task { try await paster.paste("second|", preferPid: 42, pidPostingEnabled: false) }
        await Task.yield()
        let third = Task { try await paster.paste("third", preferPid: 42, pidPostingEnabled: false) }

        try await first.value
        try await second.value
        try await third.value

        let finalState = state.withLock { $0 }
        XCTAssertEqual(finalState.insertedOrder, ["first|", "second|", "third"])
        XCTAssertEqual(finalState.document, "first|second|third")
    }

    func testNewRecordingRefreshesScreenBeforePreviousToastHides() {
        let frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let a = DictationOverlayController.PlacementScreen(id: "a", frame: frame, visibleFrame: frame)
        let b = DictationOverlayController.PlacementScreen(id: "b", frame: frame, visibleFrame: frame)
        var current = a
        let controller = DictationOverlayController(
            screensProvider: { [a, b] }, mainScreenProvider: { current },
            frontmostAppSnapshotProvider: { nil }
        )
        defer { controller.hide() }
        controller.showInfoAndAutoHide("Done")
        XCTAssertEqual(controller.placementScreenForTesting, a)
        current = b
        controller.showStarting()
        XCTAssertEqual(controller.placementScreenForTesting, b)
        current = a
        controller.showRecording(isHoldMode: true)
        XCTAssertEqual(controller.placementScreenForTesting, b)
        controller.showError("Stalled", action: .openMicrophoneSettings, autoHideAfter: nil)
        controller.showRecording(isHoldMode: true, recoveringFromStall: true)
        XCTAssertEqual(controller.placementScreenForTesting, b)
        controller.showInfoAndAutoHide("Done")
        controller.showRecording(isHoldMode: false)
        XCTAssertEqual(controller.placementScreenForTesting, a)
    }

    func testStalledOverlayPlacementUpdatesWhenActiveAndIgnoresStaleResultAfterHideOrNewShow() async throws {
        let screenA = DictationOverlayController.PlacementScreen(
            id: "screen-a",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875)
        )
        let screenB = DictationOverlayController.PlacementScreen(
            id: "screen-b",
            frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 1440, y: 0, width: 1920, height: 1055)
        )
        let fakeToken = AXElementToken(AXUIElementCreateSystemWide())
        let hooks = LockedState<(onResolve: (@Sendable () -> Void)?, onFrame: (@Sendable () -> Void)?)>((nil, nil))

        var backend = AccessibilityWorker.Backend()
        backend.isProcessTrusted = { true }
        backend.resolveFocusedElement = { _, _ in
            let cb = hooks.withLock { $0.onResolve }
            cb?()
            Thread.sleep(forTimeInterval: 0.25)
            return .success(AccessibilityFocusedElementResolution(
                element: fakeToken.element,
                appName: "Editor",
                strategy: "test-placement"
            ))
        }
        backend.elementFrame = { _ in
            let cb = hooks.withLock { $0.onFrame }
            cb?()
            Thread.sleep(forTimeInterval: 0.25)
            // AX top-left coordinates mapping into screenB in AppKit coordinates
            return CGRect(x: 1600, y: 100, width: 200, height: 40)
        }

        let worker = AccessibilityWorker(backend: backend, queueLabel: "test.ax.overlay")
        let controller = DictationOverlayController(
            accessibilityWorker: worker,
            screensProvider: { [screenA, screenB] },
            mainScreenProvider: { screenA },
            frontmostAppSnapshotProvider: { AccessibilityAppSnapshot(pid: 42, localizedName: "Editor") }
        )

        let secondary = DictationOverlayController(
            accessibilityWorker: worker,
            screensProvider: { [screenB, screenA] },
            mainScreenProvider: { screenB },
            frontmostAppSnapshotProvider: { nil }
        )
        XCTAssertEqual(secondary.flipAXRect(CGRect(x: 0, y: 100, width: 2, height: 10)).minY, 790)

        // 1. Active session: showRecording returns immediately on screenA, then moves to screenB when AX returns.
        controller.prewarm()
        XCTAssertNil(controller.placementScreenForTesting)
        // AX cannot complete until showRecording returns. Cold window creation
        // on a shared runner is unrelated to whether placement blocks the UI.
        let returned = DispatchSemaphore(value: 0)
        hooks.withLock { $0.onResolve = {
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(returned.wait(timeout: .now() + 5), .success)
        } }
        controller.showStarting()
        let startingPlacement = controller.placementTaskForTesting
        controller.showRecording(isHoldMode: true)
        returned.signal()
        XCTAssertNotNil(startingPlacement)
        XCTAssertEqual(startingPlacement, controller.placementTaskForTesting)
        XCTAssertEqual(controller.placementScreenForTesting, screenA)
        XCTAssertEqual(controller.windowFrameForTesting?.midX ?? 0, screenA.frame.midX, accuracy: 2.0)

        let placementTask1 = try XCTUnwrap(controller.placementTaskForTesting)
        await placementTask1.value
        XCTAssertEqual(controller.placementScreenForTesting, screenB)
        XCTAssertEqual(controller.windowFrameForTesting?.midX ?? 0, screenB.frame.midX, accuracy: 2.0)

        // 2. Hidden before AX placement finishes: stale result must be ignored.
        controller.hide()
        controller.invalidatePlacementScreenForTesting()
        let (hideEnteredStream, hideEnteredCont) = AsyncStream<Void>.makeStream()
        hooks.withLock { $0.onResolve = { hideEnteredCont.yield() } }
        controller.showRecording(isHoldMode: true)
        let placementTask2 = try XCTUnwrap(controller.placementTaskForTesting)
        var hideIter = hideEnteredStream.makeAsyncIterator()
        await hideIter.next()
        XCTAssertEqual(controller.placementScreenForTesting, screenA)

        controller.hide()
        XCTAssertTrue(placementTask2.isCancelled)
        await placementTask2.value
        XCTAssertNil(controller.placementScreenForTesting)
        XCTAssertEqual(controller.windowFrameForTesting?.midX ?? 0, screenA.frame.midX, accuracy: 2.0)
        XCTAssertFalse(controller.presentationStateForTesting.isAnimating)

        // 3. Superseded by a newer show before refinePlacementIfMoved finishes: stale result must be ignored.
        hooks.withLock { $0.onResolve = nil }
        controller.invalidatePlacementScreenForTesting()
        controller.prewarm()
        XCTAssertNil(controller.placementScreenForTesting)

        let (refineEnteredStream, refineEnteredCont) = AsyncStream<Void>.makeStream()
        hooks.withLock { $0.onFrame = { refineEnteredCont.yield() } }
        controller.showRecording(isHoldMode: true)
        controller.refinePlacementIfMoved(focusHint: fakeToken.element)
        let refineTask = try XCTUnwrap(controller.placementTaskForTesting)
        var refineIter = refineEnteredStream.makeAsyncIterator()
        await refineIter.next()

        // Newer transition supersedes the in-flight refinePlacementIfMoved generation.
        controller.showInfoAndAutoHide("Recording canceled")
        XCTAssertTrue(refineTask.isCancelled)
        await refineTask.value
        XCTAssertEqual(controller.placementScreenForTesting, screenA, "Stale refinePlacementIfMoved must not move a newer overlay")
    }
}
