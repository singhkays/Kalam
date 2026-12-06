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
    var postProcessMs: Int
    var axResolveMs: Int
    var pasteSettleMs: Int
    var dispatchMs: Int
    var verifiedInsertMs: Int
    var longestMainThreadStallMs: Int
    var totalMs: Int
    var outcome: Outcome
    var recovery: Recovery
    var pasteLeg: PasteLeg
    var speculative: SpeculativeMode
    var transport: String
    var transportTag: String { transport }

    private static let allowedTransports: Set<String> = [
        "builtin", "usb", "bluetooth", "aggregate", "virtual", "other", "unknown"
    ]

    init(
        captureDrainedMs: Int = 0,
        modelWaitMs: Int = 0,
        audioPrepMs: Int = 0,
        asrMs: Int = 0,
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
        transport: String = AudioTransportTag.unknown
    ) {
        self.captureDrainedMs = max(0, captureDrainedMs)
        self.modelWaitMs = max(0, modelWaitMs)
        self.audioPrepMs = max(0, audioPrepMs)
        self.asrMs = max(0, asrMs)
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
    }

    func summaryLine() -> String {
        [
            "captureDrainedMs=\(captureDrainedMs)",
            "modelWaitMs=\(modelWaitMs)",
            "audioPrepMs=\(audioPrepMs)",
            "asrMs=\(asrMs)",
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
        ].joined(separator: " ")
    }
}

/// Measures the longest synchronous main-thread runloop turn stall during one
/// dictation stop-to-completion window without allocating in steady state or
/// leaving observers attached when idle.
@MainActor
final class MainThreadStallTracker {
    private let now: () -> CFAbsoluteTime
    private nonisolated(unsafe) var observer: CFRunLoopObserver?
    private var activeTurnStart: CFAbsoluteTime?
    private var longestStallSeconds: CFAbsoluteTime = 0
    private var finished = false

    init(now: @escaping () -> CFAbsoluteTime = { CFAbsoluteTimeGetCurrent() }) {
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
        max(0, Int((longestStallSeconds * 1000.0).rounded()))
    }

    private func handleRunLoopActivity(_ activity: CFRunLoopActivity) {
        guard !finished else { return }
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
        let elapsed = max(0, now() - start)
        if elapsed > longestStallSeconds {
            longestStallSeconds = elapsed
        }
        activeTurnStart = nil
    }

    deinit {
        if let observer {
            CFRunLoopObserverInvalidate(observer)
        }
    }
}
