import CoreFoundation
import Foundation

/// Privacy-safe end-to-end interaction timing and outcome summary for one
/// dictation stop-to-delivery cycle (key-up through capture drain, prep, ASR,
/// post-processing, AX resolution, settle, dispatch, and verified insertion).
/// Contains only integer millisecond timings and closed enum/allowlisted status
/// labels — never transcript text, audio content, app names, or paths.
struct InteractionStageMetrics: Sendable, Equatable {
    enum Outcome: String, Sendable, Equatable {
        case pasted
        case held
        case heldUnconfirmed = "held-unconfirmed"
        case noSpeech = "no-speech"
        case asrEmpty = "asr-empty"
        case postProcessEmpty = "post-process-empty"
        case asrFailed = "asr-failed"
        case emptyCapture = "empty-capture"
        case capturePathology = "capture-pathology"
        case earlyLimit = "early-limit"
        case earlyInterrupted = "early-interrupted"
        case cancelled
        case superseded
    }

    enum Recovery: String, Sendable, Equatable {
        case none
        case held
        case heldUnconfirmed = "held-unconfirmed"
        case fallbackUnicode = "fallback-unicode"
        case fallbackCmdV = "fallback-cmd-v"
        case fallbackCmdVPid = "fallback-cmd-v-pid"
        case fallbackAX = "fallback-ax"
        case capturedElement = "captured-element"
        case activatedApp = "activated-app"
        case rawFallback = "raw-fallback"
        case chunkFallback = "chunk-fallback"
    }

    enum PasteLeg: String, Sendable, Equatable {
        case none
        case ax
        case axCaptured = "ax-captured"
        case unicode
        case cmdV = "cmd-v"
        case cmdVPid = "cmd-v-pid"
        case axFallback = "ax-fallback"
    }

    enum SpeculativeMode: String, Sendable, Equatable {
        case off
        case miss
        case hit
        case chunked
    }

    var captureDrainedMs: Int
    var modelWaitMs: Int
    var audioPrepMs: Int
    var asrMs: Int
    // Session totals include overlapping speculative calls. They are not
    // additive with asrMs, the user-visible release-path stage.
    var asrQueueMs: Int
    var asrInferenceMs: Int
    var postProcessMs: Int
    /// Includes focus revalidation before Unicode bursts.
    var axResolveMs: Int
    /// Includes both key-event settle and any waits between Unicode bursts.
    var pasteSettleMs: Int
    /// Includes Unicode chunking, event construction and posting.
    var dispatchMs: Int
    /// Readback-based editor verification for AX insertion.
    var verifiedInsertMs: Int
    var longestMainThreadStallMs: Int
    var totalMs: Int
    var outcome: Outcome
    var recovery: Recovery
    var pasteLeg: PasteLeg
    var speculative: SpeculativeMode
    var transport: String
    var postRollExit: PostRollDecision.ExitReason
    var keyUpSnrDb: Int
    var keyUpQuietMs: Int
    var tailFloorDb: Int
    var tailMaxDb: Int
    var quietResetCount: Int
    var specReason: SpeculativeDiagnosticReason
    var specDetailDb: Int
    var screenVocabTerms: Int
    var screenVocabMatches: Int
    var transportTag: String { transport }

    private static let allowedTransports: Set<String> = [
        "builtin", "usb", "bluetooth", "aggregate", "virtual", "other", "unknown"
    ]

    init(
        captureDrainedMs: Int = 0,
        modelWaitMs: Int = 0,
        audioPrepMs: Int = 0,
        asrMs: Int = 0,
        asrQueueMs: Int = 0,
        asrInferenceMs: Int = 0,
        postProcessMs: Int = 0,
        axResolveMs: Int = 0,
        pasteSettleMs: Int = 0,
        dispatchMs: Int = 0,
        verifiedInsertMs: Int = 0,
        longestMainThreadStallMs: Int = 0,
        totalMs: Int = 0,
        outcome: Outcome,
        recovery: Recovery = .none,
        pasteLeg: PasteLeg = .none,
        speculative: SpeculativeMode = .off,
        transport: String = AudioTransportTag.unknown,
        postRollExit: PostRollDecision.ExitReason = .none,
        keyUpSnrDb: Int = 0,
        keyUpQuietMs: Int = 0,
        tailFloorDb: Int = -120,
        tailMaxDb: Int = -120,
        quietResetCount: Int = 0,
        specReason: SpeculativeDiagnosticReason = .none,
        specDetailDb: Int = -120,
        screenVocabTerms: Int = 0,
        screenVocabMatches: Int = 0
    ) {
        self.captureDrainedMs = max(0, captureDrainedMs)
        self.modelWaitMs = max(0, modelWaitMs)
        self.audioPrepMs = max(0, audioPrepMs)
        self.asrMs = max(0, asrMs)
        self.asrQueueMs = max(0, asrQueueMs)
        self.asrInferenceMs = max(0, asrInferenceMs)
        self.postProcessMs = max(0, postProcessMs)
        self.axResolveMs = max(0, axResolveMs)
        self.pasteSettleMs = max(0, pasteSettleMs)
        self.dispatchMs = max(0, dispatchMs)
        self.verifiedInsertMs = max(0, verifiedInsertMs)
        self.longestMainThreadStallMs = max(0, longestMainThreadStallMs)
        self.totalMs = max(0, totalMs)
        self.outcome = outcome
        self.recovery = recovery
        self.pasteLeg = pasteLeg
        self.speculative = speculative
        self.transport = Self.allowedTransports.contains(transport) ? transport : AudioTransportTag.unknown
        self.postRollExit = postRollExit
        self.keyUpSnrDb = keyUpSnrDb
        self.keyUpQuietMs = max(0, keyUpQuietMs)
        self.tailFloorDb = tailFloorDb
        self.tailMaxDb = tailMaxDb
        self.quietResetCount = max(0, quietResetCount)
        self.specReason = specReason
        self.specDetailDb = specDetailDb
        self.screenVocabTerms = max(0, screenVocabTerms)
        self.screenVocabMatches = max(0, screenVocabMatches)
    }

