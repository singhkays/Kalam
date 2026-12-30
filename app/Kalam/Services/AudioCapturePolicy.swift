import Foundation
@preconcurrency import AVFoundation
import CoreAudio

/// Immutable, framework-light capture format signature for headless-testable
/// format-agreement checks across prepare and post-start.
struct AudioFormatSignature: Sendable, Equatable {
    let sampleRate: Double
    let channelCount: AVAudioChannelCount
    let commonFormat: AVAudioCommonFormat
    let isInterleaved: Bool

    init(
        sampleRate: Double,
        channelCount: AVAudioChannelCount,
        commonFormat: AVAudioCommonFormat = .pcmFormatFloat32,
        isInterleaved: Bool = false
    ) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.commonFormat = commonFormat
        self.isInterleaved = isInterleaved
    }

    init(_ format: AVAudioFormat) {
        self.init(
            sampleRate: format.sampleRate,
            channelCount: format.channelCount,
            commonFormat: format.commonFormat,
            isInterleaved: format.isInterleaved
        )
    }

    var isValid: Bool {
        sampleRate.isFinite && sampleRate > 0 && channelCount > 0
    }

    var isDirectTargetFormat: Bool {
        abs(sampleRate - 16_000) < 1.0 && channelCount == 1 && !isInterleaved && commonFormat == .pcmFormatFloat32
    }

    func matchesSampleRate(_ rate: Double) -> Bool {
        rate.isFinite && rate > 0 && abs(sampleRate - rate) < 1.0
    }

    func matchesRateAndChannels(sampleRate: Double, channelCount: AVAudioChannelCount) -> Bool {
        matchesSampleRate(sampleRate) && self.channelCount == channelCount
    }

    func matchesRateAndChannels(_ other: AudioFormatSignature) -> Bool {
        matchesRateAndChannels(sampleRate: other.sampleRate, channelCount: other.channelCount)
    }
}

/// Pure validation rules for live capture format agreement and warm-pool spare
/// adoption. Headless-testable without live CoreAudio hardware.
enum AudioCaptureFormatValidation {
    enum MismatchReason: String, Sendable, Equatable {
        case invalidLiveInputFormat
        case attachedSinkDivergedFromInputBus
        case outputBusDivergedFromInputBus
        case hardwareSampleRateDiverged
        case converterDivergedFromSink
        case boundDeviceDiverged
    }

    /// Validates that an attached sink/tap format, live engine input/output bus
    /// formats, bound CoreAudio hardware sample rate, converter format, and bound
    /// device ID all agree. Returns `nil` when consistent, or the first mismatch.
    static func validateLiveCapture(
        attachedFormat: AudioFormatSignature?,
        liveInputBusFormat: AudioFormatSignature,
        liveOutputBusFormat: AudioFormatSignature?,
        hardwareNominalSampleRate: Double?,
        converterFormat: (sampleRate: Double, channelCount: AVAudioChannelCount)?,
        expectedDeviceID: AudioDeviceID?,
        liveBoundDeviceID: AudioDeviceID?
    ) -> MismatchReason? {
        guard liveInputBusFormat.isValid else {
            return .invalidLiveInputFormat
        }
        if let expectedDeviceID, let liveBoundDeviceID, expectedDeviceID != liveBoundDeviceID {
            return .boundDeviceDiverged
        }
        if let hardwareNominalSampleRate, hardwareNominalSampleRate.isFinite, hardwareNominalSampleRate > 0,
           !liveInputBusFormat.matchesSampleRate(hardwareNominalSampleRate) {
            return .hardwareSampleRateDiverged
        }
        if let attachedFormat {
            guard attachedFormat.isValid,
                  attachedFormat.matchesRateAndChannels(liveInputBusFormat),
                  attachedFormat.commonFormat == liveInputBusFormat.commonFormat,
                  attachedFormat.isInterleaved == liveInputBusFormat.isInterleaved else {
                return .attachedSinkDivergedFromInputBus
            }
            if let liveOutputBusFormat, liveOutputBusFormat.isValid,
               !liveOutputBusFormat.matchesRateAndChannels(attachedFormat) {
                return .outputBusDivergedFromInputBus
            }
            if !attachedFormat.isDirectTargetFormat, let converterFormat {
                if !attachedFormat.matchesRateAndChannels(
                    sampleRate: converterFormat.sampleRate,
                    channelCount: converterFormat.channelCount
                ) {
                    return .converterDivergedFromSink
                }
            }
        } else if let liveOutputBusFormat, liveOutputBusFormat.isValid,
                  !liveOutputBusFormat.matchesRateAndChannels(liveInputBusFormat) {
            return .outputBusDivergedFromInputBus
        }
        return nil
    }
}

