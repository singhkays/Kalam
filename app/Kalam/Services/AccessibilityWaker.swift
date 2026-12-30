import ApplicationServices
import Foundation
import OSLog

/// Session-start AX wake prefetch — invoked while the user is still speaking
/// (KalamApp startRecording region), not after transcript lands. Warms the AX
/// connection for the target app so the later Tier-1 SET has a hot path.
///
/// Mirrors Jot's prefetch; intentionally lightweight: one bounded AX attribute
/// read on the target app's element. No transcript or audio content is ever
/// accessed.
enum AccessibilityWaker {
    private static let logger = Logger(subsystem: "singhkays.Kalam", category: "AccessibilityWaker")
    private static let wakeTimeoutSeconds: Float = 0.75

    /// A resolved element has already contacted AX. Keep the original
    /// app-scoped prefetch only when focus resolution fails.
    static func resolveRecordingFocus<Element>(
        pid: pid_t, resolve: () -> Element?, wake: (pid_t) -> Void = { prefetch(pid: $0) }
    ) -> Element? {
        if let element = resolve() { return element }
        wake(pid)
        return nil
    }

    /// Prefetch AX connection for the captured PID. Best-effort, no throw,
    /// no log of content. Called off the critical paste path.
    nonisolated static func prefetch(pid: pid_t) {
        let appElement = AXUIElementCreateApplication(pid)
        _ = AXBoundary.applyTimeout(to: appElement, seconds: wakeTimeoutSeconds)
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &value)
        if KalamDiagnosticFlags.verboseAudio {
            logger.debug("Accessibility prefetch result=\(result.rawValue, privacy: .public)")
        }
    }
}
