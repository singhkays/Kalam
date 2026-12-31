import AppKit
import CoreAudio
import IOKit.audio
import XCTest
@testable import Kalam_test

@MainActor
final class SystemAudioDuckerTests: XCTestCase {
    func testRelaunchAllowsQuitReplyInsideAppKitModalLoop() {
        let returned = expectation(description: "Relaunch received its quit reply")
        AppRelauncher.relaunch(strategy: .init(
            launchNewInstance: { _, complete in complete(nil) },
            terminate: {
                MainActor.assumeIsolated {
                    Self.checkModalQuitReply()
                    returned.fulfill()
                }
            }
        ))
        wait(for: [returned], timeout: 2)
    }

    func testQuitDeadlineRunsInAppKitModalMode() {
        Self.checkModalQuitReply()
    }

    private static func checkModalQuitReply() {
        let output = VolumeFixture()
        let ducker = output.makeDucker(restore: { _, _ in })
        ducker.startDucking()
        var replied = false
        XCTAssertTrue(ducker.deferTermination(timeout: .zero) { replied = true })
        // AppKit can run a nested modal loop until it receives a termination reply.
        // Keep a source registered even if the implementation uses the wrong mode.
        let sentinel = Timer(timeInterval: 1, repeats: false) { _ in }
        RunLoop.main.add(sentinel, forMode: .modalPanel)
        defer { sentinel.invalidate() }
        let deadline = Date(timeIntervalSinceNow: 0.25)
        while !replied && Date() < deadline {
            _ = RunLoop.main.run(mode: .modalPanel, before: deadline)
        }
        XCTAssertTrue(replied)
    }

    func testQuitWaitsForSpeakerRestoreEvenAfterStop() throws {
        for alreadyStopped in [false, true] {
            let output = VolumeFixture()
            var finish: SystemAudioDucker.RestoreCompletion?
            var starts = 0
            let ducker = output.makeDucker(restore: { saved, complete in
                starts += 1
                finish = {
                    output.volumes[saved.id] = saved.previousVolume
                    complete($0)
                }
            })
            ducker.startDucking()
            if alreadyStopped { ducker.stopDucking() }
            var replies = 0
            let deferred = ducker.deferTermination {
                XCTAssertEqual(output.volumes[1], 0.6)
                replies += 1
            }
            XCTAssertTrue(deferred)
            XCTAssertEqual(replies, 0)
            XCTAssertEqual(starts, 1)
            try XCTUnwrap(finish)(false)
            XCTAssertEqual(replies, 1)
            ducker.startDucking()
            XCTAssertEqual(output.volumes[1], 0.6)
        }
    }

    func testStalledRestoreReleasesQuitOnceEvenIfWorkerCompletesLate() async throws {
        let output = VolumeFixture()
        var finish: SystemAudioDucker.RestoreCompletion?
        let ducker = output.makeDucker(restore: { _, complete in finish = complete })
        ducker.startDucking()
        var replies = 0
        let done = expectation(description: "deadline releases quit")
        XCTAssertTrue(ducker.deferTermination(timeout: .zero) {
            replies += 1
            done.fulfill()
        })
        await fulfillment(of: [done], timeout: 1)
        try XCTUnwrap(finish)(false)
        XCTAssertEqual(replies, 1)
    }

    func testRestoresOnlyWhenOriginalSpeakerReturnsAfterStop() throws {
        let output = VolumeFixture()
        let ducker = output.makeDucker()
        ducker.startDucking()
        let speaker = output.speakers[1]
        output.speakers[1] = nil
        output.notifySource?()
        ducker.stopDucking()
        XCTAssertEqual(output.writes, [1])
        output.speakers[1] = speaker
        output.notifySource?()
        XCTAssertEqual(output.volumes[1], 0.6)
        XCTAssertNil(output.notifySource)
    }

    func testReleaseRestoresAndUnregisters() {
        let output = VolumeFixture()
        var ducker: SystemAudioDucker? = output.makeDucker()
        ducker?.startDucking()
        ducker = nil
        XCTAssertEqual(output.volumes[1], 0.6)
        XCTAssertNil(output.notifySource)
        XCTAssertNil(output.notifyDefault)
    }

