import AVFoundation
import CoreAudio
import XCTest
@testable import Kalam_test

// microphone recovery after sleep or device change: the prepare() early-return was the stale-binding bug — after
// sleep/wake the engine stayed bound to a dead CoreAudio device until the
// user manually reordered microphones.
final class AudioPrepareDecisionTests: XCTestCase {
    func testRebindingFromBluetoothToStereoUSBUsesHardwareRateAndChannels() throws {
        let stale = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let hardware = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                                   channels: 2, interleaved: true))
        let sink = try XCTUnwrap(DeviceInput.clientFormat(rate: hardware.sampleRate, channels: hardware.channelCount))
        XCTAssertEqual(sink.sampleRate, 16_000)
        XCTAssertEqual(sink.channelCount, 2)
        XCTAssertFalse(sink.isInterleaved)
        XCTAssertNotEqual(sink.sampleRate, stale.sampleRate)
    }

    func testReusedGraphMustStillBeBoundToTheChosenInput() {
        XCTAssertFalse(AudioPrepareDecision.matchesBinding(prepared: 1, actual: 2))
        XCTAssertFalse(AudioPrepareDecision.matchesBinding(prepared: 1, actual: nil))
        XCTAssertTrue(AudioPrepareDecision.matchesBinding(prepared: 1, actual: 1))
        XCTAssertTrue(AudioPrepareDecision.matchesBinding(prepared: nil, actual: 2))
    }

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

    func testReconfiguresWhenVoiceProcessingModeChanges() {
        XCTAssertTrue(AudioPrepareDecision.shouldReconfigure(
            isPrepared: true, lastDeviceID: 5, preferredDeviceID: 5, invalidated: false,
            lastVoiceProcessing: false, wantedVoiceProcessing: true
        ))
        XCTAssertTrue(AudioPrepareDecision.shouldReconfigure(
            isPrepared: true, lastDeviceID: 5, preferredDeviceID: 5, invalidated: false,
            lastVoiceProcessing: true, wantedVoiceProcessing: false
        ))
        XCTAssertFalse(AudioPrepareDecision.shouldReconfigure(
            isPrepared: true, lastDeviceID: 5, preferredDeviceID: 5, invalidated: false,
            lastVoiceProcessing: true, wantedVoiceProcessing: true
        ))
        XCTAssertFalse(AudioPrepareDecision.shouldReconfigure(
            isPrepared: true, lastDeviceID: 5, preferredDeviceID: 5, invalidated: false,
            lastVoiceProcessing: false, wantedVoiceProcessing: false
        ))
    }

    func testInvalidateFlipsFlagOnRecorder() {
        let recorder = AudioRecorder()
        XCTAssertFalse(recorder.isPreparedStateInvalidatedForTesting)
        recorder.invalidatePreparedState()
        XCTAssertTrue(recorder.isPreparedStateInvalidatedForTesting)
    }

    func testReconfiguresWhenBoundDeviceOrFormatDriftsWithUnchangedPreferredID() {
        let fmt48Stereo = AudioFormatSignature(sampleRate: 48_000, channelCount: 2)
        let fmt16Stereo = AudioFormatSignature(sampleRate: 16_000, channelCount: 2)

        // Default-input mode (preferredDeviceID == nil): system default switched
        // from Built-in (82) to C920 (97) before AudioDeviceMonitor debounce fired.
        XCTAssertTrue(AudioPrepareDecision.shouldReconfigure(
            isPrepared: true,
            lastDeviceID: nil,
            preferredDeviceID: nil,
            invalidated: false,
            lastBoundDeviceID: 82,
            currentExpectedBoundDeviceID: 97
        ))

        // Same device ID, but attached sink format (48 kHz) diverged from current input bus (16 kHz).
        XCTAssertTrue(AudioPrepareDecision.shouldReconfigure(
            isPrepared: true,
            lastDeviceID: 97,
            preferredDeviceID: 97,
            invalidated: false,
            lastBoundDeviceID: 97,
            currentExpectedBoundDeviceID: 97,
            liveBoundDeviceID: 97,
            attachedFormat: fmt48Stereo,
            currentInputFormat: fmt16Stereo,
            currentOutputFormat: fmt48Stereo,
            hardwareNominalSampleRate: 16_000
        ))

        // Same device ID and input bus (16 kHz), but output bus stayed stuck at 48 kHz.
        XCTAssertTrue(AudioPrepareDecision.shouldReconfigure(
            isPrepared: true,
            lastDeviceID: 97,
            preferredDeviceID: 97,
            invalidated: false,
            lastBoundDeviceID: 97,
            currentExpectedBoundDeviceID: 97,
            liveBoundDeviceID: 97,
            attachedFormat: fmt16Stereo,
            currentInputFormat: fmt16Stereo,
            currentOutputFormat: fmt48Stereo,
            hardwareNominalSampleRate: 16_000
        ))

        // Same device ID, but CoreAudio hardware nominal rate shifted to 16 kHz while graph reports 48 kHz.
        XCTAssertTrue(AudioPrepareDecision.shouldReconfigure(
            isPrepared: true,
            lastDeviceID: 97,
            preferredDeviceID: 97,
            invalidated: false,
            lastBoundDeviceID: 97,
            currentExpectedBoundDeviceID: 97,
            liveBoundDeviceID: 97,
            attachedFormat: fmt48Stereo,
            currentInputFormat: fmt48Stereo,
            currentOutputFormat: fmt48Stereo,
            hardwareNominalSampleRate: 16_000
        ))

        // Consistent steady-state graph preserves Track 2A reuse (no unnecessary reconfigure).
        XCTAssertFalse(AudioPrepareDecision.shouldReconfigure(
            isPrepared: true,
            lastDeviceID: 97,
            preferredDeviceID: 97,
            invalidated: false,
            lastBoundDeviceID: 97,
            currentExpectedBoundDeviceID: 97,
            liveBoundDeviceID: 97,
            attachedFormat: fmt16Stereo,
            currentInputFormat: fmt16Stereo,
            currentOutputFormat: fmt16Stereo,
            hardwareNominalSampleRate: 16_000
        ))
    }

    func testValidateLiveCaptureDetectsAllFormatMismatchModes() {
        let fmt48Stereo = AudioFormatSignature(sampleRate: 48_000, channelCount: 2)
        let fmt16Stereo = AudioFormatSignature(sampleRate: 16_000, channelCount: 2)
        let fmt16Mono = AudioFormatSignature(sampleRate: 16_000, channelCount: 1)
        let invalidFmt = AudioFormatSignature(sampleRate: 0, channelCount: 0)

        XCTAssertEqual(
            AudioCaptureFormatValidation.validateLiveCapture(
                attachedFormat: fmt48Stereo,
                liveInputBusFormat: invalidFmt,
                liveOutputBusFormat: fmt48Stereo,
                hardwareNominalSampleRate: 16_000,
                converterFormat: (48_000, 2),
                expectedDeviceID: 97,
                liveBoundDeviceID: 97
            ),
            .invalidLiveInputFormat
        )
        XCTAssertEqual(
            AudioCaptureFormatValidation.validateLiveCapture(
                attachedFormat: fmt48Stereo,
                liveInputBusFormat: fmt16Stereo,
                liveOutputBusFormat: fmt48Stereo,
                hardwareNominalSampleRate: 16_000,
                converterFormat: (48_000, 2),
                expectedDeviceID: 97,
                liveBoundDeviceID: 97
            ),
            .attachedSinkDivergedFromInputBus
        )
        XCTAssertEqual(
            AudioCaptureFormatValidation.validateLiveCapture(
                attachedFormat: fmt16Stereo,
                liveInputBusFormat: fmt16Stereo,
                liveOutputBusFormat: fmt48Stereo,
                hardwareNominalSampleRate: 16_000,
                converterFormat: (16_000, 2),
                expectedDeviceID: 97,
                liveBoundDeviceID: 97
            ),
            .outputBusDivergedFromInputBus
        )
        XCTAssertEqual(
            AudioCaptureFormatValidation.validateLiveCapture(
                attachedFormat: fmt48Stereo,
                liveInputBusFormat: fmt48Stereo,
                liveOutputBusFormat: fmt48Stereo,
                hardwareNominalSampleRate: 16_000,
                converterFormat: (48_000, 2),
                expectedDeviceID: 97,
                liveBoundDeviceID: 97
            ),
            .hardwareSampleRateDiverged
        )
        XCTAssertEqual(
            AudioCaptureFormatValidation.validateLiveCapture(
                attachedFormat: fmt16Stereo,
                liveInputBusFormat: fmt16Stereo,
                liveOutputBusFormat: fmt16Stereo,
                hardwareNominalSampleRate: 16_000,
                converterFormat: (48_000, 2),
                expectedDeviceID: 97,
                liveBoundDeviceID: 97
            ),
            .converterDivergedFromSink
        )
        XCTAssertEqual(
            AudioCaptureFormatValidation.validateLiveCapture(
                attachedFormat: fmt16Stereo,
                liveInputBusFormat: fmt16Stereo,
                liveOutputBusFormat: fmt16Stereo,
                hardwareNominalSampleRate: 16_000,
                converterFormat: (16_000, 2),
                expectedDeviceID: 97,
                liveBoundDeviceID: 82
            ),
            .boundDeviceDiverged
        )
        XCTAssertNil(
            AudioCaptureFormatValidation.validateLiveCapture(
                attachedFormat: fmt16Stereo,
                liveInputBusFormat: fmt16Stereo,
                liveOutputBusFormat: fmt16Stereo,
                hardwareNominalSampleRate: 16_000,
                converterFormat: (16_000, 2),
                expectedDeviceID: 97,
                liveBoundDeviceID: 97
            )
        )
        XCTAssertNil(
            AudioCaptureFormatValidation.validateLiveCapture(
                attachedFormat: fmt16Mono,
                liveInputBusFormat: fmt16Mono,
                liveOutputBusFormat: fmt16Mono,
                hardwareNominalSampleRate: 16_000,
                converterFormat: nil,
                expectedDeviceID: 97,
                liveBoundDeviceID: 97
            )
        )
    }

    func testPostStart48kTo16kMismatchTriggersSingleRebuildAndSucceeds() throws {
        let recorder = AudioRecorder()
        let fmt48Stereo = AudioFormatSignature(sampleRate: 48_000, channelCount: 2)
        let fmt16Stereo = AudioFormatSignature(sampleRate: 16_000, channelCount: 2)

        var current = AudioRecorder.LiveFormatProbeSnapshot(
            attachedFormat: fmt48Stereo,
            liveInputBusFormat: fmt16Stereo,
            liveOutputBusFormat: fmt48Stereo,
            hardwareNominalSampleRate: 16_000,
            converterFormat: (48_000, 2),
            expectedDeviceID: 97,
            liveBoundDeviceID: 97
        )
        var rebuildReasons: [AudioCaptureFormatValidation.MismatchReason] = []
        var abortCount = 0

        try recorder.validateLiveCaptureOrRebuild(using: .init(
            probe: { current },
            rebuildAndRestart: { reason in
                rebuildReasons.append(reason)
                current = AudioRecorder.LiveFormatProbeSnapshot(
                    attachedFormat: fmt16Stereo,
                    liveInputBusFormat: fmt16Stereo,
                    liveOutputBusFormat: fmt16Stereo,
                    hardwareNominalSampleRate: 16_000,
                    converterFormat: (16_000, 2),
                    expectedDeviceID: 97,
                    liveBoundDeviceID: 97
                )
            },
            abortOnPersistentMismatch: { abortCount += 1 }
        ))

        XCTAssertEqual(rebuildReasons, [.attachedSinkDivergedFromInputBus])
        XCTAssertEqual(abortCount, 0)
    }

    func testPersistentPostStartFormatMismatchAbortsAndThrowsInsteadOfCapturingCorruptAudio() {
        let recorder = AudioRecorder()
        let fmt48Stereo = AudioFormatSignature(sampleRate: 48_000, channelCount: 2)

        let mismatched = AudioRecorder.LiveFormatProbeSnapshot(
            attachedFormat: fmt48Stereo,
            liveInputBusFormat: fmt48Stereo,
            liveOutputBusFormat: fmt48Stereo,
            hardwareNominalSampleRate: 16_000,
            converterFormat: (48_000, 2),
            expectedDeviceID: 97,
            liveBoundDeviceID: 97
        )
        var rebuildCount = 0
        var abortCount = 0

        XCTAssertThrowsError(try recorder.validateLiveCaptureOrRebuild(using: .init(
            probe: { mismatched },
            rebuildAndRestart: { _ in rebuildCount += 1 },
            abortOnPersistentMismatch: { abortCount += 1 }
        ))) { error in
            guard case AudioRecorderError.invalidInputFormat = error else {
                return XCTFail("Expected AudioRecorderError.invalidInputFormat, got \(error)")
            }
        }
        XCTAssertEqual(rebuildCount, 1)
        XCTAssertEqual(abortCount, 1)
    }

    @MainActor
    func testSinkAttachAndInputOnlyRouteAcrossLiveDevices() throws {
        let devices = (try? AudioDeviceDebug.allInputDeviceInfos())?.filter { !$0.isVirtualLike && !$0.isHiddenLike } ?? []
        try XCTSkipIf(devices.isEmpty, "No live CoreAudio input devices available")
        try XCTSkipUnless(
            AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            "Microphone permission not authorized in test host"
        )

        // Test A: fresh recorder per device.
        for device in devices {
            let route = MicrophoneRoute.select(
                device: device.id,
                transport: AudioTransportTag.label(forDeviceID: device.id),
                voiceProcessing: false
            )
            let recorder = AudioRecorder()
            try recorder.prepareForTesting(preferredInputDeviceID: device.id)
            if case .inputOnly(let expectedID) = route {
                XCTAssertFalse(recorder.hasLegacyEngineForTesting, "Input-only route must not construct AVAudioEngine for \(device.name)")
                XCTAssertEqual(recorder.preparedBoundDeviceIDForTesting, expectedID, "Recorder bound device mismatch for \(device.name)")
            } else {
                XCTAssertTrue(recorder.attachSinkNodeForTesting(), "Expected sink attach to succeed for \(device.name)")
                XCTAssertEqual(recorder.preparedBoundDeviceIDForTesting, device.id, "Recorder bound device mismatch for \(device.name)")
                let nominalRate = AudioDeviceDebug.nominalSampleRate(for: device.id)
                if let nominalRate {
                    XCTAssertEqual(
                        recorder.attachedSinkFormatForTesting?.sampleRate ?? 0,
                        nominalRate,
                        accuracy: 1.0,
                        "Recorder sink rate mismatch for \(device.name)"
                    )
                }
            }
        }

        // Test B: switching across all available devices on a single AudioRecorder.
        if devices.count >= 2 {
            let switchingRecorder = AudioRecorder()
            for device in devices {
                let route = MicrophoneRoute.select(
                    device: device.id,
                    transport: AudioTransportTag.label(forDeviceID: device.id),
                    voiceProcessing: false
                )
                try switchingRecorder.prepareForTesting(preferredInputDeviceID: device.id)
                if case .inputOnly(let expectedID) = route {
                    XCTAssertFalse(switchingRecorder.hasLegacyEngineForTesting, "Input-only switch must not leave AVAudioEngine allocated for \(device.name)")
                    XCTAssertEqual(switchingRecorder.preparedBoundDeviceIDForTesting, expectedID, "Switched bound device mismatch for \(device.name)")
                } else {
                    XCTAssertTrue(switchingRecorder.attachSinkNodeForTesting(), "Expected sink attach to succeed after switching to \(device.name)")
                    let nominalRate = AudioDeviceDebug.nominalSampleRate(for: device.id)
                    if let nominalRate {
                        XCTAssertEqual(
                            switchingRecorder.attachedSinkFormatForTesting?.sampleRate ?? 0,
                            nominalRate,
                            accuracy: 1.0,
                            "Switched sink rate must match hardware nominal rate for \(device.name)"
                        )
                    }
                }
            }
        }
    }

    func testTargetRingBufferFramesScalesByRateAndSkipsBluetooth() {
        XCTAssertEqual(AudioRecorder.targetRingBufferFrames(sampleRate: 16_000, transportTag: "usb"), 128)
        XCTAssertEqual(AudioRecorder.targetRingBufferFrames(sampleRate: 24_000, transportTag: "usb"), 128)
        XCTAssertEqual(AudioRecorder.targetRingBufferFrames(sampleRate: 32_000, transportTag: "usb"), 256)
        XCTAssertEqual(AudioRecorder.targetRingBufferFrames(sampleRate: 44_100, transportTag: "builtin"), 256)
        XCTAssertEqual(AudioRecorder.targetRingBufferFrames(sampleRate: 48_000, transportTag: "builtin"), 256)
        XCTAssertNil(AudioRecorder.targetRingBufferFrames(sampleRate: 16_000, transportTag: "bluetooth"))
        XCTAssertNil(AudioRecorder.targetRingBufferFrames(sampleRate: 48_000, transportTag: "bluetooth"))
        XCTAssertNil(AudioRecorder.targetRingBufferFrames(sampleRate: 0, transportTag: "usb"))
        XCTAssertNil(AudioRecorder.targetRingBufferFrames(sampleRate: -16_000, transportTag: "usb"))
    }
}