    func summaryLine() -> String {
        [
            "captureDrainedMs=\(captureDrainedMs)",
            "modelWaitMs=\(modelWaitMs)",
            "audioPrepMs=\(audioPrepMs)",
            "asrMs=\(asrMs)",
            "asrQueueMs=\(asrQueueMs)",
            "asrInferenceMs=\(asrInferenceMs)",
            "postProcessMs=\(postProcessMs)",
            "axResolveMs=\(axResolveMs)",
            "pasteSettleMs=\(pasteSettleMs)",
            "dispatchMs=\(dispatchMs)",
            "verifiedInsertMs=\(verifiedInsertMs)",
            "longestMainThreadStallMs=\(longestMainThreadStallMs)",
            "totalMs=\(totalMs)",
            "outcome=\(outcome.rawValue)",
            "recovery=\(recovery.rawValue)",
            "pasteLeg=\(pasteLeg.rawValue)",
            "speculative=\(speculative.rawValue)",
            "transport=\(transport)",
            "postRollExit=\(postRollExit.rawValue)",
            "keyUpSnrDb=\(keyUpSnrDb)",
            "keyUpQuietMs=\(keyUpQuietMs)",
            "tailFloorDb=\(tailFloorDb)",
            "tailMaxDb=\(tailMaxDb)",
            "quietResetCount=\(quietResetCount)",
            "specReason=\(specReason.rawValue)",
            "specDetailDb=\(specDetailDb)",
            "screenVocabTerms=\(screenVocabTerms)",
            "screenVocabMatches=\(screenVocabMatches)",
        ].joined(separator: " ")
    }
}

/// Measures the longest synchronous main-thread runloop turn stall during one
/// dictation stop-to-completion window without allocating in steady state or
/// leaving observers attached when idle.
@MainActor
final class MainThreadStallTracker {
    private let now: () -> ContinuousClock.Instant
    private nonisolated(unsafe) var observer: CFRunLoopObserver?
    weak var drainTrace: CaptureDrainTrace?
    private var activeTurnStart: ContinuousClock.Instant?
    private var longestStall: Duration = .zero
    private var finished = false

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    func begin() {
        guard !finished, observer == nil else { return }
        activeTurnStart = now()

        let activities: CFRunLoopActivity = [.afterWaiting, .beforeSources, .beforeWaiting, .exit]
        let weakSelf = Unmanaged.passUnretained(self)
        var context = CFRunLoopObserverContext(
            version: 0,
            info: weakSelf.toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        guard let created = CFRunLoopObserverCreate(
            kCFAllocatorDefault,
            activities.rawValue,
            true,
            0,
            { _, activity, info in
                guard let info else { return }
                let tracker = Unmanaged<MainThreadStallTracker>.fromOpaque(info).takeUnretainedValue()
                MainActor.assumeIsolated {
                    tracker.handleRunLoopActivity(activity)
                }
            },
            &context
        ) else { return }

        observer = created
        CFRunLoopAddObserver(CFRunLoopGetMain(), created, .commonModes)
    }

    func finish() -> Int {
        if !finished {
            sampleActiveTurnIfNeeded()
            finished = true
        }
        if let observer {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
            CFRunLoopObserverInvalidate(observer)
            self.observer = nil
        }
        return longestStallMs
    }

    var longestStallMs: Int {
        max(0, Int(longestStall.millisecondsDouble.rounded()))
    }

    private func handleRunLoopActivity(_ activity: CFRunLoopActivity) {
        guard !finished else { return }
        if let trace = drainTrace {
            let tick = ContinuousClock.now
            let wake = activity.contains(.afterWaiting)
            let sources = activity.contains(.beforeSources)
            let idle = activity.contains(.beforeWaiting)
            trace.mark {
                guard $0.handlerEnd != nil else { return }
                if wake && $0.wake == nil { $0.wake = tick }
                if sources && $0.sources == nil { $0.sources = tick }
                if idle && $0.idle == nil { $0.idle = tick }
            }
            if trace.marks.firstVisit != nil { drainTrace = nil }
        }
        if activity.contains(.afterWaiting) || activity.contains(.beforeSources) {
            if activeTurnStart == nil {
                activeTurnStart = now()
            }
        }
        if activity.contains(.beforeWaiting) || activity.contains(.exit) {
            sampleActiveTurnIfNeeded()
        }
    }

    private func sampleActiveTurnIfNeeded() {
        guard let start = activeTurnStart else { return }
        let elapsed = max(.zero, start.duration(to: now()))
        if elapsed > longestStall {
            longestStall = elapsed
        }
        activeTurnStart = nil
    }

    deinit {
        if let observer {
            CFRunLoopObserverInvalidate(observer)
        }
    }
}
