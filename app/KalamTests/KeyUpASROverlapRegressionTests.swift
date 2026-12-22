import AVFoundation
import KalamTextEngine
import os
import XCTest
@testable import Kalam_test

/// Deterministic headless regression tests for click-gated key-up ASR overlap
/// and non-destructive speculative candidate parking.
///
/// Uses only public/internal `SpeculativeASRPolicy`, `SpeculativeASRSession`,
/// and `DictationRuntime` APIs that also exist on `origin/main`, so revert-to-fail
/// verification can run directly against a reverted `SpeculativeASR.swift`.
@MainActor
final class KeyUpASROverlapRegressionTests: XCTestCase {

    // MARK: - Waveform Helpers

    private func sine(
        amplitude: Float,
        seconds: Double,
        frequency: Float = 220,
        sampleRate: Int = 16_000
    ) -> [Float] {
        let count = Int((Double(sampleRate) * seconds).rounded())
        guard count > 0 else { return [] }
        guard amplitude > 0 else { return [Float](repeating: 0, count: count) }
        let rateF = Float(sampleRate)
        return (0..<count).map { idx in
            amplitude * sin(2 * Float.pi * frequency * Float(idx) / rateF)
        }
    }

    private func sineSamples(
        amplitude: Float,
        count: Int,
        frequency: Float = 220,
        sampleRate: Int = 16_000
    ) -> [Float] {
        guard count > 0 else { return [] }
        guard amplitude > 0 else { return [Float](repeating: 0, count: count) }
        let rateF = Float(sampleRate)
        return (0..<count).map { idx in
            amplitude * sin(2 * Float.pi * frequency * Float(idx) / rateF)
        }
    }

    /// Sharp, isolated mechanical key-up transient (< 20 ms, peaking near -28..-29 dBFS)
    /// modeled as a 2.4 kHz chassis resonance with exponential ring-down over room floor.
    private func mechanicalKeyUpClick(
        peak: Float = 0.038,
        durationMs: Int = 10,
        decayTauMs: Float = 2.0,
        floorAmplitude: Float = 0.001,
        sampleRate: Int = 16_000
    ) -> [Float] {
        let count = (sampleRate * durationMs) / 1000
        let rateF = Float(sampleRate)
        let tauSamples = max(1, (rateF * decayTauMs) / 1000.0)
        return (0..<count).map { idx in
            let env = exp(-Float(idx) / tauSamples)
            let impulse = peak * env * cos(2 * Float.pi * 2_400 * Float(idx) / rateF)
            let floor = floorAmplitude * sin(2 * Float.pi * 220 * Float(idx) / rateF)
            return impulse + floor
        }
    }

