import Foundation

/// Pure recovery rules for sessions where every live session dies without
/// reaching a terminal presentation.
///
/// Headless-testable by design — `DictationRuntime` applies them, but the
/// *decisions* live here so the matrix stays pinned without a mic.
enum SessionRecoveryPolicy {

    // MARK: - Overlay watchdog (terminal-state guarantee)

    /// A superseded stop returns early without touching the overlay, on the
    /// theory that "the newer session owns the indicator from here"
    /// (`DictationRuntime.stopRecordingAndTranscribe`). When the newer session *also*
    /// dies — wedged HAL, zero callbacks, another supersede — nobody ever
    /// pushes a terminal presentation and the capsule strands on
    /// `transcribing` until relaunch. This is the backstop.
    ///
    /// Fires only when genuinely nothing is happening: the lifecycle is in a
    /// non-terminal state, no recording is live (the stall watchdog owns that
    /// case), no transcription task is running, and no lifecycle event has
    /// fired for the full timeout. Healthy paths resolve in ~1 s (post-roll
    /// ceiling 1.5 s + ASR ~0.2 s), so the 10 s timeout is ~5x margin —
    /// it cannot misfire on a slow-but-healthy transcription, because those
    /// still emit lifecycle events that re-arm it.
    enum OverlayWatchdog {
        /// Seconds of lifecycle silence before a non-idle overlay is reset.
        static let timeoutSeconds: Double = 10

        static func shouldReset(
            isTerminalState: Bool,
            isRecording: Bool,
            transcriptionActive: Bool,
            idleSeconds: Double,
            timeoutSeconds: Double = OverlayWatchdog.timeoutSeconds
        ) -> Bool {
            guard !isTerminalState, !isRecording, !transcriptionActive else { return false }
            return idleSeconds >= timeoutSeconds
        }
    }

    // MARK: - Held transcript lifetime & disposal

    /// Explicit lifetime and disposal rules for in-memory held transcripts.
    /// Held text is retained only for explicit retry and must be disposed of on
    /// inactivity, security-boundary transitions (lock/sleep/user switch),
    /// delivery, or manual discard.
    enum HeldTranscriptLifetime {
        static let defaultInactivityTimeout: Duration = .seconds(300)
        static let screenLockedNotificationName = Notification.Name("com.apple.screenIsLocked")

        enum ClearReason: String, Equatable {
            case delivered
            case manualDiscard
            case inactivityTimeout
            case screenLocked
            case systemWillSleep
            case screensDidSleep
            case sessionResigned
            case replaced
            case terminated
        }
    }
}
