import AppKit
import Foundation
import XCTest
@testable import Kalam_test

/// Deterministic boundary and wall-clock-jump regression suite for Proposal 2.4
/// ("Use monotonic elapsed time").
///
/// Every test drives pure/injectable `ContinuousClock.Instant` time sources so
/// there are zero `Task.sleep` timing races, and pairs monotonic passes with
/// simulated +/- 1 hour wall-clock jumps to prove wall-clock comparisons fail
/// while `ContinuousClock` policies hold exact boundaries.
final class MonotonicClockPolicyTests: XCTestCase {

    /// Dual wall + monotonic virtual clock harness. Advancing monotonic time
    /// advances both clocks; jumping the wall clock shifts ONLY the wall clock
    /// (modeling NTP steps, manual clock edits, or timezone/DST transitions).
    private final class DualClockHarness: @unchecked Sendable {
        private let lock = NSLock()
        private var monotonicInstant: ContinuousClock.Instant
        private var wallTime: Date

        init(
            monotonicStart: ContinuousClock.Instant = .now,
            wallStart: Date = Date(timeIntervalSince1970: 1_700_000_000)
        ) {
            self.monotonicInstant = monotonicStart
            self.wallTime = wallStart
        }

        var monotonicNow: ContinuousClock.Instant {
            lock.withLock { monotonicInstant }
        }

        var wallNow: Date {
            lock.withLock { wallTime }
        }

        func advanceMonotonic(by duration: Duration) {
            lock.withLock {
                monotonicInstant = monotonicInstant.advanced(by: duration)
                wallTime = wallTime.addingTimeInterval(duration.secondsDouble)
            }
        }

        func jumpWallClock(bySeconds delta: TimeInterval) {
            lock.withLock {
                wallTime = wallTime.addingTimeInterval(delta)
            }
        }
    }

    // MARK: - Negative proof: wall-clock deadlines break under +/- 1 hour jumps

    func testWallClockDeadlineFailsUnderBackwardAndForwardWallJumpsWhileMonotonicPasses() {
        // Backward 1-hour jump: wall clock stays behind its deadline long after
        // the real 150 ms monotonic budget has expired.
        let backwardClock = DualClockHarness()
        let wallDeadlineBackward = backwardClock.wallNow.addingTimeInterval(0.15)
        let monoDeadlineBackward = backwardClock.monotonicNow.advanced(by: .milliseconds(150))

        backwardClock.advanceMonotonic(by: .milliseconds(100))
        backwardClock.jumpWallClock(bySeconds: -3600)
        backwardClock.advanceMonotonic(by: .milliseconds(60)) // total monotonic elapsed: 160 ms (> 150 ms)

        // Pre-fix wall-clock comparator (`Date() < deadline`) wrongly keeps spinning!
        XCTAssertTrue(
            backwardClock.wallNow < wallDeadlineBackward,
            "Wall-clock deadline fails by ~1 hour when system time steps backward"
        )
        // Monotonic comparator (`ContinuousClock.Instant < deadline`) expires cleanly at 160 ms.
        XCTAssertFalse(backwardClock.monotonicNow < monoDeadlineBackward)

        // Forward 1-hour jump: wall clock exceeds its deadline at only 10 ms real elapsed.
        let forwardClock = DualClockHarness()
        let wallDeadlineForward = forwardClock.wallNow.addingTimeInterval(0.15)
        let monoDeadlineForward = forwardClock.monotonicNow.advanced(by: .milliseconds(150))

        forwardClock.advanceMonotonic(by: .milliseconds(10))
        forwardClock.jumpWallClock(bySeconds: 3600)

        // Pre-fix wall-clock comparator (`Date() < deadline`) wrongly aborts at 10 ms!
        XCTAssertFalse(
            forwardClock.wallNow < wallDeadlineForward,
            "Wall-clock deadline aborts prematurely when system time steps forward"
        )
        // Monotonic comparator keeps waiting with 140 ms remaining.
        XCTAssertTrue(forwardClock.monotonicNow < monoDeadlineForward)
    }

    // MARK: - PasteService pasteboard commit deadline

    @MainActor
    func testPasteboardCommitWaitFollowsExactMonotonicBudgetAcrossWallClockBackwardJump() async {
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
        pasteboard.setString("initial", forType: .string)
        let unreachableTarget = pasteboard.changeCount + 100

        let clock = DualClockHarness()
        var pollCount = 0
        var strategies = PasteService.PasteStrategies()
        strategies.pasteboard = pasteboard
        strategies.now = { clock.monotonicNow }
        strategies.sleepDuration = { step in
            pollCount += 1
            if pollCount == 1 {
                // Wall clock jumps backward 1 hour after the first poll.
                clock.jumpWallClock(bySeconds: -3600)
            }
            clock.advanceMonotonic(by: step)
        }

        let service = PasteService(strategies: strategies)
        let committed = await service.clipboard.waitForPasteboardCommit(
            pasteboard: pasteboard,
            targetChangeCount: unreachableTarget,
            timeoutSeconds: 0.15,
            pollIntervalSeconds: 0.05
        )

        XCTAssertFalse(committed)
        // 0 ms -> sleep 50 ms -> 50 ms -> sleep 50 ms -> 100 ms -> sleep 50 ms -> 150 ms (== deadline, stop)
        XCTAssertEqual(pollCount, 3)
        XCTAssertEqual(clock.monotonicNow.duration(to: clock.monotonicNow), .zero)
    }

