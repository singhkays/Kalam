import Foundation
import CoreAudio
import AudioToolbox
import IOKit.audio
import OSLog

// Float clamp helper
private extension Float {
    func clamped(to range: ClosedRange<Float>) -> Float {
        return min(max(self, range.lowerBound), range.upperBound)
    }
}

// MARK: - SystemAudioDucker

@MainActor
final class SystemAudioDucker {
    static let shared = SystemAudioDucker(volume: VolumeIO(restoreOnWorker: restoreOnQueue))
    nonisolated private static let logger = Logger(subsystem: "singhkays.Kalam", category: "SystemAudioDucker")
    private let capabilitiesProvider: () -> RuntimeCapabilities

    typealias RouteChange = @MainActor @Sendable () -> Void
    typealias CancelObservation = @MainActor () -> Void

    struct VolumeIO {
        // Injected test hardware runs synchronously on its owning actor.
        var restoreOnWorker: RestoreWorker?
        var defaultOutput: @MainActor () -> AudioDeviceID = SystemAudioDucker.getDefaultOutputDevice
        var uid: @MainActor (AudioDeviceID) -> String? = AudioDeviceDebug.deviceUID(for:)
        var speakerSource: @MainActor (AudioDeviceID) -> UInt32? = SystemAudioDucker.getSpeakerSource
        var observe: @MainActor (AudioDeviceID?, @escaping RouteChange) -> CancelObservation? = SystemAudioDucker.observeRoute
        var read: @MainActor (AudioDeviceID) -> Float? = SystemAudioDucker.getVirtualMainVolume
        var write: @MainActor (AudioDeviceID, Float) -> Bool = SystemAudioDucker.setVirtualMainVolume
    }

    private let volume: VolumeIO
    private let isEnabled: () -> Bool

    init(
        capabilitiesProvider: @escaping () -> RuntimeCapabilities = RuntimeCapabilities.current,
        volume: VolumeIO = VolumeIO(),
        isEnabled: @escaping () -> Bool = { GeneralSettingsConfiguration.load().muteWhileRecording }
    ) {
        self.capabilitiesProvider = capabilitiesProvider
        self.volume = volume
        self.isEnabled = isEnabled
    }

    struct DuckedOutput: Sendable {
        let id: AudioDeviceID
        let uid: String
        let source: UInt32
        let previousVolume: Float
    }

    private var duckedOutput: DuckedOutput?
    private var restoring = false
    private var isActive = false

    isolated deinit {
        cancelDefault?()
        cancelSource?()
        if !restoring { restoreIfUnchanged() }
    }
    private var observedDevice: AudioDeviceID?
    private var cancelDefault: CancelObservation?
    private var cancelSource: CancelObservation?

    func initialize() {
        let capabilities = capabilitiesProvider()
        Self.logger.info("Runtime capabilities: sandbox=\(capabilities.appSandbox), audioInput=\(capabilities.audioInput), accessibility=\(capabilities.accessibility), outgoingNetwork=\(capabilities.outgoingNetworkClient)")
        if let caveat = capabilities.sandboxedAudioCaveat {
            Self.logger.warning("Manual CoreAudio ducking may be unavailable: \(caveat, privacy: .public)")
        }
    }
    
    func startDucking() {
        guard !terminating, !isActive, isEnabled() else { return }
        isActive = true
        cancelDefault = volume.observe(nil) { [weak self] in self?.refreshRoute() }
        refreshRoute()
    }

    private func refreshRoute() {
        // Queued callbacks carry no device or volume from an earlier route.
        guard !terminating, !restoring else { return }
        guard isActive else {
            if duckedOutput != nil { finishRestore() }
            return
        }
        let device = volume.defaultOutput()
        if observedDevice != device {
            cancelSource?()
            cancelSource = nil
            observedDevice = device
            if device != kAudioObjectUnknown {
                cancelSource = volume.observe(device) { [weak self] in self?.refreshRoute() }
            }
            restoreIfUnchanged()
        }
        // Duplicate notifications must not undo a user's volume change. Keep
        // the saved level if a jack temporarily masks this device's speakers.
        guard duckedOutput == nil, device != kAudioObjectUnknown,
              let source = volume.speakerSource(device),
              let uid = volume.uid(device),
              let previous = volume.read(device), previous > 0 else { return }

        let output = DuckedOutput(id: device, uid: uid, source: source, previousVolume: previous)
        // HAL reads and writes are separate calls. Revalidate after reading the level.
        guard volume.defaultOutput() == device, stillMatches(output), volume.write(device, 0) else { return }
        duckedOutput = output
        if KalamDiagnosticFlags.verboseAudio { Self.logger.debug("Muted system volume for recording") }
    }

