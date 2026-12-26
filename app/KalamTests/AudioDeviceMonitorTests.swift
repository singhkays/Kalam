import CoreAudio
import XCTest
@testable import Kalam_test

// microphone recovery after sleep or device change: device-change bursts (dock reconnect churn) must coalesce into one
// refresh; wake must fire immediately, NOT debounced. @MainActor: the
// monitor is MainActor-isolated (dictionary data-loss edge cases pattern).
@MainActor
final class AudioDeviceMonitorTests: XCTestCase {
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

    private func makeMonitor(debounceInterval: TimeInterval) -> AudioDeviceMonitor {
        AudioDeviceMonitor(debounceInterval: debounceInterval, properties: .init(
            add: { _, _, _ in noErr },
            remove: { _, _, _ in },
            defaultInput: { kAudioObjectUnknown }
        ))
    }

}