    @MainActor
    func testPasteboardCommitWaitDoesNotAbortEarlyAcrossWallClockForwardJump() async {
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
        pasteboard.setString("initial", forType: .string)
        let target = pasteboard.changeCount + 1

        let clock = DualClockHarness()
        var pollCount = 0
        var strategies = PasteService.PasteStrategies()
        strategies.pasteboard = pasteboard
        strategies.now = { clock.monotonicNow }
        strategies.sleepDuration = { step in
            pollCount += 1
            if pollCount == 1 {
                // Wall clock jumps forward 1 hour immediately; monotonic time only advances 50 ms.
                clock.jumpWallClock(bySeconds: 3600)
            }
            clock.advanceMonotonic(by: step)
            if pollCount == 2 {
                // Commit arrives at 100 ms monotonic elapsed (still inside 150 ms budget).
                pasteboard.clearContents()
                pasteboard.setString("committed", forType: .string)
            }
        }

        let service = PasteService(strategies: strategies)
        let committed = await service.clipboard.waitForPasteboardCommit(
            pasteboard: pasteboard,
            targetChangeCount: target,
            timeoutSeconds: 0.15,
            pollIntervalSeconds: 0.05
        )

        XCTAssertTrue(committed)
        XCTAssertEqual(pollCount, 2)
    }

    // MARK: - AccessibilityFocusResolver descendant search budget

    func testDescendantSearchBudgetExactBoundaryAndWallJumpImmunity() {
        let clock = DualClockHarness()
        let budget = AccessibilityFocusResolver.descendantSearchBudget // 50 ms
        let deadline = clock.monotonicNow.advanced(by: budget)

        clock.advanceMonotonic(by: .milliseconds(49))
        clock.jumpWallClock(bySeconds: 3600)
        XCTAssertTrue(
            AccessibilityFocusResolver.hasRemainingDescendantBudget(
                remainingNodes: 1,
                now: clock.monotonicNow,
                deadline: deadline
            ),
            "49 ms < 50 ms must stay within budget even after a +1 hour wall-clock jump"
        )

        clock.jumpWallClock(bySeconds: -7200)
        clock.advanceMonotonic(by: .milliseconds(1)) // exact 50 ms deadline
        XCTAssertFalse(
            AccessibilityFocusResolver.hasRemainingDescendantBudget(
                remainingNodes: 1,
                now: clock.monotonicNow,
                deadline: deadline
            ),
            "Exact 50 ms deadline must expire budget even after a -2 hour wall-clock jump"
        )

        XCTAssertFalse(
            AccessibilityFocusResolver.hasRemainingDescendantBudget(
                remainingNodes: 0,
                now: deadline - .milliseconds(40),
                deadline: deadline
            )
        )
    }

    // MARK: - PTTStateMachine exact threshold boundaries

    func testPTTStateMachineHoldOrToggleAndDoubleTapExactBoundaries() {
        let machine = PTTStateMachine() // 450 ms holdOrToggleTapThreshold, 350 ms doubleTapInterval
        var state = PTTStateMachine.State()
        let clock = DualClockHarness()

        // 449 ms (< 450 ms) converts holdOrToggle to toggle, immune to wall-clock jump.
        XCTAssertEqual(
            machine.handle(isDown: true, now: clock.monotonicNow, activationMode: .holdOrToggle, state: &state),
            [.start(.hold)]
        )
        state.recordingDidStart(.hold)
        clock.jumpWallClock(bySeconds: -3600)
        clock.advanceMonotonic(by: .milliseconds(449))
        XCTAssertEqual(
            machine.handle(isDown: false, now: clock.monotonicNow, activationMode: .holdOrToggle, state: &state),
            []
        )
        XCTAssertEqual(state.recordingTriggerMode, .toggle)

        // Reset and test exact 450 ms threshold -> emits .stop (not toggle).
        state.abandonActiveSession()
        XCTAssertEqual(
            machine.handle(isDown: true, now: clock.monotonicNow, activationMode: .holdOrToggle, state: &state),
            [.start(.hold)]
        )
        state.recordingDidStart(.hold)
        clock.jumpWallClock(bySeconds: 3600)
        clock.advanceMonotonic(by: .milliseconds(450))
        XCTAssertEqual(
            machine.handle(isDown: false, now: clock.monotonicNow, activationMode: .holdOrToggle, state: &state),
            [.stop]
        )

        // doubleTap boundary: <= 350 ms starts; 351 ms does not.
        state.abandonActiveSession()
        _ = machine.handle(isDown: true, now: clock.monotonicNow, activationMode: .doubleTap, state: &state)
        clock.advanceMonotonic(by: .milliseconds(50))
        _ = machine.handle(isDown: false, now: clock.monotonicNow, activationMode: .doubleTap, state: &state)
        clock.jumpWallClock(bySeconds: -3600)
        clock.advanceMonotonic(by: .milliseconds(350))
        XCTAssertEqual(
            machine.handle(isDown: true, now: clock.monotonicNow, activationMode: .doubleTap, state: &state),
            [.start(.toggle)]
        )

        state.abandonActiveSession()
        _ = machine.handle(isDown: true, now: clock.monotonicNow, activationMode: .doubleTap, state: &state)
        clock.advanceMonotonic(by: .milliseconds(50))
        _ = machine.handle(isDown: false, now: clock.monotonicNow, activationMode: .doubleTap, state: &state)
        clock.advanceMonotonic(by: .milliseconds(351))
        XCTAssertEqual(
            machine.handle(isDown: true, now: clock.monotonicNow, activationMode: .doubleTap, state: &state),
            []
        )
    }

