import Foundation
import CoreAudio
import AudioToolbox
import OSLog
import AVFoundation

enum GeneralSettingsKeys {
    static let launchAtLogin = "general.launchAtLogin"
    static let showInDock = "general.showInDock"
    static let escapeCancelsRecording = "general.escapeCancelsRecording"
    static let indicatorPlacementPreset = "general.indicatorPlacementPreset"
    static let indicatorStylePreset = "general.indicatorStylePreset"
    static let appearanceMode = "general.appearanceMode"
    static let selectedInputUID = "audio.selectedInputDeviceUID"
    static let backupMicrophone = "general.backupMicrophone"
    static let muteWhileRecording = "general.muteWhileRecording"
}

struct GeneralSettingsConfiguration: Equatable {
    static let defaults = GeneralSettingsConfiguration(
        launchAtLogin: false,
        showInDock: true,
        escapeCancelsRecording: false,
        indicatorPlacement: .topCenter,
        indicatorStyle: .machined,
        appearanceMode: .system,
        muteWhileRecording: true
    )

    var launchAtLogin: Bool
    var showInDock: Bool
    var escapeCancelsRecording: Bool
    var indicatorPlacement: IndicatorPlacement
    var indicatorStyle: IndicatorStyle
    var appearanceMode: AppearancePreference
    var muteWhileRecording: Bool

    static func load(from defaults: UserDefaults = .standard) -> GeneralSettingsConfiguration {
        let presetRaw = defaults.string(forKey: GeneralSettingsKeys.indicatorPlacementPreset)
        let preset = IndicatorPlacement.migrating(fromStored: presetRaw)

        let styleRaw = defaults.string(forKey: GeneralSettingsKeys.indicatorStylePreset)
        let style = IndicatorStyle.migrating(fromStored: styleRaw)

        return GeneralSettingsConfiguration(
            launchAtLogin: bool(forKey: GeneralSettingsKeys.launchAtLogin, defaults: defaults, fallback: Self.defaults.launchAtLogin),
            showInDock: bool(forKey: GeneralSettingsKeys.showInDock, defaults: defaults, fallback: Self.defaults.showInDock),
            escapeCancelsRecording: bool(forKey: GeneralSettingsKeys.escapeCancelsRecording, defaults: defaults, fallback: Self.defaults.escapeCancelsRecording),
            indicatorPlacement: preset,
            indicatorStyle: style,
            appearanceMode: .migrating(fromStored: defaults.string(forKey: GeneralSettingsKeys.appearanceMode)),
            muteWhileRecording: bool(forKey: GeneralSettingsKeys.muteWhileRecording, defaults: defaults, fallback: Self.defaults.muteWhileRecording)
        )
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(launchAtLogin, forKey: GeneralSettingsKeys.launchAtLogin)
        defaults.set(showInDock, forKey: GeneralSettingsKeys.showInDock)
        defaults.set(escapeCancelsRecording, forKey: GeneralSettingsKeys.escapeCancelsRecording)
        defaults.set(indicatorPlacement.rawValue, forKey: GeneralSettingsKeys.indicatorPlacementPreset)
        defaults.set(indicatorStyle.rawValue, forKey: GeneralSettingsKeys.indicatorStylePreset)
        defaults.set(appearanceMode.rawValue, forKey: GeneralSettingsKeys.appearanceMode)
        defaults.set(muteWhileRecording, forKey: GeneralSettingsKeys.muteWhileRecording)
    }

    private static func bool(forKey key: String, defaults: UserDefaults, fallback: Bool) -> Bool {
        guard defaults.object(forKey: key) != nil else { return fallback }
        return defaults.bool(forKey: key)
    }
}

struct MicrophonePriorityConfiguration: Equatable {
    var priorityUIDs: [String]
    var knownDeviceNames: [String: String]

    private static let priorityUIDsKey = "audio.inputPriorityUIDs"
    private static let knownDeviceNamesKey = "audio.inputKnownDeviceNames"

    static func load(from defaults: UserDefaults = .standard) -> MicrophonePriorityConfiguration {
        let uids = defaults.array(forKey: priorityUIDsKey) as? [String] ?? []
        let names = defaults.dictionary(forKey: knownDeviceNamesKey) as? [String: String] ?? [:]
        return MicrophonePriorityConfiguration(priorityUIDs: uids, knownDeviceNames: names)
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(priorityUIDs, forKey: Self.priorityUIDsKey)
        defaults.set(knownDeviceNames, forKey: Self.knownDeviceNamesKey)
    }

