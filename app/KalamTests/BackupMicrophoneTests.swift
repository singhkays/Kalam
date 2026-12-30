import XCTest
import AVFoundation
import CoreAudio
import os
@testable import Kalam_test

final class BackupMicrophoneTests: XCTestCase {
    @MainActor
    func testStartupTimeoutTransfersActualUIDAndRetryWithoutChangingPriority() async throws {
        let devices = ["preferred", "alternate"].enumerated().map { i, uid in
            MicrophoneDeviceDescriptor(uid: uid, name: uid, deviceID: UInt32(i + 1), isAvailable: true, channelCount: 2)
        }
        let runtime = DictationRuntime()
        _ = runtime.beginSyntheticRecordingForTesting()
        let alternate = AudioRecorder()
        alternate.beginCollectingForTesting()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800))
        buffer.frameLength = 800
        buffer.floatChannelData![0].update(repeating: 0.25, count: 800)
        XCTAssertTrue(alternate.process(buffer: buffer))
        let blocked = ControlledAudioStart()
        let capture = Task { @MainActor in
            await BackupMicrophone.startCapture(primary: AudioRecorder(), device: 1, alternate: 2,
                deadline: .now + .seconds(10), primaryOperations: blocked.operations,
                makeBackup: { BackupMicrophone(synthetic: alternate) }) { source in
                let result = runtime.adoptBackupForTesting(source, devices: devices)
                XCTAssertEqual(result.actual, "alternate")
                XCTAssertEqual(result.stalled, "preferred")
                XCTAssertEqual(result.next, "preferred")
                return true
            }
        }
        await fulfillment(of: [blocked.entered], timeout: 2)
        blocked.fireDeadline()
        let result = await capture.value
        blocked.release.signal()
        await fulfillment(of: [blocked.cleaned], timeout: 2)
        XCTAssertEqual(result.0, .started)
        await runtime.stopSyntheticRecordingForTesting()?.value
    }

    @MainActor
    func testLiveBackupReceivesPostRollWhenPrimaryHasNoCallbacksOrIsSilent() async throws {
        for silent in [false, true] {
            let runtime = DictationRuntime()
            let backup = AudioRecorder()
            backup.beginCollectingForTesting()
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000))
            buffer.frameLength = 8000
            buffer.floatChannelData![0].update(repeating: 0.15, count: 8000)
            XCTAssertTrue(backup.process(buffer: buffer))
            buffer.floatChannelData![0].update(repeating: 0, count: 8000)
            _ = runtime.beginSyntheticRecordingForTesting(backup: backup)
            if silent { runtime.feedSyntheticBufferForTesting(buffer) }
            let work = try XCTUnwrap(runtime.stopSyntheticRecordingForTesting(elapsedMs: 500))
            await work.value
            XCTAssertNotEqual(backup.lastPostRollDiagnostics, .empty)
        }
    }

    @MainActor
    func testDeviceInputStopIsIdempotentAndClearsState() throws {
        let input = try DeviceInput(exchange: AudioCaptureExchange(), timing: SessionTimingMarks())
        input.stop()
        input.stop()
        XCTAssertFalse(input.running)
        XCTAssertNil(input.currentDevice)
        XCTAssertFalse(input.suspend())
    }

    @MainActor
    func testBackupMicrophoneFinishAndDiscardStopFakeInputOffMainActor() async throws {
        for useFinish in [false, true] {
            let stopExpectation = expectation(description: "stop called for useFinish=\(useFinish)")
            let fake = FakeLocalMicrophone(device: 42, onStop: { stopExpectation.fulfill() })
            let recorder = AudioRecorder(
                makeInput: { _, _ in fake },
                microphoneAuthorization: { .authorized },
                transportTag: { _ in "builtin" }
            )
            let outcome = await recorder.startCollectingBounded(
                deadline: .now + .seconds(2),
                isolatedDevice: 42,
                commit: { true }
            )
            XCTAssertEqual(outcome, .started)
            let backup = BackupMicrophone(synthetic: recorder)
            if useFinish {
                _ = backup.finish()
            } else {
                backup.discard()
            }
            await fulfillment(of: [stopExpectation], timeout: 2.0)
            let snapshot = fake.snapshot()
            XCTAssertEqual(snapshot.stopCount, 1)
            XCTAssertEqual(snapshot.suspendCount, 0)
            XCTAssertEqual(snapshot.stopWasOnMainThread, [false])
        }
    }

    @MainActor
    func testThreeChannelBuiltInArrayCanFeedMonoCapture() throws {
        let format = try XCTUnwrap(DeviceInput.clientFormat(rate: 48000, channels: 3))
        XCTAssertFalse(format.isInterleaved)
        XCTAssertEqual(format.channelCount, 3)
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        buffer.frameLength = 4800
        for channel in 0..<3 { buffer.floatChannelData![channel].update(repeating: 0.25, count: 4800) }
        defer { for channel in 0..<3 { buffer.floatChannelData![channel].update(repeating: 0, count: 4800) } }
        XCTAssertTrue(recorder.process(buffer: buffer))
        var samples = recorder.finishStop(expectedGeneration: recorder.captureGeneration)
        defer { samples.secureZero() }
        XCTAssertEqual(samples.count, 1600, accuracy: 32)
        XCTAssertGreaterThan(recorder.lastCaptureStats.nonZeroCount, 1500)
    }

    @MainActor
    func testUnrelatedDeviceChangeDoesNotCancelPinnedPrimaryStartup() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: GeneralSettingsKeys.backupMicrophone)
        let runtime = DictationRuntime(defaults: defaults)
        let task = Task<Void, Never> {}
        runtime.setPendingStartForTesting(task, pinnedInput: 42)
        runtime.refreshAudioInputAfterDeviceChange()
        XCTAssertFalse(task.isCancelled)
        XCTAssertNotNil(runtime.startWorkForTesting)
        runtime.cancelPendingStartIfActive(reason: "test")
    }

    @MainActor
    func testReadyPrimaryDoesNotWaitForSilentOrStuckBackup() async throws {
        let runtime = DictationRuntime()
        let stuck = AudioRecorder()
        stuck.beginCollectingForTesting()
        _ = runtime.beginSyntheticRecordingForTesting(backup: stuck)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
        buffer.frameLength = 160
        buffer.floatChannelData![0].update(repeating: 0, count: 160)
        runtime.feedSyntheticBufferForTesting(buffer)
        var ready = false
        runtime.whenPrimaryReadyForTesting { ready = true }
        XCTAssertTrue(ready, "The primary first buffer must present synchronously without a backup callback")
        await runtime.stopSyntheticRecordingForTesting(interrupted: true)?.value
    }

    @MainActor
    func testSilentPrimaryRecoversOpeningAndRetriesOnNextPress() {
        let first = AudioRecorder()
        let second = AudioRecorder()
        for frames in [8_000, 64_000] {
            for live in [false, true] {
                for (recorder, level) in [(first, live ? Float(0.25) : 0), (second, Float(0.5))] {
                    recorder.beginCollectingForTesting()
                    let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
                    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800)!
                    buffer.frameLength = 800
                    for index in 0..<(frames / 800) {
                        buffer.floatChannelData![0].update(repeating: index == 0 ? level : level / 2, count: 800)
                        XCTAssertTrue(recorder.process(buffer: buffer))
                    }
                }
                let primary = CapturedPCM(first.finishStop(expectedGeneration: first.captureGeneration))
                let backup = CapturedPCM(second.finishStop(expectedGeneration: second.captureGeneration))
                let pcm = BackupMicrophone.select(primary: primary, stats: first.lastCaptureStats,
                    backup: backup, backupStats: second.lastCaptureStats, holdMs: frames / 16)
                XCTAssertEqual((live ? backup : primary).count, 0)
                var samples = pcm.take()
                defer { samples.secureZero() }
                XCTAssertEqual(samples.count, frames)
                XCTAssertEqual(samples.first, live ? 0.25 : 0.5)
                XCTAssertEqual(samples.last, live ? 0.125 : 0.25)
            }
        }
    }
}

