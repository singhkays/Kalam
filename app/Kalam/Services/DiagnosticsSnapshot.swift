import Foundation
import KalamTextEngine

/// Collects the structured fields approved for the Copy diagnostics action.
enum DiagnosticsSnapshot {
    private enum Transport: String {
        case builtin, usb, bluetooth, aggregate, virtual, other, unknown
    }

    @MainActor
    static func makeBundle(
        model: SettingsModel, dictionaryEntries: [DictionaryEntry]? = nil, defaults: UserDefaults = .standard
    ) -> String {
        let selection = model.activeSelection
        let manifest = model.modelFileManifest(for: selection)
        let engineState: String
        switch model.engine {
        case .verified: engineState = "verified"
        case .missing: engineState = "missing"
        case .incomplete: engineState = "incomplete"
        }
        let micPermission: String
        switch model.microphonePermission {
        case .granted: micPermission = "granted"
        case .denied: micPermission = "denied"
        case .notDetermined: micPermission = "notDetermined"
        }
        let connected = model.connectedMicrophone
        let transport = connected.map { Transport(rawValue: $0.transportTag) ?? .unknown }
        let caps = RuntimeCapabilities.current()

        // Only product metadata, counts, enum labels, and booleans reach the bundle.
        return [
            "Kalam diagnostics",
            "app=\(KalamAppName.current) \(model.versionString)",
            "os=\(ProcessInfo.processInfo.operatingSystemVersionString)",
            "model=\(selection.rawValue)",
            "engine=\(engineState) manifest=\(manifest.filter(\.isPresent).count)/\(manifest.count)",
            "verboseAudio=\(defaults.bool(forKey: KalamDiagnosticFlags.verboseAudioKey))",
            // These keys mirror AppDelegate.LatencyTuningOptions.
            "stageTiming=\(defaults.bool(forKey: "internal.latency.enableStageTiming"))",
            "startStageTiming=\(defaults.bool(forKey: "internal.latency.startStageTiming"))",
            "voiceIsolationFlag=\(VoiceIsolationConfiguration.isEnabled(defaults: defaults))",
            "backupMicrophone=\(model.backupMicrophone)",
            "ultraLanguagesCount=\(model.ultraLanguages.count)",
            "ultraAlternateChunking=\(model.ultraAlternateChunking)",
            "muteOtherAudio=\(model.muteOtherAudio)",
            "cleanupEnabled=\(model.cleanupEnabled)",
            "hexCleanupEnabled=\(model.hexCleanupEnabled)",
            "hexCleanupModel=\(model.hexCleanupModelStatus.diagnosticsLabel)",
            "dictionaryTotal=\(dictionaryEntries?.count ?? model.rules.count)",
            "dictionaryEnabled=\(dictionaryEntries?.filter(\.isEnabled).count ?? model.enabledRuleCount)",
            "micPermission=\(micPermission)",
            "usableInputs=\(model.microphones.filter(\.isConnected).count)",
            "connectedTransport=\(transport?.rawValue ?? "none")",
            "connectedChannels=\(connected.map { String($0.inputChannels) } ?? "none")",
            "removeFillers=\(model.removeFillers)",
            "handleBacktracks=\(model.handleBacktracks)",
            "formatLists=\(model.formatLists)",
            "normalizePunctuation=\(model.normalizePunctuation)",
            "itnEnabled=\(model.cleanupEnabled)",
            "itnAvailable=\(NemoTextProcessing.isAvailable)",
            "itnVersion=\(NemoTextProcessing.version ?? "unknown")",
            "activationMode=\(model.activation.rawValue)",
            "hotkeySet=\(model.hotkey != nil)",
            "axTrusted=\(AccessibilityHelper.isTrusted)",
            "sandbox=\(caps.appSandbox)",
            "audioInput=\(caps.audioInput)",
            "accessibilityEntitlement=\(caps.accessibility)",
            "outgoingNetwork=\(caps.outgoingNetworkClient)",
        ].joined(separator: "\n")
    }
}
