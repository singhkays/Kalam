import AppKit
import Foundation
import OSLog
import os

/// Event-driven destination app activator that awaits `NSWorkspace.didActivateApplicationNotification`
/// instead of polling `NSWorkspace.shared.frontmostApplication`.
@MainActor
final class AppActivationWaiter {
    private static let logger = Logger(subsystem: "singhkays.Kalam", category: "AppActivationWaiter")

    struct ObserverToken: @unchecked Sendable {
        let raw: any NSObjectProtocol
    }

    @MainActor
    struct Environment {
        var frontmostPID: @MainActor () -> pid_t?
        var activateApplication: @MainActor (PasteService.Destination) async -> Bool
        var observeDidActivate: (@escaping @Sendable (pid_t) -> Void) -> ObserverToken
        var removeObserver: @Sendable (ObserverToken) -> Void
        var sleep: @Sendable (Duration) async throws -> Void
        var now: @Sendable () -> ContinuousClock.Instant
        var timeout: Duration

        init(
            frontmostPID: @escaping @MainActor () -> pid_t? = {
                NSWorkspace.shared.frontmostApplication?.processIdentifier
            },
            activateApplication: @escaping @MainActor (PasteService.Destination) async -> Bool = { destination in
                guard destination.isAlive(),
                      let app = NSRunningApplication(processIdentifier: destination.pid) else {
                    return false
                }
                if app.activate() {
                    return true
                }
                guard let url = app.bundleURL, destination.isAlive() else {
                    return false
                }
                do {
                    let opened = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
                    return opened.processIdentifier == destination.pid
                } catch {
                    return false
                }
            },
            observeDidActivate: ((@escaping @Sendable (pid_t) -> Void) -> ObserverToken)? = nil,
            removeObserver: (@Sendable (ObserverToken) -> Void)? = nil,
            sleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
                try await Task.sleep(for: duration)
            },
            now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
            timeout: Duration = .seconds(1)
        ) {
            self.frontmostPID = frontmostPID
            self.activateApplication = activateApplication
            let workspaceObserver = Self.makeWorkspaceNotificationObserver()
            self.observeDidActivate = observeDidActivate ?? workspaceObserver.observe
            self.removeObserver = removeObserver ?? workspaceObserver.remove
            self.sleep = sleep
            self.now = now
            self.timeout = timeout
        }

        static func makeWorkspaceNotificationObserver(
            center: NotificationCenter = NSWorkspace.shared.notificationCenter,
            extractPID: @escaping @Sendable (Notification) -> pid_t? = { notification in
                (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            }
        ) -> (
            observe: (@escaping @Sendable (pid_t) -> Void) -> ObserverToken,
            remove: @Sendable (ObserverToken) -> Void
        ) {
            let observe: (@escaping @Sendable (pid_t) -> Void) -> ObserverToken = { handler in
                let token = center.addObserver(
                    forName: NSWorkspace.didActivateApplicationNotification,
                    object: nil,
                    queue: nil
                ) { notification in
                    guard let pid = extractPID(notification) else { return }
                    handler(pid)
                }
                return ObserverToken(raw: token)
            }
            let remove: @Sendable (ObserverToken) -> Void = { token in
                center.removeObserver(token.raw)
            }
            return (observe, remove)
        }
    }

    private final class Waiter: @unchecked Sendable {
        enum Outcome: String, Equatable, Sendable {
            case activated
            case timedOut
            case cancelled
        }

        private struct State: Sendable {
            var continuation: CheckedContinuation<Outcome, Never>?
            var observer: ObserverToken?
            var timeoutTask: Task<Void, Never>?
            var outcome: Outcome?
            var isCleanedUp = false
        }

        private let targetPID: pid_t
        private let removeObserver: @Sendable (ObserverToken) -> Void
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(targetPID: pid_t, removeObserver: @escaping @Sendable (ObserverToken) -> Void) {
            self.targetPID = targetPID
            self.removeObserver = removeObserver
        }

        var currentOutcome: Outcome? {
            state.withLock { $0.outcome }
        }

        func attachObserver(_ token: ObserverToken) {
            let shouldRemoveImmediately = state.withLock { s -> Bool in
                if s.isCleanedUp || s.outcome != nil {
                    return true
                }
                s.observer = token
                return false
            }
            if shouldRemoveImmediately {
                removeObserver(token)
            }
        }

        func handleActivated(pid: pid_t) {
            guard pid == targetPID else { return }
            resolve(with: .activated)
        }

        /// Arms the suspension continuation. Returns `true` if still pending and a timeout
        /// task should be attached; returns `false` if already resolved and resumed.
        func arm(_ continuation: CheckedContinuation<Outcome, Never>, alreadyFrontmost: Bool) -> Bool {
            let immediateOutcome: Outcome? = state.withLock { s in
                if let existing = s.outcome {
                    return existing
                }
                if Task.isCancelled {
                    s.outcome = .cancelled
                    s.isCleanedUp = true
                    return .cancelled
                }
                if alreadyFrontmost {
                    s.outcome = .activated
                    s.isCleanedUp = true
                    return .activated
                }
                s.continuation = continuation
                return nil
            }
            if let immediateOutcome {
                cleanupResources()
                continuation.resume(returning: immediateOutcome)
                return false
            }
            return true
        }