extension BackupMicrophoneTests {
    @MainActor
    func testDiscardEndsOnlyTheOwnedGeneration() {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let old = BackupMicrophone(synthetic: recorder)
        recorder.beginCollectingForTesting()
        let current = BackupMicrophone(synthetic: recorder)
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800)!
        buffer.frameLength = 800
        buffer.floatChannelData![0].update(repeating: 0.25, count: 800)
        XCTAssertTrue(recorder.process(buffer: buffer))
        XCTAssertFalse(old.canCoverMissingPrimary(since: .now))
        XCTAssertEqual(old.watchdogCallbacks(since: .now), 0)
        old.terminate()
        XCTAssertTrue(recorder.hasBufferedAudioForTesting)
        old.finish()?.discard()
        XCTAssertTrue(recorder.hasBufferedAudioForTesting)
        current.finish()?.discard()
        XCTAssertFalse(recorder.hasBufferedAudioForTesting)
        XCTAssertNil(current.finish())
    }

    @MainActor
    func testLongNearSilentPrimaryRecoversOnlyBelowHealthThreshold() {
        var stats = CaptureStats(sampleCount: 80000, durationMs: 5000, callbacks: 500,
                                 dropped: 0, nonZeroCount: 40000)
        let healthy = stats
        for count in [0, 1, 1599, 1600] {
            stats.nonZeroCount = count
            let primary = CapturedPCM([0])
            let other = CapturedPCM([0.25])
            let selected = BackupMicrophone.select(primary: primary, stats: stats, backup: other,
                                                   backupStats: healthy, holdMs: 5000)
            XCTAssertEqual(selected === other, count < 1600, "count=\(count)")
            selected.discard()
        }
        stats.nonZeroCount = 1
        XCTAssertFalse(BackupMicrophone.needsRecovery(stats, expectedMs: 3999))
    }

    @MainActor
    func testLateBackupCannotSignalReadyOrMaskStall() throws {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let backup = BackupMicrophone(synthetic: recorder)
        defer { backup.discard() }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800))
        buffer.frameLength = 800
        buffer.floatChannelData![0].update(repeating: 0.25, count: 800)
        defer { buffer.floatChannelData![0].update(repeating: 0, count: 800) }
        XCTAssertTrue(recorder.process(buffer: buffer))
        let first = try XCTUnwrap(recorder.lastSessionTiming.firstBufferAt)
        XCTAssertTrue(backup.canCoverMissingPrimary(since: first - .milliseconds(220)))
        XCTAssertGreaterThan(backup.watchdogCallbacks(since: first - .milliseconds(220)), 0)
        let onset = first - .milliseconds(221)
        XCTAssertFalse(backup.canCoverMissingPrimary(since: onset))
        var monitor = MicStallMonitor()
        for expected in [MicStallEvent.ok, .ok, .warn] {
            XCTAssertTrue(recorder.process(buffer: buffer))
            XCTAssertEqual(monitor.observe(count: backup.watchdogCallbacks(since: onset)), expected)
        }

        // A dropped buffer permanently disqualifies even a timely stream.
        let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 2))
        XCTAssertFalse(recorder.process(audioBufferList: buffer.audioBufferList, frameCount: 800, format: stereo))
        XCTAssertFalse(backup.canCoverMissingPrimary(since: first))
        XCTAssertEqual(backup.watchdogCallbacks(since: first), 0)
    }

    @MainActor
    func testColdUSBBackupRejectsExcessiveLagAndMissingTail() {
        let stats = CaptureStats(sampleCount: 19200, durationMs: 1200, callbacks: 120, dropped: 0, nonZeroCount: 0)
        for (duration, lag, recover) in [(1050, 150, true), (900, 150, false), (980, 220, true),
                                         (979, 221, false), (1300, -100, true), (1150, -160, false)] {
            let secondary = CaptureStats(sampleCount: duration * 16, durationMs: duration, callbacks: duration / 10,
                                         dropped: 0, nonZeroCount: 10000)
            let primary = CapturedPCM([0])
            let backup = CapturedPCM([0.25])
            let selected = BackupMicrophone.select(primary: primary, stats: stats, backup: backup,
                                                   backupStats: secondary, holdMs: 1200, openingLagMs: lag)
            XCTAssertEqual(selected === backup, recover)
            selected.discard()
        }
    }

    @MainActor
    func testOnlyStalledDeviceRetriesRawAndMonoBuiltInAvoidsVoiceIO() {
        func input(_ tag: String, _ channels: UInt32) -> MicrophoneDeviceDescriptor {
            .init(uid: tag, name: tag, deviceID: 7, isAvailable: true, channelCount: channels, transportTag: tag)
        }
        XCTAssertNil(BackupMicrophone.rawPrimary(input("usb", 1)))
        XCTAssertEqual(BackupMicrophone.rawPrimary(input("usb", 1), stalledUID: "usb"), 7)
        XCTAssertNil(BackupMicrophone.rawPrimary(input("builtin", 3), stalledUID: "usb"))
        XCTAssertEqual(BackupMicrophone.rawPrimary(input("builtin", 1)), 7)
    }

    @MainActor
    func testRawRetryLatchRequiresMissingTimeAndClearsOnDeviceChange() {
        let recorder = AudioRecorder()
        recorder.beginCollectingForTesting()
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000)!
        buffer.frameLength = 8000
        buffer.floatChannelData![0].update(repeating: 0, count: 8000)
        XCTAssertTrue(recorder.process(buffer: buffer))
        CapturedPCM(recorder.finishStop(expectedGeneration: recorder.captureGeneration)).discard()
        recorder.recordHybridCoverage(uid: "A", expectedMs: 500)
        XCTAssertNil(recorder.stalledPrimaryUID)
        recorder.recordHybridCoverage(uid: "A", expectedMs: 1000)
        XCTAssertEqual(recorder.stalledPrimaryUID, "A")
        recorder.recordHybridCoverage(uid: nil, expectedMs: 500)
        XCTAssertEqual(recorder.stalledPrimaryUID, "A")
        recorder.recordHybridCoverage(uid: "A", expectedMs: 500)
        XCTAssertNil(recorder.stalledPrimaryUID)
        recorder.recordHybridCoverage(uid: "B", expectedMs: 500)
        XCTAssertNil(recorder.stalledPrimaryUID)
    }

    @MainActor
    func testBackupCanPresentWhenPrimaryNeverCallsBack() async {
        let runtime = DictationRuntime()
        let backup = AudioRecorder()
        backup.beginCollectingForTesting()
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800)!
        buffer.frameLength = 800
        buffer.floatChannelData![0].update(repeating: 0.25, count: 800)
        defer { buffer.floatChannelData![0].update(repeating: 0, count: 800) }
        XCTAssertTrue(backup.process(buffer: buffer))
        _ = runtime.beginSyntheticRecordingForTesting(backup: backup)
        let ready = expectation(description: "Live backup rescued missing first callback")
        runtime.whenPrimaryReadyForTesting { ready.fulfill() }
        await fulfillment(of: [ready], timeout: 2)
        await runtime.stopSyntheticRecordingForTesting(interrupted: true)?.value
    }

    @MainActor
    func testStallBoundaryAndDroppedBackup() {
        let primary = CaptureStats(sampleCount: 12000, durationMs: 750, callbacks: 75, dropped: 0, nonZeroCount: 1)
        XCTAssertFalse(BackupMicrophone.needsRecovery(primary, expectedMs: 999))
        XCTAssertTrue(BackupMicrophone.needsRecovery(primary, expectedMs: 1000))
        let dropped = CaptureStats(sampleCount: 16000, durationMs: 1000, callbacks: 100, dropped: 1, nonZeroCount: 9000)
        let first = CapturedPCM([1])
        let result = BackupMicrophone.select(primary: first, stats: primary, backup: CapturedPCM([2]),
                                             backupStats: dropped, holdMs: 1000)
        XCTAssertTrue(result === first)
        result.discard()
    }

    @MainActor
    func testBenchmarkRoutesStayPinnedWhenUSBOrderChanges() {
        func mic(_ id: UInt32, _ name: String, _ tag: String, channels: UInt32 = 1) -> MicrophoneDeviceDescriptor {
            .init(uid: String(id), name: name, deviceID: id, isAvailable: true, channelCount: channels, transportTag: tag)
        }
        let codec = mic(1, "USB audio CODEC", "usb")
        let webcam = mic(2, "HD Pro Webcam C920", "usb", channels: 2)
        let mac = mic(3, "MacBook Pro Microphone", "builtin")
        for inputs in [[codec, webcam, mac], [mac, codec, webcam], [webcam, mac, codec]] {
            XCTAssertEqual(MicrophoneDeviceService.benchmarkIndex("c920", in: inputs), inputs.firstIndex(of: webcam))
            XCTAssertEqual(MicrophoneDeviceService.benchmarkIndex("builtin", in: inputs), inputs.firstIndex(of: mac))
        }
        XCTAssertNil(MicrophoneDeviceService.benchmarkIndex("c920", in: [codec, mac]))
        XCTAssertNil(MicrophoneDeviceService.benchmarkIndex("builtin", in: [codec, webcam]))
        XCTAssertNil(MicrophoneDeviceService.benchmarkIndex("c920", in: [webcam, webcam, codec]))
        XCTAssertEqual(MicrophoneDeviceService.benchmarkIndex("0", in: [codec]), 0)
    }

    @MainActor
    func testPrioritySkipsUnavailableAndDuplicateInputs() {
        func mic(_ uid: String, _ id: UInt32, available: Bool = true) -> MicrophoneDeviceDescriptor {
            MicrophoneDeviceDescriptor(uid: uid, name: uid, deviceID: id, isAvailable: available, channelCount: 1)
        }
        let order = [mic("failed", 1), mic("primary", 2), mic("alias", 2),
                     mic("offline", 3, available: false), mic("next", 4), mic("last", 5)]
        XCTAssertEqual(BackupMicrophone.candidate(after: "primary", in: order), 4)
        XCTAssertNil(BackupMicrophone.candidate(after: "last", in: order))
        XCTAssertNil(BackupMicrophone.candidate(after: nil, in: order))
    }

    // Breadth-first traversal of BackupMicrophone.tla, using the production
    // selection at Release and checking the abstract verdict independently.
    @MainActor
    func testModel() {
        enum Primary: CaseIterable { case empty, silent, nearSilent, live, noisy, stalled }
        enum Backup: CaseIterable { case off, starting, silent, room, partial, dropped, late, complete }
        enum State: Hashable {
            case idle
            case recording(Primary, Backup, preview: Bool)
            case draining(Primary, Backup, Bool, preview: Bool)
            case delivered(Primary, Backup, Bool, preview: Bool)
        }
        var queue: [State] = [.idle]
        var visited = Set<State>()
        while !queue.isEmpty {
            let state = queue.removeFirst()
            guard visited.insert(state).inserted else { continue }
            switch state {
            case .idle:
                queue += [.recording(.empty, .off, preview: false), .recording(.empty, .starting, preview: false)]
            case let .recording(live, backup, preview):
                queue += [.idle, .recording(live, backup, preview: true)]
                queue += Primary.allCases.map { .recording($0, backup, preview: preview) }
                if backup == .starting {
                    queue += Backup.allCases.filter { $0 != .starting }.map { .recording(live, $0, preview: preview) }
                }
                var selected = false
                if backup != .off && backup != .starting {
                    let primary = CapturedPCM([live == .live || live == .noisy || live == .stalled ? 1 : 0])
                    let background = Array(repeating: Float(0.001), count: 3200)
                    let other = CapturedPCM(background + Array(repeating: backup == .room ? 0.001 : 0.3, count: 3200))
                    func stats(_ duration: Int, _ signal: Bool, drops: Int = 0) -> CaptureStats {
                        CaptureStats(sampleCount: duration * 16, durationMs: duration, callbacks: 50,
                                     dropped: drops, nonZeroCount: signal ? duration * 16 : 0)
                    }
                    var primaryStats = stats(live == .empty ? 0 : live == .stalled ? 1200 : 4000,
                                             live == .live || live == .noisy || live == .stalled)
                    if live == .nearSilent { primaryStats.nonZeroCount = 1 }
                    let result = BackupMicrophone.selectForDelivery(
                        primary: primary, stats: primaryStats, backup: other,
                        backupStats: stats(backup == .partial ? 3000 : 4000, backup != .silent, drops: backup == .dropped ? 1 : 0),
                        holdMs: 4000, openingLagMs: backup == .late ? 221 : 0
                    )
                    selected = result === other
                    XCTAssertEqual((selected ? primary : other).count, 0)
                    result.discard()
                }
                queue.append(.draining(live, backup, selected, preview: preview && !selected))
            case let .draining(live, backup, selected, preview):
                if selected {
                    XCTAssertFalse(preview)
                } else {
                    queue.append(.draining(live, backup, selected, preview: true))
                }
                XCTAssertEqual(selected, live != .live && live != .noisy && backup == .complete)
                if selected || (live != .empty && live != .silent && live != .nearSilent) {
                    queue.append(.delivered(live, backup, selected, preview: preview))
                }
                queue.append(.idle)
            case let .delivered(live, backup, selected, preview):
                XCTAssertTrue(selected || (live != .empty && live != .silent && live != .nearSilent))
                XCTAssertFalse(selected && (preview || backup != .complete))
                queue.append(.idle)
            }
        }
        XCTAssertEqual(visited.count, 239)
    }
}

