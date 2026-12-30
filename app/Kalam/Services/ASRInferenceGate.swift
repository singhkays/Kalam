import Foundation
import os

enum InferencePriority: Int, Sendable {
    case warmup, preserved, speculative, chunk, final
}

/// The main actor can supersede a session while one of its requests is
/// already waiting on ASRService. Only small scheduling facts cross actors.
final class InferenceSession: Sendable {
    struct Timing: Sendable {
        var queue: Duration = .zero
        var inference: Duration = .zero
    }
    private struct State {
        var preserved = false
        var timing = Timing()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func preserve() { state.withLock { $0.preserved = true } }
    var isPreserved: Bool { state.withLock { $0.preserved } }
    var timing: Timing { state.withLock { $0.timing } }

    func record(queue: Duration, inference: Duration) {
        state.withLock {
            $0.timing.queue += queue
            $0.timing.inference += inference
        }
    }
}

final class InferenceRequest: Sendable {
    let session: InferenceSession?
    private let work: OSAllocatedUnfairLock<InferencePriority>

    init(_ priority: InferencePriority, session: InferenceSession? = nil) {
        self.session = session
        work = OSAllocatedUnfairLock(initialState: priority)
    }

    var priority: InferencePriority {
        if session?.isPreserved == true { return .preserved }
        return work.withLock { $0 }
    }

    func promoteToChunk() { work.withLock { $0 = .chunk } }
}

/// Only ASRService mutates this queue. Cancellation removes waiters, never
/// the owner, which must unwind backend work before handing off the slot.
struct ASRInferenceGate {
    private var busy = false
    private var queue: [(id: UUID, request: InferenceRequest, continuation: CheckedContinuation<Void, Error>)] = []
    var waitingCount: Int { queue.count }

    mutating func tryAcquire() -> Bool {
        guard !busy else { return false }
        busy = true
        return true
    }

    mutating func enqueue(_ id: UUID, request: InferenceRequest, continuation: CheckedContinuation<Void, Error>) {
        queue.append((id, request, continuation))
    }

    mutating func cancel(_ id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    mutating func release() {
        guard !queue.isEmpty else { busy = false; return }
        // Re-evaluate at handoff. Promotions and supersession also affect
        // queued work. Strict comparison retains arrival order for ties.
        var winner = 0
        var best = queue[0].request.priority
        for index in queue.indices.dropFirst() {
            let priority = queue[index].request.priority
            if priority.rawValue > best.rawValue {
                winner = index
                best = priority
            }
        }
        queue.remove(at: winner).continuation.resume()
    }
}
