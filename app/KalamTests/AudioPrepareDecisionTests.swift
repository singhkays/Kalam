import AVFoundation
import CoreAudio
import XCTest
@testable import Kalam_test

// microphone recovery after sleep or device change: the prepare() early-return was the stale-binding bug — after
// sleep/wake the engine stayed bound to a dead CoreAudio device until the
// user manually reordered microphones.
final class AudioPrepareDecisionTests: XCTestCase {
    func testSkipsWhenFullyPreparedAndNotInvalidated() {
        XCTAssertFalse(AudioPrepareDecision.shouldReconfigure(isPrepared: true, lastDeviceID: 5, preferredDeviceID: 5, invalidated: false))
    }

    func testReconfiguresWhenDeviceIDChanges() {
        XCTAssertTrue(AudioPrepareDecision.shouldReconfigure(isPrepared: true, lastDeviceID: 5, preferredDeviceID: 6, invalidated: false))
    }

    func testReconfiguresWhenNotPrepared() {
        XCTAssertTrue(AudioPrepareDecision.shouldReconfigure(isPrepared: false, lastDeviceID: 5, preferredDeviceID: 5, invalidated: false))
    }

    func testReconfiguresWhenInvalidated() {
        XCTAssertTrue(AudioPrepareDecision.shouldReconfigure(isPrepared: true, lastDeviceID: 5, preferredDeviceID: 5, invalidated: true))
    }

    func testInvalidateFlipsFlagOnRecorder() {
        let recorder = AudioRecorder()
        XCTAssertFalse(recorder.isPreparedStateInvalidatedForTesting)
        recorder.invalidatePreparedState()
        XCTAssertTrue(recorder.isPreparedStateInvalidatedForTesting)
    }

    @MainActor
    func testSinkAttachAndWarmPoolMatchHardwareInputFormatAcrossLiveDevices() throws {
        let devices = (try? AudioDeviceDebug.allInputDeviceInfos())?.filter { !$0.isVirtualLike && !$0.isHiddenLike } ?? []
        try XCTSkipIf(devices.isEmpty, "No live CoreAudio input devices available")
        try XCTSkipUnless(
            AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            "Microphone permission not authorized in test host"
        )

        // Test A: fresh warm graph + fresh recorder per device.
        for device in devices {
            let graph = try WarmEnginePool.defaultPreparedGraphFactory(for: device.uid)
            let hwFormat = graph.engine.inputNode.inputFormat(forBus: 0)
            XCTAssertEqual(graph.converterInputSampleRate, hwFormat.sampleRate, "Warm pool converter rate mismatch for \(device.name)")
            XCTAssertEqual(graph.converterInputChannelCount, hwFormat.channelCount, "Warm pool converter channel mismatch for \(device.name)")

            let recorder = AudioRecorder()
            try recorder.prepare(preferredInputDeviceID: device.id)
            XCTAssertTrue(recorder.attachSinkNodeForTesting(), "Expected sink attach to succeed for \(device.name)")
        }

        // Test B: switching across all available devices on a single AudioRecorder.
        if devices.count >= 2 {
            let switchingRecorder = AudioRecorder()
            for device in devices {
                try switchingRecorder.prepare(preferredInputDeviceID: device.id)
                XCTAssertTrue(switchingRecorder.attachSinkNodeForTesting(), "Expected sink attach to succeed after switching to \(device.name)")
            }
        }
    }
}
