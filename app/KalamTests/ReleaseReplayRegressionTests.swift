import AppKit
import ApplicationServices
import AVFoundation
import KalamTextEngine
import os
import XCTest
@testable import Kalam_test

/// Reproducible Release-path regression replays covering the 4.1 scenario matrix:
/// immediate release, resumed speech after pauses, rapid sessions, simulated
/// Bluetooth, long holds, noise, slow editors, focus changes, and cancellation.
@MainActor
final class ReleaseReplayRegressionTests: XCTestCase {
    func testCurrentFinalOvertakesAlreadyQueuedPreservation() async throws {
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let release = AsyncStream<Void>.makeStream()
        let entered = AsyncStream<Void>.makeStream()
        let order = OSAllocatedUnfairLock(initialState: [Int]())
        let asr = ASRService(testingSelection: selection) { pcm, _ in
            if pcm.count == 1 {
                entered.continuation.finish()
                for await _ in release.stream { break }
            } else {
                order.withLock { $0.append(pcm.count) }
            }
            return ASRTranscript(text: "recognized")
        }
        let blocker = Task { try await asr.transcribe(samples: [0]) }
        defer { release.continuation.finish() }
        for await _ in entered.stream { break }
        let pid: pid_t = 5212
        let element = AXUIElementCreateSystemWide()
        var strategies = makeAXStrategies(element: element, pid: pid, frontmostPID: { pid })
        strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
        strategies.postUnicodeText = { _ in true }
        let runtime = DictationRuntime(asr: asr, selectedASRModel: { selection },
            paster: PasteService(strategies: strategies), defaults: makeDefaults(speculative: false))
        runtime.frontmostPIDOverrideForTesting = { pid }
        let target = PasteService.Destination(pid: pid, name: "Editor", isAlive: { true })
        func waitForQueue(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while await asr.queuedInferenceCountForTesting != count {
                guard ContinuousClock.now < deadline else { throw CocoaError(.userCancelled) }
                await Task.yield()
            }
        }
        let (oldID, first) = runtime.releaseRecordingForTesting(buffer: makeSpeechBuffer(seconds: 0.75), destination: target)
        try await waitForQueue(1)
        let (newID, second) = runtime.releaseRecordingForTesting(buffer: makeSpeechBuffer(seconds: 2), destination: target)
        try await waitForQueue(2)
        release.continuation.finish()
        _ = try await blocker.value
        await second?.value
        await first?.value
        let sizes = order.withLock { $0 }
        XCTAssertEqual(sizes.count, 2)
        XCTAssertGreaterThan(try XCTUnwrap(sizes.first), try XCTUnwrap(sizes.last))
        XCTAssertEqual(runtime.heldTranscriptForTesting?.session, oldID)
        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: newID, outcome: .pasted))
    }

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

    private func makeBuffer(seconds: Double, amplitude: Float, sampleRate: Double = 16_000) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let frames = AVAudioFrameCount(sampleRate * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        if amplitude > 0 {
            let rateF = Float(sampleRate)
            for i in 0..<Int(frames) {
                let phase = (Float(i) / rateF) * (2 * Float.pi) * 220
                buffer.floatChannelData![0][i] = amplitude * sin(phase)
            }
        }
        return buffer
    }

    private func makeSamples(seconds: Double, amplitude: Float, sampleRate: Int = 16_000) -> [Float] {
        let count = Int(Double(sampleRate) * seconds)
        guard amplitude > 0 else { return [Float](repeating: 0, count: count) }
        let rateF = Float(sampleRate)
        return (0..<count).map { i in
            amplitude * sin((Float(i) / rateF) * (2 * Float.pi) * 220)
        }
    }

    private func makeBuffer(from slice: ArraySlice<Float>, sampleRate: Double = 16_000) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(slice.count))!
        buffer.frameLength = AVAudioFrameCount(slice.count)
        let channel = buffer.floatChannelData![0]
        slice.withUnsafeBufferPointer { ptr in
            channel.update(from: ptr.baseAddress!, count: slice.count)
        }
        return buffer
    }

    private func makeNoiseSamples(seconds: Double, amplitude: Float, seed: UInt32 = 17, sampleRate: Int = 16_000) -> [Float] {
        var rng = seed
        let count = Int(Double(sampleRate) * seconds)
        return (0..<count).map { _ in
            rng = rng &* 1_664_525 &+ 1_013_904_223
            let unit = Float(rng >> 24) / Float(0xFF)
            return (unit * 2 - 1) * amplitude
        }
    }

    private func makeDefaults(speculative: Bool = true, escapeCancels: Bool = true) -> UserDefaults {
        let suite = "ReleaseReplayRegressionTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "internal.latency.enableStageTiming")
        defaults.set(speculative, forKey: "internal.latency.speculativeAsrEnabled")
        defaults.set(true, forKey: "internal.latency.snrAwareEnabled")
        defaults.set(60, forKey: "internal.latency.postRollMinMs")
        defaults.set(120, forKey: "internal.latency.postRollMaxMs")
        defaults.set(false, forKey: GeneralSettingsKeys.muteWhileRecording)
        defaults.set(true, forKey: "textCleanup.enabled")
        defaults.set(false, forKey: "internal.itn.enabled")
        defaults.set(escapeCancels, forKey: GeneralSettingsKeys.escapeCancelsRecording)
        return defaults
    }

    private func makeAXStrategies(
        element: AXUIElement,
        pid: pid_t,
        frontmostPID: @escaping () -> pid_t?
    ) -> PasteService.PasteStrategies {
        var strategies = PasteService.PasteStrategies()
        strategies.pasteboard = NSPasteboard(name: NSPasteboard.Name("Replay.\(UUID().uuidString)"))
        strategies.isProcessTrusted = { true }
        strategies.isSecureEventInputEnabled = { false }
        strategies.secureInputOwnerPID = { nil }
        strategies.activeModifierFlags = { [] }
        strategies.frontmostPID = frontmostPID
        strategies.frontmostBundleID = { "com.example.ReplayEditor" }
        strategies.bundleIDForPID = { _ in "com.example.ReplayEditor" }
        strategies.axGetPid = { _ in pid }
        strategies.getElementRole = { _ in kAXTextAreaRole as String }
        strategies.getElementSubrole = { _ in nil }
        strategies.resolveFocusedElement = { _ in
            .success(AccessibilityFocusedElementResolution(element: element, appName: "ReplayEditor", strategy: "test"))
        }
        strategies.resolveFocusedElementWithoutDescendantSearch = { _ in
            .success(AccessibilityFocusedElementResolution(element: element, appName: "ReplayEditor", strategy: "test"))
        }
        strategies.sleepMilliseconds = { ms in
            try await Task.sleep(for: .milliseconds(ms))
        }
        return strategies
    }

    private func waitWithTimeout<T: Sendable>(
        seconds: TimeInterval = 5,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw CancellationError()
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    // MARK: 1. Immediate release (active end + trailing quiet speculative hit)

    func testBackupKeepsPrimarySpeculationAndRejectsEqualLengthStaleDecode() async throws {
        enum Scenario: CaseIterable { case healthy, completedPrimary, inFlightPrimary, stalled, empty }
        for scenario in Scenario.allCases {
            let failover = scenario != .healthy
            let started = expectation(description: "primary decode started")
            let cancelled = OSAllocatedUnfairLock(initialState: false)
            let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let asr = ASRService(testingSelection: selection) { _, _ in
                let index = calls.withLock { $0 += 1; return $0 }
                if index == 1 {
                    started.fulfill()
                    if scenario == .inFlightPrimary {
                        do {
                            try await Task.sleep(for: .seconds(5))
                            XCTFail("Primary decode was never cancelled")
                        } catch is CancellationError {
                            cancelled.withLock { $0 = true }
                        }
                    }
                    return ASRTranscript(text: "primary result")
                }
                return ASRTranscript(text: "backup result")
            }
            let element = AXUIElementCreateSystemWide()
            let pid: pid_t = 5001
            var pasted = [String]()
            var strategies = makeAXStrategies(element: element, pid: pid, frontmostPID: { pid })
            strategies.getElementValue = { _ in pasted.joined() }
            strategies.getSelection = { _ in NSRange(location: pasted.joined().utf16.count, length: 0) }
            strategies.axSetSelectedText = { _, text in pasted.append(text); return .success }
            let runtime = DictationRuntime(
                asr: asr, selectedASRModel: { selection },
                paster: PasteService(strategies: strategies), defaults: makeDefaults()
            )
            runtime.frontmostPIDOverrideForTesting = { pid }
            let backup = AudioRecorder()
            backup.beginCollectingForTesting()
            backup.setTransportTagForTesting("builtin")
            XCTAssertTrue(backup.process(buffer: makeSpeechBuffer(seconds: 1)))
            // Force a stale primary preview even for a silent final capture.
            // Equal sample counts would pass the normal suffix reuse check.
            let preview = makeSamples(seconds: 0.15, amplitude: 0.001)
                + makeSamples(seconds: 0.70, amplitude: 0.35) + makeSamples(seconds: 0.15, amplitude: 0)
            _ = runtime.beginSyntheticRecordingForTesting(
                destination: .init(pid: pid, name: "Editor", isAlive: { true }), targetElement: element,
                transportTag: "usb", watchSpeculative: true, backup: backup,
                speculativeCapture: { generation in
                    ScriptedChunkCapture(generation: generation, pcm: preview, callbacks: [(preview.count, 150)])
                }
            )
            let primary = failover ? makeSamples(seconds: 1, amplitude: 0) : preview
            if scenario == .stalled {
                runtime.feedSyntheticBufferForTesting(makeBuffer(from: preview.prefix(6400)))
            } else if scenario != .empty {
                runtime.feedSyntheticBufferForTesting(makeBuffer(from: primary[...]))
            }
            await fulfillment(of: [started], timeout: 2)
            XCTAssertEqual(calls.withLock { $0 }, 1)
            let task = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting(elapsedMs: 1000))
            await task.value
            XCTAssertEqual(cancelled.withLock { $0 }, scenario == .inFlightPrimary)
            XCTAssertEqual(pasted, [failover ? "backup result" : "primary result"])
            XCTAssertEqual(calls.withLock { $0 }, failover ? 2 : 1)
            XCTAssertEqual(runtime.lastInteractionStageMetrics?.speculative, failover ? .off : .hit)
            XCTAssertEqual(runtime.lastInteractionStageMetrics?.transport, failover ? "builtin" : "usb")
        }
    }

    func testOfflineFailoverEdges() async throws {
        for role in ["silent", "room", "broadband", "stall", "healthy"] {
            let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let asr = ASRService(testingSelection: selection) { _, _ in
                calls.withLock { $0 += 1 }
                return ASRTranscript(text: "test result")
            }
            let element = AXUIElementCreateSystemWide()
            let pid: pid_t = 5001
            var deliveries = 0
            var strategies = makeAXStrategies(element: element, pid: pid, frontmostPID: { pid })
            strategies.getElementValue = { _ in deliveries == 0 ? "" : "test result" }
            strategies.getSelection = { _ in NSRange(location: 0, length: 0) }
            strategies.axSetSelectedText = { _, _ in deliveries += 1; return .success }
            let runtime = DictationRuntime(asr: asr, selectedASRModel: { selection },
                paster: PasteService(strategies: strategies), defaults: makeDefaults(speculative: false))
            runtime.frontmostPIDOverrideForTesting = { pid }
            var cues = 0
            runtime.chimeProbe = { cues += 1 }
            let other = AudioRecorder()
            other.beginCollectingForTesting()
            other.setTransportTagForTesting("builtin")
            let noise = makeBuffer(seconds: 1, amplitude: role == "silent" ? 0 : 0.015)
            defer { noise.floatChannelData![0].update(repeating: 0, count: Int(noise.frameLength)) }
            if role == "broadband" {
                var seed: UInt32 = 17
                for i in 0..<Int(noise.frameLength) {
                    seed = seed &* 1664525 &+ 1013904223
                    noise.floatChannelData![0][i] = Float(Int32(bitPattern: seed)) * (0.01 / Float(Int32.max))
                }
            }
            XCTAssertTrue(other.process(buffer: noise))
            _ = runtime.beginSyntheticRecordingForTesting(
                destination: .init(pid: pid, name: "Editor", isAlive: { true }), targetElement: element,
                transportTag: "usb", backup: other)
            runtime.presentReadyForTesting(bluetooth: false)
            XCTAssertEqual(cues, 1)
            let hasSpeech = role == "stall" || role == "healthy"
            let signal = hasSpeech ? makeSpeechBuffer(seconds: role == "stall" ? 0.65 : 1) :
                makeBuffer(seconds: 1, amplitude: 0)
            defer { signal.floatChannelData![0].update(repeating: 0, count: Int(signal.frameLength)) }
            runtime.feedSyntheticBufferForTesting(signal)
            let work = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting(elapsedMs: 1000))
            await work.value
            XCTAssertEqual(cues, 1, role)
            XCTAssertEqual(calls.withLock { $0 }, hasSpeech ? 1 : 0, role)
            XCTAssertEqual(deliveries, hasSpeech ? 1 : 0, role)
            XCTAssertFalse(other.hasBufferedAudioForTesting)
        }
    }

    func testReplay_SilentPrimaryDeliversBackupThroughHealthGate() async throws {
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 5001
        var currentDocument = ""
        var strategies = makeAXStrategies(element: element, pid: pid, frontmostPID: { pid })
        strategies.getElementValue = { _ in currentDocument }
        strategies.getSelection = { _ in NSRange(location: currentDocument.utf16.count, length: 0) }
        strategies.axSetSelectedText = { _, inserted in
            currentDocument += inserted
            return .success
        }

        let asr = ASRService(testingSelection: selection) { samples, _ in
            XCTAssertGreaterThanOrEqual(samples.count, 48_000)
            return ASRTranscript(text: "backup delivered")
        }
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: makeDefaults(speculative: true)
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "ReplayEditor", isAlive: { true })

        let backup = AudioRecorder()
        backup.beginCollectingForTesting()
        XCTAssertTrue(backup.process(buffer: makeSpeechBuffer(seconds: 4.5)))
        let silence = makeSamples(seconds: 4.5, amplitude: 0)
        let (session, work) = runtime.releaseRecordingForTesting(
            buffer: makeBuffer(from: silence[...]), destination: destination,
            targetElement: element, transportTag: "usb", backup: backup
        )
        let task = try XCTUnwrap(work)
        await task.value
        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: session, outcome: .pasted))
        XCTAssertEqual(currentDocument, "backup delivered")
        XCTAssertFalse(backup.hasBufferedAudioForTesting)

        // A single transient must not strand a usable alternate at the health gate.
        currentDocument = ""
        backup.beginCollectingForTesting()
        XCTAssertTrue(backup.process(buffer: makeSpeechBuffer(seconds: 4.5)))
        let next = runtime.beginSyntheticRecordingForTesting(
            destination: destination, targetElement: element, transportTag: "usb", backup: backup
        )
        let transient = makeBuffer(from: silence[...])
        transient.floatChannelData![0][100] = 0.25
        defer { transient.floatChannelData![0].update(repeating: 0, count: Int(transient.frameLength)) }
        runtime.feedSyntheticBufferForTesting(transient)
        let recovery = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting(elapsedMs: 4500))
        await recovery.value
        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: next, outcome: .pasted))
        XCTAssertEqual(currentDocument, "backup delivered")
        XCTAssertFalse(backup.hasBufferedAudioForTesting)
    }

    private func feedPhraseAndPause(
        into runtime: DictationRuntime,
        pause: Double,
        decodeStarted: () -> Bool
    ) async {
        runtime.feedSyntheticBufferForTesting(makeBuffer(seconds: 0.10, amplitude: 0.001))
        runtime.feedSyntheticBufferForTesting(makeBuffer(seconds: 0.55, amplitude: 0.35))
        // The watcher takes its initial callback count when its task first runs.
        // Publish the pause after that baseline so it sees a new buffer.
        let deadline = ContinuousClock.now + .seconds(3)
        while !runtime.recordingWatcherArmedForTesting, .now < deadline { await Task.yield() }
        XCTAssertTrue(runtime.recordingWatcherArmedForTesting)
        runtime.feedSyntheticBufferForTesting(makeBuffer(seconds: pause, amplitude: 0))
        while !decodeStarted(), .now < deadline { await Task.yield() }
    }

    func testReplay_ImmediateReleaseActiveAndQuietTailBothDeliver() async throws {
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 5001
        var currentDocument = ""
        var strategies = makeAXStrategies(element: element, pid: pid, frontmostPID: { pid })
        strategies.getElementValue = { _ in currentDocument }
        strategies.getSelection = { _ in NSRange(location: currentDocument.utf16.count, length: 0) }
        strategies.axSetSelectedText = { _, inserted in
            currentDocument += inserted
            return .success
        }

        let decodeCount = OSAllocatedUnfairLock(initialState: 0)
        let asr = ASRService(testingSelection: selection) { samples, _ in
            decodeCount.withLock { $0 += 1 }
            XCTAssertGreaterThanOrEqual(samples.count, 4_800)
            return ASRTranscript(text: "immediate release ok")
        }
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: makeDefaults(speculative: true)
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "ReplayEditor", isAlive: { true })

        // (a) Immediate release with active speech right at key-up (leading quiet sets noise floor)
        let activeClip = makeSamples(seconds: 0.15, amplitude: 0.001) + makeSamples(seconds: 0.55, amplitude: 0.35)
        let (activeSession, activeWork) = runtime.releaseRecordingForTesting(
            buffer: makeBuffer(from: activeClip[...]),
            destination: destination,
            targetElement: element,
            transportTag: "builtin"
        )
        let activeTask = try XCTUnwrap(activeWork)
        await activeTask.value
        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: activeSession, outcome: .pasted))
        XCTAssertEqual(currentDocument, "immediate release ok")
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.outcome, .pasted)

        // (b) Trailing quiet at key-up -> speculative recording watcher hits and is reused
        decodeCount.withLock { $0 = 0 }
        currentDocument = ""
        _ = runtime.beginSyntheticRecordingForTesting(
            destination: destination,
            targetElement: element,
            transportTag: "builtin",
            watchSpeculative: true
        )
        await feedPhraseAndPause(into: runtime, pause: 0.14) { decodeCount.withLock { $0 > 0 } }
        XCTAssertEqual(decodeCount.withLock { $0 }, 1, "The quiet tail must trigger recognition before key-up")
        let specWork = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        await specWork.value
        XCTAssertEqual(currentDocument, "immediate release ok")
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.speculative, .hit)
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.audioPrepMs, 0)
        XCTAssertEqual(decodeCount.withLock { $0 }, 1, "Key-up must reuse the recording decode")
    }

    // MARK: 2. Resumed speech after pause invalidates stale speculative decode

    func testReplay_ResumedSpeechAfterPauseInvalidatesSpeculativeAndKeepsFullText() async throws {
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 5002
        var currentDocument = ""
        var strategies = makeAXStrategies(element: element, pid: pid, frontmostPID: { pid })
        strategies.getElementValue = { _ in currentDocument }
        strategies.getSelection = { _ in NSRange(location: currentDocument.utf16.count, length: 0) }
        strategies.axSetSelectedText = { _, inserted in
            currentDocument += inserted
            return .success
        }

        let decodeCounts = OSAllocatedUnfairLock(initialState: [Int]())
        let asr = ASRService(testingSelection: selection) { samples, _ in
            decodeCounts.withLock { $0.append(samples.count) }
            // Full clip includes second speech burst (> 1.1s prepared), whereas pre-pause clip was shorter
            return ASRTranscript(text: samples.count > 16_500 ? "alpha phrase and resumed phrase" : "alpha phrase")
        }
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: makeDefaults(speculative: true)
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "ReplayEditor", isAlive: { true })

        _ = runtime.beginSyntheticRecordingForTesting(
            destination: destination,
            targetElement: element,
            transportTag: "builtin",
            watchSpeculative: true
        )
        // First phrase (with leading quiet floor) + 120 ms pause -> triggers pre-release speculative decode
        await feedPhraseAndPause(into: runtime, pause: 0.12) { decodeCounts.withLock { !$0.isEmpty } }
        XCTAssertEqual(decodeCounts.withLock { $0.count }, 1, "Recognition must start before speech resumes")
        // Resumed speech arrives before key-up -> forces invalidation + full-clip decode
        runtime.feedSyntheticBufferForTesting(makeBuffer(seconds: 0.45, amplitude: 0.35))
        let work = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        await work.value

        XCTAssertEqual(currentDocument, "alpha phrase and resumed phrase")
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.outcome, .pasted)
        let lengths = decodeCounts.withLock { $0 }
        XCTAssertGreaterThanOrEqual(lengths.count, 2)
        XCTAssertLessThanOrEqual(try XCTUnwrap(lengths.first), 16_500)
        XCTAssertGreaterThan(try XCTUnwrap(lengths.last), 16_500)
    }

    // MARK: 3. Rapid back-to-back sessions preserve superseded transcript for original destination

    func testReplay_RapidSessionsPreserveOlderASRForItsDestinationWhileNewerPastes() async throws {
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let elementB = AXUIElementCreateSystemWide()
        let pidA: pid_t = 5003
        let pidB: pid_t = 5004
        var frontmost: pid_t = pidA
        var pastedToA: [String] = []
        var pastedToB: [String] = []
        var strategies = makeAXStrategies(element: elementB, pid: pidB, frontmostPID: { frontmost })
        strategies.axGetPid = { _ in frontmost }
        strategies.getElementValue = { _ in nil }
        strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
        strategies.postUnicodeText = { text in
            if frontmost == pidA {
                pastedToA.append(text)
            } else {
                pastedToB.append(text)
            }
            return true
        }

        let (enteredFirstASR, notifyFirstASR) = AsyncStream.makeStream(of: Void.self)
        let (releaseFirstASR, publishRelease) = AsyncStream.makeStream(of: Void.self)
        let invocation = OSAllocatedUnfairLock(initialState: 0)
        let asr = ASRService(testingSelection: selection) { _, _ in
            let current = invocation.withLock { count -> Int in
                count += 1
                return count
            }
            if current == 1 {
                notifyFirstASR.yield(())
                notifyFirstASR.finish()
                for await _ in releaseFirstASR { break }
                return ASRTranscript(text: "earlier dictation")
            }
            return ASRTranscript(text: "beta dictation")
        }
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: makeDefaults(speculative: false)
        )
        runtime.frontmostPIDOverrideForTesting = { frontmost }
        let destA = PasteService.Destination(pid: pidA, name: "App A", isAlive: { true })
        let destB = PasteService.Destination(pid: pidB, name: "App B", isAlive: { true })

        let (sessionA, workA) = runtime.releaseRecordingForTesting(
            buffer: makeSpeechBuffer(),
            destination: destA
        )
        try await waitWithTimeout {
            var firstIt = enteredFirstASR.makeAsyncIterator()
            _ = await firstIt.next()
        }

        // Rapid second recording into App B while Session A is suspended in ASR
        frontmost = pidB
        let (sessionB, workB) = runtime.releaseRecordingForTesting(
            buffer: makeSpeechBuffer(),
            destination: destB
        )
        // Wave 3 permits a second capture but only one backend inference.
        // Require actual contention before releasing A, even on a slow runner.
        let workBTask = try XCTUnwrap(workB)
        let deadline = ContinuousClock.now + .seconds(5)
        while await asr.queuedInferenceCountForTesting == 0, .now < deadline { await Task.yield() }
        let queued = await asr.queuedInferenceCountForTesting
        XCTAssertEqual(queued, 1)
        XCTAssertEqual(invocation.withLock { $0 }, 1)
        XCTAssertTrue(pastedToB.isEmpty)
        publishRelease.finish()
        await workBTask.value
        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: sessionB, outcome: .pasted))
        XCTAssertEqual(pastedToB, ["beta dictation"])

        let workATask = try XCTUnwrap(workA)
        await workATask.value
        XCTAssertEqual(runtime.heldTranscriptForTesting?.session, sessionA)
        XCTAssertEqual(runtime.heldTranscriptForTesting?.text, "earlier dictation")
        XCTAssertEqual(runtime.heldTranscriptForTesting?.destination?.pid, pidA)

        frontmost = pidA
        runtime.pasteHeldTranscript()
        let heldDeliveryTask = try XCTUnwrap(runtime.heldDeliveryForTesting)
        await heldDeliveryTask.value
        XCTAssertEqual(pastedToA, ["earlier dictation"])
        XCTAssertEqual(pastedToB, ["beta dictation"])
    }

    // MARK: 4. Simulated Bluetooth (SCO ramp padMs=1000, zero pre-key-up credit, BT gating)

    func testReplay_SimulatedBluetoothPreservesSCORampAndRespectsBTPostRoll() async throws {
        // 1. Pre-key-up credit disabled on Bluetooth, and SpeculativeASR requires 90ms/40ms
        let btConfig = PostRollDecision.Config(
            minMs: 60,
            maxMs: 150,
            extensionPolicy: .snrAware(PostRollDecision.ExtensionConstants())
        )
        let credit = PostRollDecision.preKeyUpCredit(config: btConfig, snrDb: 24, trailingQuietMs: 120, isBluetooth: true)
        XCTAssertEqual(credit.effectiveMinMs, 60)
        XCTAssertEqual(credit.creditedQuietMs, 0)
        XCTAssertFalse(SpeculativeASRPolicy.postKeyUpDelaySatisfied(elapsedMs: 60, trailingQuietMs: 60, isBluetooth: true))
        XCTAssertTrue(SpeculativeASRPolicy.postKeyUpDelaySatisfied(elapsedMs: 90, trailingQuietMs: 40, isBluetooth: true))

        // 2. End-to-end BT SCO opening ramp: 400 ms attenuated speech (0.015) followed by
        //    800 ms normal speech (0.35). With padMs=1000 on BT, opening speech survives.
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 5005
        var currentDocument = ""
        var strategies = makeAXStrategies(element: element, pid: pid, frontmostPID: { pid })
        strategies.getElementValue = { _ in currentDocument }
        strategies.getSelection = { _ in NSRange(location: 0, length: 0) }
        strategies.axSetSelectedText = { _, text in currentDocument = text; return .success }

        let preparedCount = OSAllocatedUnfairLock(initialState: 0)
        let asr = ASRService(testingSelection: selection) { samples, _ in
            preparedCount.withLock { $0 = samples.count }
            return ASRTranscript(text: "bluetooth opening preserved")
        }
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: makeDefaults(speculative: true)
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let btClip = makeSamples(seconds: 0.10, amplitude: 0.001)
            + makeSamples(seconds: 0.4, amplitude: 0.015)
            + makeSamples(seconds: 0.8, amplitude: 0.35)
        let btBuffer = makeBuffer(from: btClip[...])
        let destination = PasteService.Destination(pid: pid, name: "BluetoothEditor", isAlive: { true })

        let (session, work) = runtime.releaseRecordingForTesting(
            buffer: btBuffer,
            destination: destination,
            targetElement: element,
            transportTag: "bluetooth"
        )
        let workTask = try XCTUnwrap(work)
        await workTask.value

        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: session, outcome: .pasted))
        XCTAssertEqual(currentDocument, "bluetooth opening preserved")
        XCTAssertGreaterThanOrEqual(preparedCount.withLock { $0 }, 18_000, "1000 ms BT pad must preserve SCO opening speech")
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.transport, "bluetooth")
    }

    // MARK: 5. Long holds (multi-chunk ChunkedASRPolicy + >15s BatchWindowReuse preparation parity)

    func testReplay_LongHoldChunkedJoiningAndWindowReusePreparationParity() async throws {
        // Part A: ChunkedASRPolicy seals chunk 1 at >= 12 s + >= 160 ms pause and joins chunks once
        let pauseSamples = makeSamples(seconds: 0.20, amplitude: 0.0)
        let chunk1 = makeSamples(seconds: 12.1, amplitude: 0.35)
        let chunk2 = makeSamples(seconds: 0.6, amplitude: 0.35)
        let capture = ScriptedChunkCapture(
            generation: 1,
            pcm: chunk1 + pauseSamples + chunk2,
            callbacks: [
                (chunk1.count + 100 * 16, 100),
                (chunk1.count + 180 * 16, 180),
                (chunk1.count + pauseSamples.count + chunk2.count, 100),
            ]
        )
        let decodeIndex = OSAllocatedUnfairLock(initialState: 0)
        let session = SpeculativeASRSession(
            generation: 1,
            capture: capture,
            isReady: { true }
        ) { samples, _, _, _ in
            var s = consume samples
            defer { s.secureZero() }
            let idx = decodeIndex.withLock { i -> Int in
                i += 1
                return i
            }
            let text = idx == 1 ? "check with open" : "ai tomorrow"
            let diag = SpeechQualityGuard.Diagnostics(
                verdict: true, noiseFloorDb: -60, speechThresholdDb: -54,
                peakDb: -10, requiredWindows: 6, maxRunWindows: 10, totalWindows: 20
            )
            return .transcribed(SpeculativeASROutcome(
                snapshotSampleCount: s.count,
                padMs: 300,
                originalSampleCount: s.count,
                trimmedSampleCount: s.count,
                trimCompletedAt: .now,
                quality: diag,
                asrInputMs: s.count / 16,
                text: text,
                asrDurationMs: 10
            ))
        }
        defer { session.cancel() }

        let processor = TranscriptPostProcessor(
            cleanupConfig: .defaults,
            dictionaryEngine: ReplacementCompiler.compile(entries: [
                DictionaryEntry(trigger: "open ai", replacement: "OpenAI", preserveCase: false)
            ])
        )
        let exhausted = expectation(description: "chunk callbacks consumed")
        capture.onIdle = { exhausted.fulfill() }
        session.watchRecording(
            enabled: true, isBluetooth: false, padMs: 300, snrConstants: .init(),
            isCurrent: { true }, postProcessor: processor
        )
        await fulfillment(of: [exhausted], timeout: 2)
        session.handoff(expectedGeneration: 1)
        var final = await session.finishCapture(after: Task { CapturedPCM(capture.pcm) }).take()
        defer { final.secureZero() }

        let sealedOpt = await session.sealedResults()
        let sealed = try XCTUnwrap(sealedOpt)
        XCTAssertEqual(sealed.count, 1)
        let tailOpt = await session.tailResult(finalSamples: final, padMs: 300, floorMarginDb: 3)
        let tail = try XCTUnwrap(tailOpt)
        var rawChunks: [(text: String, timings: [TranscriptTiming])] = []
        if case .transcribed(let first) = sealed[0] { rawChunks.append((first.text, first.timings)) }
        if case .transcribed(let second) = tail { rawChunks.append((second.text, second.timings)) }
        let processed = await processor.processOffMain(TranscriptInput(chunks: rawChunks))
        XCTAssertEqual(processed.text, "check with OpenAI tomorrow")

        // Part B: >15s uncommitted BatchWindowReusePolicy + WindowReusePreparation matches fresh AudioPreparation
        XCTAssertTrue(BatchWindowReusePolicy.shouldSchedulePreview(
            uncommittedSamples: 260_000, lastPreviewSampleCount: nil, previewCount: 0
        ))
        let longClip = makeSamples(seconds: 0.3, amplitude: 0.002)
            + makeSamples(seconds: 5.0, amplitude: 0.30)
            + makeSamples(seconds: 0.45, amplitude: 0.002)
            + makeSamples(seconds: 5.0, amplitude: 0.30)
            + makeSamples(seconds: 0.45, amplitude: 0.002)
            + makeSamples(seconds: 6.0, amplitude: 0.30)
            + makeSamples(seconds: 0.3, amplitude: 0.002)
        let previewPrep = SilenceTrimmer.WindowReusePreparation(padMs: 300)
        let decodedPreviewCount = OSAllocatedUnfairLock(initialState: 0)
        _ = await previewPrep.preview(
            samples: Array(longClip[..<256_000]),
            from: 0,
            snapshotEarlier: { _ in nil },
            decode: { samples in
                decodedPreviewCount.withLock { $0 = samples.count }
            }
        )
        XCTAssertGreaterThan(decodedPreviewCount.withLock { $0 }, 240_000)

        let freshCopy = longClip
        let freshResult = await AudioPreparation().prepare(samples: consume freshCopy, padMs: 300)
        var fresh = try XCTUnwrap(freshResult)
        defer { fresh.samples.secureZero() }
        XCTAssertEqual(fresh.quality?.verdict, true)
    }

    // MARK: 6. Noise (low-SNR extension vs noise-only clip rejected before ASR)

    func testReplay_NoisyRoomLowSnrExtendsAndPureNoiseNeverCallsASR() async throws {
        // (a) Low-SNR policy extends ceiling to 1500 ms so quiet speech is never clipped
        let snrConfig = PostRollDecision.Config(
            minMs: 60,
            maxMs: 150,
            extensionPolicy: .snrAware(PostRollDecision.ExtensionConstants())
        )
        XCTAssertEqual(PostRollDecision.effectiveMaxMs(config: snrConfig, segmentEstimateMs: 1000, snrDb: 7), 1500)

        // (b) Steady/bursty noise clip is rejected by SpeechQualityGuard with 0 ASR invocations
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 5006
        let strategies = makeAXStrategies(element: element, pid: pid, frontmostPID: { pid })
        let asrCalls = OSAllocatedUnfairLock(initialState: 0)
        let asr = ASRService(testingSelection: selection) { _, _ in
            asrCalls.withLock { $0 += 1 }
            return ASRTranscript(text: "should never transcribe noise")
        }
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: makeDefaults(speculative: false)
        )
        let noise = makeNoiseSamples(seconds: 0.9, amplitude: 0.025)
        let destination = PasteService.Destination(pid: pid, name: "NoiseEditor", isAlive: { true })

        let (session, work) = runtime.releaseRecordingForTesting(
            buffer: makeBuffer(from: noise[...]),
            destination: destination,
            targetElement: element
        )
        let workTask = try XCTUnwrap(work)
        await workTask.value

        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: session, outcome: .empty))
        XCTAssertEqual(asrCalls.withLock { $0 }, 0, "Noise clip must be rejected before reaching ASR")
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.outcome, .noSpeech)
    }

    // MARK: 7. Slow editors (delayed AX readback confirms vs exceeds budget -> heldUnconfirmed)

    func testReplay_SlowEditorConfirmsWithinBudgetAndHoldsWhenOverBudget() async throws {
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 5007
        var readCount = 0
        var failAfterBudget = false
        var strategies = makeAXStrategies(element: element, pid: pid, frontmostPID: { pid })
        strategies.getSelection = { _ in NSRange(location: 0, length: 0) }
        strategies.axSetSelectedText = { _, _ in .success }
        strategies.getElementValue = { _ in
            readCount += 1
            if readCount == 1 { return "" }
            if failAfterBudget { return "" }
            return readCount >= 4 ? "slow editor text" : ""
        }
        let asr = ASRService(testingSelection: selection) { _, _ in
            ASRTranscript(text: "slow editor text")
        }
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: makeDefaults(speculative: false)
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "SlowEditor", isAlive: { true })

        let (okSession, okWork) = runtime.releaseRecordingForTesting(
            buffer: makeSpeechBuffer(),
            destination: destination,
            targetElement: element
        )
        let okTask = try XCTUnwrap(okWork)
        await okTask.value
        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: okSession, outcome: .pasted))
        XCTAssertGreaterThanOrEqual(runtime.lastInteractionStageMetrics?.verifiedInsertMs ?? 0, 20)

        readCount = 0
        failAfterBudget = true
        let (heldSession, heldWork) = runtime.releaseRecordingForTesting(
            buffer: makeSpeechBuffer(),
            destination: destination,
            targetElement: element
        )
        let heldTask = try XCTUnwrap(heldWork)
        await heldTask.value
        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: heldSession, outcome: .held))
        XCTAssertEqual(runtime.heldTranscriptForTesting?.deliveryUnconfirmed, true)
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.outcome, .heldUnconfirmed)
    }

    // MARK: 8. Focus changes (capturedElement direct insert + capturedApp routing)

    func testReplay_FocusChangeRoutesToCapturedElementWithoutStealingFocus() async throws {
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let capturedElement = AXUIElementCreateSystemWide()
        let recordedPID: pid_t = 5008
        let newFrontmostPID: pid_t = 5009
        var capturedValue = "prefix "
        var strategies = makeAXStrategies(element: capturedElement, pid: recordedPID, frontmostPID: { newFrontmostPID })
        strategies.axGetPid = { _ in recordedPID }
        strategies.getElementValue = { _ in capturedValue }
        strategies.getSelection = { _ in NSRange(location: capturedValue.utf16.count, length: 0) }
        strategies.axSetSelectedText = { _, inserted in
            capturedValue += inserted
            return .success
        }

        let asr = ASRService(testingSelection: selection) { _, _ in
            ASRTranscript(text: "inserted into background field")
        }
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: makeDefaults(speculative: false)
        )
        runtime.frontmostPIDOverrideForTesting = { newFrontmostPID }
        let destination = PasteService.Destination(pid: recordedPID, name: "OriginalEditor", isAlive: { true })

        let (session, work) = runtime.releaseRecordingForTesting(
            buffer: makeSpeechBuffer(),
            destination: destination,
            targetElement: capturedElement
        )
        let workTask = try XCTUnwrap(work)
        await workTask.value

        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: session, outcome: .pasted))
        XCTAssertEqual(capturedValue, "prefix inserted into background field")
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.pasteLeg, .axCaptured)
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.recovery, .capturedElement)

        // When targetElement is nil on a switched app, PasteRouting chooses .capturedApp
        XCTAssertEqual(
            PasteService.PasteRouting.target(capturedPID: recordedPID, capturedElement: nil, frontmostPID: newFrontmostPID),
            .capturedApp(recordedPID)
        )
    }

    // MARK: 9. Cancellation (Escape during active recording / ASR leaves no paste or held text)

    func testReplay_EscapeCancellationDuringASRDiscardsResultAndAllowsNextSession() async throws {
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 5010
        var pasted: [String] = []
        var strategies = makeAXStrategies(element: element, pid: pid, frontmostPID: { pid })
        strategies.getElementValue = { _ in nil }
        strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
        strategies.postUnicodeText = { pasted.append($0); return true }

        let (enteredASR, notifyEntered) = AsyncStream.makeStream(of: Void.self)
        let (releaseASR, publishRelease) = AsyncStream.makeStream(of: Void.self)
        let callCount = OSAllocatedUnfairLock(initialState: 0)
        let asr = ASRService(testingSelection: selection) { _, _ in
            let n = callCount.withLock { c -> Int in
                c += 1
                return c
            }
            if n == 1 {
                notifyEntered.yield(())
                notifyEntered.finish()
                for await _ in releaseASR { break }
                return ASRTranscript(text: "cancelled speech")
            }
            return ASRTranscript(text: "fresh dictation")
        }
        let defaults = makeDefaults(speculative: false, escapeCancels: true)
        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: defaults
        )
        let destination = PasteService.Destination(pid: pid, name: "Editor", isAlive: { true })

        let (cancelledSession, cancelledWork) = runtime.releaseRecordingForTesting(
            buffer: makeSpeechBuffer(),
            destination: destination,
            targetElement: element
        )
        try await waitWithTimeout {
            var it = enteredASR.makeAsyncIterator()
            _ = await it.next()
        }

        let esc = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 53
        ))
        runtime.handleEscapeEvent(esc, defaults: defaults)
        XCTAssertEqual(runtime.dictationStateForTesting, .cancelled(session: cancelledSession, reason: .userEsc))

        publishRelease.yield(())
        publishRelease.finish()
        let cancelledTask = try XCTUnwrap(cancelledWork)
        await cancelledTask.value
        XCTAssertTrue(pasted.isEmpty)
        XCTAssertNil(runtime.heldTranscriptForTesting)
        XCTAssertEqual(runtime.lastInteractionStageMetrics?.outcome, .cancelled)

        // Next dictation runs normally after cancellation
        let (nextSession, nextWork) = runtime.releaseRecordingForTesting(
            buffer: makeSpeechBuffer(),
            destination: destination,
            targetElement: element
        )
        let nextTask = try XCTUnwrap(nextWork)
        await nextTask.value
        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: nextSession, outcome: .pasted))
        XCTAssertEqual(pasted, ["fresh dictation"])
    }

    private final class ScriptedChunkCapture: SpeculativeASRCapture {
        let generation: Int
        let pcm: [Float]
        private var callbacks: [(Int, Int)]
        private var frame: (count: Int, quietMs: Int)?
        private var callbackCount = 0
        private let idle = AsyncStream<Void>.makeStream()
        var onIdle: (() -> Void)?

        init(generation: Int, pcm: [Float], callbacks: [(Int, Int)]) {
            self.generation = generation
            self.pcm = pcm
            self.callbacks = callbacks
        }

        func publishedCallbackCount() -> Int { callbackCount }

        func waitForNextBufferOrTimeout(afterCallbackCount: Int, timeoutNanoseconds: UInt64) async {
            if !callbacks.isEmpty {
                frame = callbacks.removeFirst()
                callbackCount += 1
            } else {
                onIdle?()
                onIdle = nil
                var iterator = idle.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
        }

        func recentRingSnapshot(
            expectedGeneration: Int, afterCallbackCount: Int?
        ) -> AudioCaptureExchange.WaveformSnapshot? {
            guard expectedGeneration == generation, let frame,
                  afterCallbackCount.map({ callbackCount > $0 }) ?? true else { return nil }
            let quietSamples = frame.quietMs * 16
            let ring = Array(repeating: Float(0.25), count: 4_000 - quietSamples)
                + Array(repeating: Float(0), count: quietSamples)
            return .init(samples: ring, callbackCount: callbackCount, capturedSampleCount: frame.count)
        }

        func snapshotCapturedSamples(expectedGeneration: Int, range: Range<Int>) -> [Float]? {
            guard expectedGeneration == generation, range.upperBound <= pcm.count else { return nil }
            return Array(pcm[range])
        }
    }
}
