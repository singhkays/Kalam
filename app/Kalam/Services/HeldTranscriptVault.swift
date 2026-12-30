import AppKit

@MainActor
final class HeldTranscriptVault {
    typealias Reason = SessionRecoveryPolicy.HeldTranscriptLifetime.ClearReason
    private(set) var securityEpoch: UInt64 = 0
    var onBoundary: ((Reason) -> Void)?
    var onExpire: (() -> Void)?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private(set) var heldTranscript: PasteService.HeldTranscript?
    var heldDeliveryTask: Task<Void, Never>?
    var heldDeliveryID: UUID?
    var pendingHeldNotice = false
    private(set) var heldTranscriptGeneration: UInt64 = 0
    private var heldExpiryTask: Task<Void, Never>?
    private let heldTranscriptTimeout: Duration
    private let heldTranscriptSleep: @Sendable (Duration) async throws -> Void
    private let distributedNotificationCenter: NotificationCenter
    private let workspaceNotificationCenter: NotificationCenter


    init(distributed: NotificationCenter, workspace: NotificationCenter,
         timeout: Duration = SessionRecoveryPolicy.HeldTranscriptLifetime.defaultInactivityTimeout,
         sleep: (@Sendable (Duration) async throws -> Void)? = nil) {
        distributedNotificationCenter = distributed
        workspaceNotificationCenter = workspace
        heldTranscriptTimeout = timeout
        heldTranscriptSleep = sleep ?? { try await ContinuousClock().sleep(for: $0) }
        startHeldTranscriptObservers()
    }

    isolated deinit {
        stopHeldTranscriptObservers()
        heldExpiryTask?.cancel()
        heldDeliveryTask?.cancel()
    }

    func clear(cancelDeliveryTask: Bool = true) {
        cancelHeldTranscriptExpiry()
        if heldTranscript != nil {
            heldTranscriptGeneration &+= 1
            heldTranscript = nil
        }
        if cancelDeliveryTask {
            heldDeliveryTask?.cancel()
            heldDeliveryTask = nil
        }
        pendingHeldNotice = false
    }

    func retryFailed(_ error: Error) {
        if heldTranscript?.holdReason != .deliveryUnconfirmed {
            heldTranscript?.holdReason = PasteService.HeldTranscript.HoldReason(error: error)
        }
        heldTranscriptGeneration &+= 1
        scheduleHeldTranscriptExpiry()
    }

    func park(_ held: PasteService.HeldTranscript, afterSecurityEpoch epoch: UInt64) -> Bool {
        guard securityEpoch == epoch else { return false }
        if let existing = heldTranscript, existing.session != held.session {
            heldDeliveryTask?.cancel()
            heldDeliveryTask = nil
        }
        heldTranscriptGeneration &+= 1
        heldTranscript = held
        scheduleHeldTranscriptExpiry()
        return true
    }

    private func scheduleHeldTranscriptExpiry() {
        cancelHeldTranscriptExpiry()
        guard heldTranscript != nil else { return }
        let generation = heldTranscriptGeneration
        let timeout = heldTranscriptTimeout
        let sleep = heldTranscriptSleep
        let task = Task { [weak self] in
            do {
                try await sleep(timeout)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.expireHeldTranscriptIfCurrent(generation: generation)
        }
        heldExpiryTask = task
    }

    func cancelHeldTranscriptExpiry() {
        heldExpiryTask?.cancel()
        heldExpiryTask = nil
    }

    private func expireHeldTranscriptIfCurrent(generation: UInt64) {
        guard heldTranscriptGeneration == generation, heldTranscript != nil else { return }
        if let onExpire { onExpire() } else { clear() }
    }

    private func discardAtSecurityBoundary(_ reason: Reason) {
        securityEpoch &+= 1
        if let onBoundary { onBoundary(reason) } else { clear() }
    }

    private func startHeldTranscriptObservers() {
        stopHeldTranscriptObservers()
        registerHeldLifetimeObserver(
            center: distributedNotificationCenter,
            name: SessionRecoveryPolicy.HeldTranscriptLifetime.screenLockedNotificationName,
            reason: .screenLocked
        )
        registerHeldLifetimeObserver(
            center: workspaceNotificationCenter,
            name: NSWorkspace.willSleepNotification,
            reason: .systemWillSleep
        )
        registerHeldLifetimeObserver(
            center: workspaceNotificationCenter,
            name: NSWorkspace.screensDidSleepNotification,
            reason: .screensDidSleep
        )
        registerHeldLifetimeObserver(
            center: workspaceNotificationCenter,
            name: NSWorkspace.sessionDidResignActiveNotification,
            reason: .sessionResigned
        )
    }

    private func registerHeldLifetimeObserver(
        center: NotificationCenter,
        name: Notification.Name,
        reason: SessionRecoveryPolicy.HeldTranscriptLifetime.ClearReason
    ) {
        let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.discardAtSecurityBoundary(reason) }
            } else {
                Task { @MainActor [weak self] in self?.discardAtSecurityBoundary(reason) }
            }
        }
        observers.append((center, token))
    }

    func stopHeldTranscriptObservers() {
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
    }
}
