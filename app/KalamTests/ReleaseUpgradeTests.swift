import AppKit
import XCTest
@testable import Kalam_test

@MainActor
final class ReleaseUpgradeTests: XCTestCase {
    func testV15ProfileSurvivesSettingsLoadAndResave() throws {
        // Use literal v1.5 keys and JSON so changing the current encoder cannot
        // silently change the input to this compatibility check.
        let name = "KalamUpgrade-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }
        let bookmark = try folder.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])
        defaults.setPersistentDomain([
            "general.muteWhileRecording": false,
            "general.indicatorStylePreset": "whisper",
            "models.asrVersion": "ultra",
            "models.modelLibraryBookmark": bookmark,
            "pttHotkey.activationMode": "doubleTap",
            "pttHotkey.keyCombination": "rightControl",
            "pttHotkey.customKeyCode": 40,
            "pttHotkey.customModifiersRaw": NSEvent.ModifierFlags.command.rawValue,
            "pttHotkey.customSide": "either",
            "pttHotkey.customDisplayVerbose": "Command + K",
            "pttHotkey.customDisplayCompact": "⌘K"
        ], forName: name)
        let dictionary = folder.appendingPathComponent("user_dictionary.json")
        let json = #"[{"id":"F189AA80-0529-46D0-A7D5-40D767927014","trigger":"swift kit","replacement":"SwiftKit","isEnabled":true,"caseInsensitive":false,"preserveCase":false,"userAdded":true}]"#
        try Data(json.utf8).write(to: dictionary)

        for _ in 0..<2 {
            let general = GeneralSettingsConfiguration.load(from: defaults)
            XCTAssertFalse(general.muteWhileRecording)
            XCTAssertEqual(general.indicatorStyle, .whisper)
            let hotkey = PTTHotkeyConfiguration.load(from: defaults)
            XCTAssertEqual(hotkey.keyCombination, .rightControl)
            XCTAssertEqual(hotkey.activationMode, .doubleTap)
            XCTAssertEqual(hotkey.resolvedChord?.keyCode, 40)
            XCTAssertEqual(hotkey.resolvedChord?.modifiersRaw, NSEvent.ModifierFlags.command.rawValue)
            let models = ModelsConfiguration.load(from: defaults)
            XCTAssertEqual(models.asrVersion, .ultra)
            XCTAssertEqual(models.modelLibraryURL?.resolvingSymlinksInPath().path, folder.resolvingSymlinksInPath().path)
            let manager = CustomDictionaryManager(storeURL: dictionary)
            manager.bootstrap()
            DictionaryRuleMigration.runIfNeeded(manager: manager, defaults: defaults)
            XCTAssertNil(manager.loadFailureNotice)
            XCTAssertEqual(manager.currentCompiledEngine.apply(to: "swift kit").0, "SwiftKit")
            general.save(to: defaults)
            hotkey.save(to: defaults)
            models.save(to: defaults)
        }
    }
}
