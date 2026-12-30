import AVFoundation
import XCTest
@testable import Kalam_test

/// Pins the bounded-start policy (engine-start freeze hardening): deadline
/// value, outcome classification precedence, and the self-clean contract.
/// Pure types — no AVFoundation, no engine, fully headless.
final class AudioStartPolicyTests: XCTestCase {
    // PrimaryReadiness.tla. Two USB primaries, one outstanding cleanup bit.
    @MainActor
    func testPrimaryReadinessReachability() {
        enum Phase { case idle, starting, recording, rescued }
        enum Backup { case off, starting, running, stalled, late, dropped, failed }
        struct State: Hashable {
            var phase = Phase.idle
            var backup = Backup.off
            var stale = false
            var device: String?
            var latched: String?
            var hal = false
        }
        var queue = [State()]
        var seen = Set(queue)
        var index = 0
        while index < queue.count {
            let s = queue[index]
            index += 1
            func visit(_ move: (inout State) -> Void) {
                var next = s
                move(&next)
                if seen.insert(next).inserted { queue.append(next) }
            }
            let requested = s.backup != .off
            if s.stale { visit { $0.stale = false } }
            if s.phase == .idle {
                XCTAssertFalse(requested)
                for uid in ["A", "B"] {
                    let mic = MicrophoneDeviceDescriptor(uid: uid, name: uid, deviceID: 7,
                        isAvailable: true, channelCount: 2, transportTag: "usb")
                    for request in [false, true] {
                        visit {
                            $0.device = uid
                            $0.phase = .starting
                            $0.backup = request ? .starting : .off
                            $0.hal = request && BackupMicrophone.rawPrimary(mic, stalledUID: s.latched) != nil
                        }
                    }
                }
                continue
            }
            XCTAssertEqual(s.hal, requested && s.device == s.latched)
            if s.phase == .rescued { XCTAssertEqual(s.backup, .running) }
            if s.backup == .starting {
                for outcome in [Backup.running, .failed, .late, .dropped] { visit { $0.backup = outcome } }
            }
            if s.phase == .starting {
                visit { $0.phase = .recording }
                let callbacks = BackupMicrophone.eligibleCallbacks(
                    openingLagMs: s.backup == .late ? 221 : 220,
                    usable: [.late, .running].contains(s.backup) ? 1 : 0
                )
                XCTAssertEqual(callbacks > 0, s.backup == .running)
                if callbacks > 0 {
                    visit { $0.backup = .stalled }
                    visit { $0.phase = .rescued }
                    visit { $0.phase = .rescued; $0.stale = true }
                }
            }
            for shortfall in [false, true] {
                visit {
                    $0 = State()
                    $0.latched = requested && (shortfall || s.latched == s.device) ? s.device : nil
                    $0.stale = s.stale || (requested && s.backup != .failed)
                }
            }
        }
        XCTAssertEqual(seen.count, 186)
    }


    // MARK: - Classification

    func testClassifyStarted() {
        // A completed attempt inside the budget that neither threw nor was
        // abandoned is a committed start.
        XCTAssertEqual(AudioStartPolicy.classify(elapsedMs: 40, didThrow: false, wasAbandoned: false),
                       .started)
        // Just under the deadline still counts as started.
        XCTAssertEqual(AudioStartPolicy.classify(elapsedMs: AudioStartPolicy.timeoutMs - 1, didThrow: false, wasAbandoned: false),
                       .started)
    }

    func testClassifyFailsOnThrow() {
        // A thrown error (device gone, permission, bind failure) is a failure
        // even when it returned quickly.
        XCTAssertEqual(AudioStartPolicy.classify(elapsedMs: 50, didThrow: true, wasAbandoned: false),
                       .failed)
    }

    func testClassifyTimeoutAtAndBeyondDeadline() {
        // Exactly at the deadline the attempt is treated as timed out — the
        // boundary belongs to the deadline branch, not to success.
        XCTAssertEqual(AudioStartPolicy.classify(elapsedMs: AudioStartPolicy.timeoutMs, didThrow: false, wasAbandoned: false),
                       .timedOut)
        XCTAssertEqual(AudioStartPolicy.classify(elapsedMs: AudioStartPolicy.timeoutMs + 5000, didThrow: false, wasAbandoned: false),
                       .timedOut)
    }