    func saveAndNotify(to defaults: UserDefaults = .standard) {
        save(to: defaults)
        NotificationCenter.default.post(name: .microphonePriorityDidChange, object: nil)
    }
}

struct MicrophoneDeviceDescriptor: Identifiable, Equatable, Sendable {
    var id: String { uid }
    let uid: String
    let name: String
    let deviceID: AudioDeviceID
    let isAvailable: Bool
    let channelCount: UInt32
    /// AudioTransportTag bucket ("builtin"/"usb"/"bluetooth"/…); "unknown" when
    /// only a remembered-but-absent fallback is constructible.
    var transportTag: String = "unknown"
    /// True when the hardware object IS present yet exposes no input stream —
    /// Bluetooth parked in A2DP. Renders TAP TO WAKE instead of dead OFFLINE.
    var isWakeable: Bool = false
}

/// Diagnostic log gating: `Logger.debug` still prints in Xcode when attached,
/// so high-frequency audio/enumeration telemetry must be gated (not merely
/// demoted) to actually quiet the console. Enable with:
/// `defaults write singhkays.Kalam internal.logging.verboseAudio -bool YES`
enum KalamDiagnosticFlags {
    static let verboseAudioKey = "internal.logging.verboseAudio"
    /// High-frequency audio/enumeration telemetry. Default OFF.
    static var verboseAudio: Bool {
        UserDefaults.standard.bool(forKey: verboseAudioKey)
    }
}

enum MicrophoneDeviceService {
    private static let logger = Logger(subsystem: "singhkays.Kalam", category: "MicPriority")
    // Dedup for the OFFLINE-fallback line: mergedPriorityList runs on every
    // press/wake/prewarm, so an absent priority mic would otherwise spam once
    // per enumeration. Log once per UID per launch; Settings UI still shows
    // the row every time.
    private static nonisolated(unsafe) var loggedOfflineFallbackUIDs = Set<String>()
    private static let offlineFallbackLogLock = NSLock()

    #if DEBUG || FAILOVER_BENCH
    static func benchmarkIndex(_ token: String, in devices: [MicrophoneDeviceDescriptor]) -> Int? {
        if let index = Int(token) { return devices.indices.contains(index) ? index : nil }
        let matches = devices.indices.filter { index in
            let device = devices[index]
            guard device.isAvailable else { return false }
            switch token {
            case "c920":
                return device.transportTag == "usb" &&
                    device.name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains("c920")
            case "builtin": return device.transportTag == "builtin"
            default: return false
            }
        }
        return matches.count == 1 ? matches[0] : nil
    }
    #endif

