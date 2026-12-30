import AVFoundation
import CoreAudio
import os
import XCTest
@testable import Kalam_test

final class VoiceIsolationAudioRecorderTests: XCTestCase {
    func testEngineCannotReuseDiscardedInputOnlyRouteWithSameDeviceID() throws {
        let transport = OSAllocatedUnfairLock(initialState: "usb")
        let recorder = AudioRecorder(makeInput: { _, _ in StubLocalMicrophone() },
            microphoneAuthorization: { .authorized }, transportTag: { _ in transport.withLock { $0 } })
        try recorder.prepareForTesting(preferredInputDeviceID: 42)
        transport.withLock { $0 = "bluetooth" }
        recorder.prepareRawGraphForTesting = { throw AudioRecorderError.invalidInputFormat }
        XCTAssertThrowsError(try recorder.prepareForTesting(preferredInputDeviceID: 42))
    }

    func testSameEngineRebuildRetriesAfterFormatFailure() throws {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let recorder = AudioRecorder(microphoneAuthorization: { .authorized }, transportTag: { _ in "bluetooth" })
        recorder.prepareRawGraphForTesting = {
            let attempt = attempts.withLock { $0 += 1; return $0 }
            if attempt == 2 { throw AudioRecorderError.invalidInputFormat }
        }
        try recorder.prepareForTesting(preferredInputDeviceID: 42)
        recorder.invalidatePreparedState()
        XCTAssertThrowsError(try recorder.prepareForTesting(preferredInputDeviceID: 42))
        try recorder.prepareForTesting(preferredInputDeviceID: 42)
        XCTAssertEqual(attempts.withLock { $0 }, 3)
        XCTAssertEqual(recorder.preparedBoundDeviceIDForTesting, 42)
    }

    func testInvalidationDuringPrepareRequiresOneMoreRebuildOnBothRoutes() throws {
        for transport in ["usb", "bluetooth"] {
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let target = OSAllocatedUnfairLock<AudioRecorder?>(initialState: nil)
            let during: @Sendable () -> Void = {
                if attempts.withLock({ $0 += 1; return $0 }) == 1 {
                    target.withLock { $0 }?.invalidatePreparedState()
                }
            }
            let recorder = AudioRecorder(makeInput: { _, _ in StubLocalMicrophone(onPrepare: { _ in during() }) },
                microphoneAuthorization: { .authorized }, transportTag: { _ in transport })
            target.withLock { $0 = recorder }
            defer { target.withLock { $0 = nil } }
            recorder.prepareRawGraphForTesting = during
            try recorder.prepareForTesting(preferredInputDeviceID: 42)
            XCTAssertTrue(recorder.isPreparedStateInvalidatedForTesting, transport)
            try recorder.prepareForTesting(preferredInputDeviceID: 42)
            XCTAssertFalse(recorder.isPreparedStateInvalidatedForTesting)
            try recorder.prepareForTesting(preferredInputDeviceID: 42)
            XCTAssertEqual(attempts.withLock { $0 }, 2, transport)
        }
    }

    func testIdleBluetoothPrepareLeavesEngineUninitialized() throws {
        let recorder = AudioRecorder(microphoneAuthorization: { .denied }, transportTag: { _ in "bluetooth" })
        recorder.syncVoiceIsolationEnabled(true)
        try recorder.prepareForTesting(preferredInputDeviceID: 89, idle: true)
        XCTAssertFalse(recorder.hasLegacyEngineForTesting)
        XCTAssertEqual(recorder.lastSessionTiming.voiceProcessingMode, .off)
    }

    func testRawBluetoothNotificationsCannotLatchPreviousVoiceProcessingDevice() {
        let recorder = AudioRecorder()
        recorder.syncVoiceIsolationEnabled(true)
        recorder.seedActiveVoiceIsolationDeviceForTesting("USB")
        recorder.setTransportTagForTesting("bluetooth")
        for t in 0..<4 { recorder.handleEngineConfigurationChange(at: Int64(t * 100)) }
        XCTAssertNil(recorder.voiceIsolationPolicySnapshotForTesting.fallbackReason)
        XCTAssertEqual(recorder.lastSessionTiming.voiceProcessingMode, .off)
    }

    private enum SyntheticStartError: Error, Equatable {
        case startFailed
        case rawFallbackFailed
    }

    // MARK: - AudioVoiceProcessingStartRunner

