import Foundation
import Darwin
import os

/// One release, shared between the stop worker and MainActor. No render-thread writes.
/// entryUs sums submission and queue time. freshUs is nested inside rollUs.
final class CaptureDrainTrace: Sendable {
    typealias Instant = ContinuousClock.Instant
    struct Marks: Sendable {
        var submitted: Instant?
        var entered: Instant?
        var polling: Instant?
        var fresh: Instant?
        var firstDecision: Instant?
        var firstVisit: Instant?
        var firstReject: Instant?
        var closed: Instant?
        var duckStart: Instant?
        var duckEnd: Instant?
        var queueTurn: Instant?
        var sources: Instant?
        var idle: Instant?
        var wake: Instant?
        var handlerCPU: UInt64?
        var visitCPU: UInt64?
        var overlayEnd: Instant?
        var handlerEnd: Instant?
        var finalizeStart: Instant?
        var watchStart: Instant?
        var awaitStart: Instant?
        var firstDelta = -1
        var decided: Instant?
        var finishing: Instant?
        var finished: Instant?
        var delivered: Instant?
        var quietRetries = 0
        var deferredFrames = 0
        var converterFrames = 0
    }

    let released: Instant
    private let state = OSAllocatedUnfairLock(initialState: Marks())

    init(released: Instant) { self.released = released }

    func mark(_ update: @Sendable (inout Marks) -> Void) {
        state.withLock(update)
    }

    var marks: Marks { state.withLock { $0 } }

    struct Drain: Equatable {
        let entryUs: Int
        let submitUs: Int
        let queueUs: Int
        let setupUs: Int
        let freshUs: Int
        let rollUs: Int
        let finishQueueUs: Int
        let finishUs: Int
        let handoffUs: Int
        let receiveUs: Int
        let deferredFrames: Int
        let converterFrames: Int
        let quietRetries: Int
    }

    func fields(received: Instant) -> Drain {
        let m = marks
        func us(_ a: Instant?, _ b: Instant?) -> Int {
            guard let a, let b else { return -1 }
            let d = a.duration(to: b).components
            return Int(d.seconds * 1_000_000 + d.attoseconds / 1_000_000_000_000)
        }
        return Drain(
            entryUs: us(released, m.entered),
            submitUs: us(released, m.submitted),
            queueUs: us(m.submitted, m.entered),
            setupUs: us(m.entered, m.polling),
            freshUs: us(m.polling, m.fresh),
            rollUs: us(m.polling, m.decided),
            finishQueueUs: us(m.decided, m.finishing),
            finishUs: us(m.finishing, m.finished),
            handoffUs: us(m.finished, m.delivered),
            receiveUs: us(m.delivered, received),
            deferredFrames: m.deferredFrames,
            converterFrames: m.converterFrames,
            quietRetries: m.quietRetries
        )
    }

    // Format after capture. Stage durations can overlap the worker's queue wait.
    @MainActor
    func handlerReturned() {
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        mark { $0.handlerCPU = cpu; $0.handlerEnd = .now }
        DispatchQueue.main.async { [self] in mark { $0.queueTurn = .now } }
    }

    @MainActor
    func recordVisit(_ visit: Instant?, cpu: UInt64, accepted: Bool) {
        mark {
            if $0.firstVisit == nil { $0.firstVisit = visit; $0.visitCPU = cpu }
            if accepted { $0.finishing = visit }
        }
    }

    struct Gap: Equatable {
        let gapUs: Int
        let mainCPUUs: Int
        let offCPUUs: Int
        let mainQueueUs: Int
        let sourcesUs: Int
        let idleUs: Int
        let wakeUs: Int
        let finalizeUs: Int
        let awaitUs: Int
    }

