import AppKit
import ApplicationServices
import AVFoundation
import os
import XCTest
@testable import Kalam_test

@MainActor
final class InteractionStageMetricsTests: XCTestCase {
    private func makeSpeechBuffer(seconds: Double = 0.75, amplitude: Float = 0.35, sampleRate: Double = 16_000) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let totalFrames = Int(sampleRate * seconds)
        let edgeFrames = min(totalFrames / 5, Int(sampleRate * 0.15))
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames))!
        buffer.frameLength = AVAudioFrameCount(totalFrames)
        let rateF = Float(sampleRate)
        let channel = buffer.floatChannelData![0]
        for i in 0..<totalFrames {
            let phase = (Float(i) / rateF) * (2 * Float.pi) * 220
            let amp: Float = (i < edgeFrames || i >= totalFrames - edgeFrames) ? 0.001 : amplitude
            channel[i] = amp * sin(phase)
        }
        return buffer
    }

    private func makeSilentBuffer(seconds: Double = 0.6, sampleRate: Double = 16_000) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let frames = AVAudioFrameCount(sampleRate * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        return buffer
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "InteractionStageMetricsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "internal.latency.enableStageTiming")
        defaults.set(false, forKey: "internal.latency.speculativeAsrEnabled")
        defaults.set(false, forKey: "internal.latency.snrAwareEnabled")
        defaults.set(50, forKey: "internal.latency.postRollMinMs")
        defaults.set(60, forKey: "internal.latency.postRollMaxMs")
        defaults.set(false, forKey: GeneralSettingsKeys.muteWhileRecording)
        defaults.set(false, forKey: "textCleanup.enabled")
        defaults.set(false, forKey: "internal.itn.enabled")
        return defaults
    }

    private func makeAXStrategies(
        element: AXUIElement,
        pid: pid_t,
        board: NSPasteboard,
        readbackText: String? = nil,
        axSetResult: AXError = .success,
        readDelaySlices: Int = 0
    ) -> PasteService.PasteStrategies {
        var strategies = PasteService.PasteStrategies()
        strategies.pasteboard = board
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.activeModifierFlags = { [] }
        strategies.frontmostPID = { pid }
        strategies.frontmostBundleID = { "com.example.SyntheticEditor" }
        strategies.bundleIDForPID = { _ in "com.example.SyntheticEditor" }
        strategies.axGetPid = { _ in pid }
        strategies.getElementRole = { _ in kAXTextAreaRole as String }
        strategies.getElementSubrole = { _ in nil }
        strategies.resolveFocusedElement = { _ in
            .success(AccessibilityFocusedElementResolution(element: element, appName: "SyntheticEditor", strategy: "test"))
        }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
            .success(AccessibilityFocusedElementResolution(element: element, appName: "SyntheticEditor", strategy: "test"))
        }
        var valueReads = 0
        strategies.getElementValue = { _ in
            valueReads += 1
            if valueReads == 1 { return "" }
            if valueReads - 1 <= readDelaySlices { return "" }
            return readbackText
        }
        strategies.getSelection = { _ in NSRange(location: 0, length: 0) }
        strategies.axSetSelectedText = { _, _ in axSetResult }
        strategies.sleepMilliseconds = { ms in
            try await Task.sleep(for: .milliseconds(ms))
        }
        return strategies
    }

    func testSummaryLineSanitizesTransportAndContainsNoSensitiveText() {
        let metrics = InteractionStageMetrics(
            captureDrainedMs: 22,
            modelWaitMs: 0,
            audioPrepMs: 3,
            asrMs: 41,
            postProcessMs: 2,
            axResolveMs: 4,
            pasteSettleMs: 12,
            dispatchMs: 5,
            verifiedInsertMs: 19,
            longestMainThreadStallMs: 18,
            totalMs: 126,
            outcome: .pasted,
            recovery: .fallbackUnicode,
            pasteLeg: .unicode,
            speculative: .miss,
            transport: "Secret AirPods Name / Transcript Leakage",
            postRollExit: .relativeCap,
            keyUpSnrDb: 19,
            keyUpQuietMs: 60,
            tailFloorDb: -54,
            tailMaxDb: -39,
            quietResetCount: 2,
            specReason: .rejectSuffixPeak,
            specDetailDb: -28,
            screenVocabTerms: 7,
            screenVocabMatches: 2
        )
        let summary = metrics.summaryLine()
        for expected in [
            "captureDrainedMs=22",
            "modelWaitMs=0",
            "audioPrepMs=3",
            "asrMs=41",
            "postProcessMs=2",
            "axResolveMs=4",
            "pasteSettleMs=12",
            "dispatchMs=5",
            "verifiedInsertMs=19",
            "longestMainThreadStallMs=18",
            "totalMs=126",
            "outcome=pasted",
            "recovery=fallback-unicode",
            "pasteLeg=unicode",
            "speculative=miss",
            "transport=unknown",
            "postRollExit=relative-cap",
            "keyUpSnrDb=19",
            "keyUpQuietMs=60",
            "tailFloorDb=-54",
            "tailMaxDb=-39",
            "quietResetCount=2",
            "specReason=reject-suffix-peak",
            "specDetailDb=-28",
            "screenVocabTerms=7",
            "screenVocabMatches=2",
        ] {
            XCTAssertTrue(summary.contains(expected), "Missing \(expected) in \(summary)")
        }
        XCTAssertFalse(summary.contains("Secret"))
        XCTAssertFalse(summary.contains("Transcript"))
        XCTAssertFalse(summary.contains("AirPods"))
    }

    private func blockSynchronously(ms: Int) {
        usleep(useconds_t(ms * 1000))
    }

    func testMainThreadStallTrackerMeasuresInjectedAndRealRunLoopTurns() async {
        var fakeTime = ContinuousClock.now
        let injected = MainThreadStallTracker(now: { fakeTime })
        injected.begin()
        fakeTime += .milliseconds(47)
        XCTAssertEqual(injected.finish(), 47)
        // Idempotent after finish
        fakeTime += .seconds(1)
        XCTAssertEqual(injected.finish(), 47)

        let live = MainThreadStallTracker()
        live.begin()
        await Task.yield()
        blockSynchronously(ms: 35)
        await Task.yield()
        let maxStall = live.finish()
        XCTAssertGreaterThanOrEqual(maxStall, 30)
    }

    func testRuntimeRecordsAllStageMetricsAndExcludesTranscriptFromSummaryOnAXPaste() async throws {
        let secretTranscript = "SENSITIVE_PRIVATE_DICTATION_PAYLOAD"
        let secretAppName = "SecretTextEditor"
        let board = NSPasteboard(name: NSPasteboard.Name("StageMetrics.\(UUID().uuidString)"))
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 4242
        let strategies = makeAXStrategies(
            element: element,
            pid: pid,
            board: board,
            readbackText: secretTranscript,
            axSetResult: .success,
            readDelaySlices: 1
        )
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let asr = ASRService(testingSelection: selection) { _, _ in
            try await Task.sleep(for: .milliseconds(15))
            return ASRTranscript(text: secretTranscript)
        }
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: makeDefaults()
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: secretAppName, isAlive: { true })

        let (session, work) = runtime.releaseRecordingForTesting(
            buffer: makeSpeechBuffer(),
            destination: destination,
            targetElement: element,
            transportTag: "builtin"
        )
        let task = try XCTUnwrap(work)
        await task.value

        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: session, outcome: .pasted))
        let metrics = try XCTUnwrap(runtime.lastInteractionStageMetrics)
        XCTAssertEqual(metrics.outcome, .pasted)
        XCTAssertEqual(metrics.recovery, .none)
        XCTAssertEqual(metrics.pasteLeg, .ax)
        XCTAssertEqual(metrics.transport, "builtin")
        XCTAssertGreaterThanOrEqual(metrics.asrInferenceMs, 10)
        XCTAssertEqual(metrics.asrQueueMs, 0)
        XCTAssertTrue(metrics.summaryLine().contains("asrQueueMs=0"))
        XCTAssertTrue(metrics.summaryLine().contains("asrInferenceMs="))
        XCTAssertGreaterThanOrEqual(metrics.asrMs, 10)
        XCTAssertGreaterThanOrEqual(metrics.verifiedInsertMs, 5)
        XCTAssertGreaterThanOrEqual(metrics.totalMs, metrics.captureDrainedMs + metrics.asrMs)

        let summary = metrics.summaryLine()
        XCTAssertFalse(summary.contains(secretTranscript))
        XCTAssertFalse(summary.contains(secretAppName))
        XCTAssertFalse(summary.contains("SyntheticEditor"))
    }

    func testRuntimeRecordsFallbackSettleAndMainThreadStall() async throws {
        let board = NSPasteboard(name: NSPasteboard.Name("StageMetricsFallback.\(UUID().uuidString)"))
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 4343
        var strategies = makeAXStrategies(
            element: element,
            pid: pid,
            board: board,
            axSetResult: .attributeUnsupported
        )
        var modifierChecks = 0
        strategies.activeModifierFlags = {
            modifierChecks += 1
            // Hold modifier across enough polls so waitForKeyEventSettle reliably exceeds 8 ms.
            return modifierChecks <= 5 ? .maskCommand : []
        }
        strategies.postUnicodeText = { _ in
            Thread.sleep(forTimeInterval: 0.035)
            return true
        }
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let asr = ASRService(testingSelection: selection) { _, _ in
            ASRTranscript(text: "hello world")
        }
        let defaults = makeDefaults()
        // Use max clamp (300 ms) so busy CI runners taking >80 ms in setup don't clamp
        // frontmostSettleDelayMs to 0; activeModifierFlags still clears after 5 polls.
        defaults.set(300, forKey: "internal.latency.pasteDelayShortMs")
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: defaults
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "FallbackEditor", isAlive: { true })

        let (_, work) = runtime.releaseRecordingForTesting(
            buffer: makeSpeechBuffer(),
            destination: destination,
            targetElement: element,
            transportTag: "usb",
            interrupted: true
        )
        let task = try XCTUnwrap(work)
        await task.value

        let metrics = try XCTUnwrap(runtime.lastInteractionStageMetrics)
        XCTAssertEqual(metrics.outcome, .pasted)
        XCTAssertEqual(metrics.recovery, .fallbackUnicode)
        XCTAssertEqual(metrics.pasteLeg, .unicode)
        XCTAssertEqual(metrics.transport, "usb")
        XCTAssertGreaterThanOrEqual(metrics.pasteSettleMs, 8)
        XCTAssertGreaterThanOrEqual(metrics.dispatchMs, 30)
        XCTAssertGreaterThanOrEqual(metrics.longestMainThreadStallMs, 30)
    }

    func testRuntimeRecordsUnconfirmedHeldAndNoSpeechOutcomes() async throws {
        let board = NSPasteboard(name: NSPasteboard.Name("StageMetricsHeld.\(UUID().uuidString)"))
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 4444
        let strategies = makeAXStrategies(
            element: element,
            pid: pid,
            board: board,
            readbackText: "", // Never updates -> deliveryUnconfirmed
            axSetResult: .success,
            readDelaySlices: 99
        )
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let asrCalls = OSAllocatedUnfairLock(initialState: 0)
        let asr = ASRService(testingSelection: selection) { _, _ in
            asrCalls.withLock { $0 += 1 }
            return ASRTranscript(text: "unconfirmed text")
        }
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: makeDefaults()
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "SlowEditor", isAlive: { true })

        let (heldSession, heldWork) = runtime.releaseRecordingForTesting(
            buffer: makeSpeechBuffer(),
            destination: destination,
            targetElement: element
        )
        let heldTask = try XCTUnwrap(heldWork)
        await heldTask.value
        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: heldSession, outcome: .held))
        let heldMetrics = try XCTUnwrap(runtime.lastInteractionStageMetrics)
        XCTAssertEqual(heldMetrics.outcome, .heldUnconfirmed)
        XCTAssertEqual(heldMetrics.recovery, .heldUnconfirmed)
        XCTAssertGreaterThanOrEqual(heldMetrics.verifiedInsertMs, 100)

        runtime.discardHeldTranscript()
        let (_, quietWork) = runtime.releaseRecordingForTesting(
            buffer: makeSilentBuffer(),
            destination: destination,
            targetElement: element
        )
        let quietTask = try XCTUnwrap(quietWork)
        await quietTask.value
        let quietMetrics = try XCTUnwrap(runtime.lastInteractionStageMetrics)
        XCTAssertEqual(quietMetrics.outcome, .noSpeech)
        XCTAssertEqual(quietMetrics.pasteLeg, .none)
        XCTAssertEqual(asrCalls.withLock { $0 }, 1)
    }
}
