import AVFoundation
import XCTest
@testable import Kalam_test

final class OnboardingFlowTests: XCTestCase {
    func testClearingPrioritySurvivesRefresh() {
        let empty = MicrophonePriorityConfiguration(priorityUIDs: [], knownDeviceNames: [:])
        MicrophoneDeviceService.normalize(config: empty, available: microphoneFixtures).save(to: defaults)
        XCTAssertTrue(MicrophonePriorityConfiguration.load(from: defaults).priorityUIDs.isEmpty)
    }

    @MainActor
    func testCannotConfirmWithoutPersistingShortcut() {
        let controller = makeController(saveHotkeyConfiguration: { _ in false })
        XCTAssertFalse(controller.confirmHotkey())
    }


    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "OnboardingFlowTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testOnboardingConfigurationRoundTrip() {
        var config = OnboardingConfiguration.defaults
        config.hasCompletedRequiredSetup = true
        config.hasAttemptedAccessibilitySetup = true
        config.hasConfirmedHFCLIInstall = true
        config.hasConfirmedModelLocation = true
        config.save(to: defaults)

        let loaded = OnboardingConfiguration.load(from: defaults)
        XCTAssertTrue(loaded.hasCompletedRequiredSetup)
        XCTAssertTrue(loaded.hasAttemptedAccessibilitySetup)
        XCTAssertTrue(loaded.hasConfirmedHFCLIInstall)
        XCTAssertTrue(loaded.hasConfirmedModelLocation)
    }

    func testEvaluateReturnsFirstRunWhenNeverCompleted() {
        let snapshot = makeSnapshot(
            microphoneAuthorization: .notDetermined,
            accessibilityTrusted: false,
            hasAttemptedAccessibilitySetup: false,
            selectedModelVersion: .v2,
            modelLibraryURL: nil,
            selectedModelAvailability: .modelLibraryNotConfigured,
            installedModelVersions: [],
            hasCompletedRequiredSetup: false,
            isAudioReady: false,
            isASRReady: false
        )

        XCTAssertEqual(snapshot.mode, .firstRun)
        XCTAssertTrue(snapshot.hasIncompleteRequirements)
        XCTAssertEqual(snapshot.completedRequirements, 0)
        XCTAssertFalse(snapshot.canStartDictating)
    }

    func testEvaluateReturnsRepairWhenCompletedUserRegresses() {
        let snapshot = makeSnapshot(
            microphoneAuthorization: .authorized,
            accessibilityTrusted: false,
            hasAttemptedAccessibilitySetup: false,
            selectedModelVersion: .v2,
            modelLibraryURL: URL(fileURLWithPath: "/tmp/models", isDirectory: true),
            selectedModelAvailability: .installed(path: "/tmp/models/parakeet-tdt-0.6b-v2"),
            installedModelVersions: [.v2],
            hasCompletedRequiredSetup: true,
            isAudioReady: true,
            isASRReady: true,
            hasPickedHotkey: true
        )

        XCTAssertEqual(snapshot.mode, .repair)
        XCTAssertTrue(snapshot.hasIncompleteRequirements)
        XCTAssertEqual(snapshot.brokenRequirements, [.accessibility])
        XCTAssertFalse(snapshot.canStartDictating)
    }

    @MainActor
    func testCompletionRequiresRuntimeReadiness() {
        var completions = 0
        let controller = makeController(snapshot: readySnapshot(isASRReady: false), completion: { completions += 1 })
        controller.finishOnboarding()
        XCTAssertEqual(completions, 0)
        controller.apply(snapshot: readySnapshot())
        XCTAssertEqual(completions, 0)
        controller.finishOnboarding()
        XCTAssertEqual(completions, 1)
    }

    func testFinalCardProgressUsesElapsedTimeWithoutInferringFailure() {
        let loading = readySnapshot(isASRReady: false)
        func state(_ elapsed: Duration) -> OnboardingFinalState {
            OnboardingFinalState(snapshot: loading, elapsed: elapsed)
        }
        XCTAssertEqual(state(.milliseconds(299)), .summary)
        XCTAssertEqual(state(.milliseconds(300)), .preparing)
        XCTAssertEqual(state(.milliseconds(4999)), .preparing)
        XCTAssertEqual(state(.seconds(5)), .takingLonger)
        XCTAssertEqual(state(.milliseconds(14999)), .takingLonger)
        XCTAssertEqual(state(.seconds(15)), .stillPreparing)
        XCTAssertEqual(state(.seconds(600)), .stillPreparing)
        XCTAssertEqual(loading.runtimePreparationMessage, "Preparing dictation engine…")
        for elapsed in [Duration.zero, .seconds(6), .seconds(30)] {
            XCTAssertEqual(OnboardingFinalState(snapshot: readySnapshot(), elapsed: elapsed), .ready)
        }
    }

    func testFinalCardShowsFailuresImmediatelyAndClearsProgress() {
        for failure in [RuntimePreparationFailure.model, .microphone] {
            var snapshot = readySnapshot(isAudioReady: failure != .microphone, isASRReady: failure != .model)
            snapshot.preparationFailure = failure
            XCTAssertEqual(OnboardingFinalState(snapshot: snapshot, elapsed: .zero), .failed(failure))
            XCTAssertNil(snapshot.runtimePreparationMessage)
            snapshot.preparationFailure = nil
            XCTAssertEqual(OnboardingFinalState(snapshot: snapshot, elapsed: .seconds(1)), .preparing)
        }
    }

    func testBackgroundReadinessDoesNotCloseRevisitedSteps() {
        for route in [OnboardingDeckRoute.hotkey, .modelFolder, .microphoneSelection] {
            for snapshot in [readySnapshot(isASRReady: false), readySnapshot()] {
                XCTAssertEqual(routeAfterSnapshotUpdate(current: route, snapshot: snapshot, reviewingStep: true), route)
            }
        }
    }

    func testFinalInstructionsMatchActivationMode() {
        let snapshot = readySnapshot()
        for (mode, verb) in [(PTTActivationMode.hold, "Hold"), (.toggle, "Press"),
                             (.doubleTap, "Double-tap"), (.holdOrToggle, "Hold")] {
            let message = OnboardingFinalState.ready.message(snapshot: snapshot, mode: mode)
            XCTAssertTrue(message?.hasPrefix("\(verb) \(snapshot.selectedHotkeyDisplay)") == true)
        }
    }

    func testEvaluateAllowsStartOnlyAfterRuntimePrep() {
        let baseSnapshot = makeSnapshot(
            microphoneAuthorization: .authorized,
            accessibilityTrusted: true,
            hasAttemptedAccessibilitySetup: false,
            selectedModelVersion: .v2,
            modelLibraryURL: URL(fileURLWithPath: "/tmp/models", isDirectory: true),
            selectedModelAvailability: .installed(path: "/tmp/models/parakeet-tdt-0.6b-v2"),
            installedModelVersions: [.v2],
            hasCompletedRequiredSetup: false,
            isAudioReady: false,
            isASRReady: false,
            hasPickedHotkey: true
        )

        XCTAssertEqual(baseSnapshot.completedRequirements, 4)
        XCTAssertFalse(baseSnapshot.canStartDictating)
        XCTAssertEqual(baseSnapshot.runtimePreparationMessage, "Preparing microphone…")

        let readySnapshot = makeSnapshot(
            microphoneAuthorization: .authorized,
            accessibilityTrusted: true,
            hasAttemptedAccessibilitySetup: false,
            selectedModelVersion: .v2,
            modelLibraryURL: URL(fileURLWithPath: "/tmp/models", isDirectory: true),
            selectedModelAvailability: .installed(path: "/tmp/models/parakeet-tdt-0.6b-v2"),
            installedModelVersions: [.v2],
            hasCompletedRequiredSetup: false,
            isAudioReady: true,
            isASRReady: true,
            hasPickedHotkey: true
        )

        XCTAssertTrue(readySnapshot.canStartDictating)
        XCTAssertNil(readySnapshot.runtimePreparationMessage)
    }

    func testRuntimePreparationMessageShowsEnginePreparingWhileModelReadyButASRLoading() {
        let snapshot = makeSnapshot(
            microphoneAuthorization: .authorized,
            accessibilityTrusted: true,
            hasAttemptedAccessibilitySetup: false,
            selectedModelVersion: .v2,
            modelLibraryURL: URL(fileURLWithPath: "/tmp/models", isDirectory: true),
            selectedModelAvailability: .installed(path: "/tmp/models/parakeet-tdt-0.6b-v2"),
            installedModelVersions: [.v2],
            hasCompletedRequiredSetup: false,
            isAudioReady: true,
            isASRReady: false,
            hasPickedHotkey: false
        )

        // Model files are present but the engine is still loading in the
        // background — the user should see progress even before all four
        // requirements are complete (first-run folder pick scenario).
        XCTAssertEqual(snapshot.completedRequirements, 3)
        XCTAssertEqual(snapshot.runtimePreparationMessage, "Preparing dictation engine…")
    }

    func testEvaluateMarksInvalidModelFolderAsBrokenRequirement() {
        let snapshot = makeSnapshot(
            microphoneAuthorization: .authorized,
            accessibilityTrusted: true,
            hasAttemptedAccessibilitySetup: false,
            selectedModelVersion: .ultra,
            modelLibraryURL: URL(fileURLWithPath: "/tmp/models", isDirectory: true),
            selectedModelAvailability: .invalidModelFolder(expectedPath: "/tmp/models/parakeet-ultra"),
            installedModelVersions: [],
            hasCompletedRequiredSetup: true,
            isAudioReady: true,
            isASRReady: false,
            hasPickedHotkey: true
        )

        XCTAssertEqual(snapshot.mode, .repair)
        XCTAssertEqual(snapshot.brokenRequirements, [.model])
        XCTAssertFalse(snapshot.modelStatus.isReady)
    }

    @MainActor
    func testAccessibilityFlowTransitionsToPendingExternalAfterRequest() {
        let controller = makeController(accessibilityTrustCheck: { false })

        controller.requestAccessibilityAccess()

        XCTAssertEqual(controller.accessibilitySetupState, .needsExternalEnable)
    }

    @MainActor
    func testAccessibilityFlowTransitionsToPendingRelaunchAfterConfirmationIfStillUntrusted() {
        let controller = makeController(accessibilityTrustCheck: { false })

        controller.requestAccessibilityAccess()
        controller.confirmAccessibilityEnabled()

        XCTAssertEqual(controller.accessibilitySetupState, .enabledPendingRelaunch)
    }

    @MainActor
    func testAccessibilityFlowResetsWhenTrustBecomesAvailable() {
        var isTrusted = false
        let controller = makeController(accessibilityTrustCheck: { isTrusted })

        controller.requestAccessibilityAccess()
        isTrusted = true
        controller.confirmAccessibilityEnabled()
        controller.apply(snapshot: readySnapshot())

        XCTAssertEqual(controller.accessibilitySetupState, .idle)
    }

    // MARK: - accessibility relaunch escape hatch (relaunch path reachability)

    @MainActor
    func testConfirmAccessibilityEnabledIfAttemptedTransitionsToPendingRelaunchWhenUntrusted() {
        let controller = makeController(accessibilityTrustCheck: { false })

        controller.requestAccessibilityAccess()   // → .needsExternalEnable
        controller.confirmAccessibilityEnabledIfAttempted()

        XCTAssertEqual(controller.accessibilitySetupState, .enabledPendingRelaunch)
    }

    @MainActor
    func testConfirmAccessibilityEnabledIfAttemptedGoesIdleWhenTrusted() {
        var isTrusted = false
        let controller = makeController(accessibilityTrustCheck: { isTrusted })

        controller.requestAccessibilityAccess()
        isTrusted = true
        controller.confirmAccessibilityEnabledIfAttempted()

        XCTAssertEqual(controller.accessibilitySetupState, .idle)
    }

    @MainActor
    func testConfirmAccessibilityEnabledIfAttemptedIsNoopWhenIdle() {
        let controller = makeController(accessibilityTrustCheck: { false })

        // Setup never attempted — the refresh hook must not force a relaunch state.
        controller.confirmAccessibilityEnabledIfAttempted()

        XCTAssertEqual(controller.accessibilitySetupState, .idle)
    }

    @MainActor
    func testConfirmHFCLIInstalledPersistsFlag() {
        var savedConfiguration = OnboardingConfiguration.defaults
        let controller = makeController(
            loadOnboardingConfiguration: { savedConfiguration },
            saveOnboardingConfiguration: { savedConfiguration = $0 }
        )

        controller.confirmHFCLIInstalled()

        XCTAssertTrue(savedConfiguration.hasConfirmedHFCLIInstall)
    }

    @MainActor
    func testModelSetupWizardStateUnlocksWithManualCLIConfirmation() {
        var onboardingConfiguration = OnboardingConfiguration.defaults
        onboardingConfiguration.hasConfirmedHFCLIInstall = true

        let controller = makeController(
            snapshot: folderReadySnapshot(),
            loadOnboardingConfiguration: { onboardingConfiguration }
        )

        XCTAssertTrue(controller.modelSetupWizardState.isCLIComplete)
        XCTAssertTrue(controller.modelSetupWizardState.isCLIManuallyConfirmed)
        XCTAssertEqual(controller.modelSetupWizardState.currentStep, .download)
    }

    @MainActor
    func testModelSetupWizardStateRequiresManualConfirmationWhenModelMissing() {
        let controller = makeController(snapshot: folderReadySnapshot())

        XCTAssertFalse(controller.modelSetupWizardState.isCLIComplete)
        XCTAssertFalse(controller.modelSetupWizardState.isCLIManuallyConfirmed)
        XCTAssertEqual(controller.modelSetupWizardState.currentStep, .cli)
    }

    @MainActor
    func testChangingSelectedDownloadVersionClearsCopiedDownloadState() {
        let controller = makeController(snapshot: folderReadySnapshot())

        controller.copyDownloadCommand()
        XCTAssertTrue(controller.downloadCommandCopied)

        controller.selectedDownloadVersion = .ultra

        XCTAssertFalse(controller.downloadCommandCopied)
    }

    @MainActor
    func testSwitchingBetweenInstalledV2AndUltraInOnboarding() throws {
        let previous = ModelsConfiguration.load()
        defer { previous.save() }

        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("OnboardingUltraSwitch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: library) }

        try ModelLayoutFixture.write(
            ModelSetupSupport.requiredModelFiles(for: .v2),
            to: ASRModelVersion.v2.directory(in: library)
        )
        try ModelLayoutFixture.write(
            ModelSetupSupport.requiredModelFiles(for: .ultra),
            to: ASRModelVersion.ultra.directory(in: library)
        )

        var config = ModelsConfiguration.defaults
        config.asrVersion = .v2
        try config.setModelLibraryURL(library)
        config.save()

        let snapshot = makeSnapshot(
            microphoneAuthorization: .authorized,
            accessibilityTrusted: true,
            hasAttemptedAccessibilitySetup: false,
            selectedModelVersion: .v2,
            modelLibraryURL: library,
            selectedModelAvailability: config.availability(for: .v2),
            installedModelVersions: [.v2, .ultra],
            hasCompletedRequiredSetup: false,
            isAudioReady: true,
            isASRReady: true
        )
        let controller = makeController(snapshot: snapshot)

        XCTAssertEqual(controller.snapshot.installedModelVersions, [.v2, .ultra])
        controller.selectedDownloadVersion = .ultra
        XCTAssertEqual(controller.snapshot.selectedModelVersion, .ultra)
        XCTAssertTrue(controller.snapshot.modelStatus.isReady)
        XCTAssertEqual(ModelsConfiguration.load().asrVersion, .ultra)
    }

    @MainActor
    func testBeginHotkeyChangeClearsOnlyOnboardingProgress() {
        var savedConfiguration = OnboardingConfiguration.defaults
        savedConfiguration.hasPickedHotkey = true
        var refreshCount = 0
        let controller = makeController(
            loadOnboardingConfiguration: { savedConfiguration },
            saveOnboardingConfiguration: { savedConfiguration = $0 },
            refreshAction: { refreshCount += 1 }
        )

        controller.beginHotkeyChange()

        XCTAssertFalse(savedConfiguration.hasPickedHotkey)
        XCTAssertEqual(refreshCount, 1)
    }

    @MainActor
    func testConfirmHotkeyPersistsProgressAndRefreshes() {
        var savedConfiguration = OnboardingConfiguration.defaults
        var refreshCount = 0
        let controller = makeController(
            loadOnboardingConfiguration: { savedConfiguration },
            saveOnboardingConfiguration: { savedConfiguration = $0 },
            refreshAction: { refreshCount += 1 }
        )

        controller.confirmHotkey()

        XCTAssertTrue(savedConfiguration.hasPickedHotkey)
        XCTAssertEqual(refreshCount, 1)
    }

    @MainActor
    func testUpdateHotkeyConfigurationPersistsConfigurationAndProgressThroughInjectedActions() {
        var savedOnboardingConfiguration = OnboardingConfiguration.defaults
        var savedHotkeyConfiguration = PTTHotkeyConfiguration.defaults
        var refreshCount = 0
        var updatedHotkeyConfiguration = PTTHotkeyConfiguration.defaults
        updatedHotkeyConfiguration.activationMode = .toggle
        let controller = makeController(
            loadOnboardingConfiguration: { savedOnboardingConfiguration },
            saveOnboardingConfiguration: { savedOnboardingConfiguration = $0 },
            refreshAction: { refreshCount += 1 },
            loadHotkeyConfiguration: { savedHotkeyConfiguration },
            saveHotkeyConfiguration: {
                savedHotkeyConfiguration = $0
                return true
            }
        )

        controller.updateHotkeyConfiguration(updatedHotkeyConfiguration, markPicked: true)

        XCTAssertEqual(savedHotkeyConfiguration, updatedHotkeyConfiguration)
        XCTAssertTrue(savedOnboardingConfiguration.hasPickedHotkey)
        XCTAssertEqual(refreshCount, 1)
    }

    @MainActor
    func testRejectedLaunchShortcutRequiresOnboardingRepairAndCannotBeConfirmed() throws {
        let suiteName = "OnboardingHotkeyTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let registrar = SyntheticHotkeyRegistrar()
        var saved = PTTHotkeyConfiguration.defaults
        saved.selectShortcut(KeyChord(
            keyCode: 1,
            modifiersRaw: NSEvent.ModifierFlags.control.rawValue,
            side: .either,
            displayVerbose: "Control + S",
            displayCompact: "⌃ S"
        ))
        saved.save(to: defaults)
        registrar.blockedKeyCode = 1
        let registration = HotkeyRegistrationController(
            defaults: defaults,
            listener: HotkeyListener(registerChord: registrar.register(_:onChange:))
        )
        registration.start()
        XCTAssertEqual(registrar.attempts.count, 1)
        XCTAssertEqual(registration.configuration, saved.normalized())
        XCTAssertNil(registration.activeConfiguration)
        XCTAssertTrue(registrar.active.isEmpty)

        var onboarding = OnboardingConfiguration.defaults
        onboarding.hasCompletedRequiredSetup = true
        onboarding.hasPickedHotkey = true

        func snapshot() -> OnboardingStatusSnapshot {
            makeSnapshot(
                microphoneAuthorization: .authorized,
                accessibilityTrusted: true,
                hasAttemptedAccessibilitySetup: true,
                selectedModelVersion: .v2,
                modelLibraryURL: URL(fileURLWithPath: "/tmp/models", isDirectory: true),
                selectedModelAvailability: .installed(path: "/tmp/models/parakeet-tdt-0.6b-v2"),
                installedModelVersions: [.v2],
                hasCompletedRequiredSetup: true,
                isAudioReady: true,
                isASRReady: true,
                hotkeyConfig: registration.configuration,
                hasPickedHotkey: onboarding.hasPickedHotkey,
                hasRegisteredHotkey: registration.activeConfiguration != nil,
                hotkeyRegistrationError: registration.registrationError
            )
        }

        let launchSnapshot = snapshot()
        XCTAssertEqual(launchSnapshot.brokenRequirements, [.hotkey])
        XCTAssertEqual(initialDeckRoute(mode: .repair, snapshot: launchSnapshot), .hotkey)
        XCTAssertFalse(launchSnapshot.canStartDictating)
        XCTAssertTrue(launchSnapshot.hotkeyStatus.message.contains("Control + S"))

        // An unconfirmed user also cannot bypass the blocked registration.
        onboarding.hasPickedHotkey = false
        let controller = makeController(
            snapshot: snapshot(),
            loadOnboardingConfiguration: { onboarding },
            saveOnboardingConfiguration: { onboarding = $0 },
            loadHotkeyConfiguration: { registration.configuration },
            saveHotkeyConfiguration: { registration.update(configuration: $0) }
        )
        registration.onChange = { _ in controller.apply(snapshot: snapshot()) }
        controller.updateHotkeyConfiguration(saved, markPicked: true)
        XCTAssertFalse(controller.confirmHotkey())
        XCTAssertFalse(onboarding.hasPickedHotkey)

        var replacement = saved
        replacement.selectShortcut(HotkeyPreset.rightCmd.makeChord())
        controller.updateHotkeyConfiguration(replacement)
        XCTAssertTrue(controller.snapshot.hasRegisteredHotkey)
        XCTAssertFalse(controller.snapshot.hotkeyStatus.isReady, "Selecting still requires explicit confirmation.")
        XCTAssertEqual(registration.configuration, replacement.normalized())
        XCTAssertNil(controller.snapshot.hotkeyRegistrationError)
        XCTAssertTrue(controller.confirmHotkey())
        XCTAssertTrue(onboarding.hasPickedHotkey)
        XCTAssertTrue(snapshot().canStartDictating)
    }

    @MainActor
    func testSelectMicrophoneUsesInjectedActionAndRefreshes() {
        let descriptor = MicrophoneDeviceDescriptor(
            uid: "mic-1",
            name: "Test Microphone",
            deviceID: 1,
            isAvailable: true,
            channelCount: 2
        )
        var selectedDescriptor: MicrophoneDeviceDescriptor?
        var refreshCount = 0
        let controller = makeController(
            refreshAction: { refreshCount += 1 },
            selectMicrophoneAction: { selectedDescriptor = $0 }
        )

        controller.selectMicrophone(descriptor)

        XCTAssertEqual(selectedDescriptor, descriptor)
        XCTAssertEqual(refreshCount, 1)
    }

    @MainActor
    func testSameNameMicrophonesSelectAndActivateByUID() {
        let usb = MicrophoneDeviceDescriptor(
            uid: "usb-private-uid", name: "Desk Mic", deviceID: 1, isAvailable: true, channelCount: 1, transportTag: "usb"
        )
        let bluetooth = MicrophoneDeviceDescriptor(
            uid: "bluetooth-private-uid", name: "Desk Mic", deviceID: 2, isAvailable: true, channelCount: 1, transportTag: "bluetooth"
        )
        var selected: [String] = []
        let snapshot = baseSnapshot(selectedMicrophoneUID: usb.uid, selectedMicrophoneName: usb.name)
        let controller = makeController(
            snapshot: snapshot.updatingModelStatus(version: .ultra, availability: .modelLibraryNotConfigured),
            selectMicrophoneAction: { selected.append($0.uid) },
            availableMicrophoneDevicesAction: { [usb, bluetooth] }
        )

        XCTAssertEqual(controller.microphoneRows.filter(\.isSelected).map(\.id), [usb.uid])
        XCTAssertEqual(controller.microphoneRows.map(\.detail), ["USB · 1 channel", "Bluetooth · 1 channel"])
        controller.selectMicrophone(usb)
        controller.selectMicrophone(bluetooth)
        XCTAssertEqual(selected, [bluetooth.uid])

        controller.apply(snapshot: baseSnapshot(selectedMicrophoneUID: bluetooth.uid, selectedMicrophoneName: bluetooth.name))
        XCTAssertEqual(controller.microphoneRows.filter(\.isSelected).map(\.id), [bluetooth.uid])
    }

    func testIdenticalMicrophoneMetadataUsesDistinctLabelsWithoutUIDs() {
        let devices = [
            MicrophoneDeviceDescriptor(uid: "private-b", name: "Desk Mic", deviceID: 70, isAvailable: true, channelCount: 2),
            MicrophoneDeviceDescriptor(uid: "private-a", name: "Desk Mic", deviceID: 80, isAvailable: true, channelCount: 2)
        ]
        let rows = OnboardingMicrophoneRow.makeRows(devices: devices, selectedUID: nil)
        XCTAssertEqual(rows.map(\.detail), ["2 channels · Input 2", "2 channels · Input 1"])
        XCTAssertFalse(rows.contains(where: \.isSelected))
        XCTAssertEqual(
            OnboardingMicrophoneRow.makeRows(devices: devices.reversed(), selectedUID: "absent").map(\.detail),
            rows.reversed().map(\.detail)
        )
    }

    @MainActor
    func testMicrophoneCheckStopsOnSelectionPermissionAndShortcutChanges() async {
        let device = MicrophoneDeviceDescriptor(
            uid: "mic", name: "Desk Mic", deviceID: 1, isAvailable: true, channelCount: 1
        )
        let check = MicrophoneSetupCheck(isAuthorized: { true })
        let controller = makeController(microphoneCheck: check)
        let deniedSnapshot = makeSnapshot(
            microphoneAuthorization: .denied,
            accessibilityTrusted: false,
            hasAttemptedAccessibilitySetup: false,
            selectedModelVersion: .v2,
            modelLibraryURL: nil,
            selectedModelAvailability: .modelLibraryNotConfigured,
            installedModelVersions: [],
            hasCompletedRequiredSetup: false,
            isAudioReady: false,
            isASRReady: false
        )

        let changes: [() -> Void] = [
            { controller.selectMicrophone(device) },
            { controller.clearMicrophoneSelection() },
            { controller.apply(snapshot: self.baseSnapshot(selectedMicrophoneUID: device.uid)) },
            { controller.apply(snapshot: deniedSnapshot) },
            { controller.beginHotkeyChange() }
        ]
        for change in changes {
            controller.apply(snapshot: baseSnapshot())
            controller.startMicrophoneCheck()
            XCTAssertEqual(check.phase, .starting)
            // Deliver the event before the queued start can reach capture.
            change()
            XCTAssertEqual(check.phase, .stopping)
            await check.stopAndWait()
            XCTAssertEqual(check.phase, .idle)
        }
    }

    func testOnboardingResetPreservesRealUserConfiguration() {
        defaults.set(true, forKey: "internal.hasCompletedRequiredSetup")
        defaults.set(true, forKey: "internal.hasAttemptedAccessibilitySetup")
        defaults.set(true, forKey: "internal.hasPickedHotkey")
        defaults.set(true, forKey: "internal.hasConfirmedHFCLIInstall")
        defaults.set("v3", forKey: "models.asrVersion")
        let bookmark = Data([1, 2, 3])
        defaults.set(bookmark, forKey: "models.modelLibraryBookmark")
        defaults.set("mic-1", forKey: GeneralSettingsKeys.selectedInputUID)
        defaults.set("shiftCommand", forKey: "pttHotkey.keyCombination")

        OnboardingConfiguration.reset(from: defaults)

        XCTAssertFalse(defaults.bool(forKey: "internal.hasCompletedRequiredSetup"))
        XCTAssertFalse(defaults.bool(forKey: "internal.hasAttemptedAccessibilitySetup"))
        XCTAssertFalse(defaults.bool(forKey: "internal.hasPickedHotkey"))
        XCTAssertFalse(defaults.bool(forKey: "internal.hasConfirmedHFCLIInstall"))
        // Progress flags include the model-location acknowledgment.
        XCTAssertFalse(defaults.bool(forKey: "internal.hasConfirmedModelLocation"))
        XCTAssertEqual(defaults.string(forKey: "models.asrVersion"), "v3")
        // OnboardingConfiguration.reset itself preserves the model library
        // POINTER — clearing it is the DEBUG reset ceremony's explicit job
        // (testModelLocationClearDropsOnlyThePointer below).
        XCTAssertEqual(defaults.data(forKey: "models.modelLibraryBookmark"), bookmark)
        XCTAssertEqual(defaults.string(forKey: GeneralSettingsKeys.selectedInputUID), "mic-1")
        XCTAssertEqual(defaults.string(forKey: "pttHotkey.keyCombination"), "shiftCommand")
    }

    func testModelLocationClearDropsOnlyThePointer() {
        // 2026-08-22: the DEBUG reset clears the stored security-scoped
        // bookmark so a rehearsal replays the model step instead of silently
        // skipping it (the carried-over-install bug). Only the pointer to
        // the library drops — version choice and files on disk are untouched,
        // and re-picking the folder restores everything.
        defaults.set(Data([9, 9]), forKey: "models.modelLibraryBookmark")
        defaults.set("v3", forKey: "models.asrVersion")

        ModelsConfiguration.clearStoredModelLibraryBookmark(defaults)

        XCTAssertNil(defaults.data(forKey: "models.modelLibraryBookmark"))
        XCTAssertEqual(defaults.string(forKey: "models.asrVersion"), "v3")
    }

    @MainActor
    func testRepeatedCopyRestartsEachConfirmationIndependently() {
        var scheduled: [@MainActor () -> Void] = []
        var copied: [String] = []
        let controller = makeController(
            copyFeedbackScheduler: { delay, action in
                XCTAssertEqual(delay, 2)
                scheduled.append(action)
            },
            copyCommand: { copied.append($0) }
        )

        controller.copyInstallCommand()
        controller.copyDownloadCommand()
        controller.copyInstallCommand()
        controller.copyDownloadCommand()

        XCTAssertEqual(copied, [
            ModelSetupSupport.huggingFaceInstallCommand, controller.downloadCommand,
            ModelSetupSupport.huggingFaceInstallCommand, controller.downloadCommand
        ])
        XCTAssertEqual(scheduled.count, 4)
        scheduled[0]()
        scheduled[1]()
        XCTAssertTrue(controller.installCommandCopied)
        XCTAssertTrue(controller.downloadCommandCopied)

        scheduled[2]()
        XCTAssertFalse(controller.installCommandCopied)
        XCTAssertTrue(controller.downloadCommandCopied)
        scheduled[3]()
        XCTAssertFalse(controller.downloadCommandCopied)
    }

    @MainActor
    private func makeController(
        snapshot: OnboardingStatusSnapshot? = nil,
        completion: @escaping () -> Void = {},
        accessibilityTrustCheck: @escaping () -> Bool = { false },
        loadOnboardingConfiguration: @escaping () -> OnboardingConfiguration = { .defaults },
        saveOnboardingConfiguration: @escaping (OnboardingConfiguration) -> Void = { _ in },
        refreshAction: @escaping () -> Void = {},
        selectMicrophoneAction: @escaping (MicrophoneDeviceDescriptor) -> Void = { _ in },
        clearMicrophoneSelectionAction: @escaping () -> Void = {},
        availableMicrophoneDevicesAction: @escaping () -> [MicrophoneDeviceDescriptor] = { [] },
        microphoneCheck: MicrophoneSetupCheck = MicrophoneSetupCheck(),
        loadHotkeyConfiguration: @escaping () -> PTTHotkeyConfiguration = { .defaults },
        saveHotkeyConfiguration: @escaping (PTTHotkeyConfiguration) -> Bool = { _ in true },
        copyFeedbackScheduler: @escaping OnboardingFlowController.CopyFeedbackScheduler = { _, _ in },
        copyCommand: @escaping @MainActor (String) -> Void = { _ in }
    ) -> OnboardingFlowController {
        OnboardingFlowController(
            snapshot: snapshot ?? baseSnapshot(),
            requestMicrophoneAccessAction: {},
            refreshAction: refreshAction,
            requestAccessibilityAccessAction: {},
            openAccessibilitySettingsAction: {},
            accessibilityTrustCheck: accessibilityTrustCheck,
            relaunchAppAction: {},
            loadOnboardingConfiguration: loadOnboardingConfiguration,
            saveOnboardingConfiguration: saveOnboardingConfiguration,
            selectMicrophoneAction: selectMicrophoneAction,
            clearMicrophoneSelectionAction: clearMicrophoneSelectionAction,
            availableMicrophoneDevicesAction: availableMicrophoneDevicesAction,
            microphoneCheck: microphoneCheck,
            loadHotkeyConfiguration: loadHotkeyConfiguration,
            saveHotkeyConfiguration: saveHotkeyConfiguration,
            copyFeedbackScheduler: copyFeedbackScheduler,
            copyCommand: copyCommand,
            finishOnboardingAction: completion
        )
    }

    private func baseSnapshot(
        selectedMicrophoneUID: String? = nil,
        selectedMicrophoneName: String? = nil
    ) -> OnboardingStatusSnapshot {
        makeSnapshot(
            microphoneAuthorization: .authorized,
            accessibilityTrusted: false,
            hasAttemptedAccessibilitySetup: false,
            selectedModelVersion: .v2,
            modelLibraryURL: nil,
            selectedModelAvailability: .modelLibraryNotConfigured,
            installedModelVersions: [],
            hasCompletedRequiredSetup: false,
            isAudioReady: false,
            isASRReady: false,
            selectedMicrophoneUID: selectedMicrophoneUID,
            selectedMicrophoneName: selectedMicrophoneName
        )
    }

    private func readySnapshot(isAudioReady: Bool = true, isASRReady: Bool = true) -> OnboardingStatusSnapshot {
        makeSnapshot(
            microphoneAuthorization: .authorized,
            accessibilityTrusted: true,
            hasAttemptedAccessibilitySetup: false,
            selectedModelVersion: .v2,
            modelLibraryURL: URL(fileURLWithPath: "/tmp/models", isDirectory: true),
            selectedModelAvailability: .installed(path: "/tmp/models/parakeet-tdt-0.6b-v2"),
            installedModelVersions: [.v2],
            hasCompletedRequiredSetup: false,
            isAudioReady: isAudioReady,
            isASRReady: isASRReady,
            hasPickedHotkey: true
        )
    }

    private func folderReadySnapshot() -> OnboardingStatusSnapshot {
        makeSnapshot(
            microphoneAuthorization: .authorized,
            accessibilityTrusted: true,
            hasAttemptedAccessibilitySetup: false,
            selectedModelVersion: .v2,
            modelLibraryURL: URL(fileURLWithPath: "/tmp/models", isDirectory: true),
            selectedModelAvailability: .missingModelFolder(expectedPath: "/tmp/models/parakeet-tdt-0.6b-v2"),
            installedModelVersions: [],
            hasCompletedRequiredSetup: false,
            isAudioReady: true,
            isASRReady: false
        )
    }

    private func makeSnapshot(
        microphoneAuthorization: AVAuthorizationStatus,
        accessibilityTrusted: Bool,
        hasAttemptedAccessibilitySetup: Bool,
        selectedModelVersion: ASRModelVersion,
        modelLibraryURL: URL?,
        selectedModelAvailability: ASRModelAvailability,
        installedModelVersions: [ASRModelVersion],
        hasCompletedRequiredSetup: Bool,
        hasConfirmedModelLocation: Bool = false,
        isAudioReady: Bool,
        isASRReady: Bool,
        selectedMicrophoneUID: String? = nil,
        selectedMicrophoneName: String? = nil,
        hotkeyConfig: PTTHotkeyConfiguration = .defaults,
        hasPickedHotkey: Bool = false,
        hasRegisteredHotkey: Bool = true,
        hotkeyRegistrationError: String? = nil
    ) -> OnboardingStatusSnapshot {
        OnboardingStatusSnapshot.evaluate(
            microphoneAuthorization: microphoneAuthorization,
            selectedMicrophoneUID: selectedMicrophoneUID,
            selectedMicrophoneName: selectedMicrophoneName,
            accessibilityTrusted: accessibilityTrusted,
            hasAttemptedAccessibilitySetup: hasAttemptedAccessibilitySetup,
            hotkeyConfig: hotkeyConfig,
            hasPickedHotkey: hasPickedHotkey,
            hasRegisteredHotkey: hasRegisteredHotkey,
            hotkeyRegistrationError: hotkeyRegistrationError,
            selectedModelVersion: selectedModelVersion,
            modelLibraryURL: modelLibraryURL,
            selectedModelAvailability: selectedModelAvailability,
            installedModelVersions: installedModelVersions,
            hasCompletedRequiredSetup: hasCompletedRequiredSetup,
            hasConfirmedModelLocation: hasConfirmedModelLocation,
            isAudioReady: isAudioReady,
            isASRReady: isASRReady
        )
    }

    func testEvaluatePreservesAccessibilityRecoveryStateAfterAttempt() {
        let snapshot = makeSnapshot(
            microphoneAuthorization: .authorized,
            accessibilityTrusted: false,
            hasAttemptedAccessibilitySetup: true,
            selectedModelVersion: .v2,
            modelLibraryURL: nil,
            selectedModelAvailability: .modelLibraryNotConfigured,
            installedModelVersions: [],
            hasCompletedRequiredSetup: false,
            isAudioReady: false,
            isASRReady: false
        )

        guard case .pendingExternal(let message) = snapshot.accessibilityStatus else {
            return XCTFail("Expected pending accessibility recovery state")
        }

        XCTAssertTrue(message.contains("still can't verify Accessibility access"))
    }
}