    func gapFields() -> Gap {
        let m = marks
        func sinceReturn(_ t: Instant?) -> Int {
            guard let base = m.handlerEnd, let t, t >= base else { return -1 }
            return Int(base.duration(to: t).millisecondsDouble * 1000)
        }
        let wall = sinceReturn(m.firstVisit)
        var cpu = -1
        if let start = m.handlerCPU, let end = m.visitCPU, end >= start {
            cpu = Int((end - start) / 1000)
        }
        let off = cpu >= 0 && wall >= 0 ? max(0, wall - cpu) : -1
        return Gap(
            gapUs: wall,
            mainCPUUs: cpu,
            offCPUUs: off,
            mainQueueUs: sinceReturn(m.queueTurn),
            sourcesUs: sinceReturn(m.sources),
            idleUs: sinceReturn(m.idle),
            wakeUs: sinceReturn(m.wake),
            finalizeUs: sinceReturn(m.finalizeStart),
            awaitUs: sinceReturn(m.awaitStart)
        )
    }

    struct Contention: Equatable {
        let callbackDelta: Int
        let retries: Int
        let firstDecisionUs: Int
        let firstVisitUs: Int
        let firstWaitUs: Int
        let rejectUs: Int
        let retryToCloseUs: Int
        let closeUs: Int
        let boundaryUs: Int
        let teardownUs: Int
        let handlerEndUs: Int
        let finalizeStartUs: Int
        let awaitStartUs: Int
        let dispatchUs: Int
        let dispatchOverlapUs: Int
        let duckUs: Int
        let duckOverlapUs: Int
        let overlayUs: Int
        let overlayOverlapUs: Int
        let scheduleUs: Int
        let scheduleOverlapUs: Int
        let prepareUs: Int
        let prepareOverlapUs: Int
        let watchUs: Int
        let watchOverlapUs: Int
        let unattributedUs: Int
    }

    func contentionFields() -> Contention {
        let m = marks
        func us(_ a: Instant?, _ b: Instant?) -> Int {
            guard let a, let b else { return -1 }
            let d = a.duration(to: b).components
            return Int(d.seconds * 1_000_000 + d.attoseconds / 1_000_000_000_000)
        }
        func overlap(_ a: Instant?, _ b: Instant?) -> Int {
            guard let a, let b, let start = m.firstDecision, let end = m.firstVisit else { return -1 }
            return max(0, us(max(a, start), min(b, end)))
        }
        let dispatchOverlapUs = overlap(m.submitted, m.duckStart)
        let duckOverlapUs = overlap(m.duckStart, m.duckEnd)
        let overlayOverlapUs = overlap(m.duckEnd, m.overlayEnd)
        let scheduleOverlapUs = overlap(m.overlayEnd, m.handlerEnd)
        let prepareOverlapUs = overlap(m.finalizeStart, m.watchStart)
        let watchOverlapUs = overlap(m.watchStart, m.awaitStart)
        let covered = [dispatchOverlapUs, duckOverlapUs, overlayOverlapUs, scheduleOverlapUs, prepareOverlapUs, watchOverlapUs]
            .reduce(0) { $0 + max(0, $1) }
        return Contention(
            callbackDelta: m.firstDelta,
            retries: m.quietRetries,
            firstDecisionUs: us(released, m.firstDecision),
            firstVisitUs: us(released, m.firstVisit),
            firstWaitUs: us(m.firstDecision, m.firstVisit),
            rejectUs: us(released, m.firstReject),
            retryToCloseUs: us(m.firstReject, m.closed),
            closeUs: us(released, m.closed),
            boundaryUs: us(m.finishing, m.closed),
            teardownUs: us(m.closed, m.finished),
            handlerEndUs: us(released, m.handlerEnd),
            finalizeStartUs: us(released, m.finalizeStart),
            awaitStartUs: us(released, m.awaitStart),
            dispatchUs: us(m.submitted, m.duckStart),
            dispatchOverlapUs: dispatchOverlapUs,
            duckUs: us(m.duckStart, m.duckEnd),
            duckOverlapUs: duckOverlapUs,
            overlayUs: us(m.duckEnd, m.overlayEnd),
            overlayOverlapUs: overlayOverlapUs,
            scheduleUs: us(m.overlayEnd, m.handlerEnd),
            scheduleOverlapUs: scheduleOverlapUs,
            prepareUs: us(m.finalizeStart, m.watchStart),
            prepareOverlapUs: prepareOverlapUs,
            watchUs: us(m.watchStart, m.awaitStart),
            watchOverlapUs: watchOverlapUs,
            unattributedUs: us(m.firstDecision, m.firstVisit) - covered
        )
    }

