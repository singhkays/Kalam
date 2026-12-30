import CoreAudio
import XCTest
@testable import Kalam_test

final class MicrophoneRouteTests: XCTestCase {
    @MainActor
    func testPrepareCannotReplaceAnActiveInput() async {
        let first = TestMicrophone(), second = TestMicrophone()
        let recorder = AudioRecorder(
            makeInput: { _, _ in first.preparations == 0 ? first : second },
            microphoneAuthorization: { .authorized }, transportTag: { _ in "usb" }
        )
        recorder.selectInputForTesting(97, transport: "usb")
        let result = await recorder.startCollectingBounded(deadline: .now + .seconds(2)) { true }
        XCTAssertEqual(result, .started)
        XCTAssertThrowsError(try recorder.prepareForTesting(preferredInputDeviceID: 122))
        XCTAssertEqual(second.preparations, 0)
        XCTAssertTrue(recorder.captureEngineIsRunning)
        XCTAssertEqual(recorder.captureInputDeviceID, 97)
        _ = recorder.finishStop(expectedGeneration: recorder.captureGeneration)
        let stopped = await recorder.waitForStartSlot(until: .now + .seconds(2))
        XCTAssertTrue(stopped)
        XCTAssertNoThrow(try recorder.prepareForTesting(preferredInputDeviceID: 122))
        XCTAssertEqual(first.disposals, 1)
        XCTAssertEqual(second.preparations, 1)
    }

    func testAutoAggregateExcludedEvenWithoutRecognizableName() {
        XCTAssertTrue(AudioDeviceDebug.isLikelyVirtualOrAggregate(
            uid: "anonymous", name: "Test", transportType: kAudioDeviceTransportTypeAutoAggregate
        ))
    }

    func testFollowSystemChangesWithoutOverwritingExplicitPriority() {
        let devices = microphoneFixtures
        for order in [[], ["Alpha", "Zulu"]] {
            let config = MicrophonePriorityConfiguration(priorityUIDs: order, knownDeviceNames: [:])
            let normalized = MicrophoneDeviceService.normalize(config: config, available: devices)
            XCTAssertEqual(normalized.priorityUIDs, order)
            for id: UInt32 in [2, 1] {
                let resolved = MicrophoneDeviceService.mergedPriorityList(config: normalized, available: devices, defaultInput: { id })
                XCTAssertEqual(resolved.first?.deviceID, order.isEmpty ? id : 1)
            }
        }
    }


    func testSelectedRawMicrophoneDoesNotFollowOutput() {
        for transport in ["usb", "builtin"] {
            XCTAssertEqual(MicrophoneRoute.select(device: 97, transport: transport, voiceProcessing: false),
                           .inputOnly(97), transport)
        }
    }

    func testVoiceProcessingAndSystemManagedRoutesKeepTheEngine() {
        for transport in ["usb", "builtin", "bluetooth", "unknown"] {
            for id: AudioDeviceID? in [nil, kAudioObjectUnknown, 97] {
                XCTAssertEqual(MicrophoneRoute.select(device: id, transport: transport, voiceProcessing: true), .engine)
                if id != 97 || transport == "bluetooth" || transport == "unknown" {
                    XCTAssertEqual(MicrophoneRoute.select(device: id, transport: transport, voiceProcessing: false), .engine)
                }
            }
        }
    }
}

// The test only inspects the input after the worker has handed ownership back.
private final class TestMicrophone: LocalMicrophone, @unchecked Sendable {
    var currentDevice: AudioDeviceID?
    var running = false
    var preparations = 0
    var disposals = 0
    var hijack = false

    func prepare(device: AudioDeviceID) {
        preparations += 1
        currentDevice = device
    }

    func matches(_ device: AudioDeviceID) -> Bool { !running && currentDevice == device }
    func start(cancelled: () -> Bool) throws {
        guard !cancelled() else { throw CancellationError() }
        if hijack { currentDevice = 122 }
        running = true
    }

    func suspend() -> Bool {
        running = false
        return true
    }

    func stop() {
        disposals += 1
        running = false
    }
}

extension MicrophoneRouteTests {
    @MainActor
    func testRepeatedPressReusesStoppedInputAndIgnoresStaleStop() async {
        let input = TestMicrophone()
        let recorder = AudioRecorder { _, _ in input }
        recorder.selectInputForTesting(97, transport: "usb")
        let first = await recorder.startCollectingBounded(deadline: .now + .seconds(2)) { true }
        XCTAssertEqual(first, .started)
        let generation = recorder.captureGeneration
        XCTAssertEqual(recorder.captureInputDeviceID, 97)
        XCTAssertTrue(recorder.captureEngineIsRunning)
        _ = recorder.finishStop(expectedGeneration: generation)
        let ready = await recorder.waitForStartSlot(until: .now + .seconds(2))
        XCTAssertTrue(ready)
        XCTAssertFalse(input.running)
        let next = await recorder.startCollectingBounded(deadline: .now + .seconds(2)) { true }
        XCTAssertEqual(next, .started)
        XCTAssertEqual(input.preparations, 1)
        _ = recorder.finishStop(expectedGeneration: generation)
        XCTAssertTrue(recorder.captureEngineIsRunning)
        input.currentDevice = 122
        XCTAssertFalse(recorder.captureEngineIsRunning)
        _ = recorder.finishStop(expectedGeneration: recorder.captureGeneration)
        let idle = await recorder.waitForStartSlot(until: .now + .seconds(2))
        XCTAssertTrue(idle)
        XCTAssertFalse(input.running)
    }