    func testStartRunnerRawModeSkipsVPAndStartsRawOnce() throws {
        var vpCalls = 0
        var rawCalls = 0
        var fallbacks: [VoiceIsolationFallbackReason] = []

        let outcome = try AudioVoiceProcessingStartRunner.start(
            wantedVoiceProcessing: false,
            expectedDeviceID: 42,
            startVP: { vpCalls += 1; return 42 },
            tearDownVPForFallback: { XCTFail("raw mode must not tear down VP") },
            recordFallback: { fallbacks.append($0) },
            startRaw: { rawCalls += 1; return 42 }
        )

        XCTAssertEqual(outcome, .rawStarted(actualDeviceID: 42))
        XCTAssertEqual(vpCalls, 0)
        XCTAssertEqual(rawCalls, 1)
        XCTAssertTrue(fallbacks.isEmpty)
    }

    func testStartRunnerVPSucceedsWhenExpectedDeviceMatchesOrIsNil() throws {
        let matched = try AudioVoiceProcessingStartRunner.start(
            wantedVoiceProcessing: true,
            expectedDeviceID: 42,
            startVP: { 42 },
            tearDownVPForFallback: { XCTFail("unexpected teardown") },
            recordFallback: { XCTFail("unexpected fallback \($0)") },
            startRaw: { XCTFail("unexpected raw fallback"); return nil }
        )
        XCTAssertEqual(matched, .voiceProcessingStarted(actualDeviceID: 42))

        let nilExpected = try AudioVoiceProcessingStartRunner.start(
            wantedVoiceProcessing: true,
            expectedDeviceID: nil,
            startVP: { 99 },
            tearDownVPForFallback: { XCTFail("unexpected teardown") },
            recordFallback: { XCTFail("unexpected fallback \($0)") },
            startRaw: { XCTFail("unexpected raw fallback"); return nil }
        )
        XCTAssertEqual(nilExpected, .voiceProcessingStarted(actualDeviceID: 99))
    }

    func testStartRunnerCatchesRealObjCExceptionAndFallsBackOnce() throws {
        var tearDownCalls = 0
        var rawCalls = 0
        var recorded: [VoiceIsolationFallbackReason] = []

        let outcome = try AudioVoiceProcessingStartRunner.start(
            wantedVoiceProcessing: true,
            expectedDeviceID: 42,
            startVP: {
                ObjCExceptionBridge.throwTestExceptionForTesting(name: "KalamVPIOException")
                return 42
            },
            tearDownVPForFallback: { tearDownCalls += 1 },
            recordFallback: { recorded.append($0) },
            startRaw: { rawCalls += 1; return 42 }
        )

        XCTAssertEqual(outcome, .fellBackToRaw(reason: .objcException, actualDeviceID: 42))
        XCTAssertEqual(tearDownCalls, 1)
        XCTAssertEqual(rawCalls, 1)
        XCTAssertEqual(recorded, [.objcException])
    }

    func testStartRunnerCatchesSwiftErrorAndFallsBackOnce() throws {
        var tearDownCalls = 0
        var rawCalls = 0
        var recorded: [VoiceIsolationFallbackReason] = []

        let outcome = try AudioVoiceProcessingStartRunner.start(
            wantedVoiceProcessing: true,
            expectedDeviceID: 42,
            startVP: { throw SyntheticStartError.startFailed },
            tearDownVPForFallback: { tearDownCalls += 1 },
            recordFallback: { recorded.append($0) },
            startRaw: { rawCalls += 1; return 42 }
        )

        XCTAssertEqual(outcome, .fellBackToRaw(reason: .startFailed, actualDeviceID: 42))
        XCTAssertEqual(tearDownCalls, 1)
        XCTAssertEqual(rawCalls, 1)
        XCTAssertEqual(recorded, [.startFailed])
    }

    func testStartRunnerDetectsDeviceHijackMismatchAndNil() throws {
        for actual in [AudioDeviceID?(99), AudioDeviceID?(nil)] {
            var tearDownCalls = 0
            var rawCalls = 0
            var recorded: [VoiceIsolationFallbackReason] = []

            let outcome = try AudioVoiceProcessingStartRunner.start(
                wantedVoiceProcessing: true,
                expectedDeviceID: 42,
                startVP: { actual },
                tearDownVPForFallback: { tearDownCalls += 1 },
                recordFallback: { recorded.append($0) },
                startRaw: { rawCalls += 1; return 42 }
            )

            XCTAssertEqual(outcome, .fellBackToRaw(reason: .deviceHijacked, actualDeviceID: 42))
            XCTAssertEqual(tearDownCalls, 1)
            XCTAssertEqual(rawCalls, 1)
            XCTAssertEqual(recorded, [.deviceHijacked])
        }
    }