    func testAbandonmentWinsOverEveryOtherOutcome() {
        // Precedence contract: if the press was abandoned, the outcome is
        // superseded REGARDLESS of how the attempt ended — a late-successful
        // engine start must never be classified as committable, and a late
        // failure must not be double-reported.
        XCTAssertEqual(AudioStartPolicy.classify(elapsedMs: 10, didThrow: false, wasAbandoned: true),
                       .superseded)
        XCTAssertEqual(AudioStartPolicy.classify(elapsedMs: 10, didThrow: true, wasAbandoned: true),
                       .superseded)
        XCTAssertEqual(AudioStartPolicy.classify(elapsedMs: AudioStartPolicy.timeoutMs + 1000, didThrow: false, wasAbandoned: true),
                       .superseded)
        XCTAssertEqual(AudioStartPolicy.classify(elapsedMs: AudioStartPolicy.timeoutMs + 1000, didThrow: true, wasAbandoned: true),
                       .superseded)
    }

    // MARK: - Self-clean contract

    func testSelfCleanOnlyWhenAbandoned() {
        // Abandoned attempts always clean up (engine stop + graph
        // invalidation) — a late-starting engine must never run unattended.
        XCTAssertTrue(AudioStartPolicy.shouldSelfClean(wasAbandoned: true))
        // Normal completions own their engine state through the regular
        // lifecycle (commit or error path) — no extra cleanup.
        XCTAssertFalse(AudioStartPolicy.shouldSelfClean(wasAbandoned: false))
    }

    @MainActor
    func testOldDeadlineCannotAbandonLaterStart() async {
        let recorder = AudioRecorder()
        let first = ControlledAudioStart(released: true)
        let firstOutcome = await recorder.startCollectingBounded(deadline: .now + .seconds(10), operations: first.operations) { true }
        XCTAssertEqual(firstOutcome, .started)

        let second = ControlledAudioStart()
        let task = Task { @MainActor in
            await recorder.startCollectingBounded(deadline: .now + .seconds(10), operations: second.operations) { true }
        }
        await fulfillment(of: [second.entered], timeout: 2)
        first.fireDeadline()
        second.release.signal()
        let secondOutcome = await task.value
        XCTAssertEqual(secondOutcome, .started)
        XCTAssertEqual(first.discards, 0)
        XCTAssertEqual(second.discards, 0)
        XCTAssertFalse(recorder.isStartInFlight)
    }

    @MainActor
    func testHardwareSuccessAfterDeadlineDiscardsBeforeNextStart() async {
        let recorder = AudioRecorder()
        let start = ControlledAudioStart()
        let task = Task { @MainActor in
            await recorder.startCollectingBounded(deadline: .now + .seconds(10), operations: start.operations) {
                XCTFail("A timed-out attempt must never commit")
                return true
            }
        }
        await fulfillment(of: [start.entered], timeout: 2)
        start.fireDeadline()
        let outcome = await task.value
        XCTAssertEqual(outcome, .timedOut)
        XCTAssertTrue(recorder.isStartInFlight)
        start.release.signal()
        let slotAvailable = await recorder.waitForStartSlot(until: .now + .seconds(2))
        XCTAssertTrue(slotAvailable)
        XCTAssertEqual(start.discards, 1)
    }

    @MainActor
    func testHardwareReturningAfterElapsedDeadlineIsDiscardedBeforeTimerRuns() async {
        let recorder = AudioRecorder()
        let start = ControlledAudioStart(released: true)
        let deadline = ContinuousClock.now + .seconds(10)
        var operations = start.operations
        operations.now = { deadline + .milliseconds(1) }
        let outcome = await recorder.startCollectingBounded(deadline: deadline, operations: operations) {
            XCTFail("Hardware success after the deadline cannot commit")
            return true
        }
        XCTAssertEqual(outcome, .timedOut)
        let slotAvailable = await recorder.waitForStartSlot(until: .now + .seconds(2))
        XCTAssertTrue(slotAvailable)
        XCTAssertEqual(start.discards, 1)
    }

