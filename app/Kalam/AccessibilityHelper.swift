import ApplicationServices
import OSLog

// MARK: - Accessibility helper

enum AccessibilityHelper {
    private static let logger = Logger(subsystem: "singhkays.Kalam", category: "Accessibility")

    static var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    static func ensureTrusted(prompt: Bool) -> Bool {
        let opts = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(opts)
        if trusted {
            logger.info("Accessibility trusted")
        } else {
            logger.info("Accessibility not enabled — enable Kalam in System Settings → Privacy & Security → Accessibility, then relaunch")
        }
        return trusted
    }
}
