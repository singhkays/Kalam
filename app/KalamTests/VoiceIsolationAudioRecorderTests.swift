import AVFoundation
import CoreAudio
import XCTest
@testable import Kalam_test

final class VoiceIsolationAudioRecorderTests: XCTestCase {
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

    func testWarmPoolRuleStaysRawOnlyAndFallbackUsesRawSpare() throws {
        XCTAssertFalse(AudioRecorder.shouldConsultWarmPool(wantedVoiceProcessing: true))
        XCTAssertTrue(AudioRecorder.shouldConsultWarmPool(wantedVoiceProcessing: false))

        let pool = WarmEnginePool(
            debounceInterval: 0.25,
            permissionCheck: { true },
            currentDeviceProvider: { "A" },
            engineFactory: { _ in AVAudioEngine() },
            scheduler: { _, _ in NoopCancellable() }
        )
        pool.prewarm(for: "A")
        let recorder = AudioRecorder()
        recorder.syncVoiceIsolationEnabled(true)
        recorder.seedActiveVoiceIsolationDeviceForTesting("A")
        recorder.handleEngineConfigurationChange(at: 0)
        recorder.handleEngineConfigurationChange(at: 1_000)
        recorder.handleEngineConfigurationChange(at: 2_000)
        recorder.handleEngineConfigurationChange(at: 3_000)
        XCTAssertEqual(recorder.voiceIsolationPolicySnapshotForTesting.mode, .fallback)

        // When latched in fallback, raw warm spare IS consulted and adopted.
        try recorder.prepare(preferredInputDeviceID: 42, preferredUID: "A", warmPool: pool)
        XCTAssertNil(pool.spareForTesting)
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
}

private final class NoopCancellable: WarmEnginePoolCancellable {
    func cancel() {}
}