    static func availableInputDevices() -> [MicrophoneDeviceDescriptor] {
        let infos = (try? AudioDeviceDebug.allInputDeviceInfos()) ?? []
        return infos
        .filter { !$0.isVirtualLike && !$0.isHiddenLike }
        .map {
            MicrophoneDeviceDescriptor(
                uid: $0.uid,
                name: $0.name,
                deviceID: $0.id,
                isAvailable: true,
                channelCount: $0.inputChannels,
                transportTag: AudioTransportTag.label(forTransportType: $0.transportType)
            )
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    ///
    /// - Parameter liveTransportTagsByUID: Test seam — UID→AudioTransportTag for
    ///   devices physically present NOW, including zero-input-channel objects.
    ///   Nil = query CoreAudio (only done when a fallback actually needs classifying).
    static func mergedPriorityList(
        config: MicrophonePriorityConfiguration,
        liveTransportTagsByUID: [String: String]? = nil,
        available: [MicrophoneDeviceDescriptor] = availableInputDevices(),
        defaultInput: () -> UInt32 = { AudioDeviceDebug.defaultInputDeviceID().0 }
    ) -> [MicrophoneDeviceDescriptor] {
        if config.priorityUIDs.isEmpty {
            let id = defaultInput()
            guard let first = available.first(where: { $0.deviceID == id }) else { return available }
            return [first] + available.filter { $0.uid != first.uid }
        }
        let availableByUID = Dictionary(uniqueKeysWithValues: available.map { ($0.uid, $0) })

        // Presence sweep runs ONLY when some priority UID fell out of the live
        // usable list: it separates truly-gone devices (no hardware object at
        // all) from A2DP-idle Bluetooth headsets (object present, zero input
        // channels) which become wakeable rather than OFFLINE.
        let pendingFallbackUIDs = config.priorityUIDs.filter { !availableByUID.keys.contains($0) }
        let presentTransportTags = liveTransportTagsByUID
            ?? (pendingFallbackUIDs.isEmpty ? [:] : AudioDeviceDebug.presentDeviceTransportTags())

        var result: [MicrophoneDeviceDescriptor] = []
        var seen = Set<String>()

        for uid in config.priorityUIDs where !seen.contains(uid) {
            if let device = availableByUID[uid] {
                result.append(device)
            } else {
                let fallbackName = config.knownDeviceNames[uid] ?? "Unavailable microphone"
                if shouldFilterPersistedUnavailableDevice(uid: uid, name: fallbackName) {
                    seen.insert(uid)
                    continue
                }
                offlineFallbackLogLock.lock()
                let alreadyLogged = loggedOfflineFallbackUIDs.contains(uid)
                if !alreadyLogged { loggedOfflineFallbackUIDs.insert(uid) }
                offlineFallbackLogLock.unlock()
                if !alreadyLogged, KalamDiagnosticFlags.verboseAudio {
                    logger.debug("Mic priority: input absent from live enumeration, showing offline fallback")
                }
                // Idle-BT presence can hide under a sibling UID: the stored
                // priority UID is the HFP-live "<base>:input" form, while the
                // parked A2DP object enumerates as "<base>"/"<base>:output".
                // Exact-miss must not kill wakeability (2026-08-27 live log:
                // the probe never showed for the AirPods row).
                let uidCandidates = AudioDeviceDebug.candidateUIDs(forStoredUID: uid)
                let presentTag = presentTransportTags[uid]
                    ?? uidCandidates.dropFirst().compactMap { presentTransportTags[$0] }.first
                let isWakeable = uidCandidates.contains { presentTransportTags[$0] == "bluetooth" }
                if isWakeable, presentTransportTags[uid] == nil, KalamDiagnosticFlags.verboseAudio {
                    logger.debug("Mic priority: idle Bluetooth input found via sibling match, offering wake")
                }
                result.append(
                    MicrophoneDeviceDescriptor(
                        uid: uid,
                        name: fallbackName,
                        deviceID: 0,
                        isAvailable: false,
                        channelCount: 0,
                        transportTag: presentTag ?? "unknown",
                        isWakeable: isWakeable
                    )
                )
            }
            seen.insert(uid)
        }

        for device in available where !seen.contains(device.uid) {
            result.append(device)
            seen.insert(device.uid)
        }

        return result
    }

    static func setupInputUID(
        config: MicrophonePriorityConfiguration = .load(),
        available: [MicrophoneDeviceDescriptor] = availableInputDevices(),
        defaultInput: () -> UInt32 = { AudioDeviceDebug.defaultInputDeviceID().0 }
    ) -> String? {
        mergedPriorityList(config: config, available: available, defaultInput: defaultInput)
            .first(where: \.isAvailable)?.uid
    }

    static func normalize(config: MicrophonePriorityConfiguration, available: [MicrophoneDeviceDescriptor] = availableInputDevices()) -> MicrophonePriorityConfiguration {
        let merged = mergedPriorityList(config: config, available: available)
        let allowedUIDs = Set(merged.map(\.uid))
        var names = config.knownDeviceNames.filter { allowedUIDs.contains($0.key) }
        for device in merged where device.isAvailable {
            names[device.uid] = device.name
        }
        return MicrophonePriorityConfiguration(
            priorityUIDs: config.priorityUIDs.isEmpty ? [] : merged.map(\.uid),
            knownDeviceNames: names
        )
    }

    private static func shouldFilterPersistedUnavailableDevice(uid: String, name: String?) -> Bool {
        AudioDeviceDebug.isLikelyVirtualOrAggregate(uid: uid, name: name, transportType: nil)
            || AudioDeviceDebug.isLikelyHiddenDevice(uid: uid, name: name)
            || AudioDeviceDebug.isLikelyNonMicrophoneDevice(uid: uid, name: name, transportType: nil)
    }
}

extension Notification.Name {
    static let generalSettingsConfigurationDidChange = Notification.Name("generalSettingsConfigurationDidChange")
    static let microphonePriorityDidChange = Notification.Name("microphonePriorityDidChange")
    /// CoreAudio topology changed (device plug/unplug, default-input switch, wake).
    /// Posted by KalamApp's AudioDeviceMonitor path so open settings UI re-enumerates
    /// the mic list instead of rendering a stale one-shot snapshot.
    static let audioDevicesDidChange = Notification.Name("audioDevicesDidChange")
}

// MARK: - Audio Device Utilities

enum AudioDeviceDebug {
    private static let logger = Logger(subsystem: "singhkays.Kalam", category: "AudioDevice")

    struct DeviceInfo {
        let id: AudioDeviceID
        let name: String
        let uid: String
        let inputChannels: UInt32
        let transportType: UInt32?
        let isHiddenLike: Bool
        let isVirtualLike: Bool
    }

    struct PhysicalDeviceSignature: Hashable, Sendable {
        let id: AudioDeviceID
        let uid: String
        let inputChannels: UInt32
    }

    struct RawDeviceSnapshot: Sendable {
        let id: AudioDeviceID
        let uid: String
        let name: String?
        let transportType: UInt32?
        let rawInputChannels: UInt32
        let outputChannels: UInt32
        let inputStreamTerminalTypes: [UInt32]
    }

    static func isOutputOnlyStreamTerminalType(_ terminalType: UInt32) -> Bool {
        switch terminalType {
        case kAudioStreamTerminalTypeSpeaker,
             kAudioStreamTerminalTypeHeadphones,
             kAudioStreamTerminalTypeLFESpeaker,
             kAudioStreamTerminalTypeReceiverSpeaker,
             kAudioStreamTerminalTypeHDMI,
             kAudioStreamTerminalTypeDisplayPort:
            return true
        case 0x0300...0x03FF:
            // USB Audio Class output terminal types (speaker, headphones, HMD, etc.)
            return true
        default:
            return false
        }
    }

    static func isLikelyNonMicrophoneDevice(
        uid: String,
        name: String?,
        transportType: UInt32?,
        inputStreamTerminalTypes: [UInt32] = []
    ) -> Bool {
        if let transportType {
            switch transportType {
            case kAudioDeviceTransportTypeDisplayPort,
                 kAudioDeviceTransportTypeHDMI,
                 kAudioDeviceTransportTypeAirPlay:
                return true
            default:
                break
            }
        }
        let loweredUID = uid.lowercased()
        if loweredUID.hasSuffix(":output") || uid == "BuiltInSpeakerDevice" {
            return true
        }
        if !inputStreamTerminalTypes.isEmpty && inputStreamTerminalTypes.allSatisfy(isOutputOnlyStreamTerminalType) {
            return true
        }
        return false
    }

    static func effectiveMicrophoneInputChannels(
        rawInputChannels: UInt32,
        outputChannels: UInt32,
        uid: String,
        name: String?,
        transportType: UInt32?,
        inputStreamTerminalTypes: [UInt32],
        captureDeviceUIDs: () -> Set<String>
    ) -> UInt32 {
        guard rawInputChannels > 0 else { return 0 }
        if isLikelyNonMicrophoneDevice(
            uid: uid,
            name: name,
            transportType: transportType,
            inputStreamTerminalTypes: inputStreamTerminalTypes
        ) {
            return 0
        }
        guard outputChannels > 0 else { return rawInputChannels }
        return captureDeviceUIDs().contains(uid) ? rawInputChannels : 0
    }

    static func physicalDeviceTopologySignature(
        from devices: [RawDeviceSnapshot],
        captureDeviceUIDs: () -> Set<String>
    ) -> Set<PhysicalDeviceSignature> {
        var cachedCaptureUIDs: Set<String>?
        let lazyCaptureUIDs: () -> Set<String> = {
            if let cached = cachedCaptureUIDs { return cached }
            let resolved = captureDeviceUIDs()
            cachedCaptureUIDs = resolved
            return resolved
        }

        var signatures = Set<PhysicalDeviceSignature>()
        for device in devices {
            if isLikelyVirtualOrAggregate(uid: device.uid, name: device.name, transportType: device.transportType)
                || isLikelyHiddenDevice(uid: device.uid, name: device.name) {
                continue
            }
            let inputChannels = effectiveMicrophoneInputChannels(
                rawInputChannels: device.rawInputChannels,
                outputChannels: device.outputChannels,
                uid: device.uid,
                name: device.name,
                transportType: device.transportType,
                inputStreamTerminalTypes: device.inputStreamTerminalTypes,
                captureDeviceUIDs: lazyCaptureUIDs
            )
            signatures.insert(PhysicalDeviceSignature(id: device.id, uid: device.uid, inputChannels: inputChannels))
        }
        return signatures
    }

    /// Physical (non-virtual, non-aggregate, non-hidden) device snapshot used by
    /// `AudioDeviceMonitor` to ignore transient `VPAUAggregateAudioDevice-*` and
    /// output-device AEC tap-stream churn fired by `AUVoiceIO`. Returns `nil`
    /// when CoreAudio enumeration fails so callers fail open rather than
    /// suppressing real topology changes.
    static func physicalDeviceTopologySignature() -> Set<PhysicalDeviceSignature>? {
        guard let ids = try? allDeviceIDs() else { return nil }
        var snapshots: [RawDeviceSnapshot] = []
        snapshots.reserveCapacity(ids.count)
        for id in ids {
            guard let uid = try? getCFString(id, selector: kAudioDevicePropertyDeviceUID) else { continue }
            let name = try? getCFString(id, selector: kAudioObjectPropertyName)
            let transportType = try? getScalar(
                id,
                selector: kAudioDevicePropertyTransportType,
                scope: kAudioObjectPropertyScopeGlobal,
                initial: UInt32(0)
            )
            let rawInputChannels = (try? getInputChannelCount(id)) ?? 0
            let outputChannels = rawInputChannels > 0 ? getOutputChannelCount(id) : 0
            let terminalTypes = rawInputChannels > 0 ? getInputStreamTerminalTypes(id) : []
            snapshots.append(RawDeviceSnapshot(
                id: id,
                uid: uid,
                name: name,
                transportType: transportType,
                rawInputChannels: rawInputChannels,
                outputChannels: outputChannels,
                inputStreamTerminalTypes: terminalTypes
            ))
        }
        return physicalDeviceTopologySignature(from: snapshots, captureDeviceUIDs: activeCaptureDeviceUIDs)
    }

    static func activeCaptureDeviceUIDs() -> Set<String> {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        return Set(session.devices.map(\.uniqueID))
    }

    static func defaultInputDeviceID() -> (deviceID: AudioDeviceID, status: OSStatus) {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &deviceID
        )
        return (deviceID, status)
    }

    static func logDefaultInputDeviceSummary() {
        guard KalamDiagnosticFlags.verboseAudio else { return }
        do {
            let (deviceID, status) = defaultInputDeviceID()
            guard status == noErr else { throw error(status) }
            let sampleRate: Double = try getScalar(deviceID, selector: kAudioDevicePropertyNominalSampleRate, scope: kAudioDevicePropertyScopeInput, initial: 0)
            let channels = try getInputChannelCount(deviceID)
            logger.debug("Default input channels=\(channels, privacy: .public) sampleRate=\(sampleRate, privacy: .public)")
        } catch {
            logger.error("Failed to query default input device code=\((error as NSError).code, privacy: .public)")
        }
    }

    /// UID→AudioTransportTag for EVERY audio object currently attached,
    /// regardless of channel layout. Used by settings-time fallback
    /// classification; deliberately bypasses the zero-input-channel drop so
    /// A2DP-idle Bluetooth headsets are visible here while staying out of the
    /// recording path.
    static func presentDeviceTransportTags() -> [String: String] {
        let ids = (try? allDeviceIDs()) ?? []
        var tags: [String: String] = [:]
        for id in ids {
            guard let uid = try? getCFString(id, selector: kAudioDevicePropertyDeviceUID),
                  tags[uid] == nil else { continue }
            let transportType = try? getScalar(id, selector: kAudioDevicePropertyTransportType, scope: kAudioObjectPropertyScopeGlobal, initial: UInt32(0))
            tags[uid] = AudioTransportTag.label(forTransportType: transportType)
        }
        return tags
    }

    /// Sibling UIDs that may denote the same physical headset. The stored
    /// priority UID is captured from the HFP-live input object ("<base>:input");
    /// while parked in A2DP the surviving object can carry "<base>" or
    /// "<base>:output", so exact-key presence lookups miss and an idle headset
    /// renders dead OFFLINE instead of TAP TO WAKE. Ordered exact-first so the
    /// known-good path is never perturbed. UIDs whose final colon segment is
    /// not an input/output side (USB webcam-style) are their own single
    /// candidate.
    static func candidateUIDs(forStoredUID uid: String) -> [String] {
        guard let sideColon = uid.range(of: ":", options: .backwards)?.lowerBound,
              uid[sideColon...].hasSuffix(":input") || uid[sideColon...].hasSuffix(":output")
        else { return [uid] }
        let base = String(uid[..<sideColon])
        var candidates = [uid, base, base + ":output", base + ":input"]
        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    static func deviceUID(for id: AudioDeviceID) -> String? {
        try? getCFString(id, selector: kAudioDevicePropertyDeviceUID)
    }

    /// Reads the device's current CoreAudio nominal sample rate, preferring input
    /// scope and falling back to global scope for aggregate/virtual devices.
    static func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        guard deviceID != kAudioObjectUnknown else { return nil }
        if let rate: Double = try? getScalar(
            deviceID,
            selector: kAudioDevicePropertyNominalSampleRate,
            scope: kAudioDevicePropertyScopeInput,
            initial: 0
        ), rate.isFinite, rate > 0 {
            return rate
        }
        if let rate: Double = try? getScalar(
            deviceID,
            selector: kAudioDevicePropertyNominalSampleRate,
            scope: kAudioObjectPropertyScopeGlobal,
            initial: 0
        ), rate.isFinite, rate > 0 {
            return rate
        }
        return nil
    }

    /// Resolves a device UID to its current `AudioDeviceID`; nil when macOS no
    /// longer knows such a device (translate fails or yields the null object).
    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        // Translate-UID convention: the CFString rides as QUALIFIER data
        // (qualifier size = sizeof a reference), the AudioDeviceID comes back
        // through the out-buffer.
        var cfUID = uid as CFString
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            UInt32(MemoryLayout<UnsafeRawPointer>.size),
            &cfUID,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != 0 else { return nil }
        return deviceID
    }

