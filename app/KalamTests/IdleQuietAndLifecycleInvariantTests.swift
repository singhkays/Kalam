import XCTest
import os
@testable import Kalam_test

@MainActor
final class IdleQuietAndLifecycleInvariantTests: XCTestCase {
    func testWatchdogCountsTimeBeforeItsFirstScheduledTurn() async throws {
        let start = ContinuousClock.now
        let time = OSAllocatedUnfairLock(initialState: start)
        let clock = SessionClock(now: { time.withLock { $0 } }, sleepUntil: { deadline in
            try Task.checkCancellation()
            if deadline > time.withLock({ $0 }) { throw CancellationError() }
        })
        let runtime = DictationRuntime(overlay: DictationOverlayController(clock: clock))
        _ = runtime.beginDictationForTesting(phase: .transcribing)
        let watchdog = try XCTUnwrap(runtime.overlayWatchdogForTesting)
        // No transcription task owns this session. Simulate a busy main actor.
        time.withLock { $0 += .seconds(10) }
        await watchdog.value
        XCTAssertEqual(runtime.dictationStateForTesting, .idle)
        XCTAssertNil(runtime.overlayWatchdogForTesting)
    }

    func testLateAutoHideUsesTheOriginalPresentationDeadline() async {
        let start = ContinuousClock.now
        let time = OSAllocatedUnfairLock(initialState: start)
        let scheduled = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
        let armed = expectation(description: "Scheduled hide")
        let clock = SessionClock(now: { time.withLock { $0 } }, sleepUntil: { deadline in
            let first = scheduled.withLock {
                guard $0 == nil else { return false }
                $0 = deadline
                return true
            }
            if first { armed.fulfill() }
            throw CancellationError()
        })
        let overlay = DictationOverlayController(clock: clock)
        overlay.showInfoAndAutoHide("Fixture")
        // The main actor can't start its timer until after the dwell interval.
        time.withLock { $0 += .milliseconds(400) }
        await fulfillment(of: [armed], timeout: 3)
        XCTAssertEqual(scheduled.withLock { $0 }, start + .milliseconds(950))
        overlay.hide()
    }

    func testNewPressResetsElapsedBeforeFirstTimerTick() {
        let state = IndicatorPresentationState()
        state.publishElapsed("02:35")
        var starting = IndicatorPresentationState.Presentation()
        starting.isStarting = true
        state.publish(presentation: starting, session: .init())
        XCTAssertEqual(state.elapsed, "00:00")
    }


