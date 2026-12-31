import AppKit
import os
import AVFoundation
import Foundation
@preconcurrency import FluidAudio
import XCTest
import KalamTextEngine
@testable import Kalam_test

@MainActor
final class ASRModelSelectionTests: XCTestCase {
    func testSupersededASRHoldsProcessedDictionaryReplacement() async throws {
        let suite = "Preserve.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "internal.latency.speculativeAsrEnabled")
        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let asr = ASRService(testingSelection: selection) { _, _ in
            entered.continuation.yield()
            for await _ in release.stream { break }
            return ASRTranscript(text: "call sam")
        }
        guard case .ready(let model) = await asr.recordingAvailability(for: selection) else { return XCTFail() }
        let runtime = DictationRuntime(asr: asr, selectedASRModel: { selection }, defaults: defaults,
            dictionaryEngine: { ReplacementCompiler.compile(entries: [
                DictionaryEntry(trigger: "sam", replacement: "Alex", preserveCase: false)
            ]) })
        let first = runtime.beginSyntheticRecordingForTesting(recordingModel: model, transportTag: "builtin")
        runtime.feedSyntheticBufferForTesting(try makeSpeechBuffer())
        let work = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        for await _ in entered.stream { break }
        _ = runtime.beginDictationForTesting(phase: .transcribing)
        release.continuation.yield()
        await work.value
        XCTAssertEqual(runtime.heldTranscriptForTesting?.session, first)
        XCTAssertEqual(runtime.heldTranscriptForTesting?.text, "call Alex")
    }

    func testEachRecordingCapturesItsOwnCleanupAndCompiledDictionary() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let configuration = try makeConfiguration(.v2, in: library)
        let service = ASRService(loadModel: { _, _, _, config in
            ParakeetASRBackend(manager: AsrManager(config: config))
        }, warmUpHook: { _ in })
        try await service.initialize(using: configuration)
        guard case .ready(let model) = await service.recordingAvailability(for: configuration.asrSelection) else {
            return XCTFail("Expected a ready model")
        }

        let suite = "KalamRecordingProcessing-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var cleanup = TextCleanupConfiguration.defaults
        cleanup.enabled = true
        cleanup.removeFillers = true
        cleanup.save(to: defaults)
        defaults.set(16, forKey: "internal.itn.maxSpanTokens")
        var dictionary = ReplacementCompiler.compile(entries: [
            DictionaryEntry(trigger: "sam", replacement: "Alex", preserveCase: false)
        ])
        let first = RecordingProcessingConfiguration(model: model, defaults: defaults, dictionaryEngine: dictionary)

        cleanup.enabled = false
        cleanup.save(to: defaults)
        defaults.set(4, forKey: "internal.itn.maxSpanTokens")
        dictionary = ReplacementCompiler.compile(entries: [
            DictionaryEntry(trigger: "sam", replacement: "Jordan", preserveCase: false)
        ])
        let next = RecordingProcessingConfiguration(model: model, defaults: defaults, dictionaryEngine: dictionary)

        var cleanupOnSmallSpan = TextCleanupConfiguration.defaults
        cleanupOnSmallSpan.enabled = true
        cleanupOnSmallSpan.save(to: defaults)
        let smallSpan = RecordingProcessingConfiguration(model: model, defaults: defaults, dictionaryEngine: dictionary)

        let input = "um call sam"
        let firstText = await first.postProcessor.processOffMain(input)
        let nextText = await next.postProcessor.processOffMain(input)
        XCTAssertTrue(firstText.itnEnabled)
        XCTAssertFalse(nextText.itnEnabled)
        XCTAssertEqual(firstText.text, "call Alex")
        XCTAssertEqual(nextText.text, "um call Jordan")