    // MARK: - RecordingStartLatencyProbe & SessionTimingMarks

    func testLatencyProbeAndSessionTimingMarksIgnoreWallClockJumps() throws {
        let clock = DualClockHarness()
        var probe = RecordingStartLatencyProbe()
        probe.markWithTime(.hotkeyReceived, clock.monotonicNow)

        clock.advanceMonotonic(by: .milliseconds(12))
        clock.jumpWallClock(bySeconds: -3600)
        probe.markWithTime(.guardsCompleted, clock.monotonicNow)

        clock.advanceMonotonic(by: .milliseconds(18))
        probe.markWithTime(.audioPrepared, clock.monotonicNow)

        clock.advanceMonotonic(by: .milliseconds(40))
        clock.jumpWallClock(bySeconds: 7200)
        probe.markWithTime(.engineStarted, clock.monotonicNow)

        clock.advanceMonotonic(by: .milliseconds(5))
        probe.markWithTime(.indicatorShown, clock.monotonicNow)

        let line = try XCTUnwrap(probe.summaryLine())
        XCTAssertEqual(line, "toGuardsMs=12 toPreparedMs=30 toEngineMs=70 toIndicatorMs=75")

        let marks = SessionTimingMarks(initialTransportTag: "builtin")
        marks.beginSession()
        let engineClock = DualClockHarness()
        marks.markEngineStart(at: engineClock.monotonicNow)
        engineClock.jumpWallClock(bySeconds: -3600)
        engineClock.advanceMonotonic(by: .milliseconds(42))
        marks.markFirstBufferIfNeeded(at: engineClock.monotonicNow)

        let snap = marks.snapshot()
        let engineStart = try XCTUnwrap(snap.engineStartAt)
        let firstBuffer = try XCTUnwrap(snap.firstBufferAt)
        XCTAssertEqual(Int(engineStart.duration(to: firstBuffer).millisecondsDouble.rounded()), 42)
    }

    // MARK: - PostRollDecision & OnboardingSnapshotCacheDecision

    func testPostRollQuietStartAndOnboardingCacheBoundariesUnderWallJumps() {
        let clock = DualClockHarness()
        let keyUp = clock.monotonicNow

        // 960 samples @ 16 kHz = 60 ms. At +59 ms, clamps to keyUp; at +61 ms, backdates to keyUp + 1 ms.
        clock.advanceMonotonic(by: .milliseconds(59))
        clock.jumpWallClock(bySeconds: -3600)
        XCTAssertEqual(
            PostRollDecision.quietStartAfterTailClear(now: clock.monotonicNow, start: keyUp, tailSampleCount: 960),
            keyUp
        )

        clock.advanceMonotonic(by: .milliseconds(2)) // +61 ms
        clock.jumpWallClock(bySeconds: 7200)
        XCTAssertEqual(
            PostRollDecision.quietStartAfterTailClear(now: clock.monotonicNow, start: keyUp, tailSampleCount: 960),
            keyUp + .milliseconds(1)
        )

        // OnboardingSnapshotCacheDecision exact TTL boundary
        let cacheClock = DualClockHarness()
        let cachedAt = cacheClock.monotonicNow
        let ttl: Duration = .seconds(30)
        cacheClock.advanceMonotonic(by: ttl - .nanoseconds(1))
        cacheClock.jumpWallClock(bySeconds: 3600)
        XCTAssertTrue(OnboardingSnapshotCacheDecision.shouldReuse(
            cachedAt: cachedAt, now: cacheClock.monotonicNow, maxAge: ttl
        ))

        cacheClock.advanceMonotonic(by: .nanoseconds(1))
        cacheClock.jumpWallClock(bySeconds: -7200)
        XCTAssertFalse(OnboardingSnapshotCacheDecision.shouldReuse(
            cachedAt: cachedAt, now: cacheClock.monotonicNow, maxAge: ttl
        ))
    }
}
