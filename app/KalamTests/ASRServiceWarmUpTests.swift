import Foundation
import os
@preconcurrency import FluidAudio
import XCTest
@testable import Kalam_test

@MainActor
final class ASRServiceWarmUpTests: XCTestCase {
    func testSwitchingModelsReleasesRetiredBackendsAfterRecordingEnds() async throws {
        let library = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: library) }
        let v2 = try makeConfig(.v2, in: library)
        let ultra = try makeConfig(.ultra, in: library)
        let backends = NSHashTable<ParakeetASRBackend>.weakObjects()
        let track: @MainActor @Sendable (ParakeetASRBackend) -> Void = { backends.add($0) }
        let service = ASRService(
            loadModel: { _, _, version, config in
                let backend = ParakeetASRBackend(manager: AsrManager(config: config), version: version)
                await track(backend)
                return backend
            },
            warmUpEnvironment: { (.serious, false) },
            integrityVerifier: makeIsolatedVerifier(suiteName: "Retirement.\(UUID())")
        )
        try await service.initialize(using: v2)
        func switchDuringRecording() async throws {
            guard case .ready(let recording) = await service.recordingAvailability(for: v2.asrSelection) else {
                return XCTFail("Expected a recording on the first model")
            }
            try await service.initialize(using: ultra)
            withExtendedLifetime(recording) {
                XCTAssertEqual(backends.allObjects.count, 2)
            }
        }
        try await switchDuringRecording()
        for config in [v2, ultra, v2, ultra] {
            try await service.initialize(using: config)
            XCTAssertEqual(backends.allObjects.count, 1)
        }
    }

    func testInferenceOrdersWorkByPurposeThenFIFOAndSkipsCancelledWaiters() async throws {
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let order = OSAllocatedUnfairLock(initialState: [Int]())
        let service = ASRService(testingSelection: .init(version: .v2, library: nil, ultraAlternateChunking: false)) { pcm, _ in
            if pcm[0] == 0 {
                entered.continuation.finish()
                for await _ in release.stream { break }
            } else {
                order.withLock { $0.append(Int(pcm[0])) }
            }
            return ASRTranscript(text: "ok")
        }
        let owner = Task { try await service.transcribe(samples: [0]) }
        defer { release.continuation.finish() }
        for await _ in entered.stream { break }
        var work: [Task<ASRTranscript, Error>] = []
        let promoted = InferenceRequest(.speculative)
        let timing = InferenceSession()
        let priorities: [InferencePriority] = [.warmup, .preserved, .speculative, .chunk, .final, .final, .chunk, .final, .speculative]
        for (index, priority) in priorities.enumerated() {
            work.append(Task(priority: .userInitiated) {
                let request = index == 8 ? promoted : InferenceRequest(priority, session: timing)
                return try await service.transcribe(samples: [Float(index + 1)], request: request)
            })
            let deadline = ContinuousClock.now + .seconds(2)
            while await service.queuedInferenceCountForTesting != work.count {
                guard .now < deadline else { throw CocoaError(.userCancelled) }
                await Task.yield()
            }
        }
        promoted.promoteToChunk()
        work[4].cancel()
        let cancellationDeadline = ContinuousClock.now + .seconds(2)
        while await service.queuedInferenceCountForTesting == work.count {
            guard .now < cancellationDeadline else { throw CocoaError(.userCancelled) }
            await Task.yield()
        }
        do {
            _ = try await work[4].value
            XCTFail("A cancelled waiter must leave the queue")
        } catch is CancellationError {}
        release.continuation.finish()
        _ = try await owner.value
        for (index, task) in work.enumerated() where index != 4 { _ = try await task.value }
        XCTAssertEqual(order.withLock { $0 }, [6, 8, 4, 7, 9, 3, 2, 1])
        XCTAssertGreaterThan(timing.timing.queue, .zero)
    }

    func testCancellingOneWaiterLeavesSharedLoadAvailable() async throws {
        let library = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfig(in: library)
        let loader = WarmUpControlledLoader(), cancelled = WarmUpFlag()
        let service = ASRService(
            loadModel: { try await loader.load($0, $1, $2, $3) },
            warmUpHook: { _ in },
            integrityVerifier: makeIsolatedVerifier(suiteName: UUID().uuidString)
        )
        let first = Task {
            do { try await service.initialize(using: config) }
            catch is CancellationError { await cancelled.mark() }
        }
        try await loader.waitForStart(.v2)
        let second = Task { try await service.initialize(using: config) }
        first.cancel()
        await cancelled.waitUntilTrue()
        let returnedBeforeLoad = await cancelled.value
        XCTAssertTrue(returnedBeforeLoad)
        await loader.finish(.v2)
        try await first.value
        try await second.value
    }

    func testUnwindingWarmupCannotHideReplacementFromCapture() async throws {
        let library = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfig(in: library)
        let calls = WarmUpCounter(), cancelled = WarmUpFlag()
        let release = AsyncStream<Void>.makeStream()
        let gate = Task { for await _ in release.stream { break } }
        let stop = AsyncStream<Void>.makeStream()
        let service = ASRService(
            loadModel: { _, _, _, cfg in ParakeetASRBackend(manager: AsrManager(config: cfg)) },
            warmUpHook: { _ in
                await calls.increment()
                if await calls.value == 1 { await gate.value }
                else {
                    for await _ in stop.stream { break }
                    if Task.isCancelled { await cancelled.mark() }
                }
            },
            warmUpEnvironment: { (.nominal, false) },
            integrityVerifier: makeIsolatedVerifier(suiteName: UUID().uuidString)
        )
        try await service.initialize(using: config)
        await calls.waitUntil(atLeast: 1)
        _ = await service.recordingAvailability(for: config.asrSelection)
        await service.reWarmIfIdle()
        release.continuation.finish()
        await calls.waitUntil(atLeast: 2)
        _ = await service.recordingAvailability(for: config.asrSelection)
        await cancelled.waitUntilTrue()
        stop.continuation.finish()
        let interrupted = await cancelled.value
        XCTAssertTrue(interrupted)
    }

    func testOneEncoderProbeDrivesBothLoadStrategyAndWarmUp() {
        let ladder = EncoderFunctions(names: ["enc_7000ms", "enc_3000ms", "enc_3000ms", "main"])
        XCTAssertTrue(ladder.requiresStandardLoader)
        XCTAssertEqual(ladder.seconds, [3, 7])
        let unknown = EncoderFunctions(names: ["enc_unknownms", "enc_0ms"])
        XCTAssertTrue(unknown.requiresStandardLoader)
        XCTAssertEqual(unknown.seconds, [])
        XCTAssertFalse(EncoderFunctions(names: ["main"]).requiresStandardLoader)
    }

    func testConcurrentInferenceWaitsForCancelledOwnerToUnwind() async throws {
        actor Probe {
            var active = 0
            var peak = 0
            func enter() { active += 1; peak = max(peak, active) }
            func exit() { active -= 1 }
        }
        let probe = Probe()
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let service = ASRService(testingSelection: .init(version: .v2, library: nil, ultraAlternateChunking: false)) { samples, _ in
            await probe.enter()
            if samples[0] == 1 {
                entered.continuation.yield()
                let unwinding = Task { for await _ in release.stream { break } }
                await unwinding.value
            }
            await probe.exit()
            return ASRTranscript(text: "ok")
        }
        let first = Task { try await service.transcribe(samples: [1]) }
        for await _ in entered.stream { break }
        first.cancel()
        let second = Task { try await service.transcribe(samples: [2]) }
        let deadline = ContinuousClock.now + .seconds(2)
        while await service.queuedInferenceCountForTesting == 0, .now < deadline { await Task.yield() }
        let waiting = await service.queuedInferenceCountForTesting
        XCTAssertEqual(waiting, 1)
        release.continuation.yield()
        _ = try? await first.value
        _ = try await second.value
        let peak = await probe.peak
        XCTAssertEqual(peak, 1)
    }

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
            loadModel: { _, _, _, cfg in ParakeetASRBackend(manager: AsrManager(config: cfg)) },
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
            loadModel: { _, _, _, cfg in ParakeetASRBackend(manager: AsrManager(config: cfg)) },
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
            loadModel: { _, _, _, cfg in ParakeetASRBackend(manager: AsrManager(config: cfg)) },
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
            loadModel: { _, _, _, cfg in ParakeetASRBackend(manager: AsrManager(config: cfg)) },
            warmUpHook: { _ in await nominalFlag.mark() },
            warmUpEnvironment: { (.nominal, false) },
            integrityVerifier: makeIsolatedVerifier(suiteName: "WarmUpNominal.\(UUID().uuidString)")
        )
        try await nominalService.initialize(using: config)
        await nominalFlag.waitUntilTrue()
        let nominalRan = await nominalFlag.value
        XCTAssertTrue(nominalRan, "Nominal idle conditions must run warmup")
    }

    func testCohereWarmUpRunsAndPreemptsOnRecordingAvailability() async throws {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamCohereWarmUp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfig(.cohere2Nano, in: library)

        let started = WarmUpFlag()
        let cancelled = WarmUpFlag()
        let backend = SuspendingWarmUpBackend(onStart: { await started.mark() }, onCancel: { await cancelled.mark() })
        let service = ASRService(
            loadModel: { _, _, _, _ in backend },
            warmUpEnvironment: { (.nominal, false) },
            integrityVerifier: makeIsolatedVerifier(suiteName: "WarmUpCohere.\(UUID().uuidString)")
        )

        try await service.initialize(using: config)
        await started.waitUntilTrue()
        let warmUpStarted = await started.value
        XCTAssertTrue(warmUpStarted)

        guard case .ready = await service.recordingAvailability(for: config.asrSelection) else {
            return XCTFail("Expected .ready availability for Cohere")
        }
        await cancelled.waitUntilTrue()
        let wasCancelled = await cancelled.value
        XCTAssertTrue(wasCancelled, "Recording availability must preempt Cohere warmup")
    }

    func testReWarmIfIdleRunsAfterWakeAndRespectsIdleThresholdAndThermalPolicy() async throws {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("KalamReWarm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: library) }
        let config = try makeConfig(in: library)

        let counter = WarmUpCounter()
        let allowWarmUp = WarmUpEnvState()
        let service = ASRService(
            loadModel: { _, _, _, cfg in ParakeetASRBackend(manager: AsrManager(config: cfg)) },
            warmUpHook: { _ in await counter.increment() },
            warmUpEnvironment: { allowWarmUp.current() },
            integrityVerifier: makeIsolatedVerifier(suiteName: "ReWarm.\(UUID().uuidString)")
        )

        try await service.initialize(using: config)
        await counter.waitUntil(atLeast: 1)

        await service.reWarmIfIdle(hasActiveRecording: true)
        // With a recent lastActiveAt, a 15-minute idle threshold skips re-warm.
        await service.reWarmIfIdle(afterIdleSeconds: 15 * 60)
        try await Task.sleep(for: .milliseconds(40))
        var count = await counter.value
        XCTAssertEqual(count, 1)

        // When lastActiveAt is older than the threshold, re-warm runs.
        await service.setLastActiveForTesting(.now - .seconds(16 * 60))
        await service.reWarmIfIdle(afterIdleSeconds: 15 * 60)
        await counter.waitUntil(atLeast: 2)
        count = await counter.value
        XCTAssertEqual(count, 2)

        // Serious thermal pressure skips wake re-warm (afterIdleSeconds: nil).
        allowWarmUp.set(thermalState: .serious, lowPower: false)
        await service.reWarmIfIdle()
        try await Task.sleep(for: .milliseconds(40))
        count = await counter.value
        XCTAssertEqual(count, 2)

        // Returning to nominal allows wake re-warm (afterIdleSeconds: nil).
        allowWarmUp.set(thermalState: .nominal, lowPower: false)
        await service.reWarmIfIdle()
        await counter.waitUntil(atLeast: 3)
        count = await counter.value
        XCTAssertEqual(count, 3)
    }
}