    func testStartRunnerPropagatesRawFallbackFailureWithoutSecondRetry() {
        var rawCalls = 0
        var recorded: [VoiceIsolationFallbackReason] = []

        XCTAssertThrowsError(try AudioVoiceProcessingStartRunner.start(
            wantedVoiceProcessing: true,
            expectedDeviceID: 42,
            startVP: { throw SyntheticStartError.startFailed },
            tearDownVPForFallback: {},
            recordFallback: { recorded.append($0) },
            startRaw: {
                rawCalls += 1
                throw SyntheticStartError.rawFallbackFailed
            }
        )) { error in
            XCTAssertEqual(error as? SyntheticStartError, .rawFallbackFailed)
        }

        XCTAssertEqual(rawCalls, 1)
        XCTAssertEqual(recorded, [.startFailed])
    }

    // MARK: - AudioRecorder policy, storm window, self-reconfigure guard, warm pool

    func testSyncVoiceIsolationInvalidatesAndToggleClearsFallbackLatch() {
        let recorder = AudioRecorder()
        recorder.syncVoiceIsolationEnabled(true)
        XCTAssertTrue(recorder.isPreparedStateInvalidatedForTesting)
        XCTAssertEqual(recorder.voiceIsolationPolicySnapshotForTesting.mode, .active)

        recorder.seedActiveVoiceIsolationDeviceForTesting("usb")
        recorder.handleEngineConfigurationChange(at: 0)
        recorder.handleEngineConfigurationChange(at: 1_000)
        recorder.handleEngineConfigurationChange(at: 2_000)
        recorder.handleEngineConfigurationChange(at: 3_000)
        XCTAssertEqual(recorder.voiceIsolationPolicySnapshotForTesting.mode, .fallback)
        XCTAssertEqual(recorder.voiceIsolationPolicySnapshotForTesting.fallbackReason, .configChangeLoop)

        // Toggling off and back on clears the latch.
        recorder.syncVoiceIsolationEnabled(false)
        XCTAssertEqual(recorder.voiceIsolationPolicySnapshotForTesting.mode, .off)
        recorder.syncVoiceIsolationEnabled(true)
        XCTAssertEqual(recorder.voiceIsolationPolicySnapshotForTesting.mode, .active)
        XCTAssertNil(recorder.voiceIsolationPolicySnapshotForTesting.fallbackReason)
    }

    func testConfigurationChangeStormLatchesOnFourthEventAndUpdatesTimingMarks() {
        let recorder = AudioRecorder()
        recorder.syncVoiceIsolationEnabled(true)
        recorder.seedActiveVoiceIsolationDeviceForTesting("usb")

        for ts in [Int64(0), 5_000, 10_000] {
            recorder.handleEngineConfigurationChange(at: ts)
            XCTAssertTrue(recorder.isPreparedStateInvalidatedForTesting)
            XCTAssertEqual(recorder.voiceIsolationPolicySnapshotForTesting.mode, .active)
        }

        recorder.handleEngineConfigurationChange(at: 30_000)
        XCTAssertEqual(recorder.voiceIsolationPolicySnapshotForTesting.mode, .fallback)
        XCTAssertEqual(recorder.voiceIsolationPolicySnapshotForTesting.fallbackReason, .configChangeLoop)
        XCTAssertEqual(recorder.lastSessionTiming.voiceProcessingMode, .fallback)
        XCTAssertEqual(recorder.lastSessionTiming.voiceProcessingFallbackReason, .configChangeLoop)
    }

    func testSelfReconfigureGuardSuppressesConfigChangeNotifications() {
        let recorder = AudioRecorder()
        recorder.syncVoiceIsolationEnabled(true)
        recorder.seedActiveVoiceIsolationDeviceForTesting("usb")
        recorder.clearPreparedStateInvalidationForTesting()

        recorder.performWithReconfigureGuardForTesting {
            for i in 0..<10 {
                recorder.handleEngineConfigurationChange(at: Int64(i * 100))
            }
        }

        XCTAssertFalse(recorder.isPreparedStateInvalidatedForTesting)
        XCTAssertEqual(recorder.voiceIsolationPolicySnapshotForTesting.mode, .active)
        XCTAssertNil(recorder.voiceIsolationPolicySnapshotForTesting.fallbackReason)
    }