    @MainActor
    func testUnacceptedHardwareStartIsDiscarded() async {
        let recorder = AudioRecorder()
        let start = ControlledAudioStart(released: true)
        let outcome = await recorder.startCollectingBounded(deadline: .now + .seconds(10), operations: start.operations) { false }
        XCTAssertEqual(outcome, .superseded)
        let slotAvailable = await recorder.waitForStartSlot(until: .now + .seconds(2))
        XCTAssertTrue(slotAvailable)
        XCTAssertEqual(start.discards, 1)
    }

    @MainActor
    func testFailedSecondStartLeavesPriorTranscriptSessionAndTarget() async {
        let recorder = AudioRecorder()
        let first = ControlledAudioStart(released: true)
        var session: SessionID?
        var target: Int?
        let firstOutcome = await recorder.startCollectingBounded(deadline: .now + .seconds(10), operations: first.operations) {
            session = SessionID()
            target = 11
            return true
        }
        XCTAssertEqual(firstOutcome, .started)
        let pendingTranscript = session

        let second = ControlledAudioStart(released: true, fails: true)
        let secondOutcome = await recorder.startCollectingBounded(deadline: .now + .seconds(10), operations: second.operations) {
            XCTFail("A failed start cannot promote its destination")
            session = SessionID()
            target = 22
            return true
        }
        XCTAssertEqual(secondOutcome, .failed)
        let slotAvailable = await recorder.waitForStartSlot(until: .now + .seconds(2))
        XCTAssertTrue(slotAvailable)
        XCTAssertEqual(second.discards, 1)
        XCTAssertNotNil(pendingTranscript)
        XCTAssertEqual(session, pendingTranscript)
        XCTAssertEqual(target, 11)
    }

    @MainActor
    func testPreparationOwnsGraphUntilReturnEvenAfterCancellation() async {
        let recorder = AudioRecorder()
        let gate = ControlledAudioStart()
        let preparation = Task { @MainActor in
            await recorder.prepareStoppedGraph(validate: { true }) {
                XCTAssertFalse(Thread.isMainThread)
                gate.entered.fulfill()
                XCTAssertEqual(gate.release.wait(timeout: .now() + 3), .success)
            }
        }
        await fulfillment(of: [gate.entered], timeout: 2)
        preparation.cancel()
        XCTAssertTrue(recorder.engineIsBusy)
        let expired = await recorder.waitForStartSlot(until: .now)
        XCTAssertFalse(expired)
        let blocked = await recorder.startCollectingBounded(
            deadline: .now + .seconds(2), operations: ControlledAudioStart(released: true).operations
        ) { XCTFail("Overlapping start committed"); return true }
        XCTAssertEqual(blocked, .timedOut)
        let waiting = Task { @MainActor in await recorder.waitForStartSlot(until: .now + .seconds(2)) }
        waiting.cancel()
        let cancelled = await waiting.value
        XCTAssertFalse(cancelled)
        gate.release.signal()
        let available = await recorder.waitForStartSlot(until: .now + .seconds(2))
        XCTAssertTrue(available)
        await preparation.value
        let next = ControlledAudioStart(released: true)
        let result = await recorder.startCollectingBounded(
            deadline: .now + .seconds(2), operations: next.operations
        ) { true }
        XCTAssertEqual(result, .started)
    }

    @MainActor
    func testPressDuringValidationSkipsPreparation() async {
        let recorder = AudioRecorder()
        let gate = ControlledAudioStart()
        let work = Task { @MainActor in
            await recorder.prepareStoppedGraph(validate: {
                gate.entered.fulfill()
                return gate.release.wait(timeout: .now() + 3) == .success
            }, prepare: { XCTFail("Cancelled preparation ran") })
        }
        await fulfillment(of: [gate.entered], timeout: 2)
        work.cancel()
        gate.release.signal()
        await work.value
        XCTAssertFalse(recorder.engineIsBusy)
        await recorder.prepareStoppedGraph(validate: { false }, prepare: { XCTFail("Invalid route prepared") })
        XCTAssertFalse(recorder.engineIsBusy)
    }

