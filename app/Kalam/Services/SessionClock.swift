import Foundation

/// Capture a deadline at the state transition, before scheduling the waiting task.
struct SessionClock: Sendable {
    typealias Instant = ContinuousClock.Instant
    var now: @Sendable () -> Instant = { .now }
    var sleepUntil: @Sendable (Instant) async throws -> Void = {
        try await ContinuousClock().sleep(until: $0)
    }

    static let continuous = SessionClock()
}