        if NemoTextProcessing.isAvailable {
            let currency = "five dollars and fifty cents"
            let firstCurrency = await first.postProcessor.processOffMain(currency)
            let smallSpanCurrency = await smallSpan.postProcessor.processOffMain(currency)
            XCTAssertEqual(firstCurrency.text, "$5.50")
            XCTAssertNotEqual(smallSpanCurrency.text, "$5.50")
        }
    }

    func testInFlightDictationKeepsFrozenProcessingSettingsWhileNextRecordingPicksUpEdits() async throws {
        let suite = "KalamRuntimeFrozenSettings-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var cleanup = TextCleanupConfiguration.defaults
        cleanup.enabled = true
        cleanup.removeFillers = true
        cleanup.save(to: defaults)
        defaults.set(16, forKey: "internal.itn.maxSpanTokens")
        defaults.set(false, forKey: "internal.latency.speculativeAsrEnabled")
        defaults.set(60, forKey: "internal.latency.postRollMinMs")
        defaults.set(80, forKey: "internal.latency.postRollMaxMs")
        defaults.set(false, forKey: "internal.latency.snrAwareEnabled")

        var currentDictionary = ReplacementCompiler.compile(entries: [
            DictionaryEntry(trigger: "sam", replacement: "Alex", preserveCase: false)
        ])

        let selection = ASRModelSelection(version: .v2, library: nil, ultraAlternateChunking: false)
        let asr = ASRService(testingSelection: selection) { _, _ in
            ASRTranscript(text: "um call sam at five dollars")
        }
        guard case .ready(let model) = await asr.recordingAvailability(for: selection) else {
            return XCTFail("Expected ready testing model")
        }

        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 6123
        let board = NSPasteboard(name: NSPasteboard.Name("FrozenSettings.\(UUID().uuidString)"))
        var pasted: [String] = []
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
        strategies.getElementValue = { _ in nil }
        strategies.getSelection = { _ in NSRange(location: 0, length: 0) }
        strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
        strategies.postUnicodeText = { text in
            pasted.append(text)
            return true
        }
        strategies.sleepMilliseconds = { ms in try await Task.sleep(for: .milliseconds(ms)) }

        let runtime = DictationRuntime(
            asr: asr,
            selectedASRModel: { selection },
            paster: PasteService(strategies: strategies),
            defaults: defaults,
            dictionaryEngine: { currentDictionary }
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "Editor", isAlive: { true })

        // Start first recording: captures cleanup=on, itnSpan=16, sam->Alex.
        _ = runtime.beginSyntheticRecordingForTesting(
            recordingModel: model,
            destination: destination,
            targetElement: element,
            transportTag: "builtin"
        )
        runtime.feedSyntheticBufferForTesting(try makeSpeechBuffer())

        // Mutate ALL processing settings mid-recording before stop/finalization.
        cleanup.enabled = false
        cleanup.removeFillers = false
        cleanup.save(to: defaults)
        defaults.set(4, forKey: "internal.itn.maxSpanTokens")
        currentDictionary = ReplacementCompiler.compile(entries: [
            DictionaryEntry(trigger: "sam", replacement: "Jordan", preserveCase: false)
        ])

        let firstWork = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        await firstWork.value
        XCTAssertEqual(pasted, ["call Alex at $5"], "In-flight recording must use settings frozen at start")

        // Second recording starts after edits and must pick up the new settings.
        _ = runtime.beginSyntheticRecordingForTesting(
            recordingModel: model,
            destination: destination,
            targetElement: element,
            transportTag: "builtin"
        )
        runtime.feedSyntheticBufferForTesting(try makeSpeechBuffer())
        let secondWork = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        await secondWork.value
        XCTAssertEqual(pasted, ["call Alex at $5", "um call Jordan at five dollars"])
    }

    func testInFlightCohereDictationFreezesTranscriptModeWithoutReloadingModel() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfiguration(.cohere2Nano, in: library)

        let suite = "KalamCohereFrozenOptions-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var cleanup = TextCleanupConfiguration.defaults
        cleanup.enabled = true
        cleanup.removeFillers = true
        cleanup.save(to: defaults)
        defaults.set(false, forKey: "internal.latency.speculativeAsrEnabled")
        defaults.set(60, forKey: "internal.latency.postRollMinMs")
        defaults.set(80, forKey: "internal.latency.postRollMaxMs")
        defaults.set(false, forKey: "internal.latency.snrAwareEnabled")

        let recorder = MockCohereBackend()
        let loadCount = ExpectationCounter()
        let service = ASRService(loadModel: { _, _, _, _ in
            await loadCount.increment()
            return recorder
        }, warmUpHook: { _ in }, integrityVerifier: ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults)))
        try await service.initialize(using: config)
        guard case .ready(let model) = await service.recordingAvailability(for: config.asrSelection) else {
            return XCTFail("Expected ready Cohere recording model")
        }

        let element = AXUIElementCreateSystemWide()
        let pid: pid_t = 6124
        let board = NSPasteboard(name: NSPasteboard.Name("CohereFrozenOptions.\(UUID().uuidString)"))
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
        strategies.getElementValue = { _ in nil }
        strategies.getSelection = { _ in NSRange(location: 0, length: 0) }
        strategies.axSetSelectedText = { _, _ in .attributeUnsupported }
        strategies.postUnicodeText = { _ in true }
        strategies.sleepMilliseconds = { ms in try await Task.sleep(for: .milliseconds(ms)) }

        let runtime = DictationRuntime(
            asr: service,
            selectedASRModel: { config.asrSelection },
            paster: PasteService(strategies: strategies),
            defaults: defaults
        )
        runtime.frontmostPIDOverrideForTesting = { pid }
        let destination = PasteService.Destination(pid: pid, name: "Editor", isAlive: { true })

        _ = runtime.beginSyntheticRecordingForTesting(
            recordingModel: model,
            destination: destination,
            targetElement: element,
            transportTag: "builtin"
        )
        runtime.feedSyntheticBufferForTesting(try makeSpeechBuffer())

        // Mutate removeFillers mid-recording: must NOT affect in-flight recording or trigger reload.
        cleanup.removeFillers = false
        cleanup.save(to: defaults)

        let firstWork = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        await firstWork.value

        // Next recording starts after edit and picks up .verbatim.
        _ = runtime.beginSyntheticRecordingForTesting(
            recordingModel: model,
            destination: destination,
            targetElement: element,
            transportTag: "builtin"
        )
        runtime.feedSyntheticBufferForTesting(try makeSpeechBuffer())
        let secondWork = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting())
        await secondWork.value

        let modes = await recorder.recordedOptions.map(\.cohereTranscriptMode)
        let loads = await loadCount.value
        XCTAssertEqual(modes, [.clean, .verbatim])
        XCTAssertEqual(loads, 1, "Toggling removeFillers must not reload Cohere models")
    }

    private func makeSpeechBuffer() throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
        ))
        let leadSamples = 2_400 // 0.15s quiet floor so SpeechQualityGuard accepts the speech burst
        let speechSamples = 8_800 // 0.55s speech burst
        let total = leadSamples + speechSamples
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<leadSamples {
            channel[index] = 0.001 * sin(Float(index) * 0.08)
        }
        for index in leadSamples..<total {
            channel[index] = 0.35 * sin(Float(index) * 0.08)
        }
        return buffer
    }
    func testAlreadyCancelledTranscriptionDoesNotReplaceReadyModel() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let ready = try makeConfiguration(.v2, in: library)
        let service = ASRService(loadModel: { _, _, _, config in
            ParakeetASRBackend(manager: AsrManager(config: config))
        }, warmUpHook: { _ in })
        try await service.initialize(using: ready)

        let decode = Task {
            // Set the flag before entering ASRService, independent of executor timing.
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.transcribe(samples: [0], using: .defaults)
        }
        guard case .failure(let error) = await decode.result else {
            return XCTFail("Expected the already-cancelled decode to fail")
        }
        XCTAssertTrue(error is CancellationError)
        let modelVersion = await service.currentModelVersion
        let status = await service.status
        XCTAssertEqual(modelVersion, .v2)
        XCTAssertTrue(status.isReady)
        XCTAssertFalse(status.isSetupIssue)
    }

    func testSelectedModelCanRecordWhileItsExistingLoadIsSuspended() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfiguration(.v2, in: library)
        let other = try makeConfiguration(.ultra, in: library)
        let loader = ControlledModelLoader()
        let service = ASRService(loadModel: loader.load, warmUpHook: { _ in })
        let initialization = Task { try await service.initialize(using: config) }
        try await loader.waitForStart(.v2)

        let availability = await service.recordingAvailability(for: config.asrSelection)
        if case .loading = availability {} else {
            XCTFail("The selected model should admit recording during its existing load")
        }
        let otherAvailability = await service.recordingAvailability(for: other.asrSelection)
        guard case .blocked = otherAvailability else {
            return XCTFail("An unrelated selection should not admit recording")
        }

        await loader.finish(.v2, fails: false)
        try await initialization.value
        let readyAvailability = await service.recordingAvailability(for: config.asrSelection)
        guard case .ready(let readyModel) = readyAvailability else { return XCTFail("Expected a ready model") }
        XCTAssertEqual(readyModel.selection, config.asrSelection)
    }

    func testRerecordingDiscardsTheOlderClipAndWaitsForTheSameLoad() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfiguration(.v2, in: library)
        let loader = ControlledModelLoader()
        let service = ASRService(loadModel: loader.load, warmUpHook: { _ in })
        let initialization = Task { try await service.initialize(using: config) }
        try await loader.waitForStart(.v2)
        guard case .loading(let load) = await service.recordingAvailability(for: config.asrSelection) else {
            await loader.finish(.v2, fails: true)
            return XCTFail("Expected an in-flight load")
        }

        let runtime = DictationRuntime(asr: service, selectedASRModel: { config.asrSelection })
        let (oldSession, oldWork) = runtime.releaseRecordingForTesting(load: load, buffer: try makeAudioBuffer())
        XCTAssertEqual(runtime.overlayMessageForTesting, "Preparing model…")
        await waitForRecordingWaiter(on: load)
        XCTAssertEqual(runtime.dictationStateForTesting, .finalizing(session: oldSession))
        let firstPCM = try XCTUnwrap(runtime.earlyPCMForTesting)
        XCTAssertEqual(firstPCM.count, 16_000)

        let (session, work) = runtime.releaseRecordingForTesting(load: load, buffer: try makeAudioBuffer())
        XCTAssertNotEqual(session, oldSession)
        XCTAssertEqual(firstPCM.count, 0)
        await oldWork?.value
        await waitForRecordingWaiter(on: load)
        let secondPCM = try XCTUnwrap(runtime.earlyPCMForTesting)
        XCTAssertEqual(secondPCM.count, 16_000)
        XCTAssertEqual(runtime.dictationStateForTesting, .finalizing(session: session))

        await loader.finish(.v2, fails: true)
        _ = await initialization.result
        await work?.value
        XCTAssertEqual(runtime.dictationStateForTesting, .cancelled(session: session, reason: .abandoned))
        XCTAssertEqual(runtime.overlayMessageForTesting, "Model initialization failed")
        XCTAssertEqual(secondPCM.count, 0)
        XCTAssertNil(runtime.earlyPCMForTesting)
        XCTAssertNil(runtime.heldTranscriptForTesting)
        let starts = await loader.startCount
        XCTAssertEqual(starts, 1)
    }

    func testEscapeReleasesPendingAudioBeforeTheLoadFinishes() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfiguration(.v2, in: library)
        let loader = ControlledModelLoader()
        let service = ASRService(loadModel: loader.load, warmUpHook: { _ in })
        let initialization = Task { try await service.initialize(using: config) }
        try await loader.waitForStart(.v2)
        guard case .loading(let load) = await service.recordingAvailability(for: config.asrSelection) else {
            await loader.finish(.v2, fails: true)
            return XCTFail("Expected an in-flight load")
        }

        let runtime = DictationRuntime(asr: service, selectedASRModel: { config.asrSelection })
        let (session, work) = runtime.releaseRecordingForTesting(load: load, buffer: try makeAudioBuffer())
        await waitForRecordingWaiter(on: load)
        let pendingPCM = try XCTUnwrap(runtime.earlyPCMForTesting)
        XCTAssertEqual(pendingPCM.count, 16_000)
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 53
        ))
        let suite = "KalamEarlyEscape-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: GeneralSettingsKeys.escapeCancelsRecording)
        runtime.handleEscapeEvent(event, defaults: defaults)
        XCTAssertEqual(pendingPCM.count, 0, "Escape must wipe PCM synchronously")
        XCTAssertNil(runtime.earlyPCMForTesting)
        XCTAssertEqual(runtime.dictationStateForTesting, .cancelled(session: session, reason: .userEsc))

        // Teardown must finish with the loader deliberately still suspended.
        await waitForRecordingWaiter(on: load, count: 0)
        let availability = await service.recordingAvailability(for: config.asrSelection)
        guard case .loading(let pending) = availability else { return XCTFail("Expected the same load to continue") }
        XCTAssertTrue(pending === load)
        await loader.finish(.v2, fails: false)
        try await initialization.value
        await work?.value
        XCTAssertNil(runtime.heldTranscriptForTesting)
    }

    func testLateModelCompletionRespectsEachRecordingDeadlineBeforeTimersRun() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfiguration(.v2, in: library)
        let loader = ControlledModelLoader()
        let service = ASRService(loadModel: loader.load, warmUpHook: { _ in })
        let initialization = Task { try await service.initialize(using: config) }
        try await loader.waitForStart(.v2)
        guard case .loading(let load) = await service.recordingAvailability(for: config.asrSelection) else {
            await loader.finish(.v2, fails: true)
            return XCTFail("Expected an in-flight load")
        }

        let start = ContinuousClock.now
        let time = OSAllocatedUnfairLock(initialState: start)
        // Keep both timers suspended. Only the shared loader can finish the waits.
        let clock = SessionClock(now: { time.withLock { $0 } }, sleepUntil: { _ in
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            defer { continuation.finish() }
            for await _ in stream {}
            try Task.checkCancellation()
        })
        let first = Task { await load.waitUntilReady(clock: clock) }
        await waitForRecordingWaiter(on: load)
        time.withLock { $0 += .seconds(1) }
        let second = Task { await load.waitUntilReady(clock: clock) }
        await waitForRecordingWaiter(on: load, count: 2)
        time.withLock { $0 = start + .seconds(30) }
        await loader.finish(.v2, fails: false)
        try await initialization.value
        let expired = await first.value
        let ready = await second.value
        let remaining = await load.waiterCountForTesting
        XCTAssertEqual(expired, .timedOut)
        XCTAssertEqual(ready, .ready)
        XCTAssertEqual(remaining, 0)
    }

    func testRecordingWaitTimesOutWithoutStartingAnotherLoad() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfiguration(.v2, in: library)
        let loader = ControlledModelLoader()
        let service = ASRService(loadModel: loader.load, warmUpHook: { _ in })
        let initialization = Task { try await service.initialize(using: config) }
        try await loader.waitForStart(.v2)
        guard case .loading(let load) = await service.recordingAvailability(for: config.asrSelection) else {
            await loader.finish(.v2, fails: true)
            return XCTFail("Expected an in-flight load")
        }

        let result = await load.waitUntilReady(timeout: .milliseconds(10))
        XCTAssertEqual(result, .timedOut)
        let count = await load.waiterCountForTesting
        XCTAssertEqual(count, 0)
        let availability = await service.recordingAvailability(for: config.asrSelection)
        guard case .loading(let pending) = availability else { return XCTFail("Expected the same load to continue") }
        XCTAssertTrue(pending === load)

        await loader.finish(.v2, fails: false)
        try await initialization.value
        let starts = await loader.startCount
        XCTAssertEqual(starts, 1)
    }

    private func makeAudioBuffer() throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
        ))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<Int(buffer.frameLength) {
            channel[index] = 0.2 * sin(Float(index) * 0.08)
        }
        return buffer
    }

    private func waitForRecordingWaiter(on load: ASRService.RecordingModel, count: Int = 1) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while await load.waiterCountForTesting != count {
            guard .now < deadline else {
                return XCTFail("Expected \(count) active recording waiters")
            }
            await Task.yield()
        }
    }

    func testOlderSuccessCannotReplaceNewerSelection() async throws {
        try await verifySupersededLoad(fails: false)
    }

    func testOlderFailureCannotClearNewerSelection() async throws {
        try await verifySupersededLoad(fails: true)
    }

    func testMissingUltraReturnsSetupErrorWithoutLoading() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }

        var config = ModelsConfiguration.defaults
        config.asrVersion = .ultra
        try config.setModelLibraryURL(library)
        let service = ASRService { _, _, _, _ in
            XCTFail("An absent Ultra model must never reach the loader")
            throw Kalam_test.ASRError.notInitialized
        }

        do {
            try await service.initialize(using: config)
            XCTFail("Expected a missing Ultra model error")
        } catch Kalam_test.ASRError.modelFolderMissing(let version, let path) {
            XCTAssertEqual(version, .ultra)
            XCTAssertEqual(path, version.directory(in: library).path)
        }

        let status = await service.status
        XCTAssertFalse(status.isReady)
        XCTAssertTrue(status.isSetupIssue)
        XCTAssertTrue(ModelHub.offlineMode)
    }

    func testIncompleteUltraReturnsSetupErrorAndPreservesDownloadedFiles() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }

        let folder = ASRModelVersion.ultra.directory(in: library)
        let vocab = ModelNames.ASR.vocabularyFile
        try ModelLayoutFixture.write([vocab], to: folder)
        let vocabURL = folder.appendingPathComponent(vocab)
        let original = try Data(contentsOf: vocabURL)

        var config = ModelsConfiguration.defaults
        config.asrVersion = .ultra
        try config.setModelLibraryURL(library)
        let service = ASRService { _, _, _, _ in
            XCTFail("An incomplete Ultra model must never reach the loader")
            throw Kalam_test.ASRError.notInitialized
        }

        do {
            try await service.initialize(using: config)
            XCTFail("Expected an invalid Ultra model error")
        } catch Kalam_test.ASRError.invalidModelFiles(let version, let path) {
            XCTAssertEqual(version, .ultra)
            XCTAssertTrue(path.hasPrefix(folder.path))
            XCTAssertTrue(path.contains("missing: Encoder.mlmodelc"))
        }

        let status = await service.status
        XCTAssertFalse(status.isReady)
        XCTAssertTrue(status.isSetupIssue)
        XCTAssertTrue(ModelHub.offlineMode)
        XCTAssertEqual(try Data(contentsOf: vocabURL), original)
    }

    func testAlternateChunkingReplacesOnlyUltraManagers() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        var ultra = try makeConfiguration(.ultra, in: library)
        var v2 = try makeConfiguration(.v2, in: library)
        let probe = ASRConfigurationProbe()
        let service = ASRService { _, _, version, config in
            await probe.record(version: version, config: config)
            return ParakeetASRBackend(manager: AsrManager(config: config))
        }

        try await service.initialize(using: ultra)
        ultra.ultraAlternateChunking = true
        try await service.initialize(using: ultra)
        try await service.initialize(using: ultra)
        ultra.ultraAlternateChunking = false
        try await service.initialize(using: ultra)

        try await service.initialize(using: v2)
        v2.ultraAlternateChunking = true
        try await service.initialize(using: v2)
        var ctc = try makeConfiguration(.tdtCtc110m, in: library)
        ctc.ultraAlternateChunking = true
        try await service.initialize(using: ctc)

        let entries = await probe.entries
        XCTAssertEqual(entries.map(\.version), [.ultra, .ultra, .ultra, .v2, .tdtCtc110m])
        XCTAssertEqual(entries.map { $0.config.dualDecodeArbitration }, [false, true, false, false, false])
        for entry in entries {
            XCTAssertNil(entry.config.melChunkContextOverride)
            XCTAssertEqual(entry.config.parallelChunkConcurrency, 4)
        }
    }

    private func makeEmptyLibrary() throws -> URL {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamUltra-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        return library
    }

    private func verifySupersededLoad(fails: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamLoad-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = try makeConfiguration(.v2, in: directory.appendingPathComponent("Old"))
        let new = try makeConfiguration(.ultra, in: directory.appendingPathComponent("New"))
        let loader = ControlledModelLoader()
        let service = ASRService(loadModel: loader.load)
        let first = Task { try await service.initialize(using: old) }
        try await loader.waitForStart(.v2)
        guard case .loading(let oldLoad) = await service.recordingAvailability(for: old.asrSelection) else {
            await loader.finish(.v2, fails: fails)
            return XCTFail("Expected an in-flight load")
        }
        let waiting = Task { await oldLoad.waitUntilReady() }
        await waitForRecordingWaiter(on: oldLoad)
        let second = Task { try await service.initialize(using: new) }
        try await loader.waitForStart(.ultra)
        await loader.finish(.ultra, fails: false)
        try await second.value
        guard case .ready(let nextModel) = await service.recordingAvailability(for: new.asrSelection) else {
            await loader.finish(.v2, fails: fails)
            return XCTFail("The next recording should acquire the replacement model")
        }
        XCTAssertEqual(nextModel.selection, new.asrSelection)
        XCTAssertEqual(oldLoad.selection, old.asrSelection)

        await loader.finish(.v2, fails: fails)
        let recordingResult = await waiting.value
        XCTAssertEqual(recordingResult, fails ? .failed : .ready)
        do {
            try await first.value
            XCTFail("Superseded settings initialization must report cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let starts = await loader.startCount
        XCTAssertEqual(starts, 2)
        let status = await service.status
        let model = await service.currentModelVersion
        XCTAssertTrue(status.isReady)
        XCTAssertFalse(status.isSetupIssue)
        XCTAssertEqual(model, .ultra)
    }

    private func makeConfiguration(_ version: ASRModelVersion, in library: URL) throws -> ModelsConfiguration {
        let directory = library.appendingPathComponent(version.repositoryFolderName)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: version), to: directory)
        var config = ModelsConfiguration.defaults
        config.asrVersion = version
        try config.setModelLibraryURL(library)
        return config
    }

    func testParseVocabularyDataSupportsDictionaryAndArrayFormats() throws {
        let dictData = Data(#"{"0": "<unk>", "42": "hello"}"#.utf8)
        let dictVocab = try ASRService.parseVocabularyData(dictData)
        XCTAssertEqual(dictVocab[0], "<unk>")
        XCTAssertEqual(dictVocab[42], "hello")

        let arrayData = Data(#"["<unk>", "world"]"#.utf8)
        let arrayVocab = try ASRService.parseVocabularyData(arrayData)
        XCTAssertEqual(arrayVocab[0], "<unk>")
        XCTAssertEqual(arrayVocab[1], "world")

        XCTAssertThrowsError(try ASRService.parseVocabularyData(Data("123".utf8)))
    }

    func testTranscribeCancelsPendingWarmupTaskBeforeFirstUtterance() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamWarmupPreempt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try makeConfiguration(.v2, in: directory)

        let started = ExpectationFlag()
        let cancelled = ExpectationFlag()
        let service = ASRService(
            loadModel: { _, _, _, _ in ParakeetASRBackend(manager: AsrManager()) },
            warmUpHook: { _ in
                await started.mark()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                await cancelled.mark()
            },
            warmUpEnvironment: { (.nominal, false) }
        )

        try await service.initialize(using: config)
        await started.waitUntilTrue()
        // Transcribe on an uninitialized AsrManager throws after preempting warmupTask.
        _ = try? await service.transcribe(samples: [0, 0, 0], using: config)
        await cancelled.waitUntilTrue()
        let wasCancelled = await cancelled.value
        XCTAssertTrue(wasCancelled, "First real transcribe must preempt an in-flight background warmup")
    }

    func testWarmUpSampleCountsSupportSingleShapeAndMultifunctionLadderBuckets() {
        XCTAssertEqual(ASRService.warmUpSampleCounts(forLadderSeconds: []), [240_000])
        XCTAssertEqual(
            ASRService.warmUpSampleCounts(forLadderSeconds: [15.0, 3.0, 7.0, 7.0]),
            [46_400, 110_400, 240_000]
        )
        XCTAssertEqual(
            ASRService.warmUpSampleCounts(forLadderSeconds: [3.0, 7.0]),
            [46_400, 110_400, 240_000]
        )
    }

    func testCohereBackendReceivesCleanModeWhenRemoveFillersEnabledAndVerbatimOtherwise() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        var config = try makeConfiguration(.cohere2Nano, in: library)

        let recorder = MockCohereBackend()
        let service = ASRService(loadModel: { _, _, _, _ in recorder }, warmUpHook: { _ in })

        config.textCleanup.enabled = true
        config.textCleanup.removeFillers = true
        _ = try await service.transcribe(samples: [0.1, 0.2], using: config)

        config.textCleanup.enabled = true
        config.textCleanup.removeFillers = false
        _ = try await service.transcribe(samples: [0.1, 0.2], using: config)

        config.textCleanup.enabled = false
        config.textCleanup.removeFillers = true
        _ = try await service.transcribe(samples: [0.1, 0.2], using: config)

        let recordedOptions = await recorder.recordedOptions
        XCTAssertEqual(
            recordedOptions.map(\.cohereTranscriptMode),
            [.clean, .verbatim, .verbatim]
        )
    }

    func testPrimeWindowReuseSkipsBackendWithoutBatchWindowReuseSupport() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfiguration(.cohere2Nano, in: library)

        let recorder = MockCohereBackend()
        let service = ASRService(loadModel: { _, _, _, _ in recorder }, warmUpHook: { _ in })
        try await service.initialize(using: config)

        let context = BatchWindowReuseContext(maximumEntries: 4)
        await service.primeWindowReuse(samples: [0.1, 0.2], context: context)
        guard case .ready(let model) = await service.recordingAvailability(for: config.asrSelection) else {
            return XCTFail("Expected ready Cohere recording model")
        }
        await service.primeWindowReuse(samples: [0.1, 0.2], context: context, recordingModel: model)

        let calls = await recorder.recordedOptions.count
        XCTAssertEqual(calls, 0, "primeWindowReuse must be a no-op for backends that do not support BatchWindowReuseContext")
    }

    func testASRTranscriptConvertsCohereWordTokenTimings() {
        let timings = [
            TokenTiming(token: "▁hello", tokenId: -1, startTime: 0.1, endTime: 0.4, confidence: 0.9),
            TokenTiming(token: "▁world", tokenId: -1, startTime: 1.2, endTime: 1.5, confidence: 0.95),
        ]
        let transcript = ASRTranscript(text: "hello world", duration: 2.0, tokenTimings: timings)

        XCTAssertEqual(transcript.timings.count, 2)
        XCTAssertEqual(transcript.timings[0].piece, " hello")
        XCTAssertEqual(transcript.timings[0].start, 0.1, accuracy: 0.001)
        XCTAssertEqual(transcript.timings[0].end, 0.4, accuracy: 0.001)
        XCTAssertEqual(transcript.timings[1].piece, " world")
        XCTAssertEqual(transcript.timings[1].start, 1.2, accuracy: 0.001)
        XCTAssertEqual(transcript.timings[1].end, 1.5, accuracy: 0.001)
    }

    func testDefaultWaitTimeoutMatchesModelFamily() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }

        let cohereConfig = try makeConfiguration(.cohere2Nano, in: library)
        let parakeetV2Config = try makeConfiguration(.v2, in: library)
        let ultraConfig = try makeConfiguration(.ultra, in: library)

        let loader = ControlledModelLoader()
        let service = ASRService(loadModel: loader.load, warmUpHook: { _ in })

        let cohereInit = Task { try await service.initialize(using: cohereConfig) }
        try await loader.waitForStart(.cohere2Nano)
        guard case .loading(let cohereModel) = await service.recordingAvailability(for: cohereConfig.asrSelection) else {
            await loader.finish(.cohere2Nano, fails: true)
            return XCTFail("Expected loading Cohere model")
        }
        XCTAssertEqual(cohereModel.defaultWaitTimeout, .seconds(60))
        await loader.finish(.cohere2Nano, fails: false)
        try await cohereInit.value

        let v2Init = Task { try await service.initialize(using: parakeetV2Config) }
        try await loader.waitForStart(.v2)
        guard case .loading(let v2Model) = await service.recordingAvailability(for: parakeetV2Config.asrSelection) else {
            await loader.finish(.v2, fails: true)
            return XCTFail("Expected loading v2 model")
        }
        XCTAssertEqual(v2Model.defaultWaitTimeout, .seconds(30))
        await loader.finish(.v2, fails: false)
        try await v2Init.value

        let ultraInit = Task { try await service.initialize(using: ultraConfig) }
        try await loader.waitForStart(.ultra)
        guard case .loading(let ultraModel) = await service.recordingAvailability(for: ultraConfig.asrSelection) else {
            await loader.finish(.ultra, fails: true)
            return XCTFail("Expected loading ultra model")
        }
        XCTAssertEqual(ultraModel.defaultWaitTimeout, .seconds(30))
        await loader.finish(.ultra, fails: false)
        try await ultraInit.value
    }

    func testStartOrJoinRecordingLoadStartsParallelLoadWhenInstalledAndBlocksWhenMissing() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }

        var missingConfig = ModelsConfiguration.defaults
        missingConfig.asrVersion = .cohere2Nano
        try missingConfig.setModelLibraryURL(library)

        let loader = ControlledModelLoader()
        let service = ASRService(loadModel: loader.load, warmUpHook: { _ in })

        let missingAvailability = await service.startOrJoinRecordingLoad(using: missingConfig)
        guard case .blocked = missingAvailability else {
            return XCTFail("Expected .blocked when model files are missing")
        }
        let startsAfterMissing = await loader.startCount
        XCTAssertEqual(startsAfterMissing, 0)

        let installedConfig = try makeConfiguration(.cohere2Nano, in: library)
        let startedAvailability = await service.startOrJoinRecordingLoad(using: installedConfig)
        guard case .loading(let model) = startedAvailability else {
            return XCTFail("Expected .loading when installed model is not yet loaded")
        }
        try await loader.waitForStart(.cohere2Nano)

        let joinedInit = Task { try await service.initialize(using: installedConfig) }
        let waiting = Task { await model.waitUntilReady() }
        await loader.finish(.cohere2Nano, fails: false)

        try await joinedInit.value
        let outcome = await waiting.value
        XCTAssertEqual(outcome, .ready)
        let totalStarts = await loader.startCount
        XCTAssertEqual(totalStarts, 1, "Concurrent initialize must join the in-flight recording load")
    }

    func testStartOrJoinRecordingLoadDoesNotBypassCustomTrustBlock() async throws {
        let library = try makeEmptyLibrary()
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfiguration(.cohere2Nano, in: library)

        let suite = "KalamTrustBlock-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let verifier = ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults))
        let modelDir = ASRModelVersion.cohere2Nano.directory(in: library)
        XCTAssertTrue(verifier.verifyForLaunch(modelDirectory: modelDir, libraryURL: library, version: .cohere2Nano).isVerified)

        // Tamper with a file after TOFU so initialize() records a trust/tamper block.
        let encoderMIL = modelDir.appendingPathComponent("cohere_encoder_v3.mlmodelc/model.mil")
        try Data("tampered program {}".utf8).write(to: encoderMIL)

        let loader = ControlledModelLoader()
        let service = ASRService(
            loadModel: loader.load,
            warmUpHook: { _ in },
            integrityVerifier: verifier
        )

        do {
            try await service.initialize(using: config)
            XCTFail("Expected integrity mismatch error")
        } catch {
            // Expected tampered failure
        }

        let availability = await service.startOrJoinRecordingLoad(using: config)
        guard case .blocked = availability else {
            return XCTFail("startOrJoinRecordingLoad must stay .blocked after an integrity error")
        }
        let starts = await loader.startCount
        XCTAssertEqual(starts, 0)
    }
}