/// Decides whether `prepare()` must rebuild the audio graph. Extracted from
/// `AudioRecorder.prepare` so the early-return logic is headless-testable
/// (microphone recovery after sleep or device change; the test host cannot touch `engine.inputNode`).
enum AudioPrepareDecision {
    static func matchesBinding(prepared: AudioDeviceID?, actual: AudioDeviceID?) -> Bool {
        prepared == nil || prepared == actual
    }

    static func shouldReconfigure(
        isPrepared: Bool,
        lastDeviceID: AudioDeviceID?,
        preferredDeviceID: AudioDeviceID?,
        invalidated: Bool,
        lastBoundDeviceID: AudioDeviceID? = nil,
        currentExpectedBoundDeviceID: AudioDeviceID? = nil,
        liveBoundDeviceID: AudioDeviceID? = nil,
        attachedFormat: AudioFormatSignature? = nil,
        currentInputFormat: AudioFormatSignature? = nil,
        currentOutputFormat: AudioFormatSignature? = nil,
        hardwareNominalSampleRate: Double? = nil,
        lastVoiceProcessing: Bool = false,
        wantedVoiceProcessing: Bool = false
    ) -> Bool {
        guard isPrepared,
              lastDeviceID == preferredDeviceID,
              !invalidated,
              lastVoiceProcessing == wantedVoiceProcessing else {
            return true
        }
        if let lastBoundDeviceID, let currentExpectedBoundDeviceID,
           lastBoundDeviceID != currentExpectedBoundDeviceID {
            return true
        }
        if let lastBoundDeviceID, let liveBoundDeviceID,
           lastBoundDeviceID != liveBoundDeviceID {
            return true
        }
        if let currentInputFormat {
            guard currentInputFormat.isValid else { return true }
            if let attachedFormat,
               !(attachedFormat.matchesRateAndChannels(currentInputFormat)
                 && attachedFormat.commonFormat == currentInputFormat.commonFormat
                 && attachedFormat.isInterleaved == currentInputFormat.isInterleaved) {
                return true
            }
            if let attachedFormat, let currentOutputFormat, currentOutputFormat.isValid,
               !currentOutputFormat.matchesRateAndChannels(attachedFormat) {
                return true
            }
            if let hardwareNominalSampleRate, hardwareNominalSampleRate.isFinite, hardwareNominalSampleRate > 0,
               !currentInputFormat.matchesSampleRate(hardwareNominalSampleRate) {
                return true
            }
        } else if let attachedFormat, let hardwareNominalSampleRate,
                  hardwareNominalSampleRate.isFinite, hardwareNominalSampleRate > 0,
                  !attachedFormat.matchesSampleRate(hardwareNominalSampleRate) {
            return true
        }
        return false
    }
}

/// Snapshot of a finished capture session. Counts and peak level only —
/// never audio content. Consumed by `CaptureHealthGuard` (see
/// SpeechQualityGuard.swift) to refuse pasting unusable bytes.
struct CaptureStats: Sendable, Equatable {
    var sampleCount: Int
    var durationMs: Int
    var callbacks: Int
    var dropped: Int
    var nonZeroCount: Int

    static let empty = CaptureStats(
        sampleCount: 0, durationMs: 0, callbacks: 0,
        dropped: 0, nonZeroCount: 0)
}

/// Mid-hold stall watchdog state (Bluetooth-dropout hardening). Polls the
/// published tap-callback count; reports `.warn` once when no new audio
/// arrives for `stallThresholdMs`, and `.recovered` when the stream resumes
/// after a warning (so the caller can heal the indicator). Pure; the
/// polling loop lives in DictationRuntime.
enum MicStallEvent: Sendable, Equatable {
    case ok
    case warn
    case recovered
}

struct MicStallMonitor: Sendable {
    /// Covers the worst observed Bluetooth engine start (~450 ms) plus
    /// converter priming with wide margin; the first poll only baselines.
    static let graceMs = 2500
    static let pollIntervalMs = 1000
    /// Two consecutive stalled polls (matches the ~2.4 s systematic AirPods
    /// stall: warns ~4.5 s into a dead hold instead of wasting all of it).
    static let stallThresholdMs = 2000

    private(set) var lastCount: Int?
    private(set) var stalledMs = 0
    private(set) var warned = false

    /// Returns the single action for this poll. Warns at most once per
    /// stall episode; a resume re-arms the next episode.
    mutating func observe(count: Int) -> MicStallEvent {
        defer { lastCount = count }
        guard let last = lastCount else { return .ok }
        if count != last {
            stalledMs = 0
            if warned {
                warned = false
                return .recovered
            }
            return .ok
        }
        stalledMs += Self.pollIntervalMs
        if !warned, stalledMs >= Self.stallThresholdMs {
            warned = true
            return .warn
        }
        return .ok
    }
}