    static func allInputDeviceInfos() throws -> [DeviceInfo] {
        let ids = try allDeviceIDs()
        var cachedCaptureUIDs: Set<String>?
        let lazyCaptureUIDs: () -> Set<String> = {
            if let cached = cachedCaptureUIDs { return cached }
            let resolved = activeCaptureDeviceUIDs()
            cachedCaptureUIDs = resolved
            return resolved
        }

        let infos = ids.compactMap { id -> DeviceInfo? in
            do {
                let rawChannels = try getInputChannelCount(id)
                guard rawChannels > 0 else {
                    // Drop-reason diagnostics: Bluetooth headsets idle in A2DP expose
                    // NO input stream (mic not live) even though System Settings
                    // lists them as a selectable input. Gated + deduped: same id
                    // logs once per launch, only when verbose audio is on.
                    if KalamDiagnosticFlags.verboseAudio {
                        enumerationLogLock.lock()
                        let seen = loggedDropIDs.contains(id)
                        if !seen { loggedDropIDs.insert(id) }
                        enumerationLogLock.unlock()
                        if !seen {
                            let transport = try? getScalar(id, selector: kAudioDevicePropertyTransportType, scope: kAudioObjectPropertyScopeGlobal, initial: UInt32(0))
                            let transportTag = AudioTransportTag.label(forTransportType: transport)
                            logger.debug("Input enumeration: dropped device with 0 input channels (output-only or Bluetooth A2DP-idle) transport=\(transportTag, privacy: .public)")
                        }
                    }
                    return nil
                }
                let name = try getCFString(id, selector: kAudioObjectPropertyName)
                let uid = try getCFString(id, selector: kAudioDevicePropertyDeviceUID)
                let transportType = try? getScalar(id, selector: kAudioDevicePropertyTransportType, scope: kAudioObjectPropertyScopeGlobal, initial: UInt32(0))
                let outputChannels = getOutputChannelCount(id)
                let terminalTypes = getInputStreamTerminalTypes(id)
                let channels = effectiveMicrophoneInputChannels(
                    rawInputChannels: rawChannels,
                    outputChannels: outputChannels,
                    uid: uid,
                    name: name,
                    transportType: transportType,
                    inputStreamTerminalTypes: terminalTypes,
                    captureDeviceUIDs: lazyCaptureUIDs
                )
                guard channels > 0 else {
                    return nil
                }
                let isHiddenLike = isLikelyHiddenDevice(uid: uid, name: name)
                let isVirtualLike = isLikelyVirtualOrAggregate(uid: uid, name: name, transportType: transportType)
                return DeviceInfo(
                    id: id,
                    name: name,
                    uid: uid,
                    inputChannels: channels,
                    transportType: transportType,
                    isHiddenLike: isHiddenLike,
                    isVirtualLike: isVirtualLike
                )
            } catch {
                if KalamDiagnosticFlags.verboseAudio {
                    logger.debug("Input enumeration: dropped device after property query failed status=\((error as NSError).code, privacy: .public)")
                }
                return nil
            }
        }
        // Log only when summary counts change (and only when verbose): one
        // press previously cost 2-3 identical summaries.
        let channelCounts = infos.map { String($0.inputChannels) }.joined(separator: ", ")
        let summary = "\(ids.count) CoreAudio devices, \(infos.count) usable inputs, channels=[\(channelCounts)]"
        enumerationLogLock.lock()
        let changed = summary != lastEnumerationSummary
        if changed { lastEnumerationSummary = summary }
        enumerationLogLock.unlock()
        if changed, KalamDiagnosticFlags.verboseAudio {
            logger.debug("Input enumeration: \(summary, privacy: .public)")
        }
        return infos
    }