private actor ExpectationFlag {
    private(set) var value = false

    func mark() {
        value = true
    }

    func waitUntilTrue() async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !value && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}

private actor ControlledModelLoader {
    private(set) var startCount = 0
    private var loads: [ASRModelVersion: CheckedContinuation<any ASRBackend, Error>] = [:]

    func load(_ directory: URL, _ library: URL, _ version: ASRModelVersion, _: ASRConfig) async throws -> any ASRBackend {
        XCTAssertTrue(directory.path.hasPrefix(library.path + "/"))
        startCount += 1
        return try await withCheckedThrowingContinuation { continuation in
            loads[version] = continuation
        }
    }

    func waitForStart(_ version: ASRModelVersion) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while loads[version] == nil {
            guard .now < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func finish(_ version: ASRModelVersion, fails: Bool) {
        let load = loads.removeValue(forKey: version)
        if fails {
            load?.resume(throwing: CocoaError(.fileReadCorruptFile))
        } else {
            load?.resume(returning: ParakeetASRBackend(manager: AsrManager()))
        }
    }
}

private actor MockCohereBackend: ASRBackend {
    nonisolated let supportsBatchWindowReuse = false
    private(set) var recordedOptions: [ASRTranscriptionOptions] = []

    func warmUp(ladderSeconds _: [Double]) async throws -> Int {
        1
    }

    func transcribe(
        pcm _: [Float],
        reuse _: BatchWindowReuseContext?,
        options: ASRTranscriptionOptions
    ) async throws -> ASRTranscript {
        recordedOptions.append(options)
        return ASRTranscript(text: "ok")
    }
}

private actor ASRConfigurationProbe {
    private(set) var entries: [(version: ASRModelVersion, config: ASRConfig)] = []

    func record(version: ASRModelVersion, config: ASRConfig) {
        entries.append((version, config))
    }
}

private actor ExpectationCounter {
    private(set) var value = 0

    func increment() {
        value += 1
    }
}
