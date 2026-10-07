import XCTest
@testable import Kalam_test

/// Recovery rules for sessions where every live session dies without
/// reaching a terminal presentation.
///
/// The policy is pure so the matrix stays pinned without a mic. The
/// AppDelegate applies it; these tests pin the *decisions*.
final class SessionRecoveryPolicyTests: XCTestCase {

    // MARK: - OverlayWatchdog.shouldReset

    func testTerminalStateNeverResets() {
        // idle/done/cancelled/failed all report phase == nil; nothing can
        // strand from a resting state no matter how long it sits.
        XCTAssertFalse(SessionRecoveryPolicy.OverlayWatchdog.shouldReset(
            isTerminalState: true, isRecording: false,
            transcriptionActive: false, idleSeconds: 3600))
    }

    func testLiveRecordingNeverResets() {
        // A live recording owns the overlay legitimately; the stall watchdog
        // owns that case, not this one.
        XCTAssertFalse(SessionRecoveryPolicy.OverlayWatchdog.shouldReset(
            isTerminalState: false, isRecording: true,
            transcriptionActive: false, idleSeconds: 3600))
    }

    func testRunningTranscriptionNeverResets() {
        // Work is still in flight — the session is moving, not stranded.
        XCTAssertFalse(SessionRecoveryPolicy.OverlayWatchdog.shouldReset(
            isTerminalState: false, isRecording: false,
            transcriptionActive: true, idleSeconds: 3600))
    }

    func testRecentEventNeverResets() {
        // A healthy pipeline emits events constantly (post-roll, ASR start,
        // ASR done); only true silence trips the watchdog.
        XCTAssertFalse(SessionRecoveryPolicy.OverlayWatchdog.shouldReset(
            isTerminalState: false, isRecording: false,
            transcriptionActive: false, idleSeconds: 9.9))
    }

    func testStrandedOverlayResets() {
        // The reported shape: capsule on transcribing, every session dead,
        // no event for 10+ s. This must clear, not sit until relaunch.
        XCTAssertTrue(SessionRecoveryPolicy.OverlayWatchdog.shouldReset(
            isTerminalState: false, isRecording: false,
            transcriptionActive: false, idleSeconds: 10))
        XCTAssertTrue(SessionRecoveryPolicy.OverlayWatchdog.shouldReset(
            isTerminalState: false, isRecording: false,
            transcriptionActive: false, idleSeconds: 600))
    }

    func testTimeoutIsTenSeconds() {
        // Generous on purpose: healthy paths resolve in ~1 s (post-roll
        // ceiling 1.5 s + ASR ~0.2 s), so 10 s cannot misfire on a
        // slow-but-healthy transcription.
        XCTAssertEqual(SessionRecoveryPolicy.OverlayWatchdog.timeoutSeconds, 10, accuracy: 0.001)
    }
}