    private static nonisolated(unsafe) var lastEnumerationSummary = ""
    private static nonisolated(unsafe) var loggedDropIDs = Set<AudioDeviceID>()
    private static let enumerationLogLock = NSLock()

    static func isLikelyVirtualOrAggregate(uid: String, name: String?, transportType: UInt32?) -> Bool {
        if transportType == kAudioDeviceTransportTypeAggregate ||
            transportType == kAudioDeviceTransportTypeAutoAggregate ||
            transportType == kAudioDeviceTransportTypeVirtual {
            return true
        }

        let haystack = "\(uid) \(name ?? "")".lowercased()
        let virtualHints = [
            "cadefaultdeviceaggregate",
            "aggregate",
            "blackhole",
            "soundflower",
            "loopback",
            "vb-cable",
            "virtual"
        ]
        return virtualHints.contains { haystack.contains($0) }
    }

    static func isLikelyHiddenDevice(uid: String, name: String?) -> Bool {
        let haystack = "\(uid) \(name ?? "")".lowercased()
        let hiddenHints = [
            "process tap",
            "system sounds",
            "null"
        ]
        return hiddenHints.contains { haystack.contains($0) }
    }

    private static func allDeviceIDs() throws -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let statusSize = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
        guard statusSize == noErr else { throw error(statusSize) }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        let statusData = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
        guard statusData == noErr else { throw error(statusData) }
        return ids
    }
    
    private static func getCFString(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) throws -> String {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var raw: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &raw)
        guard status == noErr, let cf = raw?.takeRetainedValue() else { throw error(status) }
        return cf as String
    }
    
    private static func getScalar<T>(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope, initial: T) throws -> T {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var val = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &val)
        guard status == noErr else { throw error(status) }
        return val
    }
    
    private static func getInputChannelCount(_ deviceID: AudioDeviceID) throws -> UInt32 {
        try getChannelCount(deviceID, scope: kAudioDevicePropertyScopeInput)
    }

    private static func getOutputChannelCount(_ deviceID: AudioDeviceID) -> UInt32 {
        (try? getChannelCount(deviceID, scope: kAudioDevicePropertyScopeOutput)) ?? 0
    }

    static func totalChannelCount(in bufferListPointer: UnsafeMutablePointer<AudioBufferList>, byteCount: Int) -> UInt32 {
        guard byteCount >= MemoryLayout<UInt32>.size,
              let buffersOffset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers) else {
            return 0
        }
        let declaredBuffers = Int(bufferListPointer.pointee.mNumberBuffers)
        guard declaredBuffers > 0 else { return 0 }
        let (bufferBytes, mulOverflow) = declaredBuffers.multipliedReportingOverflow(by: MemoryLayout<AudioBuffer>.stride)
        let (requiredBytes, addOverflow) = buffersOffset.addingReportingOverflow(bufferBytes)
        guard !mulOverflow, !addOverflow, byteCount >= requiredBytes else {
            return 0
        }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferListPointer)
        var count: UInt32 = 0
        for buffer in buffers {
            count += buffer.mNumberChannels
        }
        return count
    }

    private static func getChannelCount(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) throws -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size)
        guard status == noErr else { throw error(status) }
        guard Int(size) >= MemoryLayout<UInt32>.size else { return 0 }

        let allocationBytes = max(Int(size), MemoryLayout<AudioBufferList>.size)
        let ablPtr = UnsafeMutableRawPointer.allocate(byteCount: allocationBytes, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablPtr.deallocate() }

        status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, ablPtr)
        guard status == noErr else {
            if scope == kAudioDevicePropertyScopeInput, status == -10877 {
                if KalamDiagnosticFlags.verboseAudio {
                    logger.debug("Non-fatal invalid property (-10877) for input channels; assuming default (2)")
                }
                return 2
            }
            throw error(status)
        }

        return totalChannelCount(in: ablPtr.bindMemory(to: AudioBufferList.self, capacity: 1), byteCount: Int(size))
    }

    private static func getInputStreamTerminalTypes(_ deviceID: AudioDeviceID) -> [UInt32] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        guard count > 0 else { return [] }
        var streamIDs = [AudioStreamID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &streamIDs) == noErr else {
            return []
        }
        return streamIDs.compactMap { streamID in
            try? getScalar(
                streamID,
                selector: kAudioStreamPropertyTerminalType,
                scope: kAudioObjectPropertyScopeGlobal,
                initial: UInt32(0)
            )
        }
    }
    
    private static func error(_ status: OSStatus) -> NSError {
        NSError(domain: "Kalam.AudioDeviceDebug", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "OSStatus \(status)"])
    }
}

