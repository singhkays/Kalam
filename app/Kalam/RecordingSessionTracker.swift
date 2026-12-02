import Foundation

/// Monotonically advancing session identity for dictation recordings.
///
/// Each successful `startRecording` mints a fresh session UUID and async
/// completion callbacks ask `isCurrentSession(_:)`; if a newer recording has
/// started, the old task is stale and must not paste (stale-recording paste guard).
struct RecordingSessionTracker {
    /// K-52: identity of the latest session, minted at `beginNewRecording`.
    /// Captured into every async callback (stop, ASR, paste) so stale
    /// completions are dropped BY POLICY.
    private(set) var currentSessionID: UUID?

    /// Starts a new dictation session, returning its unique session ID.
    @discardableResult
    mutating func beginNewRecording() -> UUID {
        let id = UUID()
        currentSessionID = id
        return id
    }

    /// K-52: true if `id` names the latest dictation session. Async
    /// completion callbacks check this (or route through the lifecycle
    /// machine, which enforces the same policy) before touching shared state.
    func isCurrentSession(_ id: UUID) -> Bool {
        currentSessionID == id
    }
}