    func testPrepareAfterDeliverySkipsBluetoothTransport() {
        XCTAssertTrue(AudioRecorder.shouldPrepareAfterDelivery(transportTag: "builtin"))
        XCTAssertTrue(AudioRecorder.shouldPrepareAfterDelivery(transportTag: "usb"))
        XCTAssertFalse(AudioRecorder.shouldPrepareAfterDelivery(transportTag: "bluetooth"))
    }

    @MainActor
    func testBackupBlockedThroughReleaseCannotOwnNextPrimaryPress() async {
        for fails in [true, false] {
            let gate = ControlledAudioStart(fails: fails)
            let backup = BackupMicrophone(device: 42, deadline: .now + .seconds(5),
                                          maxSamples: nil, operations: gate.operations)
            await fulfillment(of: [gate.entered], timeout: 2)
            XCTAssertNil(backup.finish())
            XCTAssertTrue(backup.recorder.engineIsBusy)
            let primary = AudioRecorder()
            let outcome = await primary.startCollectingBounded(
                deadline: .now + .seconds(2), operations: ControlledAudioStart(released: true).operations
            ) { true }
            XCTAssertEqual(outcome, .started)
            XCTAssertTrue(backup.recorder.engineIsBusy)
            gate.release.signal()
            let cleaned = await backup.recorder.waitForStartSlot(until: .now + .seconds(2))
            XCTAssertTrue(cleaned)
            XCTAssertEqual(gate.discards, 1)
            XCTAssertNil(backup.finish())
        }
    }

    @MainActor
    func testBackupStartsWhilePrimaryIsOpeningAndCannotDelayCommit() async {
        let primary = ControlledAudioStart()
        let secondary = ControlledAudioStart()
        let recorder = AudioRecorder()
        let capture = Task { @MainActor in
            await BackupMicrophone.startCapture(
                primary: recorder, device: 1, alternate: 2, deadline: .now + .seconds(10),
                primaryOperations: primary.operations, backupOperations: secondary.operations
            ) { _ in true }
        }
        await fulfillment(of: [primary.entered, secondary.entered], timeout: 1)
        primary.release.signal()
        let (outcome, backup) = await capture.value
        XCTAssertEqual(outcome, .started)
        XCTAssertFalse(recorder.engineIsBusy)
        XCTAssertEqual(backup?.recorder.engineIsBusy, true)
        backup?.discard()
        secondary.release.signal()
        let idle = await backup?.recorder.waitForStartSlot(until: .now + .seconds(2))
        XCTAssertEqual(idle, true)
    }

    @MainActor
    func testFailedPrimaryAbandonsParallelBackupBeforeItUnblocks() async {
        let primary = ControlledAudioStart(fails: true)
        let secondary = ControlledAudioStart()
        let capture = Task { @MainActor in
            await BackupMicrophone.startCapture(
                primary: AudioRecorder(), device: 1, alternate: 2, deadline: .now + .seconds(10),
                primaryOperations: primary.operations, backupOperations: secondary.operations
            ) { _ in XCTFail("Failed primary committed"); return true }
        }
        await fulfillment(of: [primary.entered, secondary.entered], timeout: 2)
        primary.release.signal()
        let (outcome, backup) = await capture.value
        XCTAssertEqual(outcome, .failed)
        XCTAssertNil(backup)
        XCTAssertEqual(secondary.discards, 0)
        secondary.release.signal()
        await fulfillment(of: [secondary.cleaned], timeout: 2)
        XCTAssertEqual(secondary.discards, 1)
    }

