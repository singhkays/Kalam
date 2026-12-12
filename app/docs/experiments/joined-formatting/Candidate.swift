import Foundation
import KalamTextEngine

/// Created alongside a recording's frozen processor. Identity covers the compiled
/// dictionary and resolved ITN options as well as the cleanup configuration.
final class FormattingSnapshot: Sendable {
    let processor: TranscriptPostProcessor
    let permitsSpeculation: Bool

    init(
        cleanup: TextCleanupConfiguration,
        dictionary: CompiledReplacementEngine,
        defaults: UserDefaults
    ) {
        processor = TranscriptPostProcessor(cleanupConfig: cleanup, dictionaryEngine: dictionary, defaults: defaults)
        permitsSpeculation = !cleanup.enabled || cleanup.grammarMode == .off
    }
}

struct JoinedInput: Sendable {
    typealias Part = (text: String, timings: [TranscriptTiming])
    let parts: [Part]

    var transcript: TranscriptInput { TranscriptInput(chunks: parts) }

    var withinBudget: Bool {
        guard (2...13).contains(parts.count) else { return false }
        var bytes = 0
        var timingCount = 0
        for part in parts {
            bytes += part.text.utf8.count
            timingCount += part.timings.count
            guard bytes <= 16_384, timingCount <= 2_048 else { return false }
            for timing in part.timings {
                bytes += timing.piece.utf8.count
                guard bytes <= 16_384 else { return false }
            }
        }
        return true
    }

    func matches(_ other: JoinedInput) -> Bool {
        guard parts.count == other.parts.count else { return false }
        return zip(parts, other.parts).allSatisfy { lhs, rhs in
            lhs.text.utf8.elementsEqual(rhs.text.utf8)
                && lhs.timings.count == rhs.timings.count
                && zip(lhs.timings, rhs.timings).allSatisfy { a, b in
                    a.piece.utf8.elementsEqual(b.piece.utf8)
                        && a.start.bitPattern == b.start.bitPattern
                        && a.end.bitPattern == b.end.bitPattern
                }
        }
    }
}

/// One attempt per recording. A caller submits only a complete candidate from
/// sealed chunks plus a decoded tail. Finalization supplies its independent
/// decision about whether that tail was reusable against the drained capture.
@MainActor
final class JoinedCandidate {
    struct Key: Equatable {
        let generation: UInt64
        let tailRevision: UInt64
    }

    private let key: Key
    private let snapshot: FormattingSnapshot
    private var closed = false
    private var worker: Task<Double?, Never>?
    private var ready: (JoinedInput, TranscriptPostProcessor.Output)?

    init(key: Key, snapshot: FormattingSnapshot) {
        self.key = key
        self.snapshot = snapshot
    }

    @discardableResult
    func begin(_ input: JoinedInput) -> Bool {
        guard !closed, worker == nil, !Task.isCancelled, snapshot.permitsSpeculation,
              input.withinBudget else { return false }
        let processor = snapshot.processor
        worker = Task { [weak self] in
            guard !Task.isCancelled else { return nil }
            let start = ContinuousClock.now
            let output = await processor.processOffMain(input.transcript)
            let workMs = start.duration(to: .now).millisecondsDouble
            if !Task.isCancelled, let self, !self.closed, output.text.utf8.count <= 32_768 {
                self.ready = (input, output)
            }
            return workMs
        }
        return true
    }

    func invalidate() {
        closed = true
        ready = nil
        worker?.cancel()
    }

    func take(
        _ final: JoinedInput,
        key: Key,
        snapshot: FormattingSnapshot,
        didValidateSameTail: Bool
    ) -> TranscriptPostProcessor.Output? {
        defer { invalidate() }
        #if RELEASE_ONLY
        return nil
        #else
        guard !Task.isCancelled, didValidateSameTail, self.key == key,
              self.snapshot === snapshot, let (input, output) = ready,
              input.matches(final) else { return nil }
        return output
        #endif
    }

    // For the probe to account for discarded work and drain between runs.
    // The simulated release path never waits here.
    func workerMilliseconds() async -> Double? {
        await worker?.value
    }
}
