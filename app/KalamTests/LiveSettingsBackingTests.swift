import Combine
import XCTest
import KalamTextEngine
@testable import Kalam_test

/// settings redesign (settings UI): the LiveSettingsBacking adapter maps the settings UI protocol onto the live
/// stores without a second UserDefaults schema. Isolated defaults + temp dictionary files.
@MainActor
final class LiveSettingsBackingTests: XCTestCase {
    func testFolderChoiceKeepsModelSelectedWhilePickerWasOpen() async {
        ModelsConfiguration.select(.v2, in: suite)
        let backing = makeBacking()
        let folder = dictURL.deletingLastPathComponent()
        let result = await backing.chooseModelFolder { _ in
            ModelsConfiguration.select(.cohere2Nano, in: self.suite)
            return folder
        }
        XCTAssertEqual(result, folder)
        let saved = ModelsConfiguration.load(from: suite)
        XCTAssertEqual(saved.asrVersion, .cohere2Nano)
        XCTAssertEqual(saved.modelLibraryURL?.resolvingSymlinksInPath().path, folder.resolvingSymlinksInPath().path)
    }

    func testCloseShortcutUsesLayoutAndIgnoresCapsLock() throws {
        func matches(_ key: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
                isARepeat: false, keyCode: code
            ))
            return SettingsWindow.isCloseShortcut(event)
        }
        XCTAssertTrue(try matches("w", 13, .command))
        XCTAssertTrue(try matches("w", 6, .command))
        XCTAssertTrue(try matches("W", 13, [.command, .capsLock]))
        XCTAssertFalse(try matches("z", 13, .command))
        for extra in [NSEvent.ModifierFlags.shift, .control, .option, .function] {
            XCTAssertFalse(try matches("w", 13, [.command, extra]))
        }
        XCTAssertFalse(try matches("w", 13, []))
    }

    func testDoubleTapExplainsSinglePressStop() {
        XCTAssertEqual(ActivationMode.doubleTap.detail, "Double-tap to start, tap once to stop.")
    }

    func testExternalPriorityNotificationUpdatesOpenSettings() {
        let backing = makeBacking()
        let uid = UUID().uuidString
        fallbackConfig(priorities: [(uid, "Offline mic")]).save(to: suite)
        NotificationCenter.default.post(name: .microphonePriorityDidChange, object: nil)
        XCTAssertEqual(backing.microphones.first?.id, uid)
    }

    func testSavingAfterRecoveryPublishesClearedNoticeWithoutAnotherEdit() async throws {
        try Data("broken".utf8).write(to: dictURL)
        manager.bootstrap()
        let backing = makeBacking()
        XCTAssertTrue(backing.rules.isEmpty)
        XCTAssertNotNil(backing.dictionaryLoadFailureNotice)
        manager.addEntry(DictionaryEntry(trigger: "sam", replacement: "Sam"))
        let changes = backing.onChange
        let updated = expectation(description: "notice changed")
        let listener = Task {
            for await _ in changes {
                if Task.isCancelled { return }
                updated.fulfill()
                return
            }
        }
        defer { listener.cancel() }
        XCTAssertTrue(manager.flushPendingSave())
        await fulfillment(of: [updated], timeout: 1)
        XCTAssertNil(backing.dictionaryLoadFailureNotice)
    }

    func testIntegrityRefreshCannotSwallowConfigurationReload() {
        var batch = ModelRefreshBatch()
        batch.enqueue(.modelsConfigurationDidChange)
        batch.enqueue(.modelIntegrityDidChange)
        XCTAssertTrue(batch.takeReload())
        batch.enqueue(.modelIntegrityDidChange)
        XCTAssertFalse(batch.takeReload())
    }

    func testCLIConfirmationMigratesOnceAndSharesOnboardingState() {
        suite.set(true, forKey: "engine.hfCLIConfirmed")
        let backing = makeBacking()
        XCTAssertTrue(OnboardingConfiguration.load(from: suite).hasConfirmedHFCLIInstall)
        XCTAssertNil(suite.object(forKey: "engine.hfCLIConfirmed"))
        backing.hasConfirmedHFCLIInstall = false
        XCTAssertFalse(OnboardingConfiguration.load(from: suite).hasConfirmedHFCLIInstall)
        backing.hasConfirmedHFCLIInstall = true
        XCTAssertTrue(OnboardingConfiguration.load(from: suite).hasConfirmedHFCLIInstall)
    }



    private var suite: UserDefaults!
    private var manager: CustomDictionaryManager!
    private var dictURL: URL!
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        suiteName = "LiveSettingsBackingTests-\(UUID().uuidString)"
        suite = UserDefaults(suiteName: suiteName)!
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dictURL = dir.appendingPathComponent("user_dictionary.json")
        manager = CustomDictionaryManager(storeURL: dictURL)
    }

    override func tearDown() {
        suite.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dictURL.deletingLastPathComponent())
        super.tearDown()
    }

    func testUltraLanguageSelectionIsPersistedAndFrozenForRecording() {
        let model = SettingsModel(store: makeBacking())
        XCTAssertTrue(model.ultraLanguages.isEmpty)
        model.ultraLanguages = ["Greek", "Unknown"]
        XCTAssertEqual(makeBacking().ultraLanguages, ["Greek"])
        func processor(_ version: ASRModelVersion) -> TranscriptPostProcessor {
            TranscriptPostProcessor(cleanupConfig: .defaults, dictionaryEngine: ReplacementCompiler.compile(entries: []),
                                    defaults: suite, modelVersion: version)
        }
        let frozen = processor(.ultra)
        model.ultraLanguages = ["English"]
        XCTAssertEqual(frozen.process("hello κόσμε").text, "hello κόσμε")
        XCTAssertEqual(processor(.ultra).process("hello κόσμε").text, "hello")
        XCTAssertEqual(processor(.v2).process("hello κόσμε").text, "hello κόσμε")
        model.ultraLanguages = []
        XCTAssertEqual(processor(.ultra).process("hello κόσμε").text, "hello κόσμε")
    }

    private func makeBacking(
        register: SyntheticHotkeyRegistrar = SyntheticHotkeyRegistrar(),
        wakeExecutor: @escaping @Sendable (String) async -> Bool = { _ in false }
    ) -> LiveSettingsBacking {
        let registration = HotkeyRegistrationController(
            defaults: suite,
            listener: HotkeyListener(registerChord: register.register(_:onChange:))
        )
        return LiveSettingsBacking(manager: manager, defaults: suite, hotkeyRegistration: registration, wakeExecutor: wakeExecutor)
    }

    // MARK: - Indicator migration

    func testIndicatorCoercesLegacyBottomCenterToBottomCenter() {
        suite.set("bottomCenter", forKey: GeneralSettingsKeys.indicatorPlacementPreset)
        XCTAssertEqual(makeBacking().indicator, .bottomCenter)
    }

    func testIndicatorCoercesRemovedSidePlacementsToTopCenter() {
        for legacy in ["topLeft", "topRight"] {
            suite.set(legacy, forKey: GeneralSettingsKeys.indicatorPlacementPreset)
            XCTAssertEqual(makeBacking().indicator, .topCenter)
        }
    }

    func testIndicatorCoercesUnknownToTopCenter() {
        suite.set("Off", forKey: GeneralSettingsKeys.indicatorPlacementPreset)
        XCTAssertEqual(makeBacking().indicator, .topCenter)
    }

    func testIndicatorWriteThroughPersistsNewRawValue() {
        let backing = makeBacking()
        backing.indicator = .bottomCenter
        XCTAssertEqual(suite.string(forKey: GeneralSettingsKeys.indicatorPlacementPreset), "bottomCenter")
        XCTAssertEqual(makeBacking().indicator, .bottomCenter)
    }

    // MARK: - Indicator style

    func testIndicatorStyleRoundTrip() {
        let backing = makeBacking()
        backing.indicatorStyle = .whisper
        XCTAssertEqual(suite.string(forKey: GeneralSettingsKeys.indicatorStylePreset), "whisper")
        XCTAssertEqual(makeBacking().indicatorStyle, .whisper)
    }

    // MARK: - Behavior toggles

    func testBehaviorTogglesRoundTrip() {
        let backing = makeBacking()
        backing.launchAtLogin = true
        backing.escapeCancels = true
        XCTAssertFalse(backing.backupMicrophone)
        backing.backupMicrophone = true
        backing.muteOtherAudio = false
        XCTAssertTrue(GeneralSettingsConfiguration.load(from: suite).launchAtLogin)
        XCTAssertTrue(GeneralSettingsConfiguration.load(from: suite).escapeCancelsRecording)
        XCTAssertFalse(GeneralSettingsConfiguration.load(from: suite).muteWhileRecording)
        let fresh = makeBacking()
        XCTAssertTrue(fresh.launchAtLogin)
        XCTAssertTrue(fresh.escapeCancels)
        XCTAssertFalse(fresh.muteOtherAudio)
        XCTAssertTrue(fresh.backupMicrophone)
    }

    // MARK: - Hotkey

    func testRejectedSettingsShortcutKeepsTheSavedChoiceAndHeldRegistration() throws {
        let registrar = SyntheticHotkeyRegistrar()
        let registration = HotkeyRegistrationController(
            defaults: suite,
            listener: HotkeyListener(registerChord: registrar.register(_:onChange:))
        )
        let old = try XCTUnwrap(KeyChordFormatter.chord(from: XCTUnwrap(.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control, .shift], timestamp: 0,
            windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a",
            isARepeat: false, keyCode: 0
        ))))
        var saved = PTTHotkeyConfiguration.defaults
        saved.selectShortcut(old)
        saved.save(to: suite)
        let model = SettingsModel(store: LiveSettingsBacking(
            manager: manager, defaults: suite, hotkeyRegistration: registration
        ))
        var pressEvents: [Bool] = []
        registration.onPTTChanged = { pressEvents.append($0) }
        registration.start()
        XCTAssertEqual(registrar.attempts.count, 1)
        let original = try XCTUnwrap(registrar.active.values.first)
        original(true)

        var blocked = old
        blocked.keyCode = 1
        blocked.displayVerbose = "Control + Shift + S"
        blocked.displayCompact = "⌃ + ⇧ S"
        registrar.blockedKeyCode = blocked.keyCode
        model.hotkey = blocked
        XCTAssertEqual(PTTHotkeyConfiguration.load(from: suite), saved.normalized())
        XCTAssertEqual(model.hotkey, old)
        XCTAssertTrue(try XCTUnwrap(model.hotkeyRegistrationError).contains(blocked.displayVerbose))
        XCTAssertEqual(registrar.active.count, 1)

        model.activation = .hold
        XCTAssertEqual(registrar.attempts.count, 2, "Updating only the mode must reuse the registration.")
        XCTAssertEqual(PTTHotkeyConfiguration.load(from: suite).activationMode, .hold)
        XCTAssertNil(model.hotkeyRegistrationError)
        original(false)
        XCTAssertEqual(pressEvents, [true, false])

        // Carbon ignores Fn on a chord. A label or equivalent mask change can
        // be saved while the same underlying registration stays active.
        var equivalent = old
        equivalent.modifiersRaw |= NSEvent.ModifierFlags.function.rawValue
        equivalent.displayVerbose = "Control + Shift + A"
        model.hotkey = equivalent
        XCTAssertEqual(registrar.attempts.count, 2)
        XCTAssertEqual(model.hotkey, equivalent)

        original(true)
        registrar.blockedKeyCode = nil
        model.hotkey = blocked
        XCTAssertEqual(pressEvents, [true, false, true, false], "Replacing a held chord balances the press.")
        XCTAssertEqual(registrar.active.count, 1)
        XCTAssertEqual(registrar.active.keys.first?.keyCode, blocked.keyCode)
        XCTAssertEqual(model.hotkey, blocked)
        XCTAssertNil(model.hotkeyRegistrationError)
        let replacement = try XCTUnwrap(registrar.active.values.first)
        replacement(true)
        replacement(false)
        XCTAssertEqual(pressEvents, [true, false, true, false, true, false])
    }

    func testHotkeyPresetRoundTrip() {
        var config = PTTHotkeyConfiguration.load(from: suite)
        config.apply(keyCombination: .rightCommand)
        config.save(to: suite)

        let backing = makeBacking()
        XCTAssertEqual(backing.hotkey?.displayVerbose, "Right Command")
        XCTAssertEqual(backing.hotkey?.displayCompact, "Right ⌘")

        backing.hotkey = nil
        let reloaded = PTTHotkeyConfiguration.load(from: suite)
        XCTAssertEqual(reloaded.keyCombination, .notSpecified)
        XCTAssertNil(reloaded.customChord)
        XCTAssertNil(makeBacking().hotkey)
    }

    func testSelectingNotSpecifiedClearsRegistrationWithoutGhostCarbonChord() {
        let registrar = SyntheticHotkeyRegistrar()
        let registration = HotkeyRegistrationController(
            defaults: suite,
            listener: HotkeyListener(registerChord: registrar.register(_:onChange:))
        )
        let backing = LiveSettingsBacking(
            manager: manager, defaults: suite, hotkeyRegistration: registration
        )

        var preset = PTTHotkeyConfiguration.defaults
        preset.apply(keyCombination: .rightOption)
        preset.save(to: suite)
        registration.start()
        XCTAssertTrue(registrar.attempts.isEmpty)
        XCTAssertTrue(registrar.active.isEmpty)

        // Switching to "Not specified" must NOT register legacy Option+Space.
        backing.hotkey = nil
        XCTAssertTrue(registrar.attempts.isEmpty, "Unset hotkey must not register a Carbon shortcut: \(registrar.attempts)")
        XCTAssertTrue(registrar.active.isEmpty)
        XCTAssertNil(registration.activeConfiguration)
        XCTAssertNil(registration.registrationError)
        XCTAssertEqual(PTTHotkeyConfiguration.load(from: suite).displayString, "Not specified")
    }

    func testLegacyNonPresetShortcutMigratesOnLoadAndRegisters() {
        suite.removeObject(forKey: "pttHotkey.keyCombination")
        suite.set("k", forKey: "pttHotkey.key")
        suite.set(NSEvent.ModifierFlags.command.rawValue, forKey: "pttHotkey.modifiers")

        let loaded = PTTHotkeyConfiguration.load(from: suite)
        XCTAssertFalse(loaded.isUnset)
        XCTAssertEqual(loaded.customChord?.keyCode, PTTHotkeyKey.k.keyCode)
        XCTAssertEqual(loaded.customChord?.modifiersRaw, NSEvent.ModifierFlags.command.rawValue)
        XCTAssertEqual(loaded.customChord?.displayCompact, "⌘ K")

        let registrar = SyntheticHotkeyRegistrar()
        let registration = HotkeyRegistrationController(
            defaults: suite,
            listener: HotkeyListener(registerChord: registrar.register(_:onChange:))
        )
        registration.start()
        XCTAssertEqual(registrar.attempts.count, 1)
        XCTAssertEqual(registrar.attempts.first?.keyCode, 40)
        XCTAssertEqual(registrar.attempts.first?.modifiers, NSEvent.ModifierFlags.command.carbonFlags)
        XCTAssertNil(registration.registrationError)

        // Invalid bare non-function legacy key must not invent a modifier.
        suite.set(UInt(0), forKey: "pttHotkey.modifiers")
        let invalidLegacy = PTTHotkeyConfiguration.load(from: suite)
        XCTAssertNil(invalidLegacy.customChord)
        XCTAssertTrue(invalidLegacy.isUnset)
    }

    func testExplicitlyClearedShortcutStaysDisabledAfterReload() {
        let initialRegistrar = SyntheticHotkeyRegistrar()
        let initialRegistration = HotkeyRegistrationController(
            defaults: suite,
            listener: HotkeyListener(registerChord: initialRegistrar.register(_:onChange:))
        )
        let backing = LiveSettingsBacking(
            manager: manager, defaults: suite, hotkeyRegistration: initialRegistration
        )
        var preset = PTTHotkeyConfiguration.defaults
        preset.apply(keyCombination: .rightOption)
        preset.save(to: suite)
        initialRegistration.start()

        backing.hotkey = nil
        let reloaded = PTTHotkeyConfiguration.load(from: suite)
        XCTAssertTrue(reloaded.isUnset)
        XCTAssertEqual(reloaded.displayString, "Not specified")

        let reloadRegistrar = SyntheticHotkeyRegistrar()
        let reloadRegistration = HotkeyRegistrationController(
            defaults: suite,
            listener: HotkeyListener(registerChord: reloadRegistrar.register(_:onChange:))
        )
        reloadRegistration.start()
        XCTAssertTrue(reloadRegistrar.attempts.isEmpty)
        XCTAssertTrue(reloadRegistrar.active.isEmpty)
        XCTAssertNil(reloadRegistration.activeConfiguration)
        XCTAssertNil(reloadRegistration.registrationError)
    }

    func testLegacyFunctionKeysAllowExplicitZeroModifiers() {
        suite.set(0, forKey: "pttHotkey.modifiers")
        suite.set("f1", forKey: "pttHotkey.key")
        XCTAssertEqual(PTTHotkeyConfiguration.load(from: suite).customChord?.keyCode, PTTHotkeyKey.f1.keyCode)

        // The retired Fn alias used to be stored as bare F12.
        suite.set("f12", forKey: "pttHotkey.key")
        XCTAssertEqual(PTTHotkeyConfiguration.load(from: suite).keyCombination, .rightOption)
    }

    func testCompleteLegacyPresetMigratesAndExplicitPresetWinsOverPartialLegacyData() {
        suite.set("space", forKey: "pttHotkey.key")
        suite.set(NSEvent.ModifierFlags.shift.rawValue, forKey: "pttHotkey.modifiers")
        let legacy = PTTHotkeyConfiguration.load(from: suite)
        XCTAssertEqual(legacy.keyCombination, .rightShift)
        XCTAssertNil(legacy.customChord)

        suite.removeObject(forKey: "pttHotkey.key")
        suite.set("rightControl", forKey: "pttHotkey.keyCombination")
        XCTAssertEqual(PTTHotkeyConfiguration.load(from: suite).keyCombination, .rightControl)
    }

    func testIncompleteOrInvalidLegacyShortcutDefaultsDoNotInventChord() {
        // Empty defaults still fall back to the app default preset.
        suite.removeObject(forKey: "pttHotkey.keyCombination")
        suite.removeObject(forKey: "pttHotkey.key")
        suite.removeObject(forKey: "pttHotkey.modifiers")
        XCTAssertEqual(PTTHotkeyConfiguration.load(from: suite).keyCombination, .rightOption)

        let cases: [(name: String, key: Any?, modifiers: Any?)] = [
            ("missing key + command", nil, NSEvent.ModifierFlags.command.rawValue),
            ("k + missing modifiers", "k", nil),
            ("invalid key + command", "bogus", NSEvent.ModifierFlags.command.rawValue),
            ("missing key + shift", nil, NSEvent.ModifierFlags.shift.rawValue),
            ("invalid key + control", "bogus", NSEvent.ModifierFlags.control.rawValue),
            ("missing key + control option", nil, NSEvent.ModifierFlags([.control, .option]).rawValue),
            ("space + missing modifiers", "space", nil),
            ("invalid key alone", "bogus", nil),
            ("non-string key + command", 1, NSEvent.ModifierFlags.command.rawValue),
            ("invalid modifiers alone", nil, "invalid"),
            ("negative modifiers", "k", -1),
            ("boolean modifiers", "f1", false),
            ("unsupported modifier bits", "space", NSEvent.ModifierFlags.shift.rawValue | 1),
            ("fractional modifiers", "space", Double(NSEvent.ModifierFlags.shift.rawValue) + 0.5),
        ]

        for testCase in cases {
            suite.removeObject(forKey: "pttHotkey.keyCombination")
            if let key = testCase.key {
                suite.set(key, forKey: "pttHotkey.key")
            } else {
                suite.removeObject(forKey: "pttHotkey.key")
            }
            if let modifiers = testCase.modifiers {
                suite.set(modifiers, forKey: "pttHotkey.modifiers")
            } else {
                suite.removeObject(forKey: "pttHotkey.modifiers")
            }

            let loaded = PTTHotkeyConfiguration.load(from: suite)
            XCTAssertNil(loaded.customChord, testCase.name)
            XCTAssertTrue(loaded.isUnset, testCase.name)
            XCTAssertEqual(loaded.displayString, "Not specified", testCase.name)

            let registrar = SyntheticHotkeyRegistrar()
            let registration = HotkeyRegistrationController(
                defaults: suite,
                listener: HotkeyListener(registerChord: registrar.register(_:onChange:))
            )
            registration.start()
            XCTAssertTrue(registrar.attempts.isEmpty, "\(testCase.name): \(registrar.attempts)")
            XCTAssertNil(registration.activeConfiguration, testCase.name)
        }
    }

    func testCustomChordPersistsAndWins() {
        let chord = KeyChord(
            keyCode: 1,
            modifiersRaw: NSEvent.ModifierFlags.option.rawValue,
            side: .either,
            displayVerbose: "Option + S",
            displayCompact: "⌥ S"
        )
        let backing = makeBacking()
        backing.hotkey = chord

        let reloaded = PTTHotkeyConfiguration.load(from: suite)
        XCTAssertEqual(reloaded.customChord, chord)
        XCTAssertEqual(reloaded.keyCombination, .notSpecified)
        XCTAssertEqual(makeBacking().hotkey, chord)
    }

    func testPresetSelectionClearsCustomChord() {
        let chord = KeyChord(
            keyCode: 1,
            modifiersRaw: NSEvent.ModifierFlags.option.rawValue,
            side: .either,
            displayVerbose: "Option + S",
            displayCompact: "⌥ S"
        )
        let backing = makeBacking()
        backing.hotkey = chord
        backing.hotkey = HotkeyPreset.ctrlCmd.makeChord()
        let reloaded = PTTHotkeyConfiguration.load(from: suite)
        XCTAssertNil(reloaded.customChord)
        XCTAssertEqual(reloaded.keyCombination, .controlCommand)
    }

    // MARK: - Cleanup mapping

    func testCleanupMappingRoundTrip() {
        var config = ModelsConfiguration.load(from: suite)
        config.textCleanup.enabled = true
        config.textCleanup.removeFillers = false
        config.textCleanup.backtrack = true
        config.textCleanup.listFormatting = true
        config.textCleanup.punctuation = false
        config.save(to: suite)

        let backing = makeBacking()
        XCTAssertTrue(backing.cleanupEnabled)
        XCTAssertFalse(backing.removeFillers)
        XCTAssertTrue(backing.handleBacktracks)
        XCTAssertTrue(backing.formatLists)
        XCTAssertFalse(backing.normalizePunctuation)
        XCTAssertTrue(backing.hexCleanupEnabled)

        backing.hexCleanupEnabled = false
        XCTAssertFalse(backing.hexCleanupEnabled)

        backing.removeFillers = true
        let reloaded = ModelsConfiguration.load(from: suite).textCleanup
        XCTAssertTrue(reloaded.removeFillers)
        XCTAssertFalse(reloaded.hexCleanupEnabled)
        XCTAssertFalse(makeBacking().hexCleanupEnabled)
    }

    func testDefaultHotkeyIsRightOptionAndPreservesSavedShiftCommand() {
        let fresh = PTTHotkeyConfiguration.load(from: suite)
        XCTAssertEqual(fresh.keyCombination, .rightOption)
        XCTAssertEqual(fresh.displayString, "Right ⌥")

        var explicitShiftCommand = PTTHotkeyConfiguration.defaults
        explicitShiftCommand.apply(keyCombination: .shiftCommand)
        explicitShiftCommand.save(to: suite)

        let reloaded = PTTHotkeyConfiguration.load(from: suite)
        XCTAssertEqual(reloaded.keyCombination, .shiftCommand)
        XCTAssertEqual(reloaded.displayString, "⇧ + ⌘")
    }

    // MARK: - Dictionary

    func testOpeningSettingsKeepsValidEmptyDictionaryBytes() throws {
        let original = Data("[\n]\n".utf8)
        try original.write(to: dictURL)
        manager.bootstrap()

        let backing = makeBacking()
        XCTAssertTrue(backing.rules.isEmpty)
        XCTAssertTrue(suite.bool(forKey: DictionaryRuleMigration.flagKey))
        XCTAssertEqual(try Data(contentsOf: dictURL), original)
    }

    func testEditingOneRuleKeepsOtherEntriesAndPublishesAndCompilesOnce() throws {
        let edited = DictionaryEntry(trigger: "sam", replacement: "Sam", caseInsensitive: true, preserveCase: true)
        let legacyInsensitive = DictionaryEntry(trigger: "cal", replacement: "Cal", caseInsensitive: true, preserveCase: false)
        let legacyCaseSensitive = DictionaryEntry(trigger: "Li", replacement: "Lee", caseInsensitive: false, preserveCase: true)
        let original = [edited, legacyInsensitive, legacyCaseSensitive]
        var compiles = 0
        var savesScheduled = 0
        manager = CustomDictionaryManager(
            storeURL: dictURL,
            scheduleSave: { _ in savesScheduled += 1 },
            compileEntries: { entries in
                compiles += 1
                return ReplacementCompiler.compile(entries: entries)
            }
        )
        try seedDictionary(original)
        let backing = makeBacking()
        let model = SettingsModel(store: backing)
        var publications: [[DictionaryEntry]] = []
        let subscription = manager.$entries.dropFirst().sink { publications.append($0) }
        defer { subscription.cancel() }

        model.updateRule(.init(id: edited.id, spoken: " sam rivera ", typed: " Sam Rivera ", mode: .literal))
        let expected = DictionaryEntry(
            id: edited.id, trigger: "sam rivera", replacement: "Sam Rivera", caseInsensitive: false, preserveCase: false
        )
        XCTAssertEqual(manager.entries, [expected, legacyInsensitive, legacyCaseSensitive])
        XCTAssertEqual(publications, [[expected, legacyInsensitive, legacyCaseSensitive]])
        XCTAssertEqual(compiles, 2, "bootstrap and one edit")
        XCTAssertEqual(savesScheduled, 1)
        XCTAssertEqual(manager.currentCompiledEngine.apply(to: "call sam rivera. CAL Li li").0, "call Sam Rivera. Cal Lee li")
        model.updateRule(.init(id: edited.id, spoken: "sam rivera", typed: "Sam Rivera", mode: .literal))
        model.updateRule(.init(spoken: "missing", typed: "ignored"))
        XCTAssertEqual(publications.count, 1)
        XCTAssertEqual(compiles, 2)
        manager.flushPendingSave()
    }

    func testRuleAddAndRemoveApplyOnlyToTheirIDs() throws {
        let kept = DictionaryEntry(trigger: "worcester", replacement: "Worcester", caseInsensitive: true, preserveCase: false)
        try seedDictionary([kept])
        let backing = makeBacking()
        let added = ReplacementRule(spoken: "one on one", typed: "1:1", mode: .literal)
        backing.addRule(added)
        XCTAssertEqual(backing.rules.map(\.mode), [.smart, .literal])
        XCTAssertTrue(manager.entries[1].userAdded)
        XCTAssertTrue(manager.entries[1].isEnabled)
        backing.removeRule(id: added.id)
        XCTAssertEqual(manager.entries, [kept])
        manager.flushPendingSave()
    }

    func testRuleAddTrimsAndCapsAt128Scalars() {
        let backing = makeBacking()
        let long = String(repeating: "a", count: 200) + "\nb"
        backing.addRule(.init(spoken: long, typed: " t ", mode: .smart))
        XCTAssertEqual(manager.entries[0].trigger.count, 128)
        XCTAssertFalse(manager.entries[0].trigger.contains("\n"))
        XCTAssertEqual(manager.entries[0].replacement, "t")
        manager.flushPendingSave()
    }

    func testDisabledRulesReEnabledOnceWithMigrationFlag() throws {
        let legacy = DictionaryEntry(trigger: "foo", replacement: "bar", isEnabled: false, caseInsensitive: false, preserveCase: true)
        try seedDictionary([legacy])
        let backing = makeBacking()
        XCTAssertEqual(backing.rules.count, 1)
        XCTAssertTrue(manager.entries[0].isEnabled)
        XCTAssertFalse(manager.entries[0].caseInsensitive)
        XCTAssertTrue(manager.entries[0].preserveCase)
        XCTAssertTrue(suite.bool(forKey: DictionaryRuleMigration.flagKey))
        let persisted = try JSONDecoder().decode([DictionaryEntry].self, from: Data(contentsOf: dictURL))
        XCTAssertEqual(persisted, manager.entries)

        manager.updateEntry(id: legacy.id) { $0.isEnabled = false }
        let second = makeBacking()
        XCTAssertEqual(second.rules.count, 1)
        XCTAssertFalse(manager.entries[0].isEnabled)
        manager.flushPendingSave()
    }

    func testLoadFailureNoticeIsForwarded() throws {
        try Data("broken".utf8).write(to: dictURL)
        manager.bootstrap()
        XCTAssertNotNil(manager.loadFailureNotice)
        XCTAssertEqual(makeBacking().dictionaryLoadFailureNotice, manager.loadFailureNotice)
    }

    private func seedDictionary(_ entries: [DictionaryEntry]) throws {
        try JSONEncoder().encode(entries).write(to: dictURL)
        manager.bootstrap()
    }

    // MARK: - Microphones

    func testLastUsedIDMapsToSelectedInputUID() {
        let backing = makeBacking()
        XCTAssertNil(backing.lastUsedID)
        backing.lastUsedID = "builtin-mic-uid"
        XCTAssertEqual(suite.string(forKey: GeneralSettingsKeys.selectedInputUID), "builtin-mic-uid")
        XCTAssertEqual(makeBacking().lastUsedID, "builtin-mic-uid")
    }

    func testMoveMicrophonePersistsPriorityOrder() throws {
        let backing = makeBacking()
        let ids = backing.microphones.map(\.id)
        guard ids.count >= 2 else {
            throw XCTSkip("test host reports no input devices — nothing to reorder")
        }
        backing.moveMicrophone(from: IndexSet(integer: 0), to: ids.count)
        let persisted = MicrophonePriorityConfiguration.load(from: suite).priorityUIDs
        XCTAssertEqual(persisted.first, ids[1])
        XCTAssertEqual(backing.microphones.first?.id, ids[1])
    }

    /// Being-heard mic list live refresh: a CoreAudio topology change posted by
    /// KalamApp's AudioDeviceMonitor path must re-enumerate the cached list (and
    /// yield onChange) while the settings window is open — otherwise a device
    /// connecting mid-session shows OFFLINE until the window is reopened.
    func testAudioDevicesDidChangeRefreshesMicrophonesAndPings() async {
        let backing = makeBacking()
        var iterator = backing.onChange.makeAsyncIterator()
        await Task.yield() // let the subscription settle before posting
        NotificationCenter.default.post(name: .audioDevicesDidChange, object: nil)
        let yielded = await iterator.next()
        XCTAssertNotNil(yielded, "device-change notification must refresh the mic list")
        // The refreshed cache must equal a fresh enumeration over the same defaults.
        let fresh = MicrophoneDeviceService
            .mergedPriorityList(config: MicrophonePriorityConfiguration.load(from: suite))
        XCTAssertEqual(backing.microphones.map(\.id), fresh.map(\.uid))
        XCTAssertEqual(backing.microphones.map(\.isConnected), fresh.map(\.isAvailable))
    }

    // MARK: - A2DP-idle wakeability

    private final class WakeCallRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        func record(_ uid: String) {
            lock.lock()
            defer { lock.unlock() }
            calls.append(uid)
        }
        func recordedCalls() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return calls
        }
    }

    private func fallbackConfig(priorities: [(uid: String, name: String)]) -> MicrophonePriorityConfiguration {
        MicrophonePriorityConfiguration(
            priorityUIDs: priorities.map(\.uid),
            knownDeviceNames: Dictionary(uniqueKeysWithValues: priorities.map { ($0.uid, $0.name) })
        )
    }

    /// Log-diagnosis regression: AirPods stay enumerated as hardware objects
    /// while parked in A2DP (zero input channels). The merged list must surface
    /// them wakeable rather than indistinguishable from unplugged devices.
    func testMergedPriorityListMarksPresentIdleBluetoothAsWakeable() throws {
        let merged = MicrophoneDeviceService.mergedPriorityList(
            config: fallbackConfig(priorities: [("airpods", "Test headset")]),
            liveTransportTagsByUID: ["airpods": "bluetooth"]
        )
        let row = try XCTUnwrap(merged.first)
        XCTAssertEqual(row.uid, "airpods")
        XCTAssertFalse(row.isAvailable, "idle headset is still not usable for capture")
        XCTAssertTrue(row.isWakeable, "present BT without input stream must be wakeable")
        XCTAssertEqual(row.transportTag, "bluetooth")
    }

    func testMergedPriorityListKeepsGoneDevicePlainOffline() throws {
        let merged = MicrophoneDeviceService.mergedPriorityList(
            config: fallbackConfig(priorities: [("usb-codec", "USB audio CODEC")]),
            liveTransportTagsByUID: [:]
        )
        let row = try XCTUnwrap(merged.first)
        XCTAssertFalse(row.isAvailable)
        XCTAssertFalse(row.isWakeable, "no hardware object ⇒ genuinely gone, not wakeable")
        XCTAssertEqual(row.transportTag, "unknown")
    }

    func testMergedPriorityListDoesNotWakeNonBluetoothDrops() throws {
        let merged = MicrophoneDeviceService.mergedPriorityList(
            config: fallbackConfig(priorities: [("webcam", "HD Webcam C920")]),
            liveTransportTagsByUID: ["webcam": "usb"]
        )
        let row = try XCTUnwrap(merged.first)
        XCTAssertFalse(row.isAvailable)
        XCTAssertFalse(row.isWakeable)
    }

    /// 2026-08-27 live regression: the stored priority UID is the HFP-live
    /// form "<base>:input", but the parked A2DP object enumerates under the
    /// bare base UID — the exact-key presence lookup missed it, so the row
    /// stayed dead OFFLINE and TAP TO WAKE never appeared.
    /// Use a synthetic UID because the available inputs also include real hardware.
    func testMergedPriorityListMarksIdleBluetoothUnderSiblingUIDWakeable() throws {
        let merged = MicrophoneDeviceService.mergedPriorityList(
            config: fallbackConfig(priorities: [("fixture-headset:input", "Test headset")]),
            liveTransportTagsByUID: ["fixture-headset": "bluetooth"]
        )
        let row = try XCTUnwrap(merged.first)
        XCTAssertFalse(row.isAvailable)
        XCTAssertTrue(row.isWakeable, "presence under a sibling UID must still offer wake")
        XCTAssertEqual(row.transportTag, "bluetooth")
    }

    /// A non-bluetooth object under the sibling UID is a different device, not
    /// a parked mic — never offer wake for it.
    func testSiblingUIDPresenceOnlyWakesBluetoothTransport() throws {
        let merged = MicrophoneDeviceService.mergedPriorityList(
            config: fallbackConfig(priorities: [("fixture-headset:input", "Test headset")]),
            liveTransportTagsByUID: ["fixture-headset": "usb"]
        )
        let row = try XCTUnwrap(merged.first)
        XCTAssertFalse(row.isWakeable)
    }

    /// Drift detector for the sibling-UID heuristic itself.
    func testCandidateUIDsCoverBaseAndOutputSiblingsExactFirst() {
        XCTAssertEqual(
            AudioDeviceDebug.candidateUIDs(forStoredUID: "fixture-headset:input"),
            ["fixture-headset:input", "fixture-headset", "fixture-headset:output"]
        )
        // USB-style UIDs (final segment not an input/output side) stay single-candidate.
        XCTAssertEqual(
            AudioDeviceDebug.candidateUIDs(forStoredUID: "AppleUSBAudioEngine:HD Pro Webcam C920:35C379AF:3"),
            ["AppleUSBAudioEngine:HD Pro Webcam C920:35C379AF:3"]
        )
    }

    /// TAP TO WAKE end-to-end over the store contract: delegate to the injected
    /// waker exactly once per tap, then refresh (+ping onChange).
    func testWakeMicrophoneDelegatesAndRefreshesWithPing() async throws {
        let recorder = WakeCallRecorder()
        let backing = makeBacking { uid in
            recorder.record(uid)
            return true
        }
        var iterator = backing.onChange.makeAsyncIterator()
        await Task.yield() // let the subscription settle before invoking
        backing.wakeMicrophone(uid: "airpods")
        let yielded = await iterator.next()
        XCTAssertNotNil(yielded, "wake completion must refresh the mic list")
        XCTAssertEqual(recorder.recordedCalls(), ["airpods"])
    }

    // MARK: - Engine

    func testEngineMissingWhenLibraryNotConfigured() {
        XCTAssertEqual(makeBacking().engine, .missing)
    }

    func testEnginePresenceFromAvailability() throws {
        let lib = dictURL.deletingLastPathComponent().appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        var config = ModelsConfiguration.load(from: suite)
        try config.setModelLibraryURL(lib)
        config.asrVersion = .v2
        config.save(to: suite)

        // No parakeet folder → missing.
        XCTAssertEqual(makeBacking().engine, .missing)

        // Partial model folder → incomplete.
        let repo = lib.appendingPathComponent("parakeet-tdt-0.6b-v2", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: repo.appendingPathComponent("Preprocessor.mlmodelc", isDirectory: true),
            withIntermediateDirectories: true
        )
        XCTAssertEqual(makeBacking().engine, .incomplete)
    }

    // MARK: - Engine wizard confirm flag (Option D Step 2)

    func testHFCLIConfirmedDefaultsFalse() {
        XCTAssertFalse(makeBacking().hasConfirmedHFCLIInstall)
        XCTAssertFalse(OnboardingConfiguration.load(from: suite).hasConfirmedHFCLIInstall)
    }

    func testHFCLIConfirmedRoundTrip() {
        let backing = makeBacking()
        backing.hasConfirmedHFCLIInstall = true
        XCTAssertTrue(OnboardingConfiguration.load(from: suite).hasConfirmedHFCLIInstall)
        XCTAssertTrue(makeBacking().hasConfirmedHFCLIInstall)
        backing.hasConfirmedHFCLIInstall = false
        XCTAssertFalse(OnboardingConfiguration.load(from: suite).hasConfirmedHFCLIInstall)
        XCTAssertFalse(makeBacking().hasConfirmedHFCLIInstall)
    }

    func testHFCLIConfirmedSurvivesFolderChange() throws {
        let backing = makeBacking()
        backing.hasConfirmedHFCLIInstall = true
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamHFCLIKeep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var config = ModelsConfiguration.load(from: suite)
        try config.setModelLibraryURL(dir)
        config.save(to: suite)

        XCTAssertTrue(OnboardingConfiguration.load(from: suite).hasConfirmedHFCLIInstall, "choosing a folder must not reset the machine-wide attestation")
        XCTAssertTrue(makeBacking().hasConfirmedHFCLIInstall)
    }

    // MARK: - Engine wizard manifest + disk space (Option D Step 3 / S6)

    func testUltraAlternateChunkingPersistsThroughSettingsModel() {
        let backing = makeBacking()
        let model = SettingsModel(store: backing)
        XCTAssertFalse(model.ultraAlternateChunking)
        backing.activeModelVersion = .ultra
        model.ultraAlternateChunking = true

        let reloaded = makeBacking()
        XCTAssertTrue(reloaded.ultraAlternateChunking)
        XCTAssertTrue(ModelsConfiguration.load(from: suite).asrSelection.ultraAlternateChunking)
        reloaded.activeModelVersion = .v2
        XCTAssertTrue(reloaded.ultraAlternateChunking)
        XCTAssertFalse(ModelsConfiguration.load(from: suite).asrSelection.ultraAlternateChunking)
        reloaded.activeModelVersion = .ultra
        XCTAssertTrue(ModelsConfiguration.load(from: suite).asrSelection.ultraAlternateChunking)
        model.ultraAlternateChunking = false
        XCTAssertFalse(makeBacking().ultraAlternateChunking)
    }

    func testModelFileManifestMatchesRequiredModelFiles() throws {
        XCTAssertFalse(makeBacking().isModelLibraryConfigured)
        XCTAssertTrue(makeBacking().modelFileManifest(for: .v2).isEmpty)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamManifestTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        var config = ModelsConfiguration.load(from: suite)
        try config.setModelLibraryURL(library)
        config.save(to: suite)

        let backing = makeBacking()
        XCTAssertTrue(backing.isModelLibraryConfigured)
        let manifest = backing.modelFileManifest(for: .v2)
        // Same file source as the validator — including the vocab file, which
        // `requiredModelDirectoryNames` never contains.
        XCTAssertEqual(manifest.map(\.name), ModelSetupSupport.requiredModelFiles(for: .v2))
        XCTAssertTrue(manifest.allSatisfy { !$0.isPresent })
        XCTAssertTrue(manifest.contains { $0.name.localizedCaseInsensitiveContains("vocab") })
    }

    func testPartialManifestUsesSelectedLibraryEvenWithCompleteDecoySibling() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamPartial-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("Selected", isDirectory: true)
        let version = ASRModelVersion.v2
        let selected = library.appendingPathComponent(version.repositoryFolderName, isDirectory: true)
        let decoy = root.appendingPathComponent(version.repositoryFolderName, isDirectory: true)
        let files = ModelSetupSupport.requiredModelFiles(for: version)
        for directory in [selected, decoy] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        // The selected model has the first required file. The sibling has
        // every required file and must be ignored by both readers.
        let first = try XCTUnwrap(files.first)
        try Data().write(to: selected.appendingPathComponent(first))
        for name in files { try Data().write(to: decoy.appendingPathComponent(name)) }

        var config = ModelsConfiguration.load(from: suite)
        config.asrVersion = version
        try config.setModelLibraryURL(library)
        config.save(to: suite)

        XCTAssertEqual(makeBacking().modelFileManifest(for: version).filter(\.isPresent).map(\.name), [first])
        XCTAssertEqual(config.availability(for: version),
                       .partial(expectedPath: selected.path, missing: Array(files.dropFirst()), total: files.count))
    }

    func testActiveModelRowsReportOnePresentFileWithNoInstalledModels() throws {
        let library = try configureModelLibrary(active: .ultra)
        let required = ModelSetupSupport.requiredModelFiles(for: .ultra)
        let first = try XCTUnwrap(required.first)
        try ModelLayoutFixture.write([first], to: ASRModelVersion.ultra.directory(in: library))

        let model = SettingsModel(store: makeBacking())
        let partial = try XCTUnwrap(model.activeModelRows.first { $0.status == .incomplete })

        XCTAssertTrue(model.activeInstalledVersions.isEmpty)
        XCTAssertEqual(partial.version, .ultra)
        XCTAssertEqual(partial.presentFiles, 1)
        XCTAssertEqual(partial.totalFiles, required.count)
        XCTAssertEqual(partial.missingFiles, Array(required.dropFirst()))
        XCTAssertFalse(model.activeModelRows.contains { $0.status == .active })
    }

    func testActiveModelRowsKeepCompleteSelectionActiveAlongsidePartial110M() throws {
        let library = try configureModelLibrary(active: .v2)
        let v2Files = ModelSetupSupport.requiredModelFiles(for: .v2)
        let compactFiles = ModelSetupSupport.requiredModelFiles(for: .tdtCtc110m)
        let compactPresent = try XCTUnwrap(compactFiles.last)
        try ModelLayoutFixture.write(v2Files, to: ASRModelVersion.v2.directory(in: library))
        try ModelLayoutFixture.write([compactPresent], to: ASRModelVersion.tdtCtc110m.directory(in: library))

        let model = SettingsModel(store: makeBacking())
        let rows = model.activeModelRows
        let active = try XCTUnwrap(rows.first { $0.version == .v2 })
        let partial = try XCTUnwrap(rows.first { $0.version == .tdtCtc110m })

        XCTAssertEqual(active.status, .active)
        XCTAssertEqual(active.presentFiles, v2Files.count)
        XCTAssertEqual(active.totalFiles, v2Files.count)
        XCTAssertTrue(active.missingFiles.isEmpty)
        XCTAssertEqual(partial.status, .incomplete)
        XCTAssertEqual(partial.presentFiles, 1)
        XCTAssertEqual(partial.totalFiles, compactFiles.count)
        XCTAssertNotEqual(partial.totalFiles, active.totalFiles)
        XCTAssertEqual(partial.missingFiles, Array(compactFiles.dropLast()))
        XCTAssertEqual(rows.first(where: { $0.version == .ultra })?.status, .missing)
    }

    private func configureModelLibrary(active version: ASRModelVersion) throws -> URL {
        let library = dictURL.deletingLastPathComponent().appendingPathComponent("Models", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        var config = ModelsConfiguration.load(from: suite)
        config.asrVersion = version
        try config.setModelLibraryURL(library)
        config.save(to: suite)
        return library
    }

    func testEngineFolderFreeBytesForExistingFolder() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamFreeBytesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var config = ModelsConfiguration.load(from: suite)
        try config.setModelLibraryURL(dir)
        config.save(to: suite)

        let backing = makeBacking()
        XCTAssertTrue(backing.modelFolderExistsOnDisk)
        let free = backing.engineFolderFreeBytes
        XCTAssertNotNil(free)
        XCTAssertGreaterThan(free ?? 0, 0)
    }

    // MARK: - Preset menu plain-name hints (hotkey onboarding card UX seventh round)

    func testTwoGlyphCombosSpellTheirModifiersInWords() {
        XCTAssertEqual(HotkeyPreset.optCmd.plainNameHint, "Option Command")
        XCTAssertEqual(HotkeyPreset.ctrlCmd.plainNameHint, "Control Command")
        XCTAssertEqual(HotkeyPreset.ctrlOpt.plainNameHint, "Control Option")
        XCTAssertEqual(HotkeyPreset.shiftCmd.plainNameHint, "Shift Command")
        XCTAssertEqual(HotkeyPreset.optShift.plainNameHint, "Option Shift")
        XCTAssertEqual(HotkeyPreset.ctrlShift.plainNameHint, "Control Shift")
    }

    func testSingleKeyAndSpecialRowsNeedNoSpelledName() {
        XCTAssertNil(HotkeyPreset.none.plainNameHint)
        XCTAssertNil(HotkeyPreset.record.plainNameHint)
        for side in [HotkeyPreset.rightCmd, .rightOpt, .rightShift, .rightCtrl] {
            XCTAssertNil(side.plainNameHint, "\(side) already says Right in words")
        }
    }

    /// Drift detector: every spelled hint must agree with the stored chord's
    /// verbose naming (minus the " + " joiner), and vice versa for combos.
    func testPlainNameHintsTrackMapVerbose() {
        for preset in HotkeyPreset.allCases {
            guard let hint = preset.plainNameHint else { continue }
            XCTAssertEqual(hint, preset.mapVerbose?.replacingOccurrences(of: " + ", with: " "))
        }
    }

    // MARK: - Engine scan memo (tap-lag fix)

    /// Disk truth re-enters only via rescan/folder-change/notification: an
    /// external change with no rescan stays stale by design (the UI promises
    /// "Check again"), and `rescanEngine()` picks it up.
    func testEngineMemoHoldsUntilRescan() throws {
        let backing = makeBacking()
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamEngineMemo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: library) }
        var config = ModelsConfiguration.load(from: suite)
        try config.setModelLibraryURL(library)
        config.save(to: suite)

        XCTAssertEqual(backing.engine, .missing)
        // External change, no rescan: memo holds.
        let version = ModelsConfiguration.load(from: suite).asrVersion
        try FileManager.default.createDirectory(
            at: library.appendingPathComponent(version.repositoryFolderName, isDirectory: true),
            withIntermediateDirectories: true)
        XCTAssertEqual(backing.engine, .missing)
        // Explicit rescan re-reads disk: an empty repo dir is invalid, not missing.
        backing.rescanEngine()
        XCTAssertEqual(backing.engine, .incomplete)
    }

    // MARK: - Appearance preference

    func testAppearanceDefaultsToSystem() {
        XCTAssertEqual(makeBacking().appearance, .system)
    }

    func testAppearanceCoercesUnknownToSystem() {
        suite.set("neon", forKey: GeneralSettingsKeys.appearanceMode)
        XCTAssertEqual(makeBacking().appearance, .system)
    }

    func testAppearanceWriteThroughPersistsRawValue() {
        makeBacking().appearance = .dark
        XCTAssertEqual(suite.string(forKey: GeneralSettingsKeys.appearanceMode), "dark")
        XCTAssertEqual(GeneralSettingsConfiguration.load(from: suite).appearanceMode, .dark)
    }

    func testLiveBackingDownloadCommandForUltraDoesNotMutateActiveV2Selection() throws {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamUltraLive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: library) }

        try ModelLayoutFixture.write(
            ModelSetupSupport.requiredModelFiles(for: .v2),
            to: ASRModelVersion.v2.directory(in: library)
        )

        var config = ModelsConfiguration.load(from: suite)
        config.asrVersion = .v2
        try config.setModelLibraryURL(library)
        config.save(to: suite)

        let model = SettingsModel(store: makeBacking())
        XCTAssertEqual(model.activeSelection, .v2)
        if case .verified = model.engine {} else { XCTFail("Expected verified v2 engine") }
        XCTAssertEqual(model.activeInstalledVersions, [.v2])

        let ultraCommand = model.downloadCommand(for: .ultra)
        XCTAssertTrue(ultraCommand.contains("FluidInference/parakeet-ultra-coreml"))
        XCTAssertTrue(ultraCommand.contains("\(library.path)/parakeet-ultra"))
        XCTAssertEqual(model.activeSelection, .v2)
        XCTAssertEqual(ModelsConfiguration.load(from: suite).asrVersion, .v2)
    }

    func testUseParentModelFolderStepsUpTwoLevelsFromCohereSubfolder() async throws {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamCohereParent-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        let cohereDir = ASRModelVersion.cohere2Nano.directory(in: library)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: .cohere2Nano), to: cohereDir)
        defer { try? FileManager.default.removeItem(at: library) }

        var config = ModelsConfiguration.load(from: suite)
        config.asrVersion = .cohere2Nano
        try config.setModelLibraryURL(cohereDir)
        config.save(to: suite)

        let backing = makeBacking()
        let ok = await backing.useParentModelFolder()
        XCTAssertTrue(ok)
        XCTAssertEqual(backing.modelFolder.standardizedFileURL, library)
        XCTAssertTrue(backing.installedModelVersions.contains(.cohere2Nano))
    }
}