    @MainActor
    func testColdDeadlineCanCommitOnlyAnAlreadyStreamingBackup() async throws {
        for (elapsed, accepted) in [(50, true), (50, false), (0, false), (500, false)] {
            let streaming = elapsed == 50
            let blocked = ControlledAudioStart()
            let primary = AudioRecorder()
            let alternate = AudioRecorder()
            alternate.beginCollectingForTesting()
            if elapsed > 0 {
                let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800))
                buffer.frameLength = 800
                buffer.floatChannelData![0].update(repeating: 0.25, count: 800)
                defer { buffer.floatChannelData![0].update(repeating: 0, count: 800) }
                XCTAssertTrue(alternate.process(buffer: buffer))
            }
            let candidate = BackupMicrophone(synthetic: alternate)
            let first = alternate.lastSessionTiming.firstBufferAt ?? .now
            let deadline = first + .seconds(10)
            var operations = blocked.operations
            operations.now = { first + .milliseconds(elapsed) }
            var commits = 0
            let capture = Task { @MainActor in
                await BackupMicrophone.startCapture(
                    primary: primary, device: nil, alternate: 2, deadline: deadline,
                    primaryOperations: operations, makeBackup: { candidate }
                ) { recorder in
                    commits += 1
                    XCTAssertTrue(recorder === alternate)
                    return accepted
                }
            }
            await fulfillment(of: [blocked.entered], timeout: 2)
            blocked.fireDeadline()
            let (outcome, spare) = await capture.value
            XCTAssertEqual(outcome, accepted ? .started : streaming ? .superseded : .timedOut)
            XCTAssertEqual(commits, streaming ? 1 : 0)
            XCTAssertNil(spare)
            candidate.discard()
            blocked.release.signal()
            await fulfillment(of: [blocked.cleaned], timeout: 2)
            XCTAssertEqual(blocked.discards, 1)
            XCTAssertEqual(alternate.hasBufferedAudioForTesting, accepted)
            alternate.discardBufferedCapture()
        }
    }

    // MARK: - Deadline sanity

    func testTimeoutCoversWorstObservedStartsWithMargin() {
        // The deadline must sit well above the worst measured engine start
        // (Bluetooth ~450 ms — the same budget MicStallMonitor.graceMs covers)
        // so slow-but-healthy devices never trip it, yet low enough that a
        // wedged HAL feels like an error, not a hang.
        XCTAssertGreaterThan(AudioStartPolicy.timeoutMs, 450 * 2,
                             "deadline must exceed worst observed Bluetooth start with margin")
        XCTAssertLessThan(AudioStartPolicy.timeoutMs, 5000,
                          "deadline must keep the perceived hang under a few seconds")
    }

    func testInFlightWaitPollIsSubFrame() {
        // Supersede-wait polling must be imperceptible.
        XCTAssertLessThan(AudioStartPolicy.inFlightWaitPollMs, 100)
        XCTAssertGreaterThan(AudioStartPolicy.inFlightWaitPollMs, 0)
    }
}

final class ControlledAudioStart: @unchecked Sendable {
    let entered = XCTestExpectation(description: "engine start entered")
    let cleaned = XCTestExpectation(description: "worker discarded")
    let release = DispatchSemaphore(value: 0)
    private let fails: Bool
    private let lock = NSLock()
    private var deadline: (@Sendable () -> Void)?
    private var discardCount = 0

    init(released: Bool = false, fails: Bool = false) {
        self.fails = fails
        if released { release.signal() }
    }

    var discards: Int { lock.withLock { discardCount } }

    var operations: AudioRecorder.StartOperations {
        AudioRecorder.StartOperations(
            start: { [self] in
                entered.fulfill()
                guard release.wait(timeout: .now() + 5) == .success, !fails else {
                    throw AudioRecorderError.invalidInputFormat
                }
            },
            discard: { [self] in lock.withLock { discardCount += 1 }; cleaned.fulfill() },
            scheduleDeadline: { [self] fire in lock.withLock { deadline = fire } }
        )
    }

    func fireDeadline() {
        let fire = lock.withLock { deadline }
        fire?()
    }
}
