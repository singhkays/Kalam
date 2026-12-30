import CoreAudio
import XCTest
@testable import Kalam_test

// microphone recovery after sleep or device change: device-change bursts (dock reconnect churn) must coalesce into one
// refresh; wake must fire immediately, NOT debounced. @MainActor: the
// monitor is MainActor-isolated (dictionary data-loss edge cases pattern).
@MainActor
final class AudioDeviceMonitorTests: XCTestCase {
    func testLiveDeviceChurnSoak() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KALAM_DEVICE_CHURN_SOAK"] == "1",
                          "Opt in and disconnect/reconnect an input twice over 60 seconds.")
        let monitor = AudioDeviceMonitor()
        var events = 0
        var topologies = Set<Set<String>>()
        func sample() {
            topologies.insert(Set(MicrophoneDeviceService.availableInputDevices().map(\.uid)))
        }
        sample()
        monitor.start(onDeviceChange: { events += 1; sample() }, onWake: {})
        defer { monitor.stop() }
        for _ in 0..<120 { try await Task.sleep(for: .milliseconds(500)) }
        XCTAssertGreaterThanOrEqual(events, 4)
        XCTAssertGreaterThanOrEqual(topologies.count, 2)
    }

    func testListenerFromStoppedGenerationCannotRefreshReplacement() async {
        var listener: AudioObjectPropertyListenerBlock?
        let monitor = AudioDeviceMonitor(debounceInterval: 0, properties: .init(
            add: { _, address, block in
                if address.mSelector == kAudioHardwarePropertyDefaultInputDevice { listener = block }
                return noErr
            }, remove: { _, _, _ in }, defaultInput: { 67 }, deviceTopology: { nil }
        ))
        monitor.start(onDeviceChange: {}, onWake: {})
        let old = listener
        var address = AudioObjectPropertyAddress()
        old?(1, &address)
        let fired = expectation(description: "Only the current listener may refresh")
        fired.isInverted = true
        monitor.start(onDeviceChange: { fired.fulfill() }, onWake: {})
        await fulfillment(of: [fired], timeout: 0.1)
    }

    func testReleaseWithoutExplicitStopUnregistersListeners() {
        var removed = 0
        let properties = AudioDeviceMonitor.PropertyIO(
            add: { _, _, _ in noErr }, remove: { _, _, _ in removed += 1 },
            defaultInput: { 67 }, deviceTopology: { nil })
        var monitor: AudioDeviceMonitor? = AudioDeviceMonitor(properties: properties)
        monitor?.start(onDeviceChange: {}, onWake: {})
        monitor = nil
        XCTAssertEqual(removed, 3)
    }

    func testRegistersReadableSelectorsAndRemovesEveryRegistration() {
        var added: [(AudioObjectID, AudioObjectPropertyAddress)] = []
        var removed: [(AudioObjectID, AudioObjectPropertyAddress)] = []
        let device: AudioDeviceID = 67
        let properties = AudioDeviceMonitor.PropertyIO(
            add: { object, address, _ in added.append((object, address)); return noErr },
            remove: { object, address, _ in removed.append((object, address)) },
            defaultInput: { device }
        )
        let monitor = AudioDeviceMonitor(properties: properties)
        monitor.start(onDeviceChange: {}, onWake: {})
        monitor.stop()

        let system = AudioObjectID(kAudioObjectSystemObject)
        XCTAssertEqual(added.map(\.0), [system, system, device])
        XCTAssertEqual(added.map { $0.1.mSelector }, [
            kAudioHardwarePropertyDefaultInputDevice,
            kAudioHardwarePropertyDevices,
            kAudioDevicePropertyDeviceIsAlive
        ])
        XCTAssertTrue(added.allSatisfy { $0.1.mScope == kAudioObjectPropertyScopeGlobal })
        XCTAssertEqual(removed.map(\.0), added.map(\.0))
        XCTAssertEqual(removed.map { $0.1.mSelector }, added.map { $0.1.mSelector })
    }

    func testAliveListenerStaysOnTheRecordingDeviceAcrossDefaultSwitch() async {
        var defaultInput: AudioDeviceID = 10
        var alive: [AudioDeviceID: Bool] = [99: true]
        var monitored: [AudioDeviceID] = []
        let properties = AudioDeviceMonitor.PropertyIO(
            add: { object, address, _ in
                if address.mSelector == kAudioDevicePropertyDeviceIsAlive { monitored.append(object) }
                return noErr
            },
            remove: { _, _, _ in },
            defaultInput: { defaultInput },
            isAlive: { alive[$0] }
        )
        let monitor = AudioDeviceMonitor(debounceInterval: 0, properties: properties)
        let changed = expectation(description: "default input changed")
        monitor.start(onDeviceChange: { changed.fulfill() }, onWake: {})
        defer { monitor.stop() }
        monitor.trackRecordingDevice(99)
        defaultInput = 20
        monitor.fireDevicesChangedForTesting()
        await fulfillment(of: [changed], timeout: 1)
        XCTAssertEqual(monitored, [10, 99])
        XCTAssertEqual(monitor.recordingDeviceIsAlive, true)
        alive[99] = false
        XCTAssertEqual(monitor.recordingDeviceIsAlive, false)
        monitor.trackRecordingDevice(nil)
        XCTAssertEqual(monitored, [10, 99, 20])
    }

    func testTopologyChangesDoNotRebuildAnOwnedGraph() {
        XCTAssertEqual(AudioInputTopologyAction.afterChange(starting: true, recording: false, draining: false,
                                                            streamIsLive: false), .abandonPendingStart)
        XCTAssertEqual(AudioInputTopologyAction.afterChange(starting: false, recording: true, draining: false,
                                                            streamIsLive: true), .deferRebuild)
        XCTAssertEqual(AudioInputTopologyAction.afterChange(starting: false, recording: true, draining: false,
                                                            streamIsLive: false), .finishCapture)
        XCTAssertEqual(AudioInputTopologyAction.afterChange(starting: false, recording: false, draining: true,
                                                            streamIsLive: true), .deferRebuild)
        XCTAssertEqual(AudioInputTopologyAction.afterChange(starting: false, recording: false, draining: true,
                                                            streamIsLive: false), .finishDrain)
        XCTAssertEqual(AudioInputTopologyAction.afterChange(starting: false, recording: false, draining: false,
                                                            streamIsLive: false), .rebuildGraph)
    }

    func testDebounceCoalescesBurstOfDeviceEvents() async throws {
        let monitor = makeMonitor(debounceInterval: 0.05)
        let fired = expectation(description: "device change fired")
        fired.assertForOverFulfill = false
        var count = 0
        monitor.start(onDeviceChange: { count += 1; fired.fulfill() }, onWake: {})
        monitor.fireDevicesChangedForTesting()
        monitor.fireDevicesChangedForTesting()
        monitor.fireDevicesChangedForTesting()
        await fulfillment(of: [fired], timeout: 1.0)
        XCTAssertEqual(count, 1)
        monitor.stop()
    }

    func testWakeFiresImmediately() async throws {
        let monitor = makeMonitor(debounceInterval: 10) // long debounce: wake must NOT wait
        let fired = expectation(description: "wake fired")
        monitor.start(onDeviceChange: {}, onWake: { fired.fulfill() })
        monitor.fireWakeForTesting()
        await fulfillment(of: [fired], timeout: 1.0)
        monitor.stop()
    }

    func testStopCancelsPendingDebounce() {
        let monitor = makeMonitor(debounceInterval: 0.05)
        let fired = expectation(description: "must not fire")
        fired.isInverted = true
        monitor.start(onDeviceChange: { fired.fulfill() }, onWake: {})
        monitor.fireDevicesChangedForTesting()
        monitor.stop()
        wait(for: [fired], timeout: 0.2)
    }

    func testListenerQueueAvoidsMainThreadDeadlockDuringHALTeardown() async throws {
        XCTAssertTrue(
            AudioDeviceMonitor.listenerQueue !== DispatchQueue.main,
            "CoreAudio listenerQueue must not be DispatchQueue.main"
        )

        final class ListenerBox: @unchecked Sendable {
            var block: AudioObjectPropertyListenerBlock?
        }

        let box = ListenerBox()
        let properties = AudioDeviceMonitor.PropertyIO(
            add: { _, address, block in
                if address.mSelector == kAudioDevicePropertyDeviceIsAlive {
                    box.block = block
                }
                return noErr
            },
            remove: { _, _, _ in },
            defaultInput: { 42 }
        )
        let monitor = AudioDeviceMonitor(debounceInterval: 0, properties: properties)
        let deviceChanged = expectation(description: "device change delivered on MainActor")
        monitor.start(onDeviceChange: { deviceChanged.fulfill() }, onWake: {})
        defer { monitor.stop() }

        let listener = try XCTUnwrap(box.block)
        let enteredPropertiesChanged = DispatchSemaphore(value: 0)
        let finishedPropertiesChanged = DispatchSemaphore(value: 0)

        // Simulate HALDevice::Teardown() -> HALObject::PropertiesChanged() holding
        // the HALObject guard and synchronously dispatching the block listener onto listenerQueue.
        DispatchQueue.global(qos: .userInitiated).async {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            enteredPropertiesChanged.signal()
            AudioDeviceMonitor.listenerQueue.sync {
                listener(1, &address)
            }
            finishedPropertiesChanged.signal()
        }

        // Simulate AVCaptureHALDevice._removePropertyListeners() blocking MainActor
        // inside AudioObjectRemovePropertyListener waiting for HALObject::PropertiesChanged().
        XCTAssertEqual(enteredPropertiesChanged.wait(timeout: .now() + 1.0), .success)
        XCTAssertEqual(
            finishedPropertiesChanged.wait(timeout: .now() + 0.5),
            .success,
            "HAL listener sync deadlocked against MainActor"
        )

        await fulfillment(of: [deviceChanged], timeout: 1.0)
    }

    func testDevicesChangedWithUnchangedPhysicalTopologyDoesNotFire() async throws {
        var devicesBlock: AudioObjectPropertyListenerBlock?
        let topology: Set<AudioDeviceDebug.PhysicalDeviceSignature> = [
            .init(id: 80, uid: "BuiltInMicrophoneDevice", inputChannels: 1)
        ]
        let properties = AudioDeviceMonitor.PropertyIO(
            add: { _, address, block in
                if address.mSelector == kAudioHardwarePropertyDevices {
                    devicesBlock = block
                }
                return noErr
            },
            remove: { _, _, _ in },
            defaultInput: { 80 },
            deviceTopology: { topology }
        )
        let monitor = AudioDeviceMonitor(debounceInterval: 0.02, properties: properties)
        let unexpected = expectation(description: "unchanged physical topology must not trigger refresh")
        unexpected.isInverted = true
        monitor.start(onDeviceChange: { unexpected.fulfill() }, onWake: {})
        defer { monitor.stop() }

        let listener = try XCTUnwrap(devicesBlock)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        listener(1, &addr)
        await fulfillment(of: [unexpected], timeout: 0.15)
    }

    func testDevicesChangedWithUpdatedPhysicalTopologyFires() async throws {
        var devicesBlock: AudioObjectPropertyListenerBlock?
        var topology: Set<AudioDeviceDebug.PhysicalDeviceSignature> = [
            .init(id: 80, uid: "BuiltInMicrophoneDevice", inputChannels: 1)
        ]
        let properties = AudioDeviceMonitor.PropertyIO(
            add: { _, address, block in
                if address.mSelector == kAudioHardwarePropertyDevices {
                    devicesBlock = block
                }
                return noErr
            },
            remove: { _, _, _ in },
            defaultInput: { 80 },
            deviceTopology: { topology }
        )
        let monitor = AudioDeviceMonitor(debounceInterval: 0.02, properties: properties)
        let fired = expectation(description: "updated physical topology must trigger refresh")
        monitor.start(onDeviceChange: { fired.fulfill() }, onWake: {})
        defer { monitor.stop() }

        topology.insert(.init(id: 97, uid: "USB-C920", inputChannels: 2))
        let listener = try XCTUnwrap(devicesBlock)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        listener(1, &addr)
        await fulfillment(of: [fired], timeout: 1.0)
    }

    func testDefaultInputChangeFiresEvenWhenPhysicalTopologyIsUnchanged() async throws {
        var defaultInputBlock: AudioObjectPropertyListenerBlock?
        let topology: Set<AudioDeviceDebug.PhysicalDeviceSignature> = [
            .init(id: 80, uid: "BuiltInMicrophoneDevice", inputChannels: 1)
        ]
        let properties = AudioDeviceMonitor.PropertyIO(
            add: { _, address, block in
                if address.mSelector == kAudioHardwarePropertyDefaultInputDevice {
                    defaultInputBlock = block
                }
                return noErr
            },
            remove: { _, _, _ in },
            defaultInput: { 80 },
            deviceTopology: { topology }
        )
        let monitor = AudioDeviceMonitor(debounceInterval: 0.02, properties: properties)
        let fired = expectation(description: "default input change must always trigger refresh")
        monitor.start(onDeviceChange: { fired.fulfill() }, onWake: {})
        defer { monitor.stop() }

        let listener = try XCTUnwrap(defaultInputBlock)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        listener(1, &addr)
        await fulfillment(of: [fired], timeout: 1.0)
    }

    func testIsLikelyNonMicrophoneDeviceRejectsOutputOnlyAndAcceptsRealMics() {
        // Output-only display/wireless transports
        XCTAssertTrue(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "1E6D9A5B-0000-0000-0121-0104B53C2278",
            name: "27GN950",
            transportType: kAudioDeviceTransportTypeDisplayPort
        ))
        XCTAssertTrue(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "HDMI-DISPLAY-1",
            name: "Studio Monitor",
            transportType: kAudioDeviceTransportTypeHDMI
        ))
        XCTAssertTrue(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "AIRPLAY-1",
            name: "Living Room",
            transportType: kAudioDeviceTransportTypeAirPlay
        ))

        // Output-only endpoints by UID
        XCTAssertTrue(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "3C-4D-BE-8E-5D-7A:output",
            name: "Headphones",
            transportType: kAudioDeviceTransportTypeBluetooth
        ))
        XCTAssertTrue(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "BuiltInSpeakerDevice",
            name: "MacBook Pro Speakers",
            transportType: kAudioDeviceTransportTypeBuiltIn
        ))

        // Input streams that are all output terminal types (AEC loopback tap streams)
        XCTAssertTrue(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "usb-dac-1",
            name: "USB Audio DAC",
            transportType: kAudioDeviceTransportTypeUSB,
            inputStreamTerminalTypes: [kAudioStreamTerminalTypeSpeaker]
        ))
        XCTAssertTrue(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "usb-hp-1",
            name: "USB Headphones",
            transportType: kAudioDeviceTransportTypeUSB,
            inputStreamTerminalTypes: [kAudioStreamTerminalTypeHeadphones]
        ))
        XCTAssertTrue(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "usb-lfe-1",
            name: "USB Sub",
            transportType: kAudioDeviceTransportTypeUSB,
            inputStreamTerminalTypes: [kAudioStreamTerminalTypeLFESpeaker]
        ))
        XCTAssertTrue(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "usb-rspk-1",
            name: "USB Receiver",
            transportType: kAudioDeviceTransportTypeUSB,
            inputStreamTerminalTypes: [kAudioStreamTerminalTypeReceiverSpeaker]
        ))
        XCTAssertTrue(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "usb-hdmi-1",
            name: "Capture Box",
            transportType: kAudioDeviceTransportTypeUSB,
            inputStreamTerminalTypes: [kAudioStreamTerminalTypeHDMI]
        ))
        XCTAssertTrue(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "usb-dp-1",
            name: "Display Audio",
            transportType: kAudioDeviceTransportTypeUSB,
            inputStreamTerminalTypes: [kAudioStreamTerminalTypeDisplayPort]
        ))
        // USB Audio output terminal range 0x0300...0x03FF
        XCTAssertTrue(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "usb-out-term",
            name: "USB Output",
            transportType: kAudioDeviceTransportTypeUSB,
            inputStreamTerminalTypes: [0x0301]
        ))

        // Real microphones must be accepted
        XCTAssertFalse(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "BuiltInMicrophoneDevice",
            name: "MacBook Pro Microphone",
            transportType: kAudioDeviceTransportTypeBuiltIn,
            inputStreamTerminalTypes: [0x0201]
        ))
        XCTAssertFalse(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "AppleUSBAudioEngine:Unknown Manufacturer:HD Pro Webcam C920:35C379AF:3",
            name: "HD Pro Webcam C920",
            transportType: kAudioDeviceTransportTypeUSB,
            inputStreamTerminalTypes: [kAudioStreamTerminalTypeMicrophone]
        ))
        XCTAssertFalse(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "AppleUSBAudioEngine:Burr-Brown from TI:USB audio CODEC:20200000:2",
            name: "USB audio CODEC",
            transportType: kAudioDeviceTransportTypeUSB,
            inputStreamTerminalTypes: [kAudioStreamTerminalTypeMicrophone]
        ))
        XCTAssertFalse(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "3C-4D-BE-8E-5D-7A:input",
            name: "Headset",
            transportType: kAudioDeviceTransportTypeBluetooth,
            inputStreamTerminalTypes: [kAudioStreamTerminalTypeHeadsetMicrophone]
        ))
        XCTAssertFalse(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "line-in-1",
            name: "Line In",
            transportType: kAudioDeviceTransportTypeUSB,
            inputStreamTerminalTypes: [kAudioStreamTerminalTypeLine]
        ))
        XCTAssertFalse(AudioDeviceDebug.isLikelyNonMicrophoneDevice(
            uid: "generic-mic-1",
            name: "Generic Mic",
            transportType: kAudioDeviceTransportTypeUSB,
            inputStreamTerminalTypes: [0]
        ))
    }

    func testEffectiveMicrophoneInputChannelsFiltersTapStreamsAndKeepsRealMics() {
        var captureLookups = 0
        let captureSet: () -> Set<String> = {
            captureLookups += 1
            return ["duplex-interface:1", "BuiltInMicrophoneDevice"]
        }

        // DisplayPort monitor with AUVP tap stream
        XCTAssertEqual(
            AudioDeviceDebug.effectiveMicrophoneInputChannels(
                rawInputChannels: 2,
                outputChannels: 2,
                uid: "1E6D9A5B-0000-0000-0121-0104B53C2278",
                name: "27GN950",
                transportType: kAudioDeviceTransportTypeDisplayPort,
                inputStreamTerminalTypes: [kAudioStreamTerminalTypeDisplayPort],
                captureDeviceUIDs: captureSet
            ),
            0
        )
        // Bluetooth :output with AUVP tap stream
        XCTAssertEqual(
            AudioDeviceDebug.effectiveMicrophoneInputChannels(
                rawInputChannels: 2,
                outputChannels: 2,
                uid: "3C-4D-BE-8E-5D-7A:output",
                name: "AirPods",
                transportType: kAudioDeviceTransportTypeBluetooth,
                inputStreamTerminalTypes: [],
                captureDeviceUIDs: captureSet
            ),
            0
        )
        // Built-in speakers with AUVP tap stream
        XCTAssertEqual(
            AudioDeviceDebug.effectiveMicrophoneInputChannels(
                rawInputChannels: 2,
                outputChannels: 2,
                uid: "BuiltInSpeakerDevice",
                name: "MacBook Pro Speakers",
                transportType: kAudioDeviceTransportTypeBuiltIn,
                inputStreamTerminalTypes: [],
                captureDeviceUIDs: captureSet
            ),
            0
        )
        XCTAssertEqual(captureLookups, 0, "Pure CoreAudio filters should reject output devices before AVCaptureDevice lookup")

        // USB DAC output with AUVP tap stream (not in captureDeviceUIDs)
        XCTAssertEqual(
            AudioDeviceDebug.effectiveMicrophoneInputChannels(
                rawInputChannels: 2,
                outputChannels: 2,
                uid: "AppleUSBAudioEngine:Burr-Brown from TI:USB audio CODEC:20200000:1",
                name: "USB audio CODEC",
                transportType: kAudioDeviceTransportTypeUSB,
                inputStreamTerminalTypes: [],
                captureDeviceUIDs: captureSet
            ),
            0
        )
        XCTAssertEqual(captureLookups, 1)

        // Pure microphone (outputChannels == 0) is accepted even when absent from captureDeviceUIDs
        XCTAssertEqual(
            AudioDeviceDebug.effectiveMicrophoneInputChannels(
                rawInputChannels: 2,
                outputChannels: 0,
                uid: "pure-usb-mic",
                name: "HD Pro Webcam C920",
                transportType: kAudioDeviceTransportTypeUSB,
                inputStreamTerminalTypes: [kAudioStreamTerminalTypeMicrophone],
                captureDeviceUIDs: { XCTFail("Pure mics must not require AVCaptureDevice lookup"); return [] }
            ),
            2
        )

        // Full-duplex interface present in captureDeviceUIDs keeps its input channels
        XCTAssertEqual(
            AudioDeviceDebug.effectiveMicrophoneInputChannels(
                rawInputChannels: 4,
                outputChannels: 2,
                uid: "duplex-interface:1",
                name: "Audio Interface",
                transportType: kAudioDeviceTransportTypeUSB,
                inputStreamTerminalTypes: [kAudioStreamTerminalTypeLine],
                captureDeviceUIDs: captureSet
            ),
            4
        )
    }

    func testPhysicalDeviceTopologySignatureIgnoresOutputTapChurnAndDetectsRealMicChanges() {
        let mic = AudioDeviceDebug.RawDeviceSnapshot(
            id: 97,
            uid: "AppleUSBAudioEngine:Unknown Manufacturer:HD Pro Webcam C920:35C379AF:3",
            name: "HD Pro Webcam C920",
            transportType: kAudioDeviceTransportTypeUSB,
            rawInputChannels: 2,
            outputChannels: 0,
            inputStreamTerminalTypes: [kAudioStreamTerminalTypeMicrophone]
        )
        let builtInMic = AudioDeviceDebug.RawDeviceSnapshot(
            id: 82,
            uid: "BuiltInMicrophoneDevice",
            name: "MacBook Pro Microphone",
            transportType: kAudioDeviceTransportTypeBuiltIn,
            rawInputChannels: 1,
            outputChannels: 0,
            inputStreamTerminalTypes: [0x0201]
        )

        func makeDevices(tapChannels: UInt32, includeExtraMic: Bool = false, micChannels: UInt32 = 2) -> [AudioDeviceDebug.RawDeviceSnapshot] {
            var list = [
                AudioDeviceDebug.RawDeviceSnapshot(
                    id: 101,
                    uid: "1E6D9A5B-0000-0000-0121-0104B53C2278",
                    name: "27GN950",
                    transportType: kAudioDeviceTransportTypeDisplayPort,
                    rawInputChannels: tapChannels,
                    outputChannels: 2,
                    inputStreamTerminalTypes: []
                ),
                AudioDeviceDebug.RawDeviceSnapshot(
                    id: 116,
                    uid: "3C-4D-BE-8E-5D-7A:output",
                    name: "Headphones",
                    transportType: kAudioDeviceTransportTypeBluetooth,
                    rawInputChannels: tapChannels,
                    outputChannels: 2,
                    inputStreamTerminalTypes: []
                ),
                AudioDeviceDebug.RawDeviceSnapshot(
                    id: 75,
                    uid: "BuiltInSpeakerDevice",
                    name: "MacBook Pro Speakers",
                    transportType: kAudioDeviceTransportTypeBuiltIn,
                    rawInputChannels: tapChannels,
                    outputChannels: 2,
                    inputStreamTerminalTypes: []
                ),
                AudioDeviceDebug.RawDeviceSnapshot(
                    id: 91,
                    uid: "AppleUSBAudioEngine:Burr-Brown from TI:USB audio CODEC:20200000:1",
                    name: "USB audio CODEC",
                    transportType: kAudioDeviceTransportTypeUSB,
                    rawInputChannels: tapChannels,
                    outputChannels: 2,
                    inputStreamTerminalTypes: []
                ),
                AudioDeviceDebug.RawDeviceSnapshot(
                    id: mic.id,
                    uid: mic.uid,
                    name: mic.name,
                    transportType: mic.transportType,
                    rawInputChannels: micChannels,
                    outputChannels: mic.outputChannels,
                    inputStreamTerminalTypes: mic.inputStreamTerminalTypes
                ),
                builtInMic
            ]
            if includeExtraMic {
                list.append(AudioDeviceDebug.RawDeviceSnapshot(
                    id: 87,
                    uid: "AppleUSBAudioEngine:Burr-Brown from TI:USB audio CODEC:20200000:2",
                    name: "USB audio CODEC",
                    transportType: kAudioDeviceTransportTypeUSB,
                    rawInputChannels: 1,
                    outputChannels: 0,
                    inputStreamTerminalTypes: [kAudioStreamTerminalTypeMicrophone]
                ))
            }
            return list
        }

        let captureUIDs: () -> Set<String> = { [mic.uid, builtInMic.uid] }
        let beforeTap = AudioDeviceDebug.physicalDeviceTopologySignature(from: makeDevices(tapChannels: 0), captureDeviceUIDs: captureUIDs)
        let duringTap = AudioDeviceDebug.physicalDeviceTopologySignature(from: makeDevices(tapChannels: 2), captureDeviceUIDs: captureUIDs)
        XCTAssertEqual(beforeTap, duringTap, "AUVP output tap streams toggling 0 <-> 2 channels must not alter topology signature")

        let addedMic = AudioDeviceDebug.physicalDeviceTopologySignature(from: makeDevices(tapChannels: 0, includeExtraMic: true), captureDeviceUIDs: captureUIDs)
        XCTAssertNotEqual(beforeTap, addedMic, "Adding a real microphone must alter topology signature")

        let changedMicChannels = AudioDeviceDebug.physicalDeviceTopologySignature(from: makeDevices(tapChannels: 0, micChannels: 1), captureDeviceUIDs: captureUIDs)
        XCTAssertNotEqual(beforeTap, changedMicChannels, "Changing a real microphone's channel count must alter topology signature")
    }

    private func makeMonitor(debounceInterval: TimeInterval) -> AudioDeviceMonitor {
        AudioDeviceMonitor(debounceInterval: debounceInterval, properties: .init(
            add: { _, _, _ in noErr },
            remove: { _, _, _ in },
            defaultInput: { kAudioObjectUnknown }
        ))
    }

}