    private func makeBuffer(from samples: [Float], sampleRate: Double = 16_000) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let channel = buffer.floatChannelData![0]
        samples.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress, !samples.isEmpty {
                channel.update(from: base, count: samples.count)
            }
        }
        return buffer
    }

    private var processor: TranscriptPostProcessor {
        TranscriptPostProcessor(
            cleanupConfig: .defaults,
            dictionaryEngine: ReplacementCompiler.compile(entries: [])
        )
    }

    private func makeQuality() -> SpeechQualityGuard.Diagnostics {
        SpeechQualityGuard.Diagnostics(
            verdict: true,
            noiseFloorDb: -55,
            speechThresholdDb: -45,
            peakDb: -8,
            requiredWindows: 6,
            maxRunWindows: 25,
            totalWindows: 40
        )
    }

    private func makeOutcome(snapshotCount: Int, padMs: Int = 300, text: String) -> SpeculativeASROutcome {
        SpeculativeASROutcome(
            snapshotSampleCount: snapshotCount,
            padMs: padMs,
            originalSampleCount: snapshotCount,
            trimmedSampleCount: snapshotCount,
            trimCompletedAt: .now,
            quality: makeQuality(),
            asrInputMs: snapshotCount / 16,
            text: text,
            asrDurationMs: 12
        )
    }

    private func makeReplayDefaults() -> UserDefaults {
        let suite = "KeyUpASROverlapRegressionTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "internal.latency.enableStageTiming")
        defaults.set(true, forKey: "internal.latency.speculativeAsrEnabled")
        defaults.set(true, forKey: "internal.latency.snrAwareEnabled")
        defaults.set(60, forKey: "internal.latency.postRollMinMs")
        defaults.set(120, forKey: "internal.latency.postRollMaxMs")
        defaults.set(false, forKey: "duckEnabled")
        defaults.set(true, forKey: "textCleanup.enabled")
        defaults.set(false, forKey: "internal.itn.enabled")
        defaults.set(true, forKey: GeneralSettingsKeys.escapeCancelsRecording)
        return defaults
    }

    private func makeReplayAXStrategies(
        element: AXUIElement,
        pid: pid_t,
        onInsert: @escaping @MainActor (String) -> Void
    ) -> PasteService.PasteStrategies {
        var strategies = PasteService.PasteStrategies()
        strategies.pasteboard = NSPasteboard(name: NSPasteboard.Name("KeyUpOverlap.\(UUID().uuidString)"))
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.activeModifierFlags = { [] }
        strategies.frontmostPID = { pid }
        strategies.frontmostBundleID = { "com.example.KeyUpOverlapEditor" }
        strategies.bundleIDForPID = { _ in "com.example.KeyUpOverlapEditor" }
        strategies.axGetPid = { _ in pid }
        strategies.getElementRole = { _ in kAXTextAreaRole as String }
        strategies.getElementSubrole = { _ in nil }
        strategies.resolveFocusedElement = { _ in
            .success(AccessibilityFocusedElementResolution(element: element, appName: "KeyUpOverlapEditor", strategy: "test"))
        }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
            .success(AccessibilityFocusedElementResolution(element: element, appName: "KeyUpOverlapEditor", strategy: "test"))
        }
        strategies.getElementValue = { _ in nil }
        strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
        strategies.postUnicodeText = { text in
            onInsert(text)
            return true
        }
        strategies.sleepMilliseconds = { ms in
            try await Task.sleep(for: .milliseconds(ms))
        }
        return strategies
    }

    // MARK: - 1. Clean Immediate Release -> t=0 Key-Up Overlap Launch & Reuse

    /// Clean immediate release with 12 ms trailing quiet (continuous word filled the 256 ms ring
    /// so no full 20 ms quiet window exists yet) AND 20 ms trailing quiet at t=0 must launch
    /// key-up ASR overlap immediately on the first snapshot without waiting 15 ms, then reuse cleanly.
    func testCleanImmediateReleaseLaunchesKeyUpOverlapImmediatelyAndReuses() async {
        // Case A: continuous speech up to 12 ms before key-up (trailingQuietMs == 0 on 20 ms windows)
        let speechA = sine(amplitude: 0.35, seconds: 0.65)
        let tailQuietA = sine(amplitude: 0.001, seconds: 0.012) // 12 ms quiet
        let keyUpPcmA = speechA + tailQuietA
        let drainedPcmA = keyUpPcmA + sine(amplitude: 0.001, seconds: 0.080)

        let captureA = ScriptedRingCapture(
            generation: 1,
            initial: .init(pcm: keyUpPcmA, sessionPeakDb: -12)
        )
        let settledA = expectation(description: "immediate overlap decides on t=0 snapshot (12 ms quiet)")
        var decodeStartedA = false
        captureA.onWaitForNextBuffer = { settledA.fulfill() }

        let sessionA = SpeculativeASRSession(
            generation: 1,
            capture: captureA,
            isReady: { true },
            decode: { [weak self] samples, count, padMs, _ in
                var pcm = consume samples
                defer { pcm.secureZero() }
                decodeStartedA = true
                settledA.fulfill()
                guard let self else { return .failedOrCancelled }
                return .transcribed(self.makeOutcome(snapshotCount: count, padMs: padMs, text: "clean twelve ms"))
            }
        )
        defer { sessionA.cancel() }

        sessionA.handoff(expectedGeneration: 1)
        sessionA.watchPostRoll(
            enabled: true,
            isBluetooth: false,
            padMs: 300,
            snrConstants: .init(),
            keyUpStartedAt: .now,
            postProcessor: processor,
            isCurrent: { true }
        )
        await fulfillment(of: [settledA], timeout: 2)
        XCTAssertTrue(decodeStartedA, "Clean 12 ms immediate release must launch key-up overlap on the t=0 snapshot")

        var finalA = await sessionA.finishCapture(after: Task { CapturedPCM(drainedPcmA) }).take()
        defer { finalA.secureZero() }
        let resultA = await sessionA.tailResult(finalSamples: finalA, padMs: 300, floorMarginDb: 5)
        guard case .transcribed(let outcomeA) = resultA else {
            return XCTFail("Expected immediate overlap decode to be reused cleanly")
        }
        XCTAssertEqual(outcomeA.text, "clean twelve ms")
        XCTAssertEqual(sessionA.lastDiagnosticReason, .hit)
        XCTAssertEqual(captureA.requestedRanges, [0..<keyUpPcmA.count])

        // Case B: 20 ms trailing quiet at keyUpStartedAt == .now (old code waited 15 ms before launching)
        let keyUpPcmB = sine(amplitude: 0.001, seconds: 0.10)
            + sine(amplitude: 0.35, seconds: 0.55)
            + sine(amplitude: 0.001, seconds: 0.020)
        let drainedPcmB = keyUpPcmB + sine(amplitude: 0.001, seconds: 0.080)

        let captureB = ScriptedRingCapture(
            generation: 2,
            initial: .init(pcm: keyUpPcmB, sessionPeakDb: -12)
        )
        let settledB = expectation(description: "immediate overlap decides on t=0 snapshot (20 ms quiet)")
        var decodeStartedB = false
        captureB.onWaitForNextBuffer = { settledB.fulfill() }

        let sessionB = SpeculativeASRSession(
            generation: 2,
            capture: captureB,
            isReady: { true },
            decode: { [weak self] samples, count, padMs, _ in
                var pcm = consume samples
                defer { pcm.secureZero() }
                decodeStartedB = true
                settledB.fulfill()
                guard let self else { return .failedOrCancelled }
                return .transcribed(self.makeOutcome(snapshotCount: count, padMs: padMs, text: "clean twenty ms"))
            }
        )
        defer { sessionB.cancel() }

        sessionB.handoff(expectedGeneration: 2)
        sessionB.watchPostRoll(
            enabled: true,
            isBluetooth: false,
            padMs: 300,
            snrConstants: .init(),
            keyUpStartedAt: .now,
            postProcessor: processor,
            isCurrent: { true }
        )
        await fulfillment(of: [settledB], timeout: 2)
        XCTAssertTrue(decodeStartedB, "20 ms trailing quiet at key-up must launch immediately at t=0 without 15 ms delay")

        var finalB = await sessionB.finishCapture(after: Task { CapturedPCM(drainedPcmB) }).take()
        defer { finalB.secureZero() }
        let resultB = await sessionB.tailResult(finalSamples: finalB, padMs: 300, floorMarginDb: 5)
        guard case .transcribed(let outcomeB) = resultB else {
            return XCTFail("Expected 20 ms clean release overlap to reuse")
        }
        XCTAssertEqual(outcomeB.text, "clean twenty ms")
        XCTAssertEqual(sessionB.lastDiagnosticReason, .hit)
    }

    // MARK: - 2. Mechanical Key-Up Click (< 20 ms at -28..-29 dBFS) Reuses Without Second Decode (§7.23)

    func testMechanicalKeyUpClickInPostRollAndKeyUpRingReusesWithoutDiscardedDecode() async {
        // Part A: Mechanical key-up click arrives during post-roll suffix (10 ms after key-up snapshot)
        let keyUpPcm = sine(amplitude: 0.001, seconds: 0.12)
            + sine(amplitude: 0.35, seconds: 0.55)
            + sine(amplitude: 0.001, seconds: 0.030)
        let postRollWithClick = sine(amplitude: 0.001, seconds: 0.010)
            + mechanicalKeyUpClick(peak: 0.038, durationMs: 10, decayTauMs: 2.0, floorAmplitude: 0.001) // -28.4 dBFS
            + sine(amplitude: 0.001, seconds: 0.080)
        let drainedPcm = keyUpPcm + postRollWithClick

        // Direct reuse policy check for both -28.4 dBFS and -24 dBFS (above 0.06 peak ceiling) isolated clicks
        XCTAssertEqual(
            SpeculativeASRPolicy.evaluateReuse(
                snapshotSampleCount: keyUpPcm.count,
                finalSamples: drainedPcm,
                floorMarginDb: 5
            ),
            .reusable,
            "Isolated -28.4 dBFS <20 ms mechanical key-up click surrounded by quiet must reuse overlap decode"
        )

        let harderClickPcm = keyUpPcm
            + sine(amplitude: 0.001, seconds: 0.010)
            + mechanicalKeyUpClick(peak: 0.063, durationMs: 10, decayTauMs: 2.0, floorAmplitude: 0.001) // -24.0 dBFS
            + sine(amplitude: 0.001, seconds: 0.080)
        XCTAssertEqual(
            SpeculativeASRPolicy.evaluateReuse(
                snapshotSampleCount: keyUpPcm.count,
                finalSamples: harderClickPcm,
                floorMarginDb: 5
            ),
            .reusable,
            "Isolated -24 dBFS <20 ms mechanical key-up click must not be peak-rejected"
        )

        // End-to-end session check: overlap launches at key-up and reuses despite post-roll click (1 decode total)
        let capture = ScriptedRingCapture(
            generation: 1,
            initial: .init(pcm: keyUpPcm, sessionPeakDb: -12)
        )
        let decoded = expectation(description: "key-up overlap decode starts")
        var decodeInvocations = 0
        capture.onWaitForNextBuffer = { decoded.fulfill() }

        let session = SpeculativeASRSession(
            generation: 1,
            capture: capture,
            isReady: { true },
            decode: { [weak self] samples, count, padMs, _ in
                var pcm = consume samples
                defer { pcm.secureZero() }
                decodeInvocations += 1
                decoded.fulfill()
                guard let self else { return .failedOrCancelled }
                return .transcribed(self.makeOutcome(snapshotCount: count, padMs: padMs, text: "click survived"))
            }
        )
        defer { session.cancel() }

        session.handoff(expectedGeneration: 1)
        session.watchPostRoll(
            enabled: true,
            isBluetooth: false,
            padMs: 300,
            snrConstants: .init(),
            keyUpStartedAt: .now,
            postProcessor: processor,
            isCurrent: { true }
        )
        await fulfillment(of: [decoded], timeout: 2)
        XCTAssertEqual(decodeInvocations, 1)

        var final = await session.finishCapture(after: Task { CapturedPCM(drainedPcm) }).take()
        defer { final.secureZero() }
        let result = await session.tailResult(finalSamples: final, padMs: 300, floorMarginDb: 5)
        guard case .transcribed(let outcome) = result else {
            return XCTFail("Post-roll mechanical click must reuse overlap decode instead of forcing a second decode")
        }
        XCTAssertEqual(outcome.text, "click survived")
        XCTAssertEqual(session.lastDiagnosticReason, .hit)
        XCTAssertEqual(decodeInvocations, 1)

        // Part B: Mechanical key-up click already landed near the trailing edge of the key-up ring
        // (16 ms pre-quiet + 6 ms click + 6 ms post-quiet -> 20 ms trailingQuietMs == 0)
        let ringClickPcm = sine(amplitude: 0.001, seconds: 0.12)
            + sine(amplitude: 0.35, seconds: 0.55)
            + sine(amplitude: 0.001, seconds: 0.016)
            + mechanicalKeyUpClick(peak: 0.036, durationMs: 8, decayTauMs: 1.8, floorAmplitude: 0.001) // -28.9 dBFS
            + sine(amplitude: 0.001, seconds: 0.006)
        let drainedRingClick = ringClickPcm + sine(amplitude: 0.001, seconds: 0.080)

        let ringCapture = ScriptedRingCapture(
            generation: 2,
            initial: .init(pcm: ringClickPcm, sessionPeakDb: -12)
        )
        let ringSettled = expectation(description: "trailing key-up ring click launches t=0 overlap")
        var ringDecodeStarted = false
        ringCapture.onWaitForNextBuffer = { ringSettled.fulfill() }

        let ringSession = SpeculativeASRSession(
            generation: 2,
            capture: ringCapture,
            isReady: { true },
            decode: { [weak self] samples, count, padMs, _ in
                var pcm = consume samples
                defer { pcm.secureZero() }
                ringDecodeStarted = true
                ringSettled.fulfill()
                guard let self else { return .failedOrCancelled }
                return .transcribed(self.makeOutcome(snapshotCount: count, padMs: padMs, text: "ring click ok"))
            }
        )
        defer { ringSession.cancel() }

        ringSession.handoff(expectedGeneration: 2)
        ringSession.watchPostRoll(
            enabled: true,
            isBluetooth: false,
            padMs: 300,
            snrConstants: .init(),
            keyUpStartedAt: .now,
            postProcessor: processor,
            isCurrent: { true }
        )
        await fulfillment(of: [ringSettled], timeout: 2)
        XCTAssertTrue(ringDecodeStarted, "Isolated mechanical click at trailing edge of key-up ring must not block t=0 overlap")

        var finalRing = await ringSession.finishCapture(after: Task { CapturedPCM(drainedRingClick) }).take()
        defer { finalRing.secureZero() }
        let ringResult = await ringSession.tailResult(finalSamples: finalRing, padMs: 300, floorMarginDb: 5)
        guard case .transcribed(let ringOutcome) = ringResult else {
            return XCTFail("Expected trailing-ring click overlap to reuse cleanly")
        }
        XCTAssertEqual(ringOutcome.text, "ring click ok")
        XCTAssertEqual(ringSession.lastDiagnosticReason, .hit)
    }

    // MARK: - 3. Partial-Window & Adaptive-Floor Reversals Survive Until Final Drain (§7.24)

    func testPartialWindowReversalSurvivesMidHoldAndReusesWithoutRedundantRetry() async {
        // Room tone at -45 dBFS (0.0079 sine -> RMS -45 dBFS, quietThreshold = -40 dBFS).
        let floorAmp: Float = 0.0079
        let basePcm = sine(amplitude: 0.35, seconds: 0.65) + sine(amplitude: floorAmp, seconds: 0.10) // 12_000 samples
        // 8 ms partial-window flutter right before key-up at -37.5 dBFS (0.019 sine: > -40 dBFS threshold alone,
        // but when completed by 12+ ms of -45 dBFS room tone during drain, the 20 ms RMS drops to -40.4 dBFS <= -40 dBFS).
        let partialFlutter = sine(amplitude: 0.019, seconds: 0.008) // 128 samples
        let keyUpPcm = basePcm + partialFlutter
        let drainedPcm = keyUpPcm + sine(amplitude: floorAmp, seconds: 0.092)

        let capture = ScriptedRingCapture(
            generation: 1,
            callbacks: [
                .init(pcm: basePcm, sessionPeakDb: -12),
                .init(pcm: keyUpPcm, sessionPeakDb: -12),
            ]
        )
        let holdConsumed = expectation(description: "recording watcher consumes both callbacks")
        capture.onIdle = { holdConsumed.fulfill() }

        var decodeCount = 0
        var firstDecodeCancelled = false
        let session = SpeculativeASRSession(
            generation: 1,
            capture: capture,
            isReady: { true },
            decode: { [weak self] samples, count, padMs, _ in
                var pcm = consume samples
                defer { pcm.secureZero() }
                decodeCount += 1
                if Task.isCancelled { firstDecodeCancelled = true }
                guard let self else { return .failedOrCancelled }
                return .transcribed(self.makeOutcome(snapshotCount: count, padMs: padMs, text: "partial reversal hit"))
            }
        )
        defer { session.cancel() }

        session.watchRecording(
            enabled: true,
            isBluetooth: false,
            padMs: 300,
            snrConstants: .init(),
            isCurrent: { true },
            postProcessor: processor
        )
        await fulfillment(of: [holdConsumed], timeout: 2)

        session.handoff(expectedGeneration: 1)
        let keyUpInspected = expectation(description: "post-roll watcher inspects key-up ring")
        capture.onSnapshotRead = { keyUpInspected.fulfill() }
        session.watchPostRoll(
            enabled: true,
            isBluetooth: false,
            padMs: 300,
            snrConstants: .init(),
            keyUpStartedAt: .now,
            postProcessor: processor,
            isCurrent: { true }
        )
        await fulfillment(of: [keyUpInspected], timeout: 2)

        var final = await session.finishCapture(after: Task { CapturedPCM(drainedPcm) }).take()
        defer { final.secureZero() }
        let result = await session.tailResult(finalSamples: final, padMs: 300, floorMarginDb: 5)
        guard case .transcribed(let outcome) = result else {
            return XCTFail("Mid-hold candidate must survive brief partial-window flutter and reuse after drain")
        }
        XCTAssertFalse(firstDecodeCancelled)
        XCTAssertEqual(outcome.text, "partial reversal hit")
        XCTAssertEqual(session.lastDiagnosticReason, .hit)
        XCTAssertEqual(decodeCount, 1, "Partial-window reversal must not trigger a wasted retry decode")
    }

    func testAdaptiveFloorReversalParksCandidateNonDestructivelyAndReusesAfterDrain() async {
        // 2 windows (-52 dBFS) + 2 windows (-48 dBFS) = 80 ms quiet before mid-hold snapshot (floor p05 = -52, thresh = -47).
        let basePcm = sine(amplitude: 0.35, seconds: 0.67)
            + sine(amplitude: 0.0035, seconds: 0.04) // 2 windows @ -52 dBFS
            + sine(amplitude: 0.0056, seconds: 0.04) // 2 windows @ -48 dBFS
        // Right before key-up: 30 ms of steady -43 dBFS room tone (> -47 dBFS ring threshold for > 18 ms).
        let keyUpShift = sine(amplitude: 0.010, seconds: 0.03)
        let keyUpPcm = basePcm + keyUpShift
        // During drain, 1.2 s of steady -43 dBFS room tone shifts the adaptive p05 floor from -52 dBFS to -43 dBFS
        // (new threshold = -38 dBFS), reversing the entire suffix to quiet/reusable.
        let drainedPcm = keyUpPcm + sine(amplitude: 0.010, seconds: 1.2)

        let capture = ScriptedRingCapture(
            generation: 1,
            callbacks: [
                .init(pcm: basePcm, sessionPeakDb: -12),
                .init(pcm: keyUpPcm, sessionPeakDb: -12),
            ]
        )
        let holdConsumed = expectation(description: "recording watcher processes floor shift before handoff")
        capture.onIdle = { holdConsumed.fulfill() }

        let session = SpeculativeASRSession(
            generation: 1,
            capture: capture,
            isReady: { true },
            decode: { [weak self] samples, count, padMs, _ in
                var pcm = consume samples
                defer { pcm.secureZero() }
                guard let self else { return .failedOrCancelled }
                return .transcribed(self.makeOutcome(snapshotCount: count, padMs: padMs, text: "adaptive floor hit"))
            }
        )
        defer { session.cancel() }

        session.watchRecording(
            enabled: true,
            isBluetooth: false,
            padMs: 300,
            snrConstants: .init(),
            isCurrent: { true },
            postProcessor: processor
        )
        await fulfillment(of: [holdConsumed], timeout: 2)

        session.handoff(expectedGeneration: 1)
        // Drain completes without launching a second decode; the parked mid-hold candidate must still be reusable.
        var final = await session.finishCapture(after: Task { CapturedPCM(drainedPcm) }).take()
        defer { final.secureZero() }
        let result = await session.tailResult(finalSamples: final, padMs: 300, floorMarginDb: 5)
        guard case .transcribed(let outcome) = result else {
            return XCTFail("Non-destructively parked candidate must survive adaptive-floor shift and reuse after drain")
        }
        XCTAssertEqual(outcome.text, "adaptive floor hit")
        XCTAssertEqual(session.lastDiagnosticReason, .hit)
    }

    // MARK: - 4. Ending Accuracy Is Sacred: Trailing Speech, Soft Endings & Resumed Speech Always Reject

    func testEndingAccuracy_TrailingSpeechSoftEndingsAndDecayingSyllablesAreNeverClassifiedAsClicks() async {
        let baseQuiet = sine(amplitude: 0.001, seconds: 0.12)
            + sine(amplitude: 0.35, seconds: 0.50)
            + sine(amplitude: 0.001, seconds: 0.06)
        let snap = baseQuiet.count

        // (a) 40 ms moderate resumed speech burst (-28 dBFS peak) + 80 ms quiet
        let burst40ms = baseQuiet
            + sine(amplitude: 0.001, seconds: 0.015)
            + sine(amplitude: 0.038, seconds: 0.040)
            + sine(amplitude: 0.001, seconds: 0.080)
        XCTAssertFalse(
            SpeculativeASRPolicy.canReuse(snapshotSampleCount: snap, finalSamples: burst40ms, floorMarginDb: 5),
            "40 ms resumed speech burst must never classify as a click"
        )

        // (b) 150 ms resumed speech burst (-22 dBFS peak) + 80 ms quiet
        let burst150ms = baseQuiet
            + sine(amplitude: 0.001, seconds: 0.015)
            + sine(amplitude: 0.075, seconds: 0.150)
            + sine(amplitude: 0.001, seconds: 0.080)
        XCTAssertFalse(
            SpeculativeASRPolicy.canReuse(snapshotSampleCount: snap, finalSamples: burst150ms, floorMarginDb: 5),
            "150 ms resumed speech burst must never classify as a click"
        )

        // (c) Decaying syllable crossing the snapshot boundary (NO pre-impulse quiet separation!)
        let decayingAcrossCutoff = sine(amplitude: 0.001, seconds: 0.12)
            + sine(amplitude: 0.35, seconds: 0.48)
            + sine(amplitude: 0.045, seconds: 0.020) // active right up to cutoff
        let cutoffSnap = decayingAcrossCutoff.count
        let decayingSuffix = mechanicalKeyUpClick(peak: 0.036, durationMs: 8, decayTauMs: 2.0, floorAmplitude: 0.001)
            + sine(amplitude: 0.001, seconds: 0.080)
        XCTAssertFalse(
            SpeculativeASRPolicy.canReuse(
                snapshotSampleCount: cutoffSnap,
                finalSamples: decayingAcrossCutoff + decayingSuffix,
                floorMarginDb: 5
            ),
            "Decaying syllable continuous across cutoff boundary must never classify as a click"
        )

        // (d) Low-level trailing negation/word (-36 dBFS RMS, peak 0.022, 70 ms duration in -50 dBFS room)
        let roomFloor = sine(amplitude: 0.0045, seconds: 0.12) // -50 dBFS
            + sine(amplitude: 0.35, seconds: 0.50)
            + sine(amplitude: 0.0045, seconds: 0.06)
        let softTrailingWord = roomFloor
            + sine(amplitude: 0.0045, seconds: 0.015)
            + sine(amplitude: 0.022, seconds: 0.070) // soft word at -36 dBFS
            + sine(amplitude: 0.0045, seconds: 0.080)
        XCTAssertFalse(
            SpeculativeASRPolicy.canReuse(snapshotSampleCount: roomFloor.count, finalSamples: softTrailingWord, floorMarginDb: 5),
            "Low-level 70 ms trailing word must reject speculative candidate"
        )

        // (e) Flat 14 ms consonant burst (-28.4 dBFS peak, uniform envelope -> low crest & spread energy)
        let flat14msBurst = baseQuiet
            + sine(amplitude: 0.001, seconds: 0.015)
            + sine(amplitude: 0.038, seconds: 0.014)
            + sine(amplitude: 0.001, seconds: 0.080)
        XCTAssertFalse(
            SpeculativeASRPolicy.canReuse(snapshotSampleCount: snap, finalSamples: flat14msBurst, floorMarginDb: 5),
            "Flat 14 ms spoken burst must fail crest/concentration checks and reject"
        )

        // (f) Short spike right at the very end of drain (< 20 ms post-quiet — could be rising word onset)
        let lateRisingOnset = baseQuiet
            + sine(amplitude: 0.001, seconds: 0.020)
            + mechanicalKeyUpClick(peak: 0.038, durationMs: 6, decayTauMs: 1.5, floorAmplitude: 0.001)
            + sine(amplitude: 0.001, seconds: 0.008) // only 8 ms quiet after onset (< 20 ms)
        XCTAssertFalse(
            SpeculativeASRPolicy.canReuse(snapshotSampleCount: snap, finalSamples: lateRisingOnset, floorMarginDb: 5),
            "Transient near drain end without >= 20 ms trailing quiet must reject"
        )

        // (g) Active mid-word speech at key-up must NOT launch immediate t=0 key-up overlap
        let activeKeyUpPcm = sine(amplitude: 0.001, seconds: 0.12) + sine(amplitude: 0.35, seconds: 0.55)
        let activeCapture = ScriptedRingCapture(
            generation: 1,
            initial: .init(pcm: activeKeyUpPcm, sessionPeakDb: -12)
        )
        let activeWaited = expectation(description: "active speech waits for post-roll without firing at t=0")
        var activeDecoded = false
        activeCapture.onWaitForNextBuffer = { activeWaited.fulfill() }

        let activeSession = SpeculativeASRSession(
            generation: 1,
            capture: activeCapture,
            isReady: { true },
            decode: { samples, _, _, _ in
                var pcm = consume samples
                defer { pcm.secureZero() }
                activeDecoded = true
                return .failedOrCancelled
            }
        )
        defer { activeSession.cancel() }

        activeSession.handoff(expectedGeneration: 1)
        activeSession.watchPostRoll(
            enabled: true,
            isBluetooth: false,
            padMs: 300,
            snrConstants: .init(),
            keyUpStartedAt: .now,
            postProcessor: processor,
            isCurrent: { true }
        )
        await fulfillment(of: [activeWaited], timeout: 2)
        XCTAssertFalse(activeDecoded, "Active speech at key-up must not launch immediate t=0 overlap")
    }

    func testEndingAccuracy_ParkedCandidateRejectedAndFullBufferDecodedWhenTrailingWordIsReal() async throws {
        // End-to-end DictationRuntime replay:
        // 1. Mid-hold pause triggers speculative decode ("ship it").
        // 2. Soft resumed negation ("not today", -33 dBFS, 120 ms) arrives after key-up.
        // 3. Parked candidate MUST be rejected and full buffer MUST be decoded ("ship it not today").
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 6101
        var pasted: [String] = []
        let strategies = makeReplayAXStrategies(element: element, pid: pid, onInsert: { pasted.append($0) })

        let decodeSampleCounts = OSAllocatedUnfairLock(initialState: [Int]())
        let asr = ASRService(testingSelection: selection) { samples, _ in
            decodeSampleCounts.withLock { $0.append(samples.count) }
            // Full drained audio with trailing soft word is > 15_000 samples; pre-pause snapshot was ~12_320.
            return ASRTranscript(text: samples.count > 14_500 ? "ship it not today" : "ship it")
        }
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: makeReplayDefaults()
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "KeyUpOverlapEditor", isAlive: { true })

        _ = runtime.beginSyntheticRecordingForTesting(
            destination: destination,
            targetElement: element,
            transportTag: "builtin",
            watchSpeculative: true
        )
        runtime.feedSyntheticBufferForTesting(makeBuffer(from: sine(amplitude: 0.001, seconds: 0.12)))
        runtime.feedSyntheticBufferForTesting(makeBuffer(from: sine(amplitude: 0.35, seconds: 0.55)))
        runtime.feedSyntheticBufferForTesting(makeBuffer(from: sine(amplitude: 0.001, seconds: 0.10)))
        try await Task.sleep(for: .milliseconds(80)) // let mid-hold speculative decode trigger

        // Release so watchPostRoll inspects the clean key-up ring first, then stream a
        // genuine low-level trailing word (-32 dBFS, 120 ms) during post-roll before drain settles.
        let postRollFeeder = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(5))
            runtime.feedSyntheticBufferForTesting(self.makeBuffer(from: self.sine(amplitude: 0.035, seconds: 0.040)))
            try? await Task.sleep(for: .milliseconds(10))
            runtime.feedSyntheticBufferForTesting(self.makeBuffer(from: self.sine(amplitude: 0.035, seconds: 0.080)))
            for _ in 0..<25 {
                try? await Task.sleep(for: .milliseconds(10))
                if Task.isCancelled { return }
                runtime.feedSyntheticBufferForTesting(self.makeBuffer(from: self.sine(amplitude: 0.001, seconds: 0.015)))
            }
        }
        defer { postRollFeeder.cancel() }

        let work = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        await work.value
        postRollFeeder.cancel()

        XCTAssertEqual(pasted, ["ship it not today"], "Soft trailing negation after key-up must reject speculative hit and decode full buffer")
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.speculative, .miss)
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.outcome, .pasted)
    }

    // MARK: - 5. Bluetooth, Escape/Cancel, Superseded Session, and secureZero() Hygiene

    func testBluetoothNeverTriggersImmediateKeyUpOverlapAtZeroDelay() async {
        let quietKeyUpPcm = sine(amplitude: 0.001, seconds: 0.12)
            + sine(amplitude: 0.35, seconds: 0.55)
            + sine(amplitude: 0.001, seconds: 0.050)
        let capture = ScriptedRingCapture(
            generation: 1,
            initial: .init(pcm: quietKeyUpPcm, sessionPeakDb: -12)
        )
        let waited = expectation(description: "Bluetooth waits past t=0 instead of launching immediate overlap")
        var decodeLaunched = false
        capture.onWaitForNextBuffer = { waited.fulfill() }

        let session = SpeculativeASRSession(
            generation: 1,
            capture: capture,
            isReady: { true },
            decode: { samples, _, _, _ in
                var pcm = consume samples
                defer { pcm.secureZero() }
                decodeLaunched = true
                return .failedOrCancelled
            }
        )
        defer { session.cancel() }

        session.handoff(expectedGeneration: 1)
        session.watchPostRoll(
            enabled: true,
            isBluetooth: true,
            padMs: 1000,
            snrConstants: .init(),
            keyUpStartedAt: .now,
            postProcessor: processor,
            isCurrent: { true }
        )
        await fulfillment(of: [waited], timeout: 2)
        XCTAssertFalse(decodeLaunched, "Bluetooth must never launch immediate t=0 key-up overlap")
    }

    func testCancelAndSupersededSessionCancelAndSecureZeroActiveAndParkedCandidates() async {
        // 1. Mid-hold candidate parked by floor shift + active post-roll overlap both in flight -> cancel() cancels & zeroes both
        let basePcm = sine(amplitude: 0.35, seconds: 0.67)
            + sine(amplitude: 0.0035, seconds: 0.04)
            + sine(amplitude: 0.0056, seconds: 0.04)
        let shiftAndQuietPcm = basePcm
            + sine(amplitude: 0.010, seconds: 0.03)
            + sine(amplitude: 0.0035, seconds: 0.02)

        let capture = ScriptedRingCapture(
            generation: 1,
            callbacks: [
                .init(pcm: basePcm, sessionPeakDb: -12),
                .init(pcm: shiftAndQuietPcm, sessionPeakDb: -12),
            ]
        )

        let firstGate = AsyncGate()
        let secondGate = AsyncGate()
        let firstStarted = expectation(description: "first (parked) decode starts")
        let secondStarted = expectation(description: "second (overlap) decode starts")
        let firstCancelled = expectation(description: "parked decode receives cancellation")
        let secondCancelled = expectation(description: "active overlap decode receives cancellation")
        let holdConsumed = expectation(description: "hold watcher consumes floor shift")
        capture.onIdle = { holdConsumed.fulfill() }

        var zeroedFlags: [Bool] = []
        var callIndex = 0
        let session = SpeculativeASRSession(
            generation: 1,
            capture: capture,
            isReady: { true },
            decode: { samples, _, _, _ in
                var pcm = consume samples
                defer {
                    pcm.secureZero()
                    zeroedFlags.append(pcm.allSatisfy { $0 == 0 })
                }
                callIndex += 1
                let idx = callIndex
                if idx == 1 {
                    return await withTaskCancellationHandler {
                        firstStarted.fulfill()
                        await firstGate.wait()
                        return .failedOrCancelled
                    } onCancel: {
                        firstCancelled.fulfill()
                    }
                }
                return await withTaskCancellationHandler {
                    secondStarted.fulfill()
                    await secondGate.wait()
                    return .failedOrCancelled
                } onCancel: {
                    secondCancelled.fulfill()
                }
            }
        )
        defer {
            session.cancel()
            firstGate.open()
            secondGate.open()
        }

        session.watchRecording(
            enabled: true,
            isBluetooth: false,
            padMs: 300,
            snrConstants: .init(),
            isCurrent: { true },
            postProcessor: processor
        )
        await fulfillment(of: [firstStarted, holdConsumed], timeout: 2)

        session.handoff(expectedGeneration: 1)
        session.watchPostRoll(
            enabled: true,
            isBluetooth: false,
            padMs: 300,
            snrConstants: .init(),
            keyUpStartedAt: .now,
            postProcessor: processor,
            isCurrent: { true }
        )
        await fulfillment(of: [secondStarted], timeout: 2)

        // Escape / cancel must cancel BOTH active overlap AND parked candidate immediately
        session.cancel()
        await fulfillment(of: [firstCancelled, secondCancelled], timeout: 2)
        firstGate.open()
        secondGate.open()

        var drained = await session.finishCapture(after: Task { CapturedPCM(shiftAndQuietPcm) }).take()
        defer { drained.secureZero() }
        let tail = await session.tailResult(finalSamples: drained, padMs: 300, floorMarginDb: 5)
        XCTAssertNil(tail)

        // Wait briefly for deferred zeroing blocks in cancelled tasks to complete
        for _ in 0..<40 where zeroedFlags.count < 2 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(zeroedFlags, [true, true], "Both cancelled active and parked decode PCM buffers must be secureZero'd")

        // 2. Superseded session (isCurrent returns false) must never launch post-roll overlap
        let supersededCapture = ScriptedRingCapture(
            generation: 2,
            initial: .init(pcm: basePcm, sessionPeakDb: -12)
        )
        var supersededDecoded = false
        let supersededSession = SpeculativeASRSession(
            generation: 2,
            capture: supersededCapture,
            isReady: { true },
            decode: { samples, _, _, _ in
                var pcm = consume samples
                defer { pcm.secureZero() }
                supersededDecoded = true
                return .failedOrCancelled
            }
        )
        defer { supersededSession.cancel() }

        supersededSession.handoff(expectedGeneration: 2)
        supersededSession.watchPostRoll(
            enabled: true,
            isBluetooth: false,
            padMs: 300,
            snrConstants: .init(),
            keyUpStartedAt: .now,
            postProcessor: processor,
            isCurrent: { false }
        )
        var supersededFinal = await supersededSession.finishCapture(after: Task { CapturedPCM(basePcm) }).take()
        defer { supersededFinal.secureZero() }
        XCTAssertFalse(supersededDecoded, "Superseded session must not launch key-up overlap")
        XCTAssertTrue(supersededCapture.requestedRanges.isEmpty)
        let supersededTail = await supersededSession.tailResult(finalSamples: supersededFinal, padMs: 300, floorMarginDb: 5)
        XCTAssertNil(supersededTail)
    }

    // MARK: - 6. End-to-End Replay Latency & Ending Parity (Key-Up Click + Immediate Release)

    func testReplay_ClickGatedImmediateKeyUpOverlapHitsOnClickTrialWithZeroSecondDecode() async throws {
        // Mirrors §7.23 key-up click trial through full DictationRuntime:
        // Speech ends 25 ms before key-up -> key-up overlap starts at t=0 -> mechanical click (-28.4 dBFS)
        // lands at +10 ms during post-roll -> post-roll drains quiet -> overlap decode REUSED with 1 ASR call.
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 6102
        var pasted: [String] = []
        let strategies = makeReplayAXStrategies(element: element, pid: pid, onInsert: { pasted.append($0) })

        let asrCalls = OSAllocatedUnfairLock(initialState: 0)
        let asr = ASRService(testingSelection: selection) { _, _ in
            asrCalls.withLock { $0 += 1 }
            try await Task.sleep(for: .milliseconds(80)) // realistic Parakeet decode time
            return ASRTranscript(text: "schedule the meeting tomorrow")
        }
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: makeReplayDefaults()
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "KeyUpOverlapEditor", isAlive: { true })

        _ = runtime.beginSyntheticRecordingForTesting(
            destination: destination,
            targetElement: element,
            transportTag: "builtin",
            watchSpeculative: true
        )
        // 0.12 s quiet floor + 0.55 s speech + 0.045 s trailing quiet (< 80 ms hold trigger,
        // >= 40 ms so post-roll launches at t=0 before the +10 ms mechanical key-up click arrives).
        runtime.feedSyntheticBufferForTesting(makeBuffer(from: sine(amplitude: 0.001, seconds: 0.12)))
        runtime.feedSyntheticBufferForTesting(makeBuffer(from: sine(amplitude: 0.35, seconds: 0.55)))
        runtime.feedSyntheticBufferForTesting(makeBuffer(from: sine(amplitude: 0.001, seconds: 0.045)))

        let feeder = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(10))
            // Mechanical key-up click at +10 ms during post-roll (after t=0 overlap already launched)
            runtime.feedSyntheticBufferForTesting(self.makeBuffer(from:
                self.mechanicalKeyUpClick(peak: 0.038, durationMs: 10, decayTauMs: 2.0, floorAmplitude: 0.001)
            ))
            for _ in 0..<25 {
                try? await Task.sleep(for: .milliseconds(10))
                if Task.isCancelled { return }
                runtime.feedSyntheticBufferForTesting(self.makeBuffer(from: self.sine(amplitude: 0.001, seconds: 0.015)))
            }
        }
        defer { feeder.cancel() }

        let work = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        await work.value
        feeder.cancel()

        let metrics = try XCTUnwrap(runtime.lastInteractionStageMetrics)
        XCTAssertEqual(pasted, ["schedule the meeting tomorrow"])
        XCTAssertEqual(metrics.outcome, .pasted)
        XCTAssertEqual(metrics.speculative, .hit, "Mechanical key-up click during post-roll must reuse overlap decode")
        XCTAssertEqual(asrCalls.withLock { $0 }, 1, "Must execute exactly 1 ASR decode (no discarded retry)")

        // Part B: Clean immediate release (12 ms quiet tail -> 0 ms 20ms-window quiet at key-up)
        // launches overlap at t=0 so an 80 ms ASR finishes almost simultaneously with post-roll drain.
        pasted.removeAll()
        asrCalls.withLock { $0 = 0 }
        _ = runtime.beginSyntheticRecordingForTesting(
            destination: destination,
            targetElement: element,
            transportTag: "builtin",
            watchSpeculative: true
        )
        runtime.feedSyntheticBufferForTesting(makeBuffer(from: sine(amplitude: 0.001, seconds: 0.12)))
        runtime.feedSyntheticBufferForTesting(makeBuffer(from: sine(amplitude: 0.35, seconds: 0.55)))
        runtime.feedSyntheticBufferForTesting(makeBuffer(from: sine(amplitude: 0.001, seconds: 0.012)))

        let cleanFeeder = Task { @MainActor in
            for _ in 0..<25 {
                try? await Task.sleep(for: .milliseconds(10))
                if Task.isCancelled { return }
                runtime.feedSyntheticBufferForTesting(self.makeBuffer(from: self.sine(amplitude: 0.001, seconds: 0.015)))
            }
        }
        defer { cleanFeeder.cancel() }

        let cleanWork = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        await cleanWork.value
        cleanFeeder.cancel()

        let cleanMetrics = try XCTUnwrap(runtime.lastInteractionStageMetrics)
        XCTAssertEqual(pasted, ["schedule the meeting tomorrow"])
        XCTAssertEqual(cleanMetrics.outcome, .pasted)
        XCTAssertEqual(cleanMetrics.speculative, .hit)
        XCTAssertEqual(asrCalls.withLock { $0 }, 1)
    }

    func testReplay_EscapeDuringPostRollOverlapCancelsAndProducesNoPasteOrHeldText() async throws {
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 6103
        var pasted: [String] = []
        let strategies = makeReplayAXStrategies(element: element, pid: pid, onInsert: { pasted.append($0) })

        let (enteredASR, notifyEntered) = AsyncStream.makeStream(of: Void.self)
        let (releaseASR, publishRelease) = AsyncStream.makeStream(of: Void.self)
        let asr = ASRService(testingSelection: selection) { _, _ in
            notifyEntered.yield(())
            notifyEntered.finish()
            for await _ in releaseASR { break }
            return ASRTranscript(text: "should be cancelled")
        }
        let defaults = makeReplayDefaults()
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: defaults
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "KeyUpOverlapEditor", isAlive: { true })

        let sessionID = runtime.beginSyntheticRecordingForTesting(
            destination: destination,
            targetElement: element,
            transportTag: "builtin",
            watchSpeculative: true
        )
        runtime.feedSyntheticBufferForTesting(makeBuffer(from: sine(amplitude: 0.001, seconds: 0.12)))
        runtime.feedSyntheticBufferForTesting(makeBuffer(from: sine(amplitude: 0.35, seconds: 0.55)))
        runtime.feedSyntheticBufferForTesting(makeBuffer(from: sine(amplitude: 0.001, seconds: 0.015)))

        let work = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        var enteredIt = enteredASR.makeAsyncIterator()
        _ = await enteredIt.next()

        let esc = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 53
        ))
        runtime.handleEscapeEvent(esc, defaults: defaults)
        XCTAssertEqual(runtime.dictationStateForTesting, .cancelled(session: sessionID, reason: .userEsc))

        publishRelease.yield(())
        publishRelease.finish()
        await work.value

        XCTAssertTrue(pasted.isEmpty)
        XCTAssertNil(runtime.heldTranscriptForTesting)
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.outcome, .cancelled)
    }

    // MARK: - Test Doubles

    @MainActor
    private final class AsyncGate {
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?

        func wait() async {
            if !isOpen { await withCheckedContinuation { waiter = $0 } }
        }

        func open() {
            isOpen = true
            waiter?.resume()
            waiter = nil
        }
    }

    @MainActor
    private final class ScriptedRingCapture: SpeculativeASRCapture {
        struct Frame {
            let pcm: [Float]
            let sessionPeakDb: Float?
        }

        let generation: Int
        private var callbacks: [Frame]
        private var current: Frame?
        private var callbackCount = 0
        private let gate = AsyncStream<Void>.makeStream()
        private(set) var requestedRanges: [Range<Int>] = []
        var onIdle: (() -> Void)?
        var onWaitForNextBuffer: (() -> Void)?
        var onSnapshotRead: (() -> Void)?

        init(generation: Int, initial: Frame? = nil, callbacks: [Frame] = []) {
            self.generation = generation
            self.current = initial
            self.callbacks = callbacks
            if initial != nil {
                self.callbackCount = 1
            }
        }

        func publishedCallbackCount() -> Int { callbackCount }

        func waitForNextBufferOrTimeout(afterCallbackCount _: Int, timeoutNanoseconds _: UInt64) async {
            if !callbacks.isEmpty {
                current = callbacks.removeFirst()
                callbackCount += 1
            } else {
                onWaitForNextBuffer?()
                onWaitForNextBuffer = nil
                onIdle?()
                onIdle = nil
                var iterator = gate.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
        }

        func recentRingSnapshot(
            expectedGeneration: Int,
            afterCallbackCount: Int?
        ) -> AudioCaptureExchange.WaveformSnapshot? {
            guard expectedGeneration == generation,
                  let current,
                  afterCallbackCount.map({ callbackCount > $0 }) ?? true else { return nil }
            onSnapshotRead?()
            onSnapshotRead = nil
            let ringCount = min(current.pcm.count, 4_096)
            return AudioCaptureExchange.WaveformSnapshot(
                samples: Array(current.pcm.suffix(ringCount)),
                callbackCount: callbackCount,
                capturedSampleCount: current.pcm.count,
                sessionPeakDb: current.sessionPeakDb
            )
        }

        func snapshotCapturedSamples(expectedGeneration: Int, range: Range<Int>) -> [Float]? {
            guard expectedGeneration == generation,
                  let current,
                  range.lowerBound >= 0,
                  range.upperBound <= current.pcm.count else { return nil }
            requestedRanges.append(range)
            return Array(current.pcm[range])
        }
    }
}