// MARK: - Bluetooth mic wake

/// Engages the HFP/mic side of an idle Bluetooth headset by opening a short
/// capture stream bound to it — precisely what the user's first PTT would
/// force implicitly, but explicit (settings TAP TO WAKE) and off the recording
/// latency path. Best-effort: any failure simply leaves the row offline.
enum BluetoothMicWaker {
    private static let logger = Logger(subsystem: "singhkays.Kalam", category: "BTMicWake")

    /// Opens the input stream for `holdSeconds` (~0.8 s is enough for macOS to
    /// switch profiles and post device-change notifications).
    @discardableResult
    static func openMicStream(forUID uid: String, holdSeconds: Double = 0.8) async -> Bool {
        await withCheckedContinuation { continuation in
            Task.detached(priority: .userInitiated) {
                continuation.resume(returning: openStreamSync(uid: uid, holdSeconds: holdSeconds))
            }
        }
    }

    private static func openStreamSync(uid: String, holdSeconds: Double) -> Bool {
        // Exact-or-sibling resolution (candidateUIDs): the parked A2DP object
        // can enumerate as "<base>"/"<base>:output" while the stored priority
        // UID is the HFP-live "<base>:input" form.
        var resolvedDeviceID = AudioDeviceID(0)
        for candidate in AudioDeviceDebug.candidateUIDs(forStoredUID: uid) {
            if let id = AudioDeviceDebug.deviceID(forUID: candidate) {
                resolvedDeviceID = id
                if candidate != uid {
                    logger.info("BT wake resolved via sibling match")
                }
                break
            }
        }
        guard resolvedDeviceID != 0 else {
            logger.info("BT wake skipped: input no longer present")
            return false
        }
        let deviceID = resolvedDeviceID
        let engine = AVAudioEngine()
        let input = engine.inputNode
        do {
            // Bind the I/O unit to the headset's input side; mirrors the
            // technique AudioRecorder.prepare uses when a preferred device is set.
            guard let audioUnit = input.audioUnit else {
                logger.error("BT wake skipped: no audio unit")
                return false
            }
            var boundDeviceID = deviceID
            let bindStatus = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &boundDeviceID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            guard bindStatus == noErr else {
                logger.error("BT wake bind failed osStatus=\(Int(bindStatus), privacy: .public)")
                return false
            }

            let hwFormat = input.inputFormat(forBus: 0)
            let tapFormat: AVAudioFormat? = (hwFormat.sampleRate > 0 && hwFormat.channelCount > 0) ? hwFormat : nil
            input.installTap(onBus: 0, bufferSize: 4096, format: tapFormat) { _, _ in }
            try engine.start()
            Thread.sleep(forTimeInterval: holdSeconds)
            engine.stop()
            input.removeTap(onBus: 0)
            logger.info("BT wake opened mic stream heldMs=\(Int(holdSeconds * 1000), privacy: .public)")
            return true
        } catch {
            engine.stop()
            input.removeTap(onBus: 0)
            logger.error("BT wake failed code=\((error as NSError).code, privacy: .public)")
            return false
        }
    }
}