    func testListenerQueueIsNotMainQueue() {
        XCTAssertTrue(SystemAudioDucker.listenerQueue !== DispatchQueue.main)
        let key = DispatchSpecificKey<Bool>()
        SystemAudioDucker.listenerQueue.setSpecific(key: key, value: true)
        defer { SystemAudioDucker.listenerQueue.setSpecific(key: key, value: nil) }
        XCTAssertNil(DispatchQueue.getSpecific(key: key))
        let done = expectation(description: "listener queue ran asynchronously off main")
        SystemAudioDucker.listenerQueue.async {
            XCTAssertFalse(Thread.isMainThread)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
    }

    func testOnlyPositiveSpeakerEvidenceQualifies() {
        let builtIn = kAudioDeviceTransportTypeBuiltIn
        let usb = kAudioDeviceTransportTypeUSB
        let speaker = UInt32(kIOAudioOutputPortSubTypeInternalSpeaker)
        let headphones = UInt32(kIOAudioOutputPortSubTypeHeadphones)
        let classify = SystemAudioDucker.speakerSource(transport:source:terminal:)
        XCTAssertEqual(classify(builtIn, speaker, UInt32(OUTPUT_SPEAKER)), speaker)
        XCTAssertEqual(classify(usb, nil, kAudioStreamTerminalTypeSpeaker), kAudioStreamTerminalTypeSpeaker)
        XCTAssertNil(classify(builtIn, headphones, UInt32(OUTPUT_SPEAKER)))
        XCTAssertNil(classify(builtIn, speaker, kAudioStreamTerminalTypeHeadphones))
        XCTAssertNil(classify(usb, nil, UInt32(OUTPUT_HEADPHONES)))
        XCTAssertNil(classify(builtIn, nil, nil))
        XCTAssertNil(classify(builtIn, 0, nil))
        for transport in [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
                          kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate,
                          kAudioDeviceTransportTypeUnknown] {
            XCTAssertNil(classify(transport, speaker, kAudioStreamTerminalTypeSpeaker))
        }
    }

    func testRouteChangesDuringRecordingAndQueuedNotificationAfterStop() throws {
        let output = VolumeFixture()
        output.device = 2
        let ducker = output.makeDucker()
        ducker.startDucking()
        let notify = try XCTUnwrap(output.notifyDefault)
        output.device = 1
        notify()
        XCTAssertEqual(output.volumes[1], 0)
        output.device = 2
        notify()
        XCTAssertEqual(output.volumes[1], 0.6)
        ducker.stopDucking()
        XCTAssertNil(output.notifyDefault)
        XCTAssertNil(output.notifySource)
        output.device = 1
        notify()
        XCTAssertEqual(output.writes, [1, 1])
    }

    func testHeadphoneJackCanChangeSourceWithoutChangingDeviceID() throws {
        let output = VolumeFixture()
        output.speakers[1] = nil
        let ducker = output.makeDucker()
        ducker.startDucking()
        let notify = try XCTUnwrap(output.notifySource)
        XCTAssertEqual(output.writes, [])
        output.speakers[1] = UInt32(kIOAudioOutputPortSubTypeInternalSpeaker)
        notify()
        XCTAssertEqual(output.volumes[1], 0)
        output.speakers[1] = nil
        notify()
        ducker.stopDucking()
        XCTAssertEqual(output.writes, [1], "Never restore the old speaker level into a muted headset")
    }

    func testDisabledSettingSkipsObservationAndMuting() {
        let output = VolumeFixture()
        let ducker = output.makeDucker(enabled: false)
        ducker.startDucking()
        XCTAssertNil(output.notifyDefault)
        XCTAssertNil(output.notifySource)
        XCTAssertEqual(output.writes, [])
    }

    func testSwitchingSpeakersRestoresEachOwnLevel() {
        let output = VolumeFixture()
        output.uids[2] = "external speakers"
        output.speakers[2] = UInt32(kIOAudioOutputPortSubTypeExternalSpeaker)
        let ducker = output.makeDucker()
        ducker.startDucking()
        output.device = 2
        output.notifyDefault?()
        XCTAssertEqual(output.volumes, [1: 0.6, 2: 0])
        ducker.stopDucking()
        XCTAssertEqual(output.volumes, [1: 0.6, 2: 0.8])
        XCTAssertEqual(output.writes, [1, 1, 2, 2])
    }

    func testJackChangeDuringVolumeReadCancelsMute() {
        let output = VolumeFixture()
        output.afterRead = { [weak output] in output?.speakers[1] = nil }
        let ducker = output.makeDucker()
        ducker.startDucking()
        ducker.stopDucking()
        XCTAssertEqual(output.writes, [])
    }

    func testDeviceIDReusedDuringVolumeReadCancelsMute() {
        let output = VolumeFixture()
        output.afterRead = { [weak output] in output?.uids[1] = "replacement speaker" }
        let ducker = output.makeDucker()
        ducker.startDucking()
        ducker.stopDucking()
        XCTAssertEqual(output.writes, [])
    }

    func testHeadphonesNeverReceiveVolumeWrites() {
        let output = VolumeFixture()
        output.device = 2
        let ducker = output.makeDucker()
        ducker.startDucking()
        XCTAssertEqual(output.volumes[2], 0.8)
        ducker.stopDucking()
        XCTAssertEqual(output.writes, [])
    }

    func testOutputSwapRestoresOnlyOriginalDevice() {
        let output = VolumeFixture()
        let ducker = output.makeDucker()
        ducker.startDucking()
        output.device = 2
        ducker.stopDucking()

        XCTAssertEqual(output.volumes, [1: 0.6, 2: 0.8])
        XCTAssertEqual(output.writes, [1, 1])
    }

    func testVolumeChangedByUserIsPreserved() {
        let output = VolumeFixture()
        let ducker = output.makeDucker()
        ducker.startDucking()
        output.volumes[1] = 0.25
        ducker.stopDucking()

        XCTAssertEqual(output.volumes[1], 0.25)
        XCTAssertEqual(output.writes, [1])
    }

    func testAReusedDeviceIDDoesNotReceiveSavedVolume() {
        let output = VolumeFixture()
        let ducker = output.makeDucker()
        ducker.startDucking()
        output.uids[1] = "replacement device"
        ducker.stopDucking()

        XCTAssertEqual(output.writes, [1])
        XCTAssertEqual(output.volumes[1], 0)
    }

    func testRejectedMuteDoesNotLeaveAStaleRestore() {
        let output = VolumeFixture()
        let ducker = output.makeDucker()
        output.rejectsWrites = true
        ducker.startDucking()
        output.rejectsWrites = false
        output.volumes[1] = 0
        ducker.stopDucking()

        XCTAssertEqual(output.writes, [1])
        XCTAssertEqual(output.volumes[1], 0)
    }

    // Replay a shortest path to every state and every outgoing edge of
    // docs/specs/SpeakerDucking.tla through the production ducker.
    func testSpeakerDuckingModel() {
        enum Action {
            case start, stop, adjust, notify(AudioDeviceID)
        }
        struct State: Hashable {
            var active = false
            var route: AudioDeviceID = 1
            var level: Float = 0.6
            var saved: Float?
            var wrote = false

            mutating func apply(_ action: Action) {
                wrote = false
                switch action {
                case .start: active = true
                case .stop: active = false
                case .adjust:
                    level = 0.25
                    return
                case .notify(let device): route = device
                }
                if active && route == 1 {
                    if saved == nil {
                        saved = level
                        level = 0
                        wrote = true
                    }
                } else {
                    if let saved, level == 0 {
                        level = saved
                        wrote = true
                    }
                    saved = nil
                }
            }
        }

        var seen: Set<State> = [State()]
        var queue: [(State, [Action])] = [(State(), [])]
        var index = 0
        while index < queue.count {
            let (state, path) = queue[index]
            index += 1
            let actions: [Action] = [state.active ? .stop : .start, .adjust,
                                     .notify(1), .notify(2), .notify(3), .notify(4)]
            for action in actions {
                let trace = path + [action]
                let output = VolumeFixture()
                output.uids[3] = "AirPods"
                output.uids[4] = "unknown"
                output.volumes[3] = 0.8
                output.volumes[4] = 0.8
                let ducker = output.makeDucker()
                for step in trace {
                    output.writes.removeAll()
                    switch step {
                    case .start: ducker.startDucking()
                    case .stop: ducker.stopDucking()
                    case .adjust: output.volumes[1] = 0.25
                    case .notify(let device):
                        output.device = device
                        output.notifyDefault?()
                    }
                }
                var next = state
                next.apply(action)
                XCTAssertEqual(output.writes, next.wrote ? [1] : [], "\(trace)")
                XCTAssertEqual(output.volumes[1], next.level, "\(trace)")
                XCTAssertEqual(output.notifyDefault != nil, next.active, "\(trace)")
                ducker.stopDucking()
                if seen.insert(next).inserted { queue.append((next, trace)) }
            }
        }
        XCTAssertEqual(seen.count, 28)
    }
}

@MainActor
private final class VolumeFixture {
    var device: AudioDeviceID = 1
    var volumes: [AudioDeviceID: Float] = [1: 0.6, 2: 0.8]
    var writes: [AudioDeviceID] = []
    var uids: [AudioDeviceID: String] = [1: "speakers", 2: "headphones"]
    var rejectsWrites = false
    var afterRead: (() -> Void)?
    var speakers: [AudioDeviceID: UInt32] = [1: UInt32(kIOAudioOutputPortSubTypeInternalSpeaker)]
    var notifyDefault: (@MainActor @Sendable () -> Void)?
    var notifySource: (@MainActor @Sendable () -> Void)?

    func makeDucker(enabled: Bool = true, restore: SystemAudioDucker.RestoreWorker? = nil) -> SystemAudioDucker {
        SystemAudioDucker(volume: .init(
            restoreOnWorker: restore,
            defaultOutput: { self.device },
            uid: { self.uids[$0] },
            speakerSource: { self.speakers[$0] },
            observe: { device, notify in
                if device == nil {
                    self.notifyDefault = notify
                    return { self.notifyDefault = nil }
                }
                self.notifySource = notify
                return { self.notifySource = nil }
            },
            read: { device in
                defer { self.afterRead?() }
                return self.volumes[device]
            },
            write: { device, volume in
                self.writes.append(device)
                guard !self.rejectsWrites else { return false }
                self.volumes[device] = volume
                return true
            }
        ), isEnabled: { enabled })
    }
}
