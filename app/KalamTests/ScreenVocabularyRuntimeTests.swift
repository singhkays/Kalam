import AppKit
import ApplicationServices
import AVFoundation
import XCTest
@testable import Kalam_test
import KalamTextEngine

@MainActor
final class ScreenVocabularyRuntimeTests: XCTestCase {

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

    private func makeDefaults() -> UserDefaults {
        let suite = "ScreenVocabularyRuntimeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: GeneralSettingsKeys.muteWhileRecording)
        defaults.set(true, forKey: GeneralSettingsKeys.escapeCancelsRecording)
        defaults.set(60, forKey: "internal.latency.postRollMinMs")
        defaults.set(120, forKey: "internal.latency.postRollMaxMs")
        defaults.set(20, forKey: "internal.latency.pasteDelayShortMs")
        defaults.set(20, forKey: "internal.latency.pasteDelayLongMs")
        defaults.set(false, forKey: "internal.latency.snrAwareEnabled")
        defaults.set(false, forKey: "internal.latency.speculativeAsrEnabled")
        defaults.set(false, forKey: "textCleanup.hexCleanupEnabled")
        return defaults
    }

    private func makeSpeechBuffer(durationSeconds: Double = 0.75) -> AVAudioPCMBuffer {
        let sampleRate = 16_000.0
        let totalFrames = Int(sampleRate * durationSeconds)
        let edgeFrames = min(totalFrames / 5, Int(sampleRate * 0.15))
        let count = AVAudioFrameCount(totalFrames)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
        buffer.frameLength = count
        let data = buffer.floatChannelData![0]
        for i in 0..<totalFrames {
            let phase = (Float(i) / Float(sampleRate)) * (2.0 * .pi) * 220.0
            let amp: Float = (i < edgeFrames || i >= totalFrames - edgeFrames) ? 0.001 : 0.35
            data[i] = amp * sin(phase)
        }
        return buffer
    }