    @MainActor
    func testHijackedStartAndRejectedCommitDisposeInput() async {
        for hijack in [true, false] {
            let input = TestMicrophone()
            input.hijack = hijack
            let recorder = AudioRecorder { _, _ in input }
            recorder.selectInputForTesting(97, transport: "usb")
            let result = await recorder.startCollectingBounded(deadline: .now + .seconds(2)) {
                XCTAssertFalse(hijack)
                return false
            }
            XCTAssertEqual(result, hijack ? .failed : .superseded)
            let ready = await recorder.waitForStartSlot(until: .now + .seconds(2))
            XCTAssertTrue(ready)
            XCTAssertFalse(input.running)
            XCTAssertEqual(input.disposals, 1)
            XCTAssertNil(recorder.captureInputDeviceID)
        }
    }
}

extension MicrophoneRouteTests {
    // Mirror Continuity.tla for two successive sessions. A stopped spare has no
    // capture owner. Only the selected unit can advance the callback counter.
    func testContinuityModel() {
        enum Phase { case idle, starting, live, closing }
        struct State: Hashable {
            var phase = Phase.idle
            var system: AudioDeviceID = 97
            var unit: AudioDeviceID?
            var generation = 0
            var owner = 0
            var progress = false
            var available = true
        }
        var queue = [State()]
        var seen = Set(queue)
        var index = 0
        while index < queue.count {
            let state = queue[index]
            index += 1
            XCTAssertEqual(state.phase == .idle, state.unit == nil && state.owner == 0)
            if state.phase != .idle { XCTAssertEqual(state.owner, state.generation) }
            if state.phase == .live {
                XCTAssertTrue(state.available)
                XCTAssertEqual(state.unit, 97)
            }
            func visit(_ change: (inout State) -> Void) {
                var next = state
                change(&next)
                if seen.insert(next).inserted { queue.append(next) }
            }
            if state.phase == .idle, state.available, state.generation < 2 {
                visit {
                    $0.phase = .starting
                    switch MicrophoneRoute.select(device: 97, transport: "usb", voiceProcessing: false) {
                    case .inputOnly(let id): $0.unit = id
                    case .engine: $0.unit = state.system
                    }
                    $0.generation += 1
                    $0.owner = $0.generation
                    $0.progress = false
                }
            }
            if state.phase == .starting, state.unit == 97, state.available {
                visit { $0.phase = .live }
            }
            for device: AudioDeviceID in [97, 122] {
                visit {
                    $0.system = device
                    let route = MicrophoneRoute.select(device: state.unit, transport: "usb", voiceProcessing: false)
                    if $0.phase == .live, route == .engine { $0.unit = device }
                }
            }
            if state.phase == .live, state.available, state.unit == 97 { visit { $0.progress.toggle() } }
            if state.phase == .starting || state.phase == .live {
                visit { $0.phase = .closing }
                visit { $0.phase = .closing; $0.unit = 122 }
            }
            if state.available {
                visit {
                    $0.available = false
                    if $0.phase != .idle { $0.phase = .closing }
                }
            }
            if state.phase == .closing {
                visit { $0.phase = .idle; $0.unit = nil; $0.owner = 0 }
            }
        }
        XCTAssertEqual(seen.count, 64)
    }
}

extension MicrophoneRouteTests {
    @MainActor
    func testChangedSelectionDisposesStoppedInputBeforeNextStart() async {
        let previous = TestMicrophone()
        let replacement = TestMicrophone()
        let recorder = AudioRecorder { _, _ in previous.disposals == 0 ? previous : replacement }
        recorder.selectInputForTesting(97, transport: "usb")
        let first = await recorder.startCollectingBounded(deadline: .now + .seconds(2)) { true }
        XCTAssertEqual(first, .started)
        _ = recorder.finishStop(expectedGeneration: recorder.captureGeneration)
        guard await recorder.waitForStartSlot(until: .now + .seconds(2)) else {
            return XCTFail("First input never stopped")
        }
        recorder.selectInputForTesting(75, transport: "builtin")
        let second = await recorder.startCollectingBounded(deadline: .now + .seconds(2)) { true }
        XCTAssertEqual(second, .started)
        XCTAssertEqual(previous.disposals, 1)
        XCTAssertFalse(previous.running)
        XCTAssertEqual(recorder.captureInputDeviceID, 75)
        XCTAssertTrue(replacement.running)
        _ = recorder.finishStop(expectedGeneration: recorder.captureGeneration)
        let idle = await recorder.waitForStartSlot(until: .now + .seconds(2))
        XCTAssertTrue(idle)
    }
}