    typealias RestoreCompletion = @MainActor @Sendable (Bool) -> Void
    typealias RestoreWorker = @MainActor (DuckedOutput, @escaping RestoreCompletion) -> Void

    private static func restoreOnQueue(_ output: DuckedOutput, complete: @escaping RestoreCompletion) {
        listenerQueue.async {
            let masked = restoreSpeaker(output)
            Task { @MainActor in complete(masked) }
        }
    }

    private var terminating = false
    private var terminationReply: (@MainActor () -> Void)?
    private var terminationDeadline: Task<Void, Never>?

    /// Give the current worker one chance to restore. The half-second cap limits
    /// quit latency even if a driver never returns from a HAL call.
    func deferTermination(timeout: Duration = .milliseconds(500), reply: @escaping @MainActor () -> Void) -> Bool {
        guard !terminating else { return terminationReply != nil }
        terminating = true
        stopDucking()
        guard restoring else { return false }
        terminationReply = reply
        terminationDeadline = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.finishTermination()
        }
        return true
    }

    private func finishTermination() {
        terminationDeadline?.cancel()
        terminationDeadline = nil
        let reply = terminationReply
        terminationReply = nil
        stopObservingSource()
        reply?()
    }

    func stopDucking() {
        isActive = false
        cancelDefault?()
        cancelDefault = nil
        if !restoring { finishRestore() }
    }

    private func finishRestore() {
        if let output = duckedOutput {
            if let restore = volume.restoreOnWorker {
                restoring = true
                restore(output) { [weak self] masked in
                    guard let self else { return }
                    self.restoring = false
                    if !masked { self.duckedOutput = nil }
                    if self.terminating {
                        // Do not synchronously probe the jack on the main actor during quit.
                        self.duckedOutput = nil
                        self.finishTermination()
                    } else if self.isActive {
                        self.refreshRoute()
                    } else if !masked {
                        self.stopObservingSource()
                    } else if self.stillMatches(output) {
                        // The jack may have changed during the worker hop.
                        self.finishRestore()
                    }
                }
                return
            }
            if volume.uid(output.id) == output.uid, volume.speakerSource(output.id) == nil {
                return
            }
            restoreIfUnchanged()
        }
        stopObservingSource()
    }

    private func stopObservingSource() {
        cancelSource?()
        cancelSource = nil
        observedDevice = nil
    }

    // Keep the jack listener while headphones mask the original speaker.
    // Never transfer a saved volume to headphones or a reused device ID.
    nonisolated private static func restoreSpeaker(_ output: DuckedOutput) -> Bool {
        guard AudioDeviceDebug.deviceUID(for: output.id) == output.uid else { return false }
        guard let source = getSpeakerSource(output.id) else { return true }
        guard source == output.source, getVirtualMainVolume(for: output.id) == 0,
              AudioDeviceDebug.deviceUID(for: output.id) == output.uid else { return false }
        guard getSpeakerSource(output.id) == output.source else { return true }
        _ = setVirtualMainVolume(for: output.id, volume: output.previousVolume)
        return false
    }

    private func restoreIfUnchanged() {
        guard let output = duckedOutput else { return }
        duckedOutput = nil
        // A reused or unavailable device ID and a user-adjusted volume
        // each invalidate the restore.
        guard volume.read(output.id) == 0, stillMatches(output) else { return }
        if volume.write(output.id, output.previousVolume), KalamDiagnosticFlags.verboseAudio {
            Self.logger.debug("Restored system volume after recording")
        }
    }

    private func stillMatches(_ output: DuckedOutput) -> Bool {
        volume.uid(output.id) == output.uid && volume.speakerSource(output.id) == output.source
    }

    // MARK: - Output routes

    // Built-in also covers wired headphones. Prefer the selected output source
    // and reject conflicting terminal evidence. Some drivers expose only a
    // stream terminal, using either CoreAudio FourCCs or IOAudio USB codes.
    nonisolated private static let speakerTransports = [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB]
    nonisolated private static let speakerTerminals = [
        kAudioStreamTerminalTypeSpeaker, UInt32(OUTPUT_SPEAKER),
        UInt32(OUTPUT_DESKTOP_SPEAKER), UInt32(OUTPUT_ROOM_SPEAKER)
    ]

    nonisolated static func speakerSource(transport: UInt32, source: UInt32?, terminal: UInt32?) -> UInt32? {
        guard speakerTransports.contains(transport) else { return nil }
        if let terminal, terminal != kAudioStreamTerminalTypeUnknown, !speakerTerminals.contains(terminal) {
            return nil
        }
        if let source {
            guard source == UInt32(kIOAudioOutputPortSubTypeInternalSpeaker) ||
                  source == UInt32(kIOAudioOutputPortSubTypeExternalSpeaker) else { return nil }
            return source
        }
        guard let terminal, speakerTerminals.contains(terminal) else { return nil }
        return terminal
    }

    nonisolated private static func getSpeakerSource(_ device: AudioDeviceID) -> UInt32? {
        let output = kAudioDevicePropertyScopeOutput
        let global = kAudioObjectPropertyScopeGlobal
        guard let transport = scalar(device, kAudioDevicePropertyTransportType, global),
              speakerTransports.contains(transport) else { return nil }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource, mScope: output, mElement: 0)
        let source: UInt32?
        if AudioObjectHasProperty(device, &address) {
            guard let selected = scalar(device, address.mSelector, output) else { return nil }
            source = selected
        } else {
            source = nil
        }
        // A mixed or multi-stream device has no unambiguous speaker endpoint.
        guard let stream = scalar(device, kAudioDevicePropertyStreams, output) else { return nil }
        let terminal = scalar(stream, kAudioStreamPropertyTerminalType, global)
        return speakerSource(transport: transport, source: source, terminal: terminal)
    }

    nonisolated private static func scalar(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               _ scope: AudioObjectPropertyScope) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
        var size: UInt32 = 0
        var value: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
              size == MemoryLayout<UInt32>.size,
              AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              size == MemoryLayout<UInt32>.size else { return nil }
        return value
    }

    // Deliver notifications and remove CoreAudio property listeners off the main queue to
    // avoid the AB-BA HAL disconnect deadlock (see AudioDeviceMonitor).
    nonisolated static let listenerQueue = DispatchQueue(
        label: "singhkays.Kalam.audio.ducker-monitor",
        qos: .utility
    )

    // nil observes the system default. A device observes its output jack.
    private static func observeRoute(_ device: AudioDeviceID?, changed: @escaping RouteChange) -> CancelObservation? {
        let object = device ?? AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: device == nil ? kAudioHardwarePropertyDefaultOutputDevice : kAudioDevicePropertyDataSource,
            mScope: device == nil ? kAudioObjectPropertyScopeGlobal : kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: @convention(block) @Sendable (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void = { _, _ in
            Task { @MainActor in changed() }
        }
        guard AudioObjectHasProperty(object, &address),
              AudioObjectAddPropertyListenerBlock(object, &address, listenerQueue, block) == noErr else { return nil }
        let registeredAddress = address
        return {
            listenerQueue.async {
                var address = registeredAddress
                AudioObjectRemovePropertyListenerBlock(object, &address, listenerQueue, block)
            }
        }
    }

    // MARK: - CoreAudio Volume Helpers
    
    private static func getDefaultOutputDevice() -> AudioDeviceID {
        var deviceID = kAudioObjectUnknown
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0, nil,
            &dataSize,
            &deviceID
        )
        
        if status != noErr {
            Self.logger.warning("Error getting default output device: \(status)")
        }
        return deviceID
    }
    
    nonisolated private static func getVirtualMainVolume(for deviceID: AudioDeviceID) -> Float? {
        var volume: Float = 0.0
        var dataSize = UInt32(MemoryLayout<Float>.size)
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        
        guard AudioObjectHasProperty(deviceID, &propertyAddress) else {
            if KalamDiagnosticFlags.verboseAudio { Self.logger.debug("Device does not support VirtualMainVolume") }
            return nil
        }
        
        let status = AudioObjectGetPropertyData(
            deviceID,
            &propertyAddress,
            0, nil,
            &dataSize,
            &volume
        )
        
        if status != noErr {
            Self.logger.warning("Error getting volume: \(status)")
            return nil
        }
        return volume
    }
    
    nonisolated private static func setVirtualMainVolume(for deviceID: AudioDeviceID, volume: Float) -> Bool {
        var newVolume = volume.clamped(to: 0.0...1.0)
        let dataSize = UInt32(MemoryLayout<Float>.size)
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        
        guard AudioObjectHasProperty(deviceID, &propertyAddress) else { return false }
        
        let status = AudioObjectSetPropertyData(
            deviceID,
            &propertyAddress,
            0, nil,
            dataSize,
            &newVolume
        )
        
        if status != noErr {
            Self.logger.warning("Error setting volume: \(status)")
        }
        return status == noErr
    }
}