/// Pure policy behind the bounded engine start (2026-09-09 audio-start
/// hardening design plan). Framework-free so the deadline and outcome
/// classification are headless-testable.
///
/// Background: `AVAudioEngine.start()` used to run synchronously on the main
/// thread. When the HAL wedges mid-start (USB device churn: `error 35` /
/// `no such object` cascade, `AVAudioIONodeImpl err = 1852797029`), the call
/// parks indefinitely instead of throwing — freezing the entire app, overlay
/// timer included, and making quit impossible. The start now runs off-main
/// under a hard deadline owned here.
enum AudioStartPolicy {
    /// Hard deadline for the entire bounded start, including the one recovery
    /// re-prepare + retry that lives inside `startCollecting`. 2000 ms covers
    /// the worst observed Bluetooth start (~450 ms — see
    /// `MicStallMonitor.graceMs`) with wide margin while keeping the perceived
    /// hang under ~2 s. A wedged HAL never returns, so this is the only bound.
    /// Revisit only with a measured `toEngineMs` distribution that approaches
    /// the margin.
    static let timeoutMs: Int = 2000

    /// Hard deadline for idle launch / device-change audio graph preparation.
    static let idlePrepareTimeoutMs: Int = 5000

    /// Poll cadence while waiting for a still-in-flight previous attempt to
    /// clear the engine (supersede path). Short enough that a superseding
    /// press feels immediate; cheap by construction.
    static let inFlightWaitPollMs: Int = 25

    /// Outcomes of a bounded start attempt.
    /// - `started`: engine live, tap installed, session may commit.
    /// - `failed`: the attempt threw (device gone, permission, bind error…).
    /// - `timedOut`: the deadline elapsed first — the attempt may still be
    ///   parked inside CoreAudio and will self-clean when/if it returns.
    /// - `superseded`: the press was abandoned while in flight (key-up, Esc,
    ///   second press, device change, wake, quit). Never surfaces a toast.
    enum Outcome: Equatable, Sendable {
        case started
        case timedOut
        case failed
        case superseded
    }

    /// Single classification point for a completed or abandoned attempt.
    /// Precedence: abandonment wins (the session is no longer wanted — even a
    /// technically-successful start must self-clean, never commit), then a
    /// thrown error, then the deadline as fallback.
    static func classify(elapsedMs: Int, didThrow: Bool, wasAbandoned: Bool) -> Outcome {
        if wasAbandoned { return .superseded }
        if didThrow { return .failed }
        if elapsedMs >= timeoutMs { return .timedOut }
        return .started
    }

    /// An abandoned attempt must ALWAYS self-clean (engine stop + graph
    /// invalidation): an engine that started late must never be left running
    /// with no committed session behind it.
    static func shouldSelfClean(wasAbandoned: Bool) -> Bool { wasAbandoned }
}

enum AudioVoiceProcessingStartOutcome: Equatable, Sendable {
    case rawStarted(actualDeviceID: AudioDeviceID?)
    case voiceProcessingStarted(actualDeviceID: AudioDeviceID?)
    case fellBackToRaw(reason: VoiceIsolationFallbackReason, actualDeviceID: AudioDeviceID?)
}

/// Pure orchestrator for the bounded VP start with Obj-C exception capture,
/// post-start device-ID verification, and at most one inline raw fallback retry.
enum AudioVoiceProcessingStartRunner {
    static func start(
        wantedVoiceProcessing: Bool,
        expectedDeviceID: AudioDeviceID?,
        startVP: () throws -> AudioDeviceID?,
        tearDownVPForFallback: () -> Void,
        recordFallback: (VoiceIsolationFallbackReason) -> Void,
        startRaw: () throws -> AudioDeviceID?
    ) throws -> AudioVoiceProcessingStartOutcome {
        guard wantedVoiceProcessing else {
            return .rawStarted(actualDeviceID: try startRaw())
        }

        let actualDeviceID: AudioDeviceID?
        do {
            actualDeviceID = try ObjCExceptionBridge.catching(startVP)
        } catch is ObjCExceptionError {
            tearDownVPForFallback()
            recordFallback(.objcException)
            return .fellBackToRaw(reason: .objcException, actualDeviceID: try startRaw())
        } catch {
            tearDownVPForFallback()
            recordFallback(.startFailed)
            return .fellBackToRaw(reason: .startFailed, actualDeviceID: try startRaw())
        }

        if let expectedDeviceID, actualDeviceID != expectedDeviceID {
            tearDownVPForFallback()
            recordFallback(.deviceHijacked)
            return .fellBackToRaw(reason: .deviceHijacked, actualDeviceID: try startRaw())
        }

        return .voiceProcessingStarted(actualDeviceID: actualDeviceID)
    }
}
