import Foundation
@preconcurrency import FluidAudio
import XCTest
@testable import Kalam_test

@MainActor
final class ASRServiceWarmUpTests: XCTestCase {
    private func makeConfig(_ version: ASRModelVersion = .v2, in library: URL) throws -> ModelsConfiguration {
        let directory = library.appendingPathComponent(version.repositoryFolderName)
        try ModelLayoutFixture.write(ModelSetupSupport.requiredModelFiles(for: version), to: directory)
        var config = ModelsConfiguration.defaults
        config.asrVersion = version
        try config.setModelLibraryURL(library)
        return config
    }

    private func makeIsolatedVerifier(suiteName: String) -> ModelIntegrityVerifier {
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        return ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults))
    }

    func testWarmUpPolicyDecisionMatrix() {
        XCTAssertEqual(
            ASRWarmUpPolicy.decide(ASRWarmUpConditions(thermalState: .nominal, isLowPowerModeEnabled: false, hasActiveRecording: false)),
            .run
        )
        XCTAssertEqual(
            ASRWarmUpPolicy.decide(ASRWarmUpConditions(thermalState: .fair, isLowPowerModeEnabled: false, hasActiveRecording: false)),
            .run
        )
        XCTAssertEqual(
            ASRWarmUpPolicy.decide(ASRWarmUpConditions(thermalState: .serious, isLowPowerModeEnabled: false, hasActiveRecording: false)),
            .skip(.thermalPressure)
        )
        XCTAssertEqual(
            ASRWarmUpPolicy.decide(ASRWarmUpConditions(thermalState: .critical, isLowPowerModeEnabled: false, hasActiveRecording: false)),
            .skip(.thermalPressure)
        )
        XCTAssertEqual(
            ASRWarmUpPolicy.decide(ASRWarmUpConditions(thermalState: .nominal, isLowPowerModeEnabled: true, hasActiveRecording: false)),
            .skip(.lowPowerMode)
        )
        // Capture-active takes precedence over thermal / low-power conditions.
        XCTAssertEqual(
            ASRWarmUpPolicy.decide(ASRWarmUpConditions(thermalState: .critical, isLowPowerModeEnabled: true, hasActiveRecording: true)),
            .skip(.captureActive)
        )
    }

    func testRecordingStartedDuringModelLoadSkipsWarmUpUponCompletion() async throws {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamWarmUpDuringLoad-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfig(in: library)

        let loader = WarmUpControlledLoader()
        let warmUpCalled = WarmUpFlag()
        let service = ASRService(
            loadModel: { dir, lib, ver, cfg in
                try await loader.load(dir, lib, ver, cfg)
            },
            warmUpHook: { _ in
                await warmUpCalled.mark()
            },
            warmUpEnvironment: { (.nominal, false) },
            integrityVerifier: makeIsolatedVerifier(suiteName: "WarmUpDuringLoad.\(UUID().uuidString)")
        )

        let initTask = Task {
            try await service.initialize(using: config)
        }
        try await loader.waitForStart(.v2)

        guard case .loading(let recordingModel) = await service.recordingAvailability(for: config.asrSelection) else {
            initTask.cancel()
            return XCTFail("Expected .loading availability while load is in flight")
        }

        await loader.finish(.v2)
        try await initTask.value
        let outcome = await recordingModel.waitUntilReady()
        XCTAssertEqual(outcome, .ready)

        // Allow any utility Task a brief window to execute if erroneously scheduled.
        try await Task.sleep(for: .milliseconds(40))
        let invoked = await warmUpCalled.value
        XCTAssertFalse(invoked, "Warmup must be skipped when a recording is already active at load completion")
    }

    func testRecordingAvailabilityReadyPreemptsInFlightWarmUpImmediately() async throws {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamWarmUpKeyDownPreempt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfig(in: library)

        let started = WarmUpFlag()
        let cancelled = WarmUpFlag()
        let service = ASRService(
            loadModel: { _, _, _, cfg in AsrManager(config: cfg) },
            warmUpHook: { _ in
                await started.mark()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                await cancelled.mark()
            },
            warmUpEnvironment: { (.nominal, false) },
            integrityVerifier: makeIsolatedVerifier(suiteName: "WarmUpKeyDown.\(UUID().uuidString)")
        )

        try await service.initialize(using: config)
        await started.waitUntilTrue()

        guard case .ready = await service.recordingAvailability(for: config.asrSelection) else {
            return XCTFail("Expected .ready availability after initialize")
        }

        await cancelled.waitUntilTrue()
        let wasCancelled = await cancelled.value
        XCTAssertTrue(wasCancelled, "Key-down recordingAvailability(.ready) must cancel in-flight warmup immediately")
    }

    func testThermalPressureAndLowPowerModeSkipWarmUpAndNominalRunsIt() async throws {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamWarmUpEnvGate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfig(in: library)

        let thermalFlag = WarmUpFlag()
        let thermalService = ASRService(
            loadModel: { _, _, _, cfg in AsrManager(config: cfg) },
            warmUpHook: { _ in await thermalFlag.mark() },
            warmUpEnvironment: { (.serious, false) },
            integrityVerifier: makeIsolatedVerifier(suiteName: "WarmUpThermal.\(UUID().uuidString)")
        )
        try await thermalService.initialize(using: config)
        try await Task.sleep(for: .milliseconds(40))
        let thermalRan = await thermalFlag.value
        XCTAssertFalse(thermalRan, "Serious thermal pressure must skip warmup")

        let lowPowerFlag = WarmUpFlag()
        let lowPowerService = ASRService(
            loadModel: { _, _, _, cfg in AsrManager(config: cfg) },
            warmUpHook: { _ in await lowPowerFlag.mark() },
            warmUpEnvironment: { (.nominal, true) },
            integrityVerifier: makeIsolatedVerifier(suiteName: "WarmUpLPM.\(UUID().uuidString)")
        )
        try await lowPowerService.initialize(using: config)
        try await Task.sleep(for: .milliseconds(40))
        let lowPowerRan = await lowPowerFlag.value
        XCTAssertFalse(lowPowerRan, "Low Power Mode must skip warmup")

        let nominalFlag = WarmUpFlag()
        let nominalService = ASRService(
            loadModel: { _, _, _, cfg in AsrManager(config: cfg) },
            warmUpHook: { _ in await nominalFlag.mark() },
            warmUpEnvironment: { (.nominal, false) },
            integrityVerifier: makeIsolatedVerifier(suiteName: "WarmUpNominal.\(UUID().uuidString)")
        )
        try await nominalService.initialize(using: config)
        await nominalFlag.waitUntilTrue()
        let nominalRan = await nominalFlag.value
        XCTAssertTrue(nominalRan, "Nominal idle conditions must run warmup")
    }
}

private actor WarmUpFlag {
    private(set) var value = false

    func mark() {
        value = true
    }

    func waitUntilTrue() async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !value && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}

private actor WarmUpControlledLoader {
    private var loads: [ASRModelVersion: CheckedContinuation<AsrManager, Error>] = [:]

    func load(_: URL, _: URL, _ version: ASRModelVersion, _ config: ASRConfig) async throws -> AsrManager {
        try await withCheckedThrowingContinuation { continuation in
            loads[version] = continuation
        }
    }

    func waitForStart(_ version: ASRModelVersion) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while loads[version] == nil {
            guard .now < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func finish(_ version: ASRModelVersion) {
        let load = loads.removeValue(forKey: version)
        load?.resume(returning: AsrManager())
    }
}
