import Foundation

/// Persisted kill-switch for Apple Voice Processing (`AUVoiceIO`) on non-Bluetooth
/// inputs. Defaults ON for built-in and USB mics; Bluetooth headsets stay on raw
/// capture (see `VoiceIsolationPolicy.supportsVoiceProcessing(transportTag:)`).
///
/// Override locally with:
/// `defaults write singhkays.Kalam internal.audio.voiceIsolationEnabled -bool NO`
enum VoiceIsolationConfiguration {
    static let enabledKey = "internal.audio.voiceIsolationEnabled"
    static let defaultEnabled = true

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: enabledKey) != nil else {
            return defaultEnabled
        }
        return defaults.bool(forKey: enabledKey)
    }
}

/// Privacy-safe telemetry label for Voice Processing state in start logs.
enum VoiceProcessingTelemetryMode: String, Sendable, Equatable {
    case off
    case active
    case fallback
}

/// Privacy-safe reason why Voice Processing latched back to raw capture.
enum VoiceIsolationFallbackReason: String, Sendable, Equatable {
    case enableThrew
    case objcException
    case startFailed
    case deviceHijacked
    case configChangeLoop
}

enum VoiceIsolationDesiredPath: Sendable, Equatable {
    case raw
    case voiceProcessing
    case rawFallback(VoiceIsolationFallbackReason)
}

enum VoiceIsolationConfigChangeOutcome: Sendable, Equatable {
    case ignored
    case keepVoiceProcessing
    case latchedFallback
}

/// Pure, framework-free state machine mirroring `app/docs/specs/VoiceIsolation.tla`.
/// Tracks whether Voice Processing is enabled, latches per-device fallback to raw
/// capture after a failure or configuration-change storm (>3 events in 30 s), and
/// clears the latch when the microphone changes or the flag is toggled.
struct VoiceIsolationPolicy: Sendable, Equatable {
    static let reconfigureWindowMs: Int64 = 30_000
    static let maxReconfiguresBeforeFallback: Int = 3

    private enum Mode: Sendable, Equatable {
        case off
        case active(deviceKey: String?, reconfigureTimestampsMs: [Int64])
        case fallback(deviceKey: String?, reason: VoiceIsolationFallbackReason)
    }

    private var mode: Mode

    init(enabled: Bool = false) {
        self.mode = enabled ? .active(deviceKey: nil, reconfigureTimestampsMs: []) : .off
    }

    var isEnabled: Bool {
        if case .off = mode { return false }
        return true
    }

    var isFallbackLatched: Bool {
        if case .fallback = mode { return true }
        return false
    }

    var telemetryMode: VoiceProcessingTelemetryMode {
        switch mode {
        case .off:
            return .off
        case .active:
            return .active
        case .fallback:
            return .fallback
        }
    }

    var fallbackReason: VoiceIsolationFallbackReason? {
        if case .fallback(_, let reason) = mode { return reason }
        return nil
    }

    var activeDeviceKey: String? {
        switch mode {
        case .off:
            return nil
        case .active(let deviceKey, _):
            return deviceKey
        case .fallback(let deviceKey, _):
            return deviceKey
        }
    }

    /// Toggling between disabled and enabled clears any latched fallback and
    /// reconfiguration history. Redundant calls with the same value are no-ops
    /// so a latched device stays latched across steady-state flag syncs.
    mutating func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        mode = enabled ? .active(deviceKey: nil, reconfigureTimestampsMs: []) : .off
    }

    /// Whether Apple Voice Processing (`AUVoiceIO`) should be used for a given
    /// CoreAudio transport tag.
    ///
    /// Bluetooth is intentionally excluded (matching `targetRingBufferFrames` and
    /// `shouldPrepareAfterDelivery` in `AudioRecorder.swift`):
    /// 1. Instantiating `AUVoiceIO` during idle `prepare()` builds a full-duplex
    ///    mic+speaker aggregate that immediately switches AirPods/BT output into
    ///    mono `BluetoothFormatSCO` (HFP), degrading A2DP playback before the
    ///    hotkey is even pressed.
    /// 2. Live A2DP↔SCO stream negotiation triggers `AUVPAggregate` stream-wait
    ///    timeouts and `AVAudioEngineConfigurationChange` storms (`configChangeLoop`),
    ///    causing multi-second start/stop stalls on the first press.
    /// 3. AirPods/BT headsets already perform hardware ECNR (`HwHasVP = 1`), so
    ///    raw capture already delivers a ~`-60 dB` noise floor at `40–54 ms` start
    ///    latency while keeping A2DP stereo audio intact while idle.
    static func supportsVoiceProcessing(transportTag: String?) -> Bool {
        transportTag != "bluetooth"
    }

    mutating func resolveDesiredPath(
        for deviceKey: String?,
        transportTag: String? = nil
    ) -> VoiceIsolationDesiredPath {
        // Bypass Bluetooth without latching fallback or clearing state tracked
        // for other microphones, so switching back to built-in/USB resumes VP.
        guard Self.supportsVoiceProcessing(transportTag: transportTag) else {
            return .raw
        }
        switch mode {
        case .off:
            return .raw
        case .active(let currentKey, var timestamps):
            if currentKey != deviceKey {
                timestamps = []
            }
            mode = .active(deviceKey: deviceKey, reconfigureTimestampsMs: timestamps)
            return .voiceProcessing
        case .fallback(let latchedKey, let reason):
            if latchedKey != deviceKey {
                mode = .active(deviceKey: deviceKey, reconfigureTimestampsMs: [])
                return .voiceProcessing
            }
            return .rawFallback(reason)
        }
    }

    mutating func recordFailure(_ reason: VoiceIsolationFallbackReason, for deviceKey: String?) {
        guard isEnabled else { return }
        mode = .fallback(deviceKey: deviceKey, reason: reason)
    }

    mutating func recordConfigurationChange(at nowMs: Int64, for deviceKey: String?) -> VoiceIsolationConfigChangeOutcome {
        guard case .active(let currentKey, var timestamps) = mode,
              currentKey == deviceKey else {
            return .ignored
        }
        timestamps.removeAll { nowMs - $0 > Self.reconfigureWindowMs }
        timestamps.append(nowMs)
        if timestamps.count > Self.maxReconfiguresBeforeFallback {
            mode = .fallback(deviceKey: currentKey, reason: .configChangeLoop)
            return .latchedFallback
        }
        mode = .active(deviceKey: currentKey, reconfigureTimestampsMs: timestamps)
        return .keepVoiceProcessing
    }

    mutating func resetForDeviceChange() {
        guard isEnabled else { return }
        mode = .active(deviceKey: nil, reconfigureTimestampsMs: [])
    }
}