private final class WarmUpEnvState: @unchecked Sendable {
    private let lock = NSLock()
    private var thermal: ProcessInfo.ThermalState = .nominal
    private var lowPower = false

    func set(thermalState: ProcessInfo.ThermalState, lowPower: Bool) {
        lock.lock()
        thermal = thermalState
        self.lowPower = lowPower
        lock.unlock()
    }

    func current() -> (ProcessInfo.ThermalState, Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (thermal, lowPower)
    }
}

private actor WarmUpCounter {
    private(set) var value = 0

    func increment() {
        value += 1
    }

    func waitUntil(atLeast target: Int) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while value < target && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}

private final class SuspendingWarmUpBackend: ASRBackend {
    let supportsBatchWindowReuse = false
    private let onStart: @Sendable () async -> Void
    private let onCancel: @Sendable () async -> Void

    init(onStart: @escaping @Sendable () async -> Void, onCancel: @escaping @Sendable () async -> Void) {
        self.onStart = onStart
        self.onCancel = onCancel
    }

    func warmUp(ladderSeconds _: [Double]) async throws -> Int {
        await onStart()
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5))
        }
        await onCancel()
        throw CancellationError()
    }

    func transcribe(
        pcm _: [Float],
        reuse _: BatchWindowReuseContext?,
        options _: ASRTranscriptionOptions
    ) async throws -> ASRTranscript {
        ASRTranscript(text: "")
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
    private var loads: [ASRModelVersion: CheckedContinuation<any ASRBackend, Error>] = [:]

    func load(_: URL, _: URL, _ version: ASRModelVersion, _ config: ASRConfig) async throws -> any ASRBackend {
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
        load?.resume(returning: ParakeetASRBackend(manager: AsrManager()))
    }
}