    private func makeAXStrategies(
        element: AXUIElement,
        pid: pid_t,
        captured: LockedState<String?>
    ) -> PasteService.PasteStrategies {
        let board = NSPasteboard(name: NSPasteboard.Name("SVRuntime.\(UUID().uuidString)"))
        var strategies = PasteService.PasteStrategies()
        strategies.pasteboard = board
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.activeModifierFlags = { [] }
        strategies.frontmostPID = { pid }
        strategies.frontmostBundleID = { "com.example.Editor" }
        strategies.bundleIDForPID = { _ in "com.example.Editor" }
        strategies.axGetPid = { _ in pid }
        strategies.getElementRole = { _ in kAXTextAreaRole as String }
        strategies.getElementSubrole = { _ in nil }
        strategies.resolveFocusedElement = { _ in
            .success(AccessibilityFocusedElementResolution(element: element, appName: "Editor", strategy: "test"))
        }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
            .success(AccessibilityFocusedElementResolution(element: element, appName: "Editor", strategy: "test"))
        }
        strategies.getElementValue = { _ in captured.withLock { $0 } ?? "" }
        strategies.getSelection = { _ in NSRange(location: 0, length: 0) }
        strategies.axSetSelectedText = { _, text in
            captured.withLock { $0 = text }
            return .success
        }
        strategies.sleepMilliseconds = { _ in }
        return strategies
    }

    private func makeWorker(
        document: String? = "file:///repo/DictationRuntime.swift",
        text: String? = "AccessibilityWorker GRPC",
        secureFocused: Bool = false,
        delay: TimeInterval = 0,
        onEnter: (@Sendable () -> Void)? = nil
    ) -> ScreenVocabularyWorker {
        let appToken = AXElementToken(AXUIElementCreateApplication(4101))
        let focusedToken = AXElementToken(AXUIElementCreateApplication(4102))
        let windowToken = AXElementToken(AXUIElementCreateApplication(4103))
        let textToken = AXElementToken(AXUIElementCreateApplication(4104))

        var backend = ScreenVocabularyWorker.Backend.testingStub()
        backend.isProcessTrusted = { true }
        backend.isSecureEventInputEnabled = { false }
        backend.secureInputOwnerPID = { nil }
        backend.makeAppElement = { _ in
            onEnter?()
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            return appToken
        }
        backend.focusedElement = { _ in focusedToken }
        backend.focusedWindow = { _ in windowToken }
        backend.elementRole = { _ in kAXStaticTextRole as String }
        backend.elementSubrole = { token in
            if secureFocused && token == focusedToken {
                return kAXSecureTextFieldSubrole as String
            }
            return nil
        }
        backend.elementChildren = { token in
            token == windowToken ? [textToken] : []
        }
        backend.elementStringAttribute = { token, attr in
            if token == windowToken && attr == (kAXDocumentAttribute as String) {
                return document
            }
            if token == textToken && attr == (kAXValueAttribute as String) {
                return text
            }
            return nil
        }
        return ScreenVocabularyWorker(backend: backend)
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testDefaultDictationPastesWithoutReadingWindowVocabulary() async throws {
        let pasted = LockedState<String?>(nil)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 4242
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let asr = ASRService(testingSelection: selection) { _, _ in
            ASRTranscript(text: "check accessibility worker in dictation runtime dot swift")
        }
        let worker = makeWorker()
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: makeAXStrategies(element: element, pid: pid, captured: pasted)),
            screenVocabularyWorker: worker,
            defaults: makeDefaults()
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "Editor", isAlive: { true })
        let appSnapshot = AccessibilityAppSnapshot(pid: pid, localizedName: "Editor")

        let sessionID = runtime.beginSyntheticRecordingForTesting(
            destination: destination,
            targetElement: element,
            transportTag: "builtin"
        )
        runtime.beginScreenVocabularyCaptureForTesting(session: sessionID, appSnapshot: appSnapshot)
        let capture = runtime.screenVocabularyCaptureForTesting
        XCTAssertNil(capture)
        await capture?.value
        XCTAssertNil(worker.lastCaptureDiagnosticsForTesting)
        XCTAssertTrue(runtime.activeSessionScreenVocabularyForTesting == nil)

        runtime.feedSyntheticBufferForTesting(makeSpeechBuffer())
        let task = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        await task.value

        let result = try XCTUnwrap(pasted.withLock { $0 })
        XCTAssertFalse(result.isEmpty)
        XCTAssertFalse(result.contains("AccessibilityWorker"))
        XCTAssertFalse(result.contains("DictationRuntime.swift"))
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.screenVocabMatches, 0)
    }

    func testEndToEndScreenVocabularyRestoresIdentifiersAndClearsAfterCommit() async throws {
        let pasted = LockedState<String?>(nil)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 4242
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let asr = ASRService(testingSelection: selection) { _, _ in
            ASRTranscript(text: "check accessibility worker in dictation runtime dot swift")
        }
        let worker = makeWorker()
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: makeAXStrategies(element: element, pid: pid, captured: pasted)),
            screenVocabularyWorker: worker,
            screenVocabularyEnabled: true,
            defaults: makeDefaults()
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "Editor", isAlive: { true })
        let appSnapshot = AccessibilityAppSnapshot(pid: pid, localizedName: "Editor")

        let sessionID = runtime.beginSyntheticRecordingForTesting(
            destination: destination,
            targetElement: element,
            transportTag: "builtin"
        )
        runtime.beginScreenVocabularyCaptureForTesting(session: sessionID, appSnapshot: appSnapshot)
        try await waitUntil { runtime.activeSessionScreenVocabularyForTesting != nil }

        runtime.feedSyntheticBufferForTesting(makeSpeechBuffer())
        let task = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        await task.value

        XCTAssertEqual(pasted.withLock { $0 }, "check AccessibilityWorker in DictationRuntime.swift")
        XCTAssertNil(runtime.activeSessionScreenVocabularyForTesting, "Screen vocabulary must be cleared after commit")
        XCTAssertEqual(worker.lastCaptureDiagnosticsForTesting?.status, .ok)
        XCTAssertEqual(worker.lastCaptureDiagnosticsForTesting?.fragmentsCount, 1)
        XCTAssertGreaterThan(runtime.lastInteractionStageMetrics?.screenVocabTerms ?? 0, 0)
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.screenVocabMatches, 2)
    }

    func testLateWorkerFromSupersededSessionCannotLeakIntoNextSession() async throws {
        let gate = DispatchSemaphore(value: 0)
        let workerEntered = LockedState(false)
        let calls = LockedState(0)

        let appToken = AXElementToken(AXUIElementCreateApplication(5101))
        let windowToken = AXElementToken(AXUIElementCreateApplication(5103))
        var backend = ScreenVocabularyWorker.Backend.testingStub()
        backend.isProcessTrusted = { true }
        backend.isSecureEventInputEnabled = { false }
        backend.secureInputOwnerPID = { nil }
        backend.makeAppElement = { _ in
            let callIndex = calls.withLock { $0 += 1; return $0 }
            if callIndex == 1 {
                workerEntered.withLock { $0 = true }
                _ = gate.wait(timeout: .now() + 2.0)
            }
            return appToken
        }
        backend.focusedElement = { _ in nil }
        backend.focusedWindow = { _ in windowToken }
        backend.elementRole = { _ in kAXStaticTextRole as String }
        backend.elementSubrole = { _ in nil }
        backend.elementChildren = { _ in [] }
        backend.elementStringAttribute = { token, attr in
            guard token == windowToken && attr == (kAXDocumentAttribute as String) else { return nil }
            let current = calls.withLock { $0 }
            return current == 1 ? "file:///repo/OldSessionSecret.swift" : nil
        }

        let worker = ScreenVocabularyWorker(backend: backend)
        let pasted = LockedState<String?>(nil)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 4243
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let asr = ASRService(testingSelection: selection) { _, _ in
            ASRTranscript(text: "check old session secret")
        }
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: makeAXStrategies(element: element, pid: pid, captured: pasted)),
            screenVocabularyWorker: worker,
            screenVocabularyEnabled: true,
            defaults: makeDefaults()
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "Editor", isAlive: { true })
        let appSnapshot = AccessibilityAppSnapshot(pid: pid, localizedName: "Editor")

        let first = runtime.beginSyntheticRecordingForTesting(destination: destination, targetElement: element, transportTag: "builtin")
        runtime.beginScreenVocabularyCaptureForTesting(session: first, appSnapshot: appSnapshot)
        try await waitUntil { workerEntered.withLock { $0 } }

        // Transition Session 1 into finalizing (non-blocking) and supersede with Session 2
        // before Session 1's delayed worker finishes.
        let stopTask = runtime.stopSyntheticRecordingForTesting()
        let second = runtime.beginSyntheticRecordingForTesting(destination: destination, targetElement: element, transportTag: "builtin")
        XCTAssertNotEqual(first, second)

        // Release Session 1's delayed worker and wait briefly for it to finish.
        gate.signal()
        try await Task.sleep(for: .milliseconds(80))
        await stopTask?.value

        XCTAssertNil(runtime.activeSessionScreenVocabularyForTesting, "Session 1 terms must never attach to Session 2")

        runtime.feedSyntheticBufferForTesting(makeSpeechBuffer())
        let task = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        await task.value

        XCTAssertEqual(pasted.withLock { $0 }, "check old session secret")
    }

    func testStalledWorkerDoesNotBlockKeyUpAndCancelsCleanly() async throws {
        let pasted = LockedState<String?>(nil)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 4244
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let asr = ASRService(testingSelection: selection) { _, _ in
            ASRTranscript(text: "quick dictation")
        }
        let stalled = LockedState(false)
        let worker = makeWorker(onEnter: {
            stalled.withLock { $0 = true }
            Thread.sleep(forTimeInterval: 1)
            stalled.withLock { $0 = false }
        })
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: makeAXStrategies(element: element, pid: pid, captured: pasted)),
            overlay: DictationOverlayController(frontmostAppSnapshotProvider: { nil }),
            screenVocabularyWorker: worker,
            screenVocabularyEnabled: true,
            defaults: makeDefaults()
        )
        defer { runtime.terminate() }
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "Editor", isAlive: { true })
        let appSnapshot = AccessibilityAppSnapshot(pid: pid, localizedName: "Editor")

        let sessionID = runtime.beginSyntheticRecordingForTesting(destination: destination, targetElement: element, transportTag: "builtin")
        // Real key-up follows a visible recording. Start the actual worker before
        // stopping, otherwise cancellation can prevent it from ever entering AX.
        runtime.overlay.showRecording(isHoldMode: true)
        runtime.feedSyntheticBufferForTesting(makeSpeechBuffer())
        runtime.beginScreenVocabularyCaptureForTesting(session: sessionID, appSnapshot: appSnapshot)
        let capture = try XCTUnwrap(runtime.screenVocabularyCaptureForTesting)
        try await waitUntil { stalled.withLock { $0 } }
        XCTAssertTrue(stalled.withLock { $0 }, "The vocabulary worker must already be stalled at key-up")
        XCTAssertTrue(runtime.overlay.isWindowVisibleForTesting, "Recording must already be visible at key-up")
        let started = ContinuousClock.now
        let task = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        let returned = ContinuousClock.now
        await task.value
        let elapsed = started.duration(to: .now)

        let metrics = runtime.lastInteractionStageMetrics
        let detail = "stopMs=\(started.duration(to: returned).millisecondsDouble) totalMs=\(elapsed.millisecondsDouble) " +
            "drainMs=\(metrics?.captureDrainedMs ?? -1) asrMs=\(metrics?.asrMs ?? -1) " +
            "postMs=\(metrics?.postProcessMs ?? -1) mainStallMs=\(metrics?.longestMainThreadStallMs ?? -1)"
        XCTAssertTrue(stalled.withLock { $0 }, "Delivery must finish while the worker is blocked. \(detail)")
        XCTAssertTrue(capture.isCancelled)
        XCTAssertLessThan(elapsed, .milliseconds(600), "Key-up must not wait on stalled 1s screen vocab worker. \(detail)")
        XCTAssertEqual(pasted.withLock { $0 }, "quick dictation")
        XCTAssertNil(runtime.screenVocabularyCaptureForTesting)
        XCTAssertNil(runtime.activeSessionScreenVocabularyForTesting)
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.screenVocabTerms, 0)
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.screenVocabMatches, 0)
        await capture.value
        XCTAssertNil(runtime.activeSessionScreenVocabularyForTesting)
    }

    func testSpeculativePreprocessWithoutVocabIsDiscardedWhenVocabArrives() async throws {
        let pasted = LockedState<String?>(nil)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 4245
        let defaults = makeDefaults()
        defaults.set(true, forKey: "internal.latency.speculativeAsrEnabled")

        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let asr = ASRService(testingSelection: selection) { _, _ in
            ASRTranscript(text: "open accessibility worker")
        }
        let worker = makeWorker(document: nil, text: "AccessibilityWorker")
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: makeAXStrategies(element: element, pid: pid, captured: pasted)),
            screenVocabularyWorker: worker,
            screenVocabularyEnabled: true,
            defaults: defaults
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "Editor", isAlive: { true })
        let appSnapshot = AccessibilityAppSnapshot(pid: pid, localizedName: "Editor")

        let sessionID = runtime.beginSyntheticRecordingForTesting(
            destination: destination,
            targetElement: element,
            transportTag: "builtin",
            watchSpeculative: true
        )
        // Feed audio first so speculative ASR pre-processes WITHOUT screen vocabulary.
        runtime.feedSyntheticBufferForTesting(makeSpeechBuffer(durationSeconds: 1.0))
        // Now capture screen vocabulary before key-up.
        runtime.beginScreenVocabularyCaptureForTesting(session: sessionID, appSnapshot: appSnapshot)
        try await waitUntil { runtime.activeSessionScreenVocabularyForTesting != nil }

        let task = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        await task.value

        XCTAssertEqual(pasted.withLock { $0 }, "open AccessibilityWorker")
        XCTAssertNil(runtime.activeSessionScreenVocabularyForTesting)
    }

    func testSecureFieldStoresNoVocabulary() async throws {
        let runtime = DictationRuntime(
            screenVocabularyWorker: makeWorker(secureFocused: true),
            screenVocabularyEnabled: true,
            defaults: makeDefaults()
        )
        let destination = PasteService.Destination(pid: 4246, name: "PasswordApp", isAlive: { true })
        let sessionID = runtime.beginSyntheticRecordingForTesting(destination: destination, transportTag: "builtin")
        runtime.beginScreenVocabularyCaptureForTesting(
            session: sessionID,
            appSnapshot: AccessibilityAppSnapshot(pid: 4246, localizedName: "PasswordApp")
        )
        try await waitUntil { runtime.screenVocabularyCaptureForTesting == nil }
        XCTAssertNil(runtime.activeSessionScreenVocabularyForTesting)
    }

    func testReleasedSessionCannotAuthorizeSpeculativeCleanup() throws {
        var runtime: DictationRuntime? = DictationRuntime(defaults: makeDefaults())
        _ = runtime?.beginSyntheticRecordingForTesting(transportTag: "builtin")
        let provider = try XCTUnwrap(runtime?.vocabularyProviderForTesting)
        XCTAssertTrue(provider().settled)
        runtime = nil
        XCTAssertFalse(provider().settled)
        XCTAssertNil(provider().snapshot)
    }

    func testEscapeScreenLockSleepAndTerminateClearVocabularyAndHeldExcludesScreenTerms() async throws {
        let distributed = NotificationCenter()
        let workspace = NotificationCenter()
        let worker = makeWorker(document: "file:///repo/DictationRuntime.swift", text: "Supabase Kalam")
        let runtime = DictationRuntime(
            screenVocabularyWorker: worker,
            screenVocabularyEnabled: true,
            distributedNotificationCenter: distributed,
            workspaceNotificationCenter: workspace,
            defaults: makeDefaults()
        )
        let appSnapshot = AccessibilityAppSnapshot(pid: 4247, localizedName: "Editor")

        // 1. Escape cancel clears vocab.
        let s1 = runtime.beginSyntheticRecordingForTesting(transportTag: "builtin")
        runtime.beginScreenVocabularyCaptureForTesting(session: s1, appSnapshot: appSnapshot)
        try await waitUntil { runtime.activeSessionScreenVocabularyForTesting != nil }
        let esc = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 53
        ))
        runtime.handleEscapeEvent(esc, defaults: makeDefaults())
        XCTAssertNil(runtime.activeSessionScreenVocabularyForTesting)

        // 2. Screen lock clears vocab.
        let s2 = runtime.beginSyntheticRecordingForTesting(transportTag: "builtin")
        runtime.beginScreenVocabularyCaptureForTesting(session: s2, appSnapshot: appSnapshot)
        try await waitUntil { runtime.activeSessionScreenVocabularyForTesting != nil }
        distributed.post(name: SessionRecoveryPolicy.HeldTranscriptLifetime.screenLockedNotificationName, object: nil)
        XCTAssertNil(runtime.activeSessionScreenVocabularyForTesting)
        runtime.handleEscapeEvent(esc, defaults: makeDefaults())

        // 3. Screens sleep clears vocab.
        let s3 = runtime.beginSyntheticRecordingForTesting(transportTag: "builtin")
        runtime.beginScreenVocabularyCaptureForTesting(session: s3, appSnapshot: appSnapshot)
        try await waitUntil { runtime.activeSessionScreenVocabularyForTesting != nil }
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertNil(runtime.activeSessionScreenVocabularyForTesting)
        runtime.handleEscapeEvent(esc, defaults: makeDefaults())

        // 4. HeldTranscript does NOT retain screen vocabulary leading words on paste failure.
        let failingPasted = LockedState<String?>(nil)
        let failingElement = AXUIElementCreateSystemWide()
        var failingStrategies = makeAXStrategies(element: failingElement, pid: 4247, captured: failingPasted)
        failingStrategies.axSetSelectedText = { _, _ in .failure }
        failingStrategies.isProcessTrusted = { false }
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let failingASR = ASRService(testingSelection: selection) { _, _ in
            ASRTranscript(text: "check supabase in dictation runtime")
        }
        let failingRuntime = DictationRuntime(
            asr: failingASR,
            selectedASRModel: { selection },
            paster: PasteService(strategies: failingStrategies),
            screenVocabularyWorker: worker,
            screenVocabularyEnabled: true,
            defaults: makeDefaults()
        )
        failingRuntime.frontmostPIDOverrideForTesting = { 4247 }
        let s4 = failingRuntime.beginSyntheticRecordingForTesting(
            destination: PasteService.Destination(pid: 4247, name: "Editor", isAlive: { true }),
            targetElement: failingElement,
            transportTag: "builtin"
        )
        failingRuntime.beginScreenVocabularyCaptureForTesting(session: s4, appSnapshot: appSnapshot)
        try await waitUntil { failingRuntime.activeSessionScreenVocabularyForTesting != nil }
        failingRuntime.feedSyntheticBufferForTesting(makeSpeechBuffer())
        let stop4 = try XCTUnwrap(failingRuntime.stopSyntheticRecordingForTesting())
        await stop4.value
        let held = try XCTUnwrap(failingRuntime.heldTranscriptForTesting)
        XCTAssertEqual(held.text, "check Supabase in DictationRuntime")
        XCTAssertFalse(held.protectedLeadingWords.contains("supabase"))
        XCTAssertFalse(held.protectedLeadingWords.contains("dictation"))
        XCTAssertNil(failingRuntime.activeSessionScreenVocabularyForTesting)

        // 5. Terminate clears vocab.
        let s5 = runtime.beginSyntheticRecordingForTesting(transportTag: "builtin")
        runtime.beginScreenVocabularyCaptureForTesting(session: s5, appSnapshot: appSnapshot)
        try await waitUntil { runtime.activeSessionScreenVocabularyForTesting != nil }
        runtime.terminate()
        XCTAssertNil(runtime.activeSessionScreenVocabularyForTesting)
    }
}