        func attachTimeout(_ task: Task<Void, Never>) {
            let shouldCancel = state.withLock { s -> Bool in
                if s.outcome != nil || s.isCleanedUp {
                    return true
                }
                s.timeoutTask = task
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        func resolve(with proposed: Outcome) {
            let extracted = state.withLock { s -> (CheckedContinuation<Outcome, Never>?, ObserverToken?, Task<Void, Never>?) in
                guard s.outcome == nil else { return (nil, nil, nil) }
                s.outcome = proposed
                s.isCleanedUp = true
                let continuation = s.continuation
                let observer = s.observer
                let timeoutTask = s.timeoutTask
                s.continuation = nil
                s.observer = nil
                s.timeoutTask = nil
                return (continuation, observer, timeoutTask)
            }
            extracted.2?.cancel()
            if let observer = extracted.1 {
                removeObserver(observer)
            }
            extracted.0?.resume(returning: proposed)
        }

        func cleanupResources() {
            let extracted = state.withLock { s -> (ObserverToken?, Task<Void, Never>?) in
                s.isCleanedUp = true
                let observer = s.observer
                let timeoutTask = s.timeoutTask
                s.observer = nil
                s.timeoutTask = nil
                return (observer, timeoutTask)
            }
            extracted.1?.cancel()
            if let observer = extracted.0 {
                removeObserver(observer)
            }
        }
    }

    private let environment: Environment

    init(environment: Environment = Environment()) {
        self.environment = environment
    }

    func bringToFront(_ destination: PasteService.Destination) async -> Bool {
        guard !Task.isCancelled, destination.isAlive() else { return false }
        if environment.frontmostPID() == destination.pid {
            return true
        }

        let startedAt = environment.now()
        let waiter = Waiter(targetPID: destination.pid, removeObserver: environment.removeObserver)
        let env = environment

        let outcome = await withTaskCancellationHandler { () -> Waiter.Outcome in
            let token = env.observeDidActivate { pid in
                waiter.handleActivated(pid: pid)
            }
            waiter.attachObserver(token)

            if Task.isCancelled || !destination.isAlive() {
                waiter.resolve(with: .cancelled)
                return .cancelled
            }
            if env.frontmostPID() == destination.pid {
                waiter.resolve(with: .activated)
                return .activated
            }

            guard env.timeout > .zero else {
                waiter.resolve(with: .timedOut)
                return .timedOut
            }

            // Activation can suspend inside NSWorkspace even after cancellation.
            // Only the waiter owns the paste turn, never the activation request.
            let deadline = startedAt.advanced(by: env.timeout)
            let request = Task { @MainActor in
                guard !Task.isCancelled, waiter.currentOutcome == nil else { return }
                guard env.now() < deadline else {
                    waiter.resolve(with: .timedOut)
                    return
                }
                guard destination.isAlive(), await env.activateApplication(destination),
                      !Task.isCancelled, destination.isAlive() else {
                    waiter.resolve(with: .cancelled)
                    return
                }
                if env.now() >= deadline {
                    waiter.resolve(with: .timedOut)
                } else if env.frontmostPID() == destination.pid {
                    waiter.resolve(with: .activated)
                }
            }
            defer { request.cancel() }
            return await withCheckedContinuation { continuation in
                guard waiter.arm(continuation, alreadyFrontmost: env.frontmostPID() == destination.pid) else { return }
                let timer = Task {
                    guard !Task.isCancelled, waiter.currentOutcome == nil else { return }
                    let remaining = env.now().duration(to: deadline)
                    do {
                        if remaining > .zero { try await env.sleep(remaining) }
                        guard !Task.isCancelled else { return }
                        waiter.resolve(with: .timedOut)
                    } catch {
                        waiter.resolve(with: .cancelled)
                    }
                }
                waiter.attachTimeout(timer)
            }
        } onCancel: {
            waiter.resolve(with: .cancelled)
        }

        waiter.cleanupResources()

        guard outcome == .activated,
              !Task.isCancelled,
              destination.isAlive(),
              env.frontmostPID() == destination.pid else {
            if KalamDiagnosticFlags.verboseAudio {
                let elapsedMs = startedAt.duration(to: env.now()).millisecondsForLog
                Self.logger.debug("Activation wait incomplete outcome=\(outcome.rawValue, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)")
            }
            return false
        }

        if KalamDiagnosticFlags.verboseAudio {
            let elapsedMs = startedAt.duration(to: env.now()).millisecondsForLog
            Self.logger.debug("Activation wait succeeded elapsedMs=\(elapsedMs, privacy: .public)")
        }
        return true
    }
}

private extension Duration {
    var millisecondsForLog: Int64 {
        let components = self.components
        return components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
    }
}