    // Only integer measurements cross the public logging boundary.
    func log(to logger: Logger, received: Instant) {
        let gap = gapFields()
        let contention = contentionFields()
        let detail = fields(received: received)
        logger.notice("""
            Stop gap gapUs=\(Int(gap.gapUs), privacy: .public) mainCPUUs=\(Int(gap.mainCPUUs), privacy: .public) \
            offCPUUs=\(Int(gap.offCPUUs), privacy: .public) mainQueueUs=\(Int(gap.mainQueueUs), privacy: .public) \
            sourcesUs=\(Int(gap.sourcesUs), privacy: .public) idleUs=\(Int(gap.idleUs), privacy: .public) \
            wakeUs=\(Int(gap.wakeUs), privacy: .public) finalizeUs=\(Int(gap.finalizeUs), privacy: .public) \
            awaitUs=\(Int(gap.awaitUs), privacy: .public)
            """)
        logger.notice("""
            Stop contention callbackDelta=\(Int(contention.callbackDelta), privacy: .public) retries=\(Int(contention.retries), privacy: .public) \
            firstDecisionUs=\(Int(contention.firstDecisionUs), privacy: .public) firstVisitUs=\(Int(contention.firstVisitUs), privacy: .public) \
            firstWaitUs=\(Int(contention.firstWaitUs), privacy: .public) rejectUs=\(Int(contention.rejectUs), privacy: .public) \
            retryToCloseUs=\(Int(contention.retryToCloseUs), privacy: .public) closeUs=\(Int(contention.closeUs), privacy: .public) \
            boundaryUs=\(Int(contention.boundaryUs), privacy: .public) teardownUs=\(Int(contention.teardownUs), privacy: .public) \
            handlerEndUs=\(Int(contention.handlerEndUs), privacy: .public) finalizeStartUs=\(Int(contention.finalizeStartUs), privacy: .public) \
            awaitStartUs=\(Int(contention.awaitStartUs), privacy: .public) dispatchUs=\(Int(contention.dispatchUs), privacy: .public) \
            dispatchOverlapUs=\(Int(contention.dispatchOverlapUs), privacy: .public) duckUs=\(Int(contention.duckUs), privacy: .public) \
            duckOverlapUs=\(Int(contention.duckOverlapUs), privacy: .public) overlayUs=\(Int(contention.overlayUs), privacy: .public) \
            overlayOverlapUs=\(Int(contention.overlayOverlapUs), privacy: .public) scheduleUs=\(Int(contention.scheduleUs), privacy: .public) \
            scheduleOverlapUs=\(Int(contention.scheduleOverlapUs), privacy: .public) prepareUs=\(Int(contention.prepareUs), privacy: .public) \
            prepareOverlapUs=\(Int(contention.prepareOverlapUs), privacy: .public) watchUs=\(Int(contention.watchUs), privacy: .public) \
            watchOverlapUs=\(Int(contention.watchOverlapUs), privacy: .public) unattributedUs=\(Int(contention.unattributedUs), privacy: .public)
            """)
        logger.notice("""
            Capture drain entryUs=\(Int(detail.entryUs), privacy: .public) submitUs=\(Int(detail.submitUs), privacy: .public) \
            queueUs=\(Int(detail.queueUs), privacy: .public) setupUs=\(Int(detail.setupUs), privacy: .public) \
            freshUs=\(Int(detail.freshUs), privacy: .public) rollUs=\(Int(detail.rollUs), privacy: .public) \
            finishQueueUs=\(Int(detail.finishQueueUs), privacy: .public) finishUs=\(Int(detail.finishUs), privacy: .public) \
            handoffUs=\(Int(detail.handoffUs), privacy: .public) receiveUs=\(Int(detail.receiveUs), privacy: .public) \
            deferredFrames=\(Int(detail.deferredFrames), privacy: .public) converterFrames=\(Int(detail.converterFrames), privacy: .public) \
            quietRetries=\(Int(detail.quietRetries), privacy: .public)
            """)
    }
}
