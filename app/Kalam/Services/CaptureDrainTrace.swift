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

    func fields(received: Instant) -> String {
        let m = marks
        func us(_ a: Instant?, _ b: Instant?) -> Int {
            guard let a, let b else { return -1 }
            let d = a.duration(to: b).components
            return Int(d.seconds * 1_000_000 + d.attoseconds / 1_000_000_000_000)
        }
        return "entryUs=\(us(released, m.entered)) submitUs=\(us(released, m.submitted)) queueUs=\(us(m.submitted, m.entered))"
            + " setupUs=\(us(m.entered, m.polling)) freshUs=\(us(m.polling, m.fresh))"
            + " rollUs=\(us(m.polling, m.decided)) finishQueueUs=\(us(m.decided, m.finishing))"
            + " finishUs=\(us(m.finishing, m.finished)) handoffUs=\(us(m.finished, m.delivered))"
            + " receiveUs=\(us(m.delivered, received)) deferredFrames=\(m.deferredFrames)"
            + " converterFrames=\(m.converterFrames) quietRetries=\(m.quietRetries)"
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

    func gapFields() -> String {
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
        return "gapUs=\(wall) mainCPUUs=\(cpu) offCPUUs=\(off) mainQueueUs=\(sinceReturn(m.queueTurn))"
            + " sourcesUs=\(sinceReturn(m.sources)) idleUs=\(sinceReturn(m.idle)) wakeUs=\(sinceReturn(m.wake))"
            + " finalizeUs=\(sinceReturn(m.finalizeStart)) awaitUs=\(sinceReturn(m.awaitStart))"
    }

    func contentionFields() -> String {
        let m = marks
        func us(_ a: Instant?, _ b: Instant?) -> Int {
            guard let a, let b else { return -1 }
            let d = a.duration(to: b).components
            return Int(d.seconds * 1_000_000 + d.attoseconds / 1_000_000_000_000)
        }
        var fields = ["callbackDelta=\(m.firstDelta)", "retries=\(m.quietRetries)"]
        func span(_ key: String, _ a: Instant?, _ b: Instant?) {
            fields.append("\(key)Us=\(us(a,b))")
        }
        span("firstDecision", released, m.firstDecision)
        span("firstVisit", released, m.firstVisit)
        span("firstWait", m.firstDecision, m.firstVisit)
        span("reject", released, m.firstReject)
        span("retryToClose", m.firstReject, m.closed)
        span("close", released, m.closed)
        span("boundary", m.finishing, m.closed)
        span("teardown", m.closed, m.finished)
        span("handlerEnd", released, m.handlerEnd)
        span("finalizeStart", released, m.finalizeStart)
        span("awaitStart", released, m.awaitStart)
        var covered = 0
        func stage(_ key: String, _ a: Instant?, _ b: Instant?) {
            span(key,a,b)
            guard let a, let b, let start = m.firstDecision, let end = m.firstVisit else { return }
            let overlap = max(0, us(max(a,start),min(b,end)))
            covered += overlap
            fields.append("\(key)OverlapUs=\(overlap)")
        }
        stage("dispatch",m.submitted,m.duckStart)
        stage("duck",m.duckStart,m.duckEnd)
        stage("overlay",m.duckEnd,m.overlayEnd)
        stage("schedule",m.overlayEnd,m.handlerEnd)
        stage("prepare",m.finalizeStart,m.watchStart)
        stage("watch",m.watchStart,m.awaitStart)
        fields.append("unattributedUs=\(us(m.firstDecision,m.firstVisit) - covered)")
        return fields.joined(separator: " ")
    }
}