    private func waitUntil(
        timeoutSeconds: TimeInterval = 1.5,
        condition: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    func testIndicatorPresentationStatePauseAndResetToIdle() {
        let state = IndicatorPresentationState()
        XCTAssertFalse(state.isVisible)
        XCTAssertFalse(state.isAnimating)

        var presentation = IndicatorPresentationState.Presentation()
        presentation.message = "Transcribing…"
        presentation.canonicalState = .transcribing
        state.publish(
            presentation: presentation,
            session: IndicatorPresentationState.Session(style: .whisper, reduceMotion: false)
        )
        let revAfterPublish = state.revision
        XCTAssertTrue(state.isVisible)
        XCTAssertTrue(state.isAnimating)

        // Pausing animations during fade-out preserves text/visibility and does not count as a state transition.
        state.pauseAnimations()
        XCTAssertTrue(state.isVisible)
        XCTAssertFalse(state.isAnimating)
        XCTAssertEqual(state.revision, revAfterPublish)

        state.publishElapsed("00:09")
        state.waveform.ingest(samples: [0.5, -0.5, 0.5, -0.5], active: true)
        XCTAssertFalse(state.waveform.envelope.history.isEmpty)

        // Resetting to idle unmounts surfaces, resets timers/waveform, and bumps revision once.
        state.resetToIdle()
        XCTAssertFalse(state.isVisible)
        XCTAssertFalse(state.isAnimating)
        XCTAssertNil(state.presentation.canonicalState)
        XCTAssertFalse(state.presentation.isRecording)
        XCTAssertFalse(state.presentation.showsTranscribingLabel)
        XCTAssertEqual(state.presentation.message, "")
        XCTAssertEqual(state.elapsed, "00:00")
        XCTAssertTrue(state.waveform.envelope.history.isEmpty)
        XCTAssertEqual(state.revision, revAfterPublish + 1)

        // Second resetToIdle is a no-op.
        state.resetToIdle()
        XCTAssertEqual(state.revision, revAfterPublish + 1)
    }

    func testHideFromTranscribingPausesImmediatelyAndResetsToIdleAfterFade() async {
        let controller = DictationOverlayController()
        controller.prewarm()
        controller.showTranscribing()

        let state = controller.presentationStateForTesting
        XCTAssertTrue(state.isVisible)
        XCTAssertTrue(state.isAnimating)
        XCTAssertEqual(state.presentation.canonicalState, .transcribing)
        XCTAssertNotNil(IndicatorTokens.ringPeriod(style: state.session.style, canonicalState: state.presentation.canonicalState))

        controller.hide()
        XCTAssertFalse(state.isAnimating, "TimelineView must pause immediately on hide()")

        let didSettle = await waitUntil {
            !state.isVisible && !controller.isWindowVisibleForTesting
        }
        XCTAssertTrue(didSettle, "Overlay should order out and reset to idle after fade")
        XCTAssertFalse(state.isVisible)
        XCTAssertFalse(state.isAnimating)
        XCTAssertNil(state.presentation.canonicalState)
        XCTAssertFalse(state.presentation.showsTranscribingLabel)
        XCTAssertFalse(state.presentation.isRecording)
        XCTAssertNil(IndicatorTokens.ringPeriod(style: state.session.style, canonicalState: state.presentation.canonicalState))
    }

    func testHideFromRecordingResetsToIdle() async {
        let controller = DictationOverlayController()
        controller.prewarm()
        controller.showRecording(isHoldMode: true)

        let state = controller.presentationStateForTesting
        XCTAssertTrue(state.isVisible)
        XCTAssertTrue(state.isAnimating)
        XCTAssertTrue(state.presentation.isRecording)

        controller.hide()
        XCTAssertFalse(state.isAnimating)

        let didSettle = await waitUntil {
            !state.isVisible && !controller.isWindowVisibleForTesting
        }
        XCTAssertTrue(didSettle, "Recording overlay should reset to idle after hide fade")
        XCTAssertFalse(state.isVisible)
        XCTAssertFalse(state.isAnimating)
        XCTAssertFalse(state.presentation.isRecording)
        XCTAssertNil(state.presentation.canonicalState)
    }

    func testRapidReShowDuringFadeOutPreventsStaleHideCompletion() async {
        let controller = DictationOverlayController()
        controller.prewarm()
        controller.showTranscribing()

        let state = controller.presentationStateForTesting
        XCTAssertTrue(controller.isWindowVisibleForTesting)

        // Start 0.18s fade-out, then immediately re-show recording before fade completes.
        controller.hide()
        controller.showRecording(isHoldMode: true)

        // Wait past the 0.18s fade duration so the stale completion callback has run.
        let deadline = Date().addingTimeInterval(0.45)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(controller.windowAlphaForTesting, 1)
        XCTAssertTrue(controller.isWindowVisibleForTesting, "Stale hide completion must not orderOut a newly shown recording capsule")
        XCTAssertTrue(state.isVisible)
        XCTAssertTrue(state.isAnimating)
        XCTAssertTrue(state.presentation.isRecording)
        XCTAssertEqual(state.presentation.canonicalState, .listening)
    }

    func testHideWhenAlreadyHiddenIsImmediateAndIdempotent() {
        let controller = DictationOverlayController()
        controller.prewarm()

        let state = controller.presentationStateForTesting
        let initialRev = state.revision

        controller.hide()
        XCTAssertFalse(state.isVisible)
        XCTAssertFalse(state.isAnimating)
        XCTAssertNil(state.presentation.canonicalState)
        XCTAssertEqual(state.revision, initialRev)

        controller.hide()
        XCTAssertEqual(state.revision, initialRev)
    }

    // MARK: - Exhaustive BFS Product State-Machine Invariants (mirrors app/docs/specs/KalamLifecycle.tla)

    private enum ModelLifecycle: Hashable {
        case idle, warming, recording, finalizing, transcribing, inserting, done, cancelled, failed
        var isResting: Bool {
            switch self {
            case .idle, .done, .cancelled, .failed: return true
            default: return false
            }
        }
    }

    private enum ModelPTT: Hashable { case idle, pending, recording }
    private enum ModelOverlayVis: Hashable { case hidden, visible, fadingOut }
    private enum ModelPresented: Hashable { case idle, starting, recording, transcribing, held, infoError }

    private struct ProductState: Hashable {
        var lifecycle: ModelLifecycle = .idle
        var ptt: ModelPTT = .idle
        var overlayVis: ModelOverlayVis = .hidden
        var staleFadePending: Bool = false
        var presented: ModelPresented = .idle
        var animationsActive: Bool = false
        var engineRunning: Bool = false
        var startInFlight: Bool = false
        var stopInFlight: Bool = false
        let escapeMonitorInstalled = true
        var escapeEligible: Bool { ptt == .pending || !lifecycle.isResting }

        mutating func showOverlay(_ next: ModelPresented) {
            if overlayVis == .fadingOut {
                staleFadePending = true
            }
            overlayVis = .visible
            presented = next
            animationsActive = true
        }

        mutating func beginHideOverlay() {
            if overlayVis == .visible {
                overlayVis = .fadingOut
                animationsActive = false
            } else {
                if overlayVis == .fadingOut {
                    staleFadePending = true
                }
                overlayVis = .hidden
                presented = .idle
                animationsActive = false
            }
        }

        func nextStates() -> [ProductState] {
            var out: [ProductState] = []

            // 1. KeyDown
            if ptt == .idle {
                var s = self
                s.ptt = .pending
                if lifecycle.isResting && presented != .held { s.showOverlay(.starting) }
                out.append(s)
            }

            // 2. BeginBoundedStart (awaits recordingStopTask first so ~stopInFlight)
            if ptt == .pending && !startInFlight && !stopInFlight {
                var s = self
                s.startInFlight = true
                out.append(s)
            }

            // 3. StartSucceeded
            if ptt == .pending && startInFlight {
                var s = self
                s.startInFlight = false
                s.engineRunning = true
                s.ptt = .recording
                s.lifecycle = .recording
                s.showOverlay(.recording)
                out.append(s)
            }

            // 4. StartFailedOrAbandoned (silent supersede or error toast)
            if startInFlight {
                var silent = self
                silent.startInFlight = false
                silent.engineRunning = false
                silent.ptt = .idle
                if presented == .starting { silent.beginHideOverlay() }
                out.append(silent)

                var errored = silent
                errored.showOverlay(.infoError)
                out.append(errored)
            }

            // 5a. KeyUpDuringPending
            if ptt == .pending {
                var s = self
                s.ptt = .idle
                if presented == .starting { s.beginHideOverlay() }
                out.append(s)
            }

            // 5b. KeyUpRecording
            if ptt == .recording && lifecycle == .recording {
                var s = self
                s.ptt = .idle
                s.lifecycle = .finalizing
                s.stopInFlight = true
                s.showOverlay(.transcribing)
                out.append(s)
            }

            // 6. StopCompleted (delivered / empty / cancel)
            if stopInFlight && lifecycle == .finalizing {
                var delivered = self
                delivered.stopInFlight = false
                delivered.engineRunning = false
                delivered.lifecycle = .transcribing
                out.append(delivered)

                var empty = delivered
                empty.lifecycle = .done
                empty.showOverlay(.infoError)
                out.append(empty)
            }
            if stopInFlight && (lifecycle == .cancelled || lifecycle == .idle) {
                var s = self
                s.stopInFlight = false
                s.engineRunning = false
                out.append(s)
            }

            // 7. ASR finished
            if lifecycle == .transcribing {
                var delivered = self
                delivered.lifecycle = .inserting
                out.append(delivered)

                var done = self
                done.lifecycle = .done
                done.showOverlay(.infoError)
                out.append(done)

                var failed = self
                failed.lifecycle = .failed
                failed.showOverlay(.infoError)
                out.append(failed)
            }

            // 8. Paste outcome
            if lifecycle == .inserting {
                var pasted = self
                pasted.lifecycle = .done
                pasted.beginHideOverlay()
                out.append(pasted)

                var held = self
                held.lifecycle = .done
                held.showOverlay(.held)
                out.append(held)
            }

            // 9. EscPressed
            if escapeMonitorInstalled && escapeEligible {
                if ptt == .pending {
                    var s = self
                    s.ptt = .idle
                    if presented == .starting { s.beginHideOverlay() }
                    out.append(s)
                } else if ptt == .recording && lifecycle == .recording {
                    var s = self
                    s.ptt = .idle
                    s.lifecycle = .cancelled
                    s.showOverlay(.infoError)
                    s.stopInFlight = true
                    out.append(s)
                } else if lifecycle == .finalizing || lifecycle == .transcribing {
                    var s = self
                    s.lifecycle = .cancelled
                    s.showOverlay(.infoError)
                    out.append(s)
                } else if lifecycle == .inserting {
                    var s = self
                    s.lifecycle = .done
                    s.showOverlay(.held)
                    out.append(s)
                }
            }

            // 10. SystemWake
            if ptt != .idle || !lifecycle.isResting {
                var s = self
                let wasRecording = (lifecycle == .recording)
                let wasActive = !lifecycle.isResting
                s.ptt = .idle
                s.lifecycle = .idle
                if wasRecording {
                    s.stopInFlight = true
                }
                if wasActive || presented == .starting {
                    s.beginHideOverlay()
                }
                out.append(s)
            }

            // 11. HideFadeCompleted, StaleHideFadeCompleted, AutoHideFired
            if overlayVis == .fadingOut {
                var s = self
                s.overlayVis = .hidden
                s.presented = .idle
                s.animationsActive = false
                out.append(s)
            }
            if staleFadePending {
                var s = self
                s.staleFadePending = false
                out.append(s)
            }
            if overlayVis == .visible && (presented == .held || presented == .infoError) {
                var s = self
                s.beginHideOverlay()
                out.append(s)
            }

            return out
        }

        func invariantViolation() -> String? {
            if overlayVis == .hidden && (presented != .idle || animationsActive) {
                return "IdleQuietInvariant violated: hidden overlay has presented=\(presented) animationsActive=\(animationsActive)"
            }
            if overlayVis == .fadingOut && animationsActive {
                return "IdleQuietInvariant violated: fadingOut overlay still has animationsActive=true"
            }
            if lifecycle == .recording && (overlayVis != .visible || presented != .recording) {
                return "RecordingVisibleInvariant violated: recording with overlayVis=\(overlayVis) presented=\(presented)"
            }
            if startInFlight && stopInFlight {
                return "NoAudioOverlapInvariant violated: startInFlight && stopInFlight"
            }
            if lifecycle.isResting && !startInFlight && !stopInFlight && ptt == .idle {
                if engineRunning || escapeEligible {
                    return "IdleResourcesReleasedInvariant violated: engine=\(engineRunning) esc=\(escapeEligible)"
                }
            }
            return nil
        }
    }

    func testEscapeMonitorsStayInstalledAndHandleWorkAfterRelease() {
        let idle = ProductState()
        XCTAssertTrue(idle.escapeMonitorInstalled)
        XCTAssertNil(idle.invariantViolation())
        for phase in [ModelLifecycle.finalizing, .transcribing] {
            let active = ProductState(lifecycle: phase, stopInFlight: phase == .finalizing)
            XCTAssertTrue(active.nextStates().contains { $0.lifecycle == .cancelled && $0.escapeMonitorInstalled })
        }
    }

    func testBFSProductStateMachineInvariants() {
        let initial = ProductState()
        var visited: Set<ProductState> = [initial]
        var queue: [ProductState] = [initial]
        var index = 0

        while index < queue.count {
            let current = queue[index]
            index += 1

            let indicator = IndicatorPresentationState()
            if current.overlayVis != .hidden {
                var content = IndicatorPresentationState.Presentation()
                content.isStarting = current.presented == .starting
                content.isRecording = current.presented == .recording
                indicator.publishElapsed("00:10")
                indicator.publish(presentation: content, session: .init(style: .whisper, reduceMotion: false))
                if content.isStarting { XCTAssertEqual(indicator.elapsed, "00:00") }
                if current.overlayVis == .fadingOut { indicator.pauseAnimations() }
            }
            XCTAssertEqual(indicator.isVisible, current.overlayVis != .hidden)
            XCTAssertEqual(indicator.isAnimating, current.animationsActive)
            if let violation = current.invariantViolation() {
                XCTFail("Invariant violation at state \(current): \(violation)")
                return
            }

            for next in current.nextStates() where !visited.contains(next) {
                visited.insert(next)
                queue.append(next)
            }
        }

        XCTAssertGreaterThan(visited.count, 100, "Expected substantive reachable product state space")
    }

    func testAppNapActivityGuardScopesTokenToActiveSessions() {
        var beginCalls: [(options: ProcessInfo.ActivityOptions, reason: String)] = []
        var endCount = 0
        final class FakeToken: NSObject {}

        let guardObj = AppNapActivityGuard(
            beginActivity: { options, reason in
                beginCalls.append((options, reason))
                return FakeToken()
            },
            endActivity: { _ in
                endCount += 1
            }
        )

        // Idle start does not hold a token.
        guardObj.sync(active: false, keepAlwaysAwake: false)
        XCTAssertFalse(guardObj.isHoldingActivityForTesting)
        XCTAssertEqual(beginCalls.count, 0)
        XCTAssertEqual(endCount, 0)

        // Active transition acquires exactly one `.userInitiatedAllowingIdleSystemSleep` token.
        guardObj.sync(active: true, keepAlwaysAwake: false)
        guardObj.sync(active: true, keepAlwaysAwake: false)
        XCTAssertTrue(guardObj.isHoldingActivityForTesting)
        XCTAssertEqual(beginCalls.count, 1)
        XCTAssertEqual(beginCalls.first?.options, [.userInitiatedAllowingIdleSystemSleep])
        XCTAssertEqual(endCount, 0)

        // Returning to idle releases the token immediately.
        guardObj.sync(active: false, keepAlwaysAwake: false)
        XCTAssertFalse(guardObj.isHoldingActivityForTesting)
        XCTAssertEqual(endCount, 1)

        // Always-awake override keeps token across idle states until explicit teardown.
        guardObj.sync(active: false, keepAlwaysAwake: true)
        XCTAssertTrue(guardObj.isHoldingActivityForTesting)
        XCTAssertEqual(beginCalls.count, 2)
        guardObj.endIfNeeded()
        XCTAssertFalse(guardObj.isHoldingActivityForTesting)
        XCTAssertEqual(endCount, 2)
    }
}
