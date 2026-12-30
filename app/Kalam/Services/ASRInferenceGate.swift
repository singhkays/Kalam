import Foundation

/// Only ASRService mutates this queue. Cancellation removes waiters, never
/// the owner, which must unwind backend work before handing off the slot.
struct ASRInferenceGate {
    private var busy = false
    private var queue: [(id: UUID, priority: TaskPriority, continuation: CheckedContinuation<Void, Error>)] = []
    var waitingCount: Int { queue.count }

    mutating func tryAcquire() -> Bool {
        guard !busy else { return false }
        busy = true
        return true
    }

    mutating func enqueue(_ id: UUID, priority: TaskPriority, continuation: CheckedContinuation<Void, Error>) {
        let index = queue.firstIndex { $0.priority < priority } ?? queue.count
        queue.insert((id, priority, continuation), at: index)
    }

    mutating func cancel(_ id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    mutating func release() {
        if queue.isEmpty { busy = false }
        else { queue.removeFirst().continuation.resume() }
    }
}