    func testVoiceIsolationFallbackPreparesInputOnlyWithoutAVAudioEngine() throws {
        let preparedDevices = OSAllocatedUnfairLock<[AudioDeviceID]>(initialState: [])
        let startCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let recorder = AudioRecorder(
            makeInput: { _, _ in
                StubLocalMicrophone(
                    onPrepare: { device in preparedDevices.withLock { $0.append(device) } },
                    onStart: { startCount.withLock { $0 += 1 } }
                )
            },
            microphoneAuthorization: { .authorized },
            transportTag: { _ in "builtin" }
        )
        recorder.syncVoiceIsolationEnabled(true)
        recorder.seedActiveVoiceIsolationDeviceForTesting("A")
        recorder.handleEngineConfigurationChange(at: 0)
        recorder.handleEngineConfigurationChange(at: 1_000)
        recorder.handleEngineConfigurationChange(at: 2_000)
        recorder.handleEngineConfigurationChange(at: 3_000)
        XCTAssertEqual(recorder.voiceIsolationPolicySnapshotForTesting.mode, .fallback)

        // When latched in fallback, raw input-only prepare runs without constructing AVAudioEngine.
        try recorder.prepareForTesting(preferredInputDeviceID: 42, preferredUID: "A")
        XCTAssertFalse(recorder.hasLegacyEngineForTesting)
        XCTAssertEqual(preparedDevices.withLock { $0 }, [42])
        XCTAssertEqual(startCount.withLock { $0 }, 0)
        XCTAssertFalse(recorder.voiceIsolationPolicySnapshotForTesting.isPreparedWithVP)
        XCTAssertEqual(recorder.lastSessionTiming.voiceProcessingMode, .fallback)
        XCTAssertEqual(recorder.lastSessionTiming.voiceProcessingFallbackReason, .configChangeLoop)
    }

    func testSessionTimingMarksPreservesVoiceProcessingTelemetryAcrossBeginSession() {
        let marks = SessionTimingMarks(initialTransportTag: "usb")
        marks.setVoiceProcessingTelemetry(mode: .fallback, fallbackReason: .deviceHijacked)
        marks.markEngineStart(at: .now)
        marks.markFirstBufferIfNeeded(at: .now)

        marks.beginSession()
        let snap = marks.snapshot()
        XCTAssertNil(snap.engineStartAt)
        XCTAssertNil(snap.firstBufferAt)
        XCTAssertEqual(snap.transportTag, "usb")
        XCTAssertEqual(snap.voiceProcessingMode, .fallback)
        XCTAssertEqual(snap.voiceProcessingFallbackReason, .deviceHijacked)
    }

    func testDevicePropertyElementUsesInputBusForVoiceProcessing() {
        XCTAssertEqual(AudioRecorder.devicePropertyElement(voiceProcessingEnabled: false), 0)
        XCTAssertEqual(AudioRecorder.devicePropertyElement(voiceProcessingEnabled: true), 1)
    }

