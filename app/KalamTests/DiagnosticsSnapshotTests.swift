import XCTest
import KalamTextEngine
import OSLog
@testable import Kalam_test

@MainActor
final class DiagnosticsSnapshotTests: XCTestCase {
    func testCollectedBundleContainsOnlyApprovedFields() throws {
        let path = "/Users/synthetic-private/Secret Model Folder"
        let chord = "Command + Shift + Synthetic K"
        let micName = "Synthetic Private Microphone"
        let micID = "SYNTHETIC-PRIVATE-MIC-UID"
        let store = InMemorySettingsStore(folder: URL(fileURLWithPath: path))
        store.activeModelVersion = .ultra
        store.testSetEnginePresence(.verified(ModelInfo(name: "Synthetic model name", detail: path)))
        store.testSetManifest([
            ASRModelFileEntry(name: "SYNTHETIC-PRIVATE-MODEL-FILE", isPresent: true),
            ASRModelFileEntry(name: "other file", isPresent: false),
        ], for: .ultra)
        store.microphones = [
            Microphone(id: micID, name: micName, isConnected: true, transportTag: "usb", inputChannels: 2),
        ]
        store.activation = .toggle
        store.hotkey = KeyChord(keyCode: 40, modifiersRaw: 0, side: .either, displayVerbose: chord, displayCompact: chord)

        let suite = "DiagnosticsSnapshotTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: KalamDiagnosticFlags.verboseAudioKey)
        defaults.set(true, forKey: "internal.latency.enableStageTiming")
        defaults.set(true, forKey: VoiceIsolationConfiguration.enabledKey)

        let trigger = "synthetic private dictionary trigger"
        let replacement = "synthetic private replacement"
        let entries = [
            DictionaryEntry(trigger: trigger, replacement: replacement),
            DictionaryEntry(trigger: "disabled trigger", replacement: "disabled replacement", isEnabled: false),
        ]
        Logger(subsystem: "singhkays.Kalam", category: "DiagnosticsFixture")
            .notice("Fixture registered \(chord, privacy: .public); model folder \(path, privacy: .public)")

        let bundle = DiagnosticsSnapshot.makeBundle(
            model: SettingsModel(store: store), dictionaryEntries: entries, defaults: defaults
        )
        let lines = bundle.components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "Kalam diagnostics")
        XCTAssertEqual(lines.dropFirst().map { $0.components(separatedBy: "=")[0] }, [
            "app", "os", "model", "engine", "verboseAudio", "stageTiming", "startStageTiming", "voiceIsolationFlag",
            "backupMicrophone", "ultraLanguagesCount", "ultraAlternateChunking", "muteOtherAudio", "cleanupEnabled", "hexCleanupEnabled", "hexCleanupModel",
            "dictionaryTotal", "dictionaryEnabled",
            "micPermission", "usableInputs", "connectedTransport", "connectedChannels",
            "removeFillers", "handleBacktracks", "formatLists", "normalizePunctuation",
            "itnEnabled", "itnAvailable", "itnVersion", "activationMode", "hotkeySet",
            "axTrusted", "sandbox", "audioInput", "accessibilityEntitlement", "outgoingNetwork",
        ])
        for expected in ["model=ultra", "engine=verified manifest=1/2", "verboseAudio=true", "stageTiming=true",
                         "voiceIsolationFlag=true",
                         "dictionaryTotal=2", "dictionaryEnabled=1", "usableInputs=1", "connectedTransport=usb",
                         "connectedChannels=2", "activationMode=toggle", "hotkeySet=true"] {
            XCTAssertTrue(lines.contains(expected), expected)
        }
        for sensitive in [path, chord, micName, micID, trigger, replacement, "SYNTHETIC-PRIVATE-MODEL-FILE",
                          "Synthetic model name", "DiagnosticsFixture"] {
            XCTAssertFalse(bundle.contains(sensitive), sensitive)
        }
    }

    func testExportOmitsUntrackedFailuresAndClassifiesUnknownTransport() throws {
        let suite = "DiagnosticsSnapshotTests.defaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let unexpected = "Synthetic private transport name"
        let store = InMemorySettingsStore()
        store.microphones = [Microphone(id: "fixture", name: "fixture", isConnected: true, transportTag: unexpected)]
        let bundle = DiagnosticsSnapshot.makeBundle(
            model: SettingsModel(store: store), dictionaryEntries: [], defaults: defaults
        )
        XCTAssertTrue(bundle.contains("connectedTransport=unknown"))
        XCTAssertTrue(bundle.contains("voiceIsolationFlag=false"))
        XCTAssertFalse(bundle.contains(unexpected))
        for field in ["lastASRInitError", "lastAudioError", "lastPasteError"] {
            XCTAssertFalse(bundle.contains("\(field)="), "\(field) is not tracked")
        }

        defaults.set(false, forKey: VoiceIsolationConfiguration.enabledKey)
        let disabledBundle = DiagnosticsSnapshot.makeBundle(
            model: SettingsModel(store: store), dictionaryEntries: [], defaults: defaults
        )
        XCTAssertTrue(disabledBundle.contains("voiceIsolationFlag=false"))
    }
}