private final class FakeLocalMicrophone: LocalMicrophone, @unchecked Sendable {
    struct Snapshot: Equatable {
        var stopCount: Int
        var suspendCount: Int
        var stopWasOnMainThread: [Bool]
    }

    private let device: AudioDeviceID
    private let onStop: @Sendable () -> Void
    private let lock = OSAllocatedUnfairLock(initialState: (running: false, stopCount: 0, suspendCount: 0, stopWasOnMainThread: [Bool]()))

    init(device: AudioDeviceID, onStop: @escaping @Sendable () -> Void = {}) {
        self.device = device
        self.onStop = onStop
    }

    var currentDevice: AudioDeviceID? { device }
    var running: Bool { lock.withLock { $0.running } }

    func prepare(device: AudioDeviceID) throws {}
    func matches(_ device: AudioDeviceID) -> Bool { self.device == device }
    func start(cancelled: () -> Bool) throws {
        guard !cancelled() else { throw CancellationError() }
        lock.withLock { $0.running = true }
    }
    func suspend() -> Bool {
        lock.withLock {
            $0.suspendCount += 1
            $0.running = false
        }
        return true
    }
    func stop() {
        let isMain = Thread.isMainThread
        let shouldFulfill = lock.withLock { state -> Bool in
            state.stopCount += 1
            state.stopWasOnMainThread.append(isMain)
            state.running = false
            return state.stopCount == 1
        }
        if shouldFulfill { onStop() }
    }

    func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(
                stopCount: $0.stopCount,
                suspendCount: $0.suspendCount,
                stopWasOnMainThread: $0.stopWasOnMainThread
            )
        }
    }
}