    func testPrebuildConverterSupportsFourChannelVoiceProcessingFormat() throws {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4))
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            interleaved: false,
            channelLayout: layout
        )
        let exchange = AudioCaptureExchange()
        XCTAssertTrue(exchange.prebuildConverter(inputFormat: format, replaceIfIdle: true))
        let info = try XCTUnwrap(exchange.converterFormatInfo)
        XCTAssertEqual(info.sampleRate, 16_000)
        XCTAssertEqual(info.channelCount, 4)
    }

    func testPreferredCaptureFormatUsesMonoForVoiceProcessingAndRawInputOtherwise() throws {
        let layout9 = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 9))
        let vp9ch = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            interleaved: false,
            channelLayout: layout9
        )
        let raw2ch = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        ))

        let vpMono48k = AudioRecorder.preferredCaptureFormat(
            voiceProcessingEnabled: true,
            inputBusFormat: raw2ch,
            outputBusFormat: vp9ch
        )
        XCTAssertEqual(vpMono48k.channelCount, 1)
        XCTAssertEqual(vpMono48k.sampleRate, 48_000)
        XCTAssertEqual(vpMono48k.commonFormat, .pcmFormatFloat32)
        XCTAssertFalse(vpMono48k.isInterleaved)

        let layout4 = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4))
        let vp4ch16k = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            interleaved: false,
            channelLayout: layout4
        )
        let vpMono16k = AudioRecorder.preferredCaptureFormat(
            voiceProcessingEnabled: true,
            inputBusFormat: raw2ch,
            outputBusFormat: vp4ch16k
        )
        XCTAssertEqual(vpMono16k.channelCount, 1)
        XCTAssertEqual(vpMono16k.sampleRate, 16_000)

        let rawSelected = AudioRecorder.preferredCaptureFormat(
            voiceProcessingEnabled: false,
            inputBusFormat: raw2ch,
            outputBusFormat: vp9ch
        )
        XCTAssertEqual(rawSelected, raw2ch)

        let exchange = AudioCaptureExchange()
        exchange.resetForNewSession(maxSamples: nil)
        XCTAssertTrue(exchange.prebuildConverter(inputFormat: vpMono48k, replaceIfIdle: true))

        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: vpMono48k, frameCapacity: 960))
        buffer.frameLength = 960
        let ch = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<960 {
            ch[i] = 0.25 * sinf(Float(i) * 2 * .pi * 440 / 48_000)
        }
        XCTAssertTrue(exchange.publish(buffer))
        let samples = exchange.stopCapture()
        let nonZeroCount = samples.filter { abs($0) > 0.0001 }.count
        XCTAssertGreaterThan(nonZeroCount, 0)
    }

    func testVoiceProcessingAttachesSinkBeforePrepareAndRebuildsWholeGraphOnMismatch() {
        XCTAssertTrue(AudioRecorder.shouldAttachSinkBeforePrepare(voiceProcessingEnabled: true))
        XCTAssertFalse(AudioRecorder.shouldAttachSinkBeforePrepare(voiceProcessingEnabled: false))

        XCTAssertTrue(AudioRecorder.shouldRebuildWholeGraphOnFormatMismatch(
            voiceProcessingEnabled: true,
            reason: .attachedSinkDivergedFromInputBus
        ))
        XCTAssertTrue(AudioRecorder.shouldRebuildWholeGraphOnFormatMismatch(
            voiceProcessingEnabled: true,
            reason: .outputBusDivergedFromInputBus
        ))
        XCTAssertTrue(AudioRecorder.shouldRebuildWholeGraphOnFormatMismatch(
            voiceProcessingEnabled: true,
            reason: .converterDivergedFromSink
        ))

        XCTAssertFalse(AudioRecorder.shouldRebuildWholeGraphOnFormatMismatch(
            voiceProcessingEnabled: false,
            reason: .attachedSinkDivergedFromInputBus
        ))
        XCTAssertTrue(AudioRecorder.shouldRebuildWholeGraphOnFormatMismatch(
            voiceProcessingEnabled: false,
            reason: .boundDeviceDiverged
        ))
    }

    func testObjCExceptionDuringSinkConnectIsCaughtNotFatal() {
        let engine = AVAudioEngine()
        let unattachedNode = AVAudioPlayerNode()

        XCTAssertThrowsError(try ObjCExceptionBridge.catching {
            engine.connect(unattachedNode, to: engine.mainMixerNode, format: nil)
        }) { error in
            XCTAssertTrue(error is ObjCExceptionError)
        }
    }

    func testBluetoothTransportNeverConsultsVoiceProcessing() {
        XCTAssertFalse(AudioRecorder.supportsVoiceProcessing(transportTag: "bluetooth"))
        XCTAssertTrue(AudioRecorder.supportsVoiceProcessing(transportTag: "builtin"))
        XCTAssertTrue(AudioRecorder.supportsVoiceProcessing(transportTag: "usb"))
    }

    func testInputOnlyPrepareFailureThrowsSoNextCandidateCanPrepare() throws {
        let prepared = OSAllocatedUnfairLock<[AudioDeviceID]>(initialState: [])
        let recorder = AudioRecorder(
            makeInput: { _, _ in
                StubLocalMicrophone(
                    onPrepare: { device in
                        prepared.withLock { $0.append(device) }
                        if device == 42 {
                            throw AudioRecorderError.invalidInputFormat
                        }
                    }
                )
            },
            microphoneAuthorization: { .authorized },
            transportTag: { _ in "usb" }
        )

        XCTAssertThrowsError(try recorder.prepareForTesting(preferredInputDeviceID: 42, preferredUID: "broken"))
        XCTAssertFalse(recorder.hasLegacyEngineForTesting)
        XCTAssertNil(recorder.preparedBoundDeviceIDForTesting)

        // Calling prepare again for the same failing device must still throw (isPrepared remained false).
        XCTAssertThrowsError(try recorder.prepareForTesting(preferredInputDeviceID: 42, preferredUID: "broken"))
        XCTAssertNil(recorder.preparedBoundDeviceIDForTesting)

        // Next healthy candidate must prepare cleanly.
        XCTAssertNoThrow(try recorder.prepareForTesting(preferredInputDeviceID: 99, preferredUID: "healthy"))
        XCTAssertEqual(recorder.preparedBoundDeviceIDForTesting, 99)
        XCTAssertFalse(recorder.hasLegacyEngineForTesting)
        XCTAssertEqual(prepared.withLock { $0 }, [42, 42, 99])
    }

    @MainActor
    func testVoiceProcessingStartFallbackStartsInputOnlyBackendWithoutAVAudioEngine() async throws {
        let failureModes: [(reason: VoiceIsolationFallbackReason, startVP: () throws -> AudioDeviceID?)] = [
            (.startFailed, { throw SyntheticStartError.startFailed }),
            (.deviceHijacked, { 99 }),
        ]

        for transport in ["builtin", "usb"] {
            for mode in failureModes {
                let preparedDevices = OSAllocatedUnfairLock<[AudioDeviceID]>(initialState: [])
                let startCount = OSAllocatedUnfairLock<Int>(initialState: 0)
                let stub = StubLocalMicrophone(
                    onPrepare: { device in preparedDevices.withLock { $0.append(device) } },
                    onStart: { startCount.withLock { $0 += 1 } }
                )
                let recorder = AudioRecorder(
                    makeInput: { _, _ in stub },
                    microphoneAuthorization: { .authorized },
                    transportTag: { _ in transport }
                )
                recorder.seedPreparedVoiceProcessingForTesting(deviceID: 42, deviceKey: "A", transport: transport)

                try recorder.startCollectingWithVoiceProcessingStartForTesting(startVoiceProcessing: mode.startVP)

                XCTAssertFalse(recorder.hasLegacyEngineForTesting, "\(transport)/\(mode.reason)")
                XCTAssertEqual(preparedDevices.withLock { $0 }, [42], "\(transport)/\(mode.reason)")
                XCTAssertEqual(startCount.withLock { $0 }, 1, "\(transport)/\(mode.reason)")
                XCTAssertTrue(stub.running, "\(transport)/\(mode.reason)")
                XCTAssertEqual(recorder.captureInputDeviceID, 42, "\(transport)/\(mode.reason)")
                XCTAssertTrue(recorder.captureEngineIsRunning, "\(transport)/\(mode.reason)")
                XCTAssertEqual(recorder.lastSessionTiming.voiceProcessingMode, .fallback, "\(transport)/\(mode.reason)")
                XCTAssertEqual(recorder.lastSessionTiming.voiceProcessingFallbackReason, mode.reason, "\(transport)/\(mode.reason)")

                _ = recorder.finishStop(expectedGeneration: recorder.captureGeneration)
                let idle = await recorder.waitForStartSlot(until: .now + .seconds(2))
                XCTAssertTrue(idle, "\(transport)/\(mode.reason)")
            }
        }
    }
}

