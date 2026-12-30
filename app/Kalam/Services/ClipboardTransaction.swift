import AppKit
import OSLog

/// Holds the clipboard until restoration finishes, including any delayed commit.
@MainActor
final class ClipboardTransaction {
    typealias PasteboardSnapshot = PasteService.PasteboardSnapshot
    typealias PasteOutcome = PasteService.PasteOutcome
    private static let logger = Logger(subsystem: "singhkays.Kalam", category: "PasteService")
    private let strategies: PasteService.PasteStrategies

    init(strategies: PasteService.PasteStrategies) {
        self.strategies = strategies
    }

    private(set) var clipboardInUse = false
    private var clipboardWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    func validateSecureInput() throws {
        try Task.checkCancellation()
        if strategies.isSecureEventInputEnabled() || (strategies.secureInputOwnerPID() ?? 0) != 0 {
            throw PasteServiceError.secureInputActive
        }
        try Task.checkCancellation()
    }

    // Returns true when the caller suspended waiting for an earlier clipboard restore.
    func acquireClipboard() async throws -> Bool {
        try validateSecureInput()
        guard clipboardInUse else {
            clipboardInUse = true
            return false
        }

        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                clipboardWaiters.append((id, continuation))
            }
        } onCancel: {
            Task { @MainActor in
                if let index = self.clipboardWaiters.firstIndex(where: { $0.id == id }) {
                    self.clipboardWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
                }
            }
        }
        do {
            try validateSecureInput()
            return true
        } catch {
            releaseClipboard()
            throw error
        }
    }

    func releaseClipboard() {
        if clipboardWaiters.isEmpty {
            clipboardInUse = false
        } else {
            clipboardWaiters.removeFirst().continuation.resume()
        }
    }

    struct InsertedPasteboardState {
        let text: String
        let changeCount: Int
    }

    func restoreClipboardIfNeeded(
        _ snapshot: PasteboardSnapshot,
        insertedState: InsertedPasteboardState,
        outcome: PasteOutcome,
        completion: @escaping @MainActor () -> Void = {}
    ) {
        // pasteboard exposure minimization: only the Cmd+V path hands the pasteboard to the target app, so
        // only it keeps a (short) grace delay for the app to read it. The AX
        // path and failures restore immediately — the transcript never needs to
        // linger. The changeCount + string-equality guard is unchanged.
        //
        // NSPasteboard commits writes asynchronously, so a restore that runs
        // before the commit lands (immediate path, or a canceled wait) retries
        // briefly until the guard matches. A user copy that replaced the
        // transcript never matches the guard and is left alone — retrying only
        // restores when the pasteboard still holds exactly what Kalam wrote.
        let delay: TimeInterval = outcome == .cmdV ? strategies.restoreDelay : 0
        let retryInterval: TimeInterval = 0.02
        let maxAttempts = 10   // ~200 ms retry budget for a slow commit

        func attemptRestore(attempt: Int) {
            let pasteboard = self.strategies.pasteboard
            guard self.pasteboardMatches(insertedState) else {
                guard pasteboard.changeCount <= insertedState.changeCount, attempt < maxAttempts else {
                    if KalamDiagnosticFlags.verboseAudio { Self.logger.debug("Clipboard restore skipped: pasteboard no longer matches Kalam's write") }
                    completion()
                    return
                }
                strategies.scheduleClipboardRestore(retryInterval) {
                    attemptRestore(attempt: attempt + 1)
                }
                return
            }
            let restored = snapshot.restore(to: pasteboard, writeObjects: strategies.writePasteboardObjects)
            if restored {
                if KalamDiagnosticFlags.verboseAudio { Self.logger.debug("Clipboard restored after paste") }
            } else {
                Self.logger.warning("Clipboard restore did not complete cleanly")
            }
            completion()
        }

        if delay > 0 {
            strategies.scheduleClipboardRestore(delay) {
                attemptRestore(attempt: 0)
            }
        } else {
            attemptRestore(attempt: 0)
        }
    }

    func pasteboardMatches(_ inserted: InsertedPasteboardState) -> Bool {
        strategies.pasteboard.changeCount == inserted.changeCount &&
            strategies.pasteboard.string(forType: .string) == inserted.text
    }

    func writeAndTrackPasteboardState(
        pasteboard: NSPasteboard, text: String, snapshot: PasteboardSnapshot
    ) throws -> InsertedPasteboardState {
        let changeCount = pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard strategies.writeString(pasteboard, text) else {
            // Only the empty generation created by prepare belongs to us on failure.
            if pasteboard.pasteboardItems?.isEmpty != false, pasteboard.changeCount == changeCount {
                snapshot.restore(to: pasteboard, writeObjects: strategies.writePasteboardObjects)
            }
            throw PasteServiceError.pasteExecutionFailed(reason: "The clipboard rejected the write.")
        }
        return InsertedPasteboardState(text: text, changeCount: changeCount)
    }

    func waitForPasteboardCommit(
        pasteboard: NSPasteboard,
        targetChangeCount: Int,
        timeoutSeconds: TimeInterval = 0.15,
        pollIntervalSeconds: TimeInterval = 0.005
    ) async -> Bool {
        await waitForPasteboardCommitStatus(
            pasteboard: pasteboard,
            targetChangeCount: targetChangeCount,
            timeoutSeconds: timeoutSeconds,
            pollIntervalSeconds: pollIntervalSeconds
        ).committed
    }

    func waitForPasteboardCommitStatus(
        pasteboard: NSPasteboard,
        targetChangeCount: Int,
        timeoutSeconds: TimeInterval = 0.15,
        pollIntervalSeconds: TimeInterval = 0.005
    ) async -> (committed: Bool, didSuspend: Bool) {
        if targetChangeCount <= pasteboard.changeCount {
            return (true, false)
        }
        let timeout = Duration.secondsInterval(timeoutSeconds)
        let pollInterval = Duration.secondsInterval(pollIntervalSeconds)
        let deadline = strategies.now().advanced(by: timeout)
        while strategies.now() < deadline {
            // cooperative pasteboard polling: cooperative sleep — yields the MainActor between polls so
            // the UI and overlay animations never stall. Cancellation aborts
            // promptly; the caller decides what that means.
            try? await strategies.sleepDuration(pollInterval)
            if Task.isCancelled { return (false, true) }
            if pasteboard.changeCount >= targetChangeCount {
                return (true, true)
            }
        }
        return (false, true)
    }
}
