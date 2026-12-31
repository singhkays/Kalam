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
    private(set) var heldDeliveryID: UUID?
    var pendingHeldNotice = false
    private(set) var heldTranscriptGeneration: UInt64 = 0
    private var heldExpiryTask: Task<Void, Never>?
    private var expiryDeadline: SessionClock.Instant?
    private let heldTranscriptTimeout: Duration
    private let clock: SessionClock
    private let distributedNotificationCenter: NotificationCenter
    private let workspaceNotificationCenter: NotificationCenter


    init(distributed: NotificationCenter, workspace: NotificationCenter,
         timeout: Duration = SessionRecoveryPolicy.HeldTranscriptLifetime.defaultInactivityTimeout,
         clock: SessionClock = .continuous) {
        distributedNotificationCenter = distributed
        workspaceNotificationCenter = workspace
        heldTranscriptTimeout = timeout
        self.clock = clock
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
            heldDeliveryID = nil
        }
        pendingHeldNotice = false
    }

    func beginDelivery() -> UUID? {
        guard heldTranscript != nil, heldDeliveryID == nil else { return nil }
        // A retry can reach the main actor before an overdue expiry task.
        if let expiryDeadline, clock.now() >= expiryDeadline {
            expireHeldTranscriptIfCurrent(generation: heldTranscriptGeneration)
            return nil
        }
        cancelHeldTranscriptExpiry()
        let id = UUID()
        heldDeliveryID = id
        return id
    }

    func finishDelivery(_ id: UUID) {
        guard heldDeliveryID == id else { return }
        heldDeliveryTask = nil
        heldDeliveryID = nil
    }

    func retryFailed(_ error: Error, attempt id: UUID) {
        guard heldDeliveryID == id, heldTranscript != nil else { return }
        finishDelivery(id)
        if heldTranscript?.holdReason != .deliveryUnconfirmed {
            heldTranscript?.holdReason = PasteService.HeldTranscript.HoldReason(error: error)
        }
        heldTranscriptGeneration &+= 1
        scheduleHeldTranscriptExpiry()
    }

    func park(_ held: PasteService.HeldTranscript, afterSecurityEpoch epoch: UInt64) -> Bool {
        guard securityEpoch == epoch else { return false }
        if heldDeliveryID != nil, heldTranscript?.session == held.session {
            // The original AX write may finish after a retry starts. Retain
            // its warning for a failed retry without restarting inactivity.
            if held.holdReason == .deliveryUnconfirmed { heldTranscript?.holdReason = .deliveryUnconfirmed }
            return false
        }
        if let existing = heldTranscript, existing.session != held.session {
            heldDeliveryTask?.cancel()
            heldDeliveryTask = nil
            heldDeliveryID = nil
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
        let clock = self.clock
        let deadline = clock.now() + heldTranscriptTimeout
        expiryDeadline = deadline
        let task = Task { [weak self] in
            do {
                try await clock.sleepUntil(deadline)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.expireHeldTranscriptIfCurrent(generation: generation)
        }
        heldExpiryTask = task
    }

    private func cancelHeldTranscriptExpiry() {
        expiryDeadline = nil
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