private final class StubLocalMicrophone: LocalMicrophone, @unchecked Sendable {
    private let onPrepare: @Sendable (AudioDeviceID) throws -> Void
    private let onStart: @Sendable () -> Void
    private let state = OSAllocatedUnfairLock<(device: AudioDeviceID?, running: Bool)>(initialState: (nil, false))

    init(
        onPrepare: @escaping @Sendable (AudioDeviceID) throws -> Void = { _ in },
        onStart: @escaping @Sendable () -> Void = {}
    ) {
        self.onPrepare = onPrepare
        self.onStart = onStart
    }

    var currentDevice: AudioDeviceID? { state.withLock { $0.device } }
    var running: Bool { state.withLock { $0.running } }

    func prepare(device: AudioDeviceID) throws {
        try onPrepare(device)
        state.withLock { $0.device = device }
    }

    func matches(_ device: AudioDeviceID) -> Bool {
        state.withLock { $0.device == device && !$0.running }
    }

    func start(cancelled: () -> Bool) throws {
        guard !cancelled() else { throw CancellationError() }
        state.withLock { $0.running = true }
        onStart()
    }

    func suspend() -> Bool {
        state.withLock { $0.running = false }
        return true
    }

    func stop() {
        state.withLock { $0.running = false }
    }
}
