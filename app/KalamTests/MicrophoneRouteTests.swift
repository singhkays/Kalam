import CoreAudio
import XCTest
@testable import Kalam_test

final class MicrophoneRouteTests: XCTestCase {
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
        let route = MicrophoneRoute.select(device: 97, transport: "usb", voiceProcessing: false)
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
                    $0.unit = 97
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