extension MicrophoneRouteTests {
    @MainActor
    func testTerminatingAlternateClosesOnlyItsGeneration() async throws {
        let input = TestMicrophone()
        let recorder = AudioRecorder { _, _ in input }
        let start = await recorder.startCollectingBounded(
            deadline: .now + .seconds(2), isolatedDevice: 97
        ) { true }
        XCTAssertEqual(start, .started)
        let owner = BackupMicrophone(synthetic: recorder)
        owner.terminate()
        let idle = await recorder.waitForStartSlot(until: .now + .seconds(2))
        XCTAssertTrue(idle)
        XCTAssertFalse(input.running)
        XCTAssertNil(owner.finish())
    }

    @MainActor
    func testDefaultDriftDoesNotStealSelectedInputAcrossPresses() async throws {
        let preferred = MicrophoneDeviceDescriptor(uid: "camera", name: "USB", deviceID: 97,
            isAvailable: true, channelCount: 2, transportTag: "usb")
        let builtIn = MicrophoneDeviceDescriptor(uid: "mac", name: "Internal", deviceID: 102,
            isAvailable: true, channelCount: 3, transportTag: "builtin")
        let config = MicrophonePriorityConfiguration(priorityUIDs: ["camera", "mac"], knownDeviceNames: [:])
        var system: AudioDeviceID = 97
        var connected = true
        let properties = AudioDeviceMonitor.PropertyIO(add: { _, _, _ in noErr }, remove: { _, _, _ in },
            defaultInput: { system }, isAlive: { $0 != 97 || connected }, deviceTopology: { [] })
        let monitor = AudioDeviceMonitor(debounceInterval: 0, properties: properties)
        let changed = expectation(description: "default changed during hold")
        monitor.start(onDeviceChange: { changed.fulfill() }, onWake: {})
        defer { monitor.stop() }
        let input = TestMicrophone()
        let recorder = AudioRecorder { _, _ in input }
        var cache = MicrophoneCandidatesCache()
        for press in 0..<2 {
            let devices = cache.resolve {
                MicrophoneDeviceService.mergedPriorityList(config: config, liveTransportTagsByUID: [:],
                    available: system == 97 ? [preferred, builtIn] : [builtIn, preferred])
            }.candidates
            XCTAssertEqual(devices.first?.deviceID, 97)
            XCTAssertEqual(BackupMicrophone.candidate(after: devices.first?.uid, in: devices), 102)
            let id = try XCTUnwrap(devices.first?.deviceID)
            recorder.selectInputForTesting(id, transport: "usb")
            let outcome = await recorder.startCollectingBounded(deadline: .now + .seconds(2)) { true }
            XCTAssertEqual(outcome, .started)
            monitor.trackRecordingDevice(recorder.captureInputDeviceID)
            if press == 0 {
                system = 102
                monitor.fireDevicesChangedForTesting()
                await fulfillment(of: [changed], timeout: 1)
                cache.invalidate()
            }
            func action() -> AudioInputTopologyAction {
                .afterChange(starting: false, recording: true, draining: false,
                    streamIsLive: recorder.captureEngineIsRunning && monitor.recordingDeviceIsAlive == true)
            }
            XCTAssertEqual(action(), .deferRebuild)
            XCTAssertEqual(input.currentDevice, 97)
            if press == 1 {
                connected = false
                XCTAssertEqual(action(), .finishCapture)
            }
            recorder.discardInput(expectedGeneration: recorder.captureGeneration)
            let idle = await recorder.waitForStartSlot(until: .now + .seconds(2))
            XCTAssertTrue(idle)
            monitor.trackRecordingDevice(nil)
        }
        XCTAssertEqual(input.preparations, 1)
    }

    func testMicrophoneCandidatesCacheAvoidsReenumerationUntilInvalidated() {
        var loads = 0
        let sampleDevice = MicrophoneDeviceDescriptor(
            uid: "mic-1", name: "Built-in Mic", deviceID: 7, isAvailable: true, channelCount: 1, transportTag: "builtin"
        )
        var cache = MicrophoneCandidatesCache()
        let first = cache.resolve {
            loads += 1
            return [sampleDevice]
        }
        XCTAssertFalse(first.fromCache)
        XCTAssertEqual(first.candidates.map(\.uid), ["mic-1"])
        XCTAssertEqual(loads, 1)

        let second = cache.resolve {
            loads += 1
            return [sampleDevice]
        }
        XCTAssertTrue(second.fromCache)
        XCTAssertEqual(loads, 1, "cached lookup must not invoke CoreAudio enumeration closure")

        cache.invalidate()
        let third = cache.resolve {
            loads += 1
            return [sampleDevice]
        }
        XCTAssertFalse(third.fromCache)
        XCTAssertEqual(loads, 2)

        let fourth = cache.resolve(forceRefresh: true) {
            loads += 1
            return [sampleDevice]
        }
        XCTAssertFalse(fourth.fromCache)
        XCTAssertEqual(loads, 3)
    }

}

let microphoneFixtures = ["Alpha", "Zulu"].enumerated().map { index, uid in
    MicrophoneDeviceDescriptor(uid: uid, name: uid, deviceID: UInt32(index + 1), isAvailable: true, channelCount: 2)
}
