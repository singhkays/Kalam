@preconcurrency import CoreML
import Foundation
@preconcurrency import FluidAudio
import OSLog
import KalamTextEngine

enum ASRError: LocalizedError, Sendable {
    case notInitialized
    case modelLibraryNotConfigured
    case modelFolderMissing(version: ASRModelVersion, expectedPath: String)
    case invalidModelFiles(version: ASRModelVersion, expectedPath: String)
    case modelIntegrityTampered(version: ASRModelVersion, expectedPath: String, reason: String)
    case modelNeedsCustomTrust(version: ASRModelVersion, expectedPath: String)
    
    var errorDescription: String? {
        switch self {
        case .notInitialized:
            return "ASR not initialized yet."
        case .modelLibraryNotConfigured:
            return "No model library folder selected. Open Settings → The engine and choose your model library folder."
        case .modelFolderMissing(let version, let expectedPath):
            return "Missing \(version.displayName) model folder at \(expectedPath)."
        case .invalidModelFiles(let version, let expectedPath):
            return "Incomplete or invalid files for \(version.displayName) at \(expectedPath)."
        case .modelIntegrityTampered(let version, _, let reason):
            return "Model integrity check failed for \(version.displayName): \(reason)"
        case .modelNeedsCustomTrust(let version, _):
            return "Custom local model variant for \(version.displayName) needs explicit verification in Settings."
        }
    }

    var isSetupRelated: Bool {
        switch self {
        case .modelLibraryNotConfigured, .modelFolderMissing, .invalidModelFiles,
             .modelIntegrityTampered, .modelNeedsCustomTrust:
            return true
        case .notInitialized:
            return false
        }
    }

    var recordingBlockMessage: String {
        switch self {
        case .modelLibraryNotConfigured:
            return "Set model folder in Settings"
        case .modelFolderMissing:
            return "Selected model is missing"
        case .invalidModelFiles:
            return "Selected model files are invalid"
        case .modelIntegrityTampered:
            return "Model integrity check failed"
        case .modelNeedsCustomTrust:
            return "Verify custom model in Settings"
        case .notInitialized:
            return "Model loading..."
        }
    }
}

struct ASRServiceStatus: Sendable {
    let isReady: Bool
    let isSetupIssue: Bool
    let recordingBlockMessage: String
}

struct ASRTranscript: Sendable {
    let text: String
    let timings: [TranscriptTiming]
    let confidences: [Float]

    init(text: String, timings: [TranscriptTiming] = [], confidences: [Float] = []) {
        self.confidences = confidences
        self.text = text
        self.timings = timings
    }

    init(text: String, duration: TimeInterval, tokenTimings: [TokenTiming]?) {
        self.text = text
        guard let tokenTimings, duration.isFinite, duration > 0,
              tokenTimings.allSatisfy({ $0.startTime <= duration }) else {
            timings = []
            confidences = []
            return
        }
        confidences = text.utf8.allSatisfy { $0 < 128 } || text.range(of: #"\p{Greek}"#, options: .regularExpression) == nil
            ? [] : tokenTimings.map(\.confidence)
        timings = tokenTimings.map {
            TranscriptTiming(
                piece: $0.token.replacingOccurrences(of: "▁", with: " "),
                start: $0.startTime,
                end: $0.endTime
            )
        }
    }
}

enum ASRWarmUpSkipReason: String, Equatable, Sendable {
    case captureActive = "capture-active"
    case thermalPressure = "thermal-pressure"
    case lowPowerMode = "low-power-mode"
}

enum ASRWarmUpDecision: Equatable, Sendable {
    case run
    case skip(ASRWarmUpSkipReason)
}

struct ASRWarmUpConditions: Equatable, Sendable {
    let thermalState: ProcessInfo.ThermalState
    let isLowPowerModeEnabled: Bool
    let hasActiveRecording: Bool
}

/// Demand-aware warmup gate: avoids competing with live capture or running
/// speculative ANE warmup under thermal pressure or Low Power Mode.
enum ASRWarmUpPolicy {
    static func decide(_ conditions: ASRWarmUpConditions) -> ASRWarmUpDecision {
        if conditions.hasActiveRecording {
            return .skip(.captureActive)
        }
        switch conditions.thermalState {
        case .serious, .critical:
            return .skip(.thermalPressure)
        case .nominal, .fair:
            break
        @unknown default:
            break
        }
        if conditions.isLowPowerModeEnabled {
            return .skip(.lowPowerMode)
        }
        return .run
    }
}

struct ASRTranscriptionOptions: Equatable, Sendable {
    var isPriming = false
    static let priming: Self = {
        var options = Self()
        options.isPriming = true
        return options
    }()

    let cohereTranscriptMode: CohereAsrConfig.TranscriptMode

    init(cohereTranscriptMode: CohereAsrConfig.TranscriptMode = .verbatim) {
        self.cohereTranscriptMode = cohereTranscriptMode
    }

    init(cleanupConfig: TextCleanupConfiguration) {
        self.cohereTranscriptMode = (cleanupConfig.enabled && cleanupConfig.removeFillers) ? .clean : .verbatim
    }

    static let `default` = ASRTranscriptionOptions()
}

protocol ASRBackend: AnyObject, Sendable {
    var supportsBatchWindowReuse: Bool { get }
    func warmUp(ladderSeconds: [Double]) async throws -> Int
    func transcribe(
        pcm: [Float],
        reuse: BatchWindowReuseContext?,
        options: ASRTranscriptionOptions
    ) async throws -> ASRTranscript
}

final class ParakeetASRBackend: ASRBackend {
    private let manager: AsrManager
    let supportsBatchWindowReuse = true

    private let version: ASRModelVersion

    init(manager: AsrManager, version: ASRModelVersion = .v2) {
        self.version = version
        self.manager = manager
    }

    func warmUp(ladderSeconds: [Double]) async throws -> Int {
        let sampleCounts = ASRService.warmUpSampleCounts(forLadderSeconds: ladderSeconds)
        let layers = await manager.decoderLayerCount
        for sampleCount in sampleCounts {
            try Task.checkCancellation()
            let warm = [Float](repeating: 0.0, count: sampleCount)
            var decoderState = TdtDecoderState.make(decoderLayers: layers)
            _ = try await manager.transcribe(warm, decoderState: &decoderState)
        }
        return sampleCounts.count
    }

    func transcribe(
        pcm: [Float],
        reuse: BatchWindowReuseContext?,
        options: ASRTranscriptionOptions
    ) async throws -> ASRTranscript {
        try await ASRService.decode(pcm, with: manager, version: options.isPriming ? nil : version, reuse: reuse)
    }
}

final class CohereASRBackend: ASRBackend {
    private let pipeline: CoherePipeline
    private let models: CoherePipeline.LoadedModels
    let supportsBatchWindowReuse = false

    init(pipeline: CoherePipeline = CoherePipeline(), models: CoherePipeline.LoadedModels) {
        self.pipeline = pipeline
        self.models = models
    }

    func warmUp(ladderSeconds _: [Double]) async throws -> Int {
        try Task.checkCancellation()
        let warm = [Float](repeating: 0.0, count: CohereAsrConfig.sampleRate)
        _ = try await pipeline.transcribe(
            audio: warm,
            models: models,
            language: nil,
            transcriptMode: .verbatim,
            maxNewTokens: 1
        )
        return 1
    }

    func transcribe(
        pcm: [Float],
        reuse _: BatchWindowReuseContext?,
        options: ASRTranscriptionOptions
    ) async throws -> ASRTranscript {
        try Task.checkCancellation()
        let result = try await pipeline.transcribeLong(
            audio: pcm,
            models: models,
            language: nil,
            transcriptMode: options.cohereTranscriptMode,
            chunking: .pauseAligned(maxSeconds: 20),
            skipSilentWindows: false,
            maxConcurrency: 1
        )
        let duration = Double(pcm.count) / Double(CohereAsrConfig.sampleRate)
        return ASRTranscript(text: result.text, duration: duration, tokenTimings: result.tokenTimings)
    }
}

actor ASRService {
    private let logger = Logger(subsystem: "singhkays.Kalam", category: "ASRService")

    /// FluidAudio must never touch the network: Kalam has no network
    /// entitlement (hard convention, see IMPROVEMENT_PLAN "What looks solid").
    /// This blocks ModelHub's delete-cache-and-redownload fallback and any
    /// HuggingFace fetch, surfacing typed `DownloadError.modelMissing`/`networkDisabled`
    /// instead (adopted with FluidAudio 0.15.5 — see app/docs/dev-design/2026-08-11-fluidaudio-0.15.x-adoption.md).
    /// Idempotent; must run before any FluidAudio loader is touched.
    static func enforceOfflineMode() {
        ModelHub.offlineMode = true
    }

    private var registry = ASRModelRegistry()
    var currentModelVersion: ASRModelVersion? { registry.currentSelection?.version }
    private(set) var lastInitializationErrorDescription: String?
    private(set) var isSetupIssue = false
    private var lastASRError: ASRError?
    private var lastASRErrorSelection: ASRModelSelection?
    private var lastActiveAt: ContinuousClock.Instant?
    private var warmupTask: (id: UUID, task: Task<Void, Never>)?
    var encoderLadderBucketSeconds: [Double] { registry.encoderLadderSeconds }
    
    typealias ModelLoader = @Sendable (URL, URL, ASRModelVersion, ASRConfig) async throws -> any ASRBackend
    typealias WarmUpHook = @Sendable (any ASRBackend) async -> Void
    typealias WarmUpEnvironment = @Sendable () -> (thermalState: ProcessInfo.ThermalState, isLowPowerModeEnabled: Bool)
    typealias Transcriber = @Sendable ([Float], BatchWindowReuseContext?) async throws -> ASRTranscript
    typealias OptionedTranscriber = @Sendable ([Float], BatchWindowReuseContext?, ASRTranscriptionOptions) async throws -> ASRTranscript
    private let loadModel: ModelLoader?
    private let warmUpHook: WarmUpHook?
    private let warmUpEnvironment: WarmUpEnvironment
    private let testTranscriber: OptionedTranscriber?
    #if DEBUG
    var queuedInferenceCountForTesting: Int { inference.waitingCount }
    #endif
    private let integrityVerifier: ModelIntegrityVerifier

    init(
        loadModel: ModelLoader? = nil,
        warmUpHook: WarmUpHook? = nil,
        warmUpEnvironment: @escaping WarmUpEnvironment = {
            (ProcessInfo.processInfo.thermalState, ProcessInfo.processInfo.isLowPowerModeEnabled)
        },
        integrityVerifier: ModelIntegrityVerifier = .shared
    ) {
        self.loadModel = loadModel
        self.warmUpHook = warmUpHook
        self.warmUpEnvironment = warmUpEnvironment
        self.testTranscriber = nil
        self.integrityVerifier = integrityVerifier
    }

    init(
        testingSelection: ASRModelSelection,
        transcribe: @escaping Transcriber
    ) {
        self.loadModel = nil
        self.warmUpHook = nil
        self.warmUpEnvironment = { (.nominal, false) }
        self.testTranscriber = { samples, reuse, _ in
            try await transcribe(samples, reuse)
        }
        self.integrityVerifier = .shared
        registry.currentSelection = testingSelection
    }

    init(
        testingSelection: ASRModelSelection,
        transcribeWithOptions: @escaping OptionedTranscriber
    ) {
        self.loadModel = nil
        self.warmUpHook = nil
        self.warmUpEnvironment = { (.nominal, false) }
        self.testTranscriber = transcribeWithOptions
        self.integrityVerifier = .shared
        registry.currentSelection = testingSelection
    }

    actor RecordingModel {
        nonisolated let selection: ASRModelSelection
        fileprivate private(set) var backend: (any ASRBackend)?
        fileprivate let testTranscriber: OptionedTranscriber?
        private var loadFailed = false
        private var waiters: [UUID: @Sendable (RecordingLoadResult) -> Void] = [:]

        fileprivate init(
            selection: ASRModelSelection,
            backend: (any ASRBackend)? = nil,
            testTranscriber: OptionedTranscriber? = nil
        ) {
            self.selection = selection
            self.backend = backend
            self.testTranscriber = testTranscriber
        }

        private var isReady: Bool {
            backend != nil || testTranscriber != nil
        }

        nonisolated var defaultWaitTimeout: Duration {
            switch selection.version.engineFamily {
            case .cohereTranscribe:
                return .seconds(60)
            case .parakeetTDT:
                return .seconds(30)
            }
        }

        /// Cancellation and timeout release only the recording's waiter.
        func waitUntilReady(timeout: Duration? = nil, clock: SessionClock = .continuous) async -> RecordingLoadResult {
            let resolvedTimeout = timeout ?? defaultWaitTimeout
            guard !Task.isCancelled else { return .cancelled }
            if isReady { return .ready }
            if loadFailed { return .failed }
            guard resolvedTimeout > .zero else { return .timedOut }

            let id = UUID()
            let (events, continuation) = AsyncStream.makeStream(
                of: RecordingLoadResult.self, bufferingPolicy: .bufferingNewest(1)
            )
            // One load may serve several recordings with different deadlines.
            // Check at completion too, in case the timeout task has not run yet.
            let deadline = clock.now() + resolvedTimeout
            waiters[id] = { result in
                continuation.yield(clock.now() >= deadline ? .timedOut : result)
                continuation.finish()
            }
            defer {
                waiters[id] = nil
                continuation.finish()
            }

            let result = await withTaskGroup(of: RecordingLoadResult.self) { group in
                group.addTask {
                    var iterator = events.makeAsyncIterator()
                    return await iterator.next() ?? .cancelled
                }
                group.addTask {
                    do {
                        try await clock.sleepUntil(deadline)
                        return .timedOut
                    } catch {
                        return .cancelled
                    }
                }
                defer { group.cancelAll() }
                return await group.next() ?? .cancelled
            }
            return Task.isCancelled ? .cancelled : result
        }

        fileprivate func complete(with backend: (any ASRBackend)?) {
            self.backend = backend
            loadFailed = backend == nil
            for waiter in waiters.values {
                waiter(loadFailed ? .failed : .ready)
            }
            waiters.removeAll()
        }

        #if DEBUG
        var waiterCountForTesting: Int { waiters.count }
        #endif
    }

    enum RecordingAvailability: Sendable {
        case ready(RecordingModel)
        case loading(RecordingModel)
        case blocked
    }

    enum RecordingLoadResult: Equatable, Sendable {
        case ready
        case failed
        case timedOut
        case cancelled
    }

    func preemptWarmUpForCapture() {
        warmupTask?.task.cancel()
        warmupTask = nil
    }

    func recordingAvailability(for selection: ASRModelSelection) -> RecordingAvailability {
        if registry.currentSelection == selection {
            if let backend = registry.backend {
                preemptWarmUpForCapture()
                return .ready(RecordingModel(selection: selection, backend: backend))
            }
            if let testTranscriber {
                preemptWarmUpForCapture()
                return .ready(RecordingModel(selection: selection, testTranscriber: testTranscriber))
            }
        }
        guard let pendingLoad = registry.pendingLoad, pendingLoad.selection == selection else { return .blocked }
        if let model = pendingLoad.lifetime.recordingModel { return .loading(model) }
        let model = RecordingModel(selection: selection)
        pendingLoad.lifetime.recordingModel = model
        return .loading(model)
    }

    func startOrJoinRecordingLoad(using config: ModelsConfiguration) -> RecordingAvailability {
        let selection = config.asrSelection
        let existing = recordingAvailability(for: selection)
        switch existing {
        case .ready, .loading:
            return existing
        case .blocked:
            break
        }
        guard config.availability(for: selection.version).isInstalled else { return .blocked }
        if lastASRErrorSelection == selection, let lastASRError {
            switch lastASRError {
            case .modelIntegrityTampered, .modelNeedsCustomTrust:
                return .blocked
            default:
                break
            }
        }
        let load = startLoad(using: config, selection: selection)
        let model = RecordingModel(selection: selection)
        load.lifetime.recordingModel = model
        return .loading(model)
    }

    // Public read-only property for readiness check
    var isReady: Bool {
        registry.backend != nil || testTranscriber != nil
    }

    var status: ASRServiceStatus {
        ASRServiceStatus(
            isReady: isReady,
            isSetupIssue: isSetupIssue,
            recordingBlockMessage: recordingBlockMessageValue
        )
    }

    private var recordingBlockMessageValue: String {
        if let lastASRError {
            return lastASRError.recordingBlockMessage
        }
        if let lastInitializationErrorDescription, !lastInitializationErrorDescription.isEmpty {
            return "Model initialization failed"
        }
        return "Model loading..."
    }
    
    func initialize() async throws {
        try await initialize(using: ModelSetupSupport.loadPersistedNormalizedSelectedModel())
    }

    func initialize(using config: ModelsConfiguration) async throws {
        let selection = config.asrSelection
        if registry.currentSelection == selection, isReady { return }

        try Task.checkCancellation()
        if registry.pendingLoad?.selection != selection {
            _ = startLoad(using: config, selection: selection)
        }
        try await waitForLoad(generation: registry.loadGeneration)
    }

    private func startLoad(using config: ModelsConfiguration, selection: ASRModelSelection) -> ASRModelRegistry.PendingLoad {
        warmupTask?.task.cancel()
        warmupTask = nil
        lastInitializationErrorDescription = nil
        isSetupIssue = false
        lastASRError = nil
        lastASRErrorSelection = nil
        let generation = registry.beginLoad()
        let lifetime = ASRModelRegistry.LoadLifetime()
        let task = Task {
            do {
                try await self.loadAndActivate(using: config, selection: selection, generation: generation, lifetime: lifetime)
                self.finishLoad(generation, result: .success(()))
            } catch {
                self.finishLoad(generation, result: .failure(error))
                throw error
            }
        }
        let load = ASRModelRegistry.PendingLoad(selection: selection, task: task, lifetime: lifetime)
        registry.pendingLoad = load
        return load
    }

    // Registration and completion are serialized on this actor. Each caller
    // owns only its continuation, never the loader shared with recordings.
    private var loadWaiters: [Int: [UUID: CheckedContinuation<Result<Void, Error>, Never>]] = [:]

    private func finishLoad(_ generation: Int, result: Result<Void, Error>) {
        guard let waiters = loadWaiters.removeValue(forKey: generation) else { return }
        for waiter in waiters.values { waiter.resume(returning: result) }
    }

    private func cancelLoadWaiter(_ id: UUID, generation: Int) {
        loadWaiters[generation]?.removeValue(forKey: id)?.resume(returning: .failure(CancellationError()))
    }

    private func waitForLoad(generation: Int) async throws {
        let id = UUID()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                loadWaiters[generation, default: [:]][id] = continuation
            }
        } onCancel: {
            Task { await self.cancelLoadWaiter(id, generation: generation) }
        }
        try Task.checkCancellation()
        guard generation == registry.loadGeneration else { throw CancellationError() }
        try result.get()
    }

    private func loadAndActivate(
        using config: ModelsConfiguration, selection: ASRModelSelection, generation: Int, lifetime: ASRModelRegistry.LoadLifetime
    ) async throws {
        defer {
            if generation == registry.loadGeneration { registry.pendingLoad = nil }
        }
        do {
            try Task.checkCancellation()
            Self.enforceOfflineMode()
            let version = selection.version
            switch config.availability(for: version) {
            case .modelLibraryNotConfigured:
                throw ASRError.modelLibraryNotConfigured
            case .missingModelFolder(let expectedPath):
                throw ASRError.modelFolderMissing(version: version, expectedPath: expectedPath)
            case .invalidModelFolder(let expectedPath):
                throw ASRError.invalidModelFiles(version: version, expectedPath: expectedPath)
            case .partial(let expectedPath, let missing, _):
                throw ASRError.invalidModelFiles(
                    version: version, expectedPath: expectedPath + missing.map { "\nmissing: \($0)" }.joined()
                )
            case .installed:
                break
            }
            guard let library = selection.library else { throw ASRError.modelLibraryNotConfigured }
            let modelDirectory = version.directory(in: library)

            let integrity = integrityVerifier.verifyForLaunch(
                modelDirectory: modelDirectory,
                libraryURL: library,
                version: version
            )
            await MainActor.run {
                NotificationCenter.default.post(name: .modelIntegrityDidCheck, object: nil)
            }
            switch integrity {
            case .verified:
                break
            case .tampered(let reason, _):
                throw ASRError.modelIntegrityTampered(
                    version: version,
                    expectedPath: modelDirectory.path,
                    reason: reason
                )
            case .unverifiedCustom:
                throw ASRError.modelNeedsCustomTrust(
                    version: version,
                    expectedPath: modelDirectory.path
                )
            case .needsVerification, .unavailable:
                throw ASRError.invalidModelFiles(version: version, expectedPath: modelDirectory.path)
            }

            let functions = await ModelsConfiguration.withSecurityScopedAccess(to: library) {
                await Self.encoderFunctions(from: modelDirectory, version: version)
            }
            try Task.checkCancellation()
            let config = Self.managerConfig(for: selection)
            let loadedBackend: any ASRBackend
            if let loadModel {
                loadedBackend = try await loadModel(modelDirectory, library, version, config)
            } else {
                loadedBackend = try await Self.loadFromDisk(modelDirectory, library, version, config, functions)
            }
            let detectedLadder = functions.seconds
            guard registry.activate(loadedBackend, for: selection, generation: generation, ladder: detectedLadder) else {
                await lifetime.recordingModel?.complete(with: loadedBackend)
                return
            }
            lastActiveAt = .now
            if detectedLadder.isEmpty {
                logger.info("ASR initialized with model=\(version.displayName, privacy: .public)")
            } else {
                let buckets = detectedLadder.map { String(format: "%.1fs", $0) }.joined(separator: ",")
                logger.info("ASR initialized with model=\(version.displayName, privacy: .public) encoderLadderBuckets=\(buckets, privacy: .public)")
            }
            let env = warmUpEnvironment()
            let decision = ASRWarmUpPolicy.decide(ASRWarmUpConditions(
                thermalState: env.thermalState,
                isLowPowerModeEnabled: env.isLowPowerModeEnabled,
                hasActiveRecording: lifetime.recordingModel != nil
            ))
            switch decision {
            case .skip(let reason):
                logger.info("ASR warm-up skipped reason=\(reason.rawValue, privacy: .public)")
            case .run:
                scheduleWarmUp(backend: loadedBackend, generation: generation)
            }
            await lifetime.recordingModel?.complete(with: loadedBackend)
        } catch {
            if generation == registry.loadGeneration {
                lastInitializationErrorDescription = error.localizedDescription
                lastASRError = error as? ASRError
                lastASRErrorSelection = selection
                isSetupIssue = lastASRError?.isSetupRelated ?? true
                registry.pendingLoad = nil
            }
            await lifetime.recordingModel?.complete(with: nil)
            throw error
        }
    }

    private struct SendableMLModel: @unchecked Sendable {
        let model: MLModel
    }

    private enum ParallelLoadedPart: Sendable {
        case preprocessor(SendableMLModel)
        case encoder(SendableMLModel)
        case decoder(SendableMLModel)
        case joint(SendableMLModel)
        case vocabulary([Int: String])
    }

    static func parseVocabularyData(_ data: Data) throws -> [Int: String] {
        let json = try JSONSerialization.jsonObject(with: data)
        var vocabulary: [Int: String] = [:]
        if let jsonArray = json as? [String] {
            for (index, token) in jsonArray.enumerated() {
                vocabulary[index] = token
            }
        } else if let jsonDict = json as? [String: String] {
            for (key, value) in jsonDict {
                if let tokenId = Int(key) {
                    vocabulary[tokenId] = value
                }
            }
        } else {
            throw AsrModelsError.loadingFailed("Vocabulary file has unexpected format")
        }
        return vocabulary
    }

    /// Track 3B: Load split-frontend Parakeet submodels (`Preprocessor`, `Encoder`,
    /// `Decoder`, `JointDecision[v3]`, and vocabulary) concurrently under the active
    /// security-scoped access token. Falls back to `AsrModels.load(...)` whenever
    /// a fused model or multifunction `encoderLadder` is present.
    private static func loadSplitModelsInParallel(
        from modelDirectory: URL,
        version: ASRModelVersion
    ) async throws -> AsrModels? {
        guard let fluidVersion = version.fluidAudioVersion,
              !fluidVersion.hasFusedEncoder else {
            return nil
        }

        let encoderName = ModelNames.ASR.encoderFile
        let preprocessorName = ModelNames.ASR.preprocessorFile
        let decoderName = ModelNames.ASR.decoderFile
        let jointName = fluidVersion.isV3Family ? ModelNames.ASR.jointV3File : ModelNames.ASR.jointFile
        let vocabName = ModelNames.ASR.vocabularyFile

        let preprocessorURL = modelDirectory.appendingPathComponent(preprocessorName)
        let encoderURL = modelDirectory.appendingPathComponent(encoderName)
        let decoderURL = modelDirectory.appendingPathComponent(decoderName)
        let jointURL = modelDirectory.appendingPathComponent(jointName)
        let vocabURL = modelDirectory.appendingPathComponent(vocabName)

        let fm = FileManager.default
        guard fm.fileExists(atPath: preprocessorURL.path),
              fm.fileExists(atPath: encoderURL.path),
              fm.fileExists(atPath: decoderURL.path),
              fm.fileExists(atPath: jointURL.path),
              fm.fileExists(atPath: vocabURL.path) else {
            return nil
        }

        let defaultConfig = MLModelConfigurationUtils.defaultConfiguration(computeUnits: .cpuAndNeuralEngine)
        var preprocessor: MLModel?
        var encoder: MLModel?
        var decoder: MLModel?
        var joint: MLModel?
        var vocabulary: [Int: String]?

        try await withThrowingTaskGroup(of: ParallelLoadedPart.self) { group in
            group.addTask {
                let cfg = MLModelConfigurationUtils.defaultConfiguration(computeUnits: .cpuOnly)
                return .preprocessor(SendableMLModel(model: try MLModel(contentsOf: preprocessorURL, configuration: cfg)))
            }
            group.addTask {
                let cfg = MLModelConfigurationUtils.defaultConfiguration(computeUnits: .cpuAndNeuralEngine)
                return .encoder(SendableMLModel(model: try MLModel(contentsOf: encoderURL, configuration: cfg)))
            }
            group.addTask {
                let cfg = MLModelConfigurationUtils.defaultConfiguration(computeUnits: .cpuAndNeuralEngine)
                return .decoder(SendableMLModel(model: try MLModel(contentsOf: decoderURL, configuration: cfg)))
            }
            group.addTask {
                let cfg = MLModelConfigurationUtils.defaultConfiguration(computeUnits: .cpuAndNeuralEngine)
                return .joint(SendableMLModel(model: try MLModel(contentsOf: jointURL, configuration: cfg)))
            }
            group.addTask {
                let data = try Data(contentsOf: vocabURL)
                return .vocabulary(try Self.parseVocabularyData(data))
            }

            for try await part in group {
                switch part {
                case .preprocessor(let wrapped): preprocessor = wrapped.model
                case .encoder(let wrapped): encoder = wrapped.model
                case .decoder(let wrapped): decoder = wrapped.model
                case .joint(let wrapped): joint = wrapped.model
                case .vocabulary(let parsed): vocabulary = parsed
                }
            }
        }

        guard let preprocessor, let encoder, let decoder, let joint, let vocabulary else {
            return nil
        }
        return AsrModels(
            encoder: encoder,
            preprocessor: preprocessor,
            decoder: decoder,
            joint: joint,
            ctcHead: nil,
            encoderLadder: [],
            configuration: defaultConfig,
            vocabulary: vocabulary,
            version: fluidVersion
        )
    }

    private static func loadFromDisk(
        _ modelDirectory: URL, _ modelLibraryURL: URL, _ version: ASRModelVersion, _ asrConfig: ASRConfig,
        _ functions: EncoderFunctions
    ) async throws -> any ASRBackend {
        switch version.engineFamily {
        case .parakeetTDT:
            guard let fluidVersion = version.fluidAudioVersion else {
                throw ASRError.invalidModelFiles(version: version, expectedPath: modelDirectory.path)
            }
            let models: AsrModels = try await ModelsConfiguration.withSecurityScopedAccess(to: modelLibraryURL) {
                do {
                    if !functions.requiresStandardLoader,
                       let parallel = try await loadSplitModelsInParallel(from: modelDirectory, version: version) {
                        return parallel
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Fall back to FluidAudio's standard loader on unexpected parallel load error.
                }
                return try await AsrModels.load(
                    from: modelDirectory,
                    version: fluidVersion
                )
            }

            return ParakeetASRBackend(manager: AsrManager(config: asrConfig, models: models), version: version)

        case .cohereTranscribe:
            let models: CoherePipeline.LoadedModels = try await ModelsConfiguration.withSecurityScopedAccess(to: modelLibraryURL) {
                try await CoherePipeline.loadModels(
                    encoderDir: modelDirectory,
                    decoderDir: modelDirectory,
                    vocabDir: modelDirectory,
                    model: .transcribe2Nano,
                    wordTimestamps: true
                )
            }
            return CohereASRBackend(models: models)
        }
    }

    private static func managerConfig(for selection: ASRModelSelection) -> ASRConfig {
        let defaults = ASRConfig.default
        return ASRConfig(
            sampleRate: defaults.sampleRate,
            tdtConfig: defaults.tdtConfig,
            encoderHiddenSize: defaults.encoderHiddenSize,
            parallelChunkConcurrency: 4,
            streamingEnabled: defaults.streamingEnabled,
            streamingThreshold: defaults.streamingThreshold,
            dualDecodeArbitration: selection.ultraAlternateChunking
        )
    }

    /// Computes warm-up sample counts matching any multifunction `encoderLadder`
    /// buckets present on disk (1F-2). Single-shape encoders return `[240_000]` (15 s).
    static func warmUpSampleCounts(forLadderSeconds ladderSeconds: [Double]) -> [Int] {
        let uniqueSorted = Array(Set(ladderSeconds.filter { $0 > 0 })).sorted()
        guard !uniqueSorted.isEmpty else { return [240_000] }
        var counts: [Int] = []
        for seconds in uniqueSorted {
            let samples = seconds >= 15.0
                ? 240_000
                : min(240_000, max(4_800, Int(seconds * 16_000.0) - 1_600))
            if !counts.contains(samples) {
                counts.append(samples)
            }
        }
        if !counts.contains(240_000) {
            counts.append(240_000)
        }
        return counts
    }

    private static func encoderFunctions(from modelDirectory: URL, version: ASRModelVersion) async -> EncoderFunctions {
        guard #available(macOS 15.0, *),
              let fluidVersion = version.fluidAudioVersion,
              !fluidVersion.hasFusedEncoder else {
            return EncoderFunctions()
        }
        let encoderURL = modelDirectory.appendingPathComponent(ModelNames.ASR.encoderFile)
        guard FileManager.default.fileExists(atPath: encoderURL.path),
              let asset = try? MLModelAsset(url: encoderURL),
              let names = try? await asset.functionNames else {
            return EncoderFunctions()
        }
        return EncoderFunctions(names: Array(names))
    }

    private var inference = ASRInferenceGate()

    private struct InferenceTurn {
        let session: InferenceSession?
        let wait: Duration
        let started: ContinuousClock.Instant
    }

    private func acquireInference(_ request: InferenceRequest) async throws -> InferenceTurn {
        try Task.checkCancellation()
        if inference.tryAcquire() {
            return InferenceTurn(session: request.session, wait: .zero, started: .now)
        }
        let queued = ContinuousClock.now
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                inference.enqueue(id, request: request, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelQueuedInference(id) }
        }
        let started = ContinuousClock.now
        return InferenceTurn(session: request.session, wait: queued.duration(to: started), started: started)
    }

    private func releaseInference(_ turn: InferenceTurn) {
        turn.session?.record(queue: turn.wait, inference: turn.started.duration(to: .now))
        inference.release()
    }

    private func cancelQueuedInference(_ id: UUID) {
        inference.cancel(id)
    }

    private func scheduleWarmUp(backend: any ASRBackend, generation: Int) {
        let id = UUID()
        let task = Task(priority: .utility) {
            await self.runWarmUp(backend: backend, generation: generation)
            if self.warmupTask?.id == id { self.warmupTask = nil }
        }
        warmupTask = (id, task)
    }

    private func runWarmUp(backend loadedBackend: any ASRBackend, generation: Int) async {
        guard let turn = try? await acquireInference(.init(.warmup)) else { return }
        defer { releaseInference(turn) }
        guard !Task.isCancelled, registry.loadGeneration == generation else { return }
        if let hook = warmUpHook {
            await hook(loadedBackend)
            if !Task.isCancelled, registry.loadGeneration == generation {
                lastActiveAt = .now
            }
        } else {
            await warmUpCurrentBackend(generation: generation)
        }
    }

    func reWarmIfIdle(afterIdleSeconds: TimeInterval? = nil, hasActiveRecording: Bool = false) {
        guard let loadedBackend = registry.backend,
              registry.pendingLoad == nil,
              warmupTask == nil else {
            return
        }
        if let afterIdleSeconds,
           let lastActiveAt,
           lastActiveAt.duration(to: .now).secondsDouble < afterIdleSeconds {
            return
        }
        let env = warmUpEnvironment()
        let decision = ASRWarmUpPolicy.decide(ASRWarmUpConditions(
            thermalState: env.thermalState,
            isLowPowerModeEnabled: env.isLowPowerModeEnabled,
            hasActiveRecording: hasActiveRecording
        ))
        guard case .run = decision else { return }
        scheduleWarmUp(backend: loadedBackend, generation: registry.loadGeneration)
    }

    #if DEBUG
    func setLastActiveForTesting(_ instant: ContinuousClock.Instant?) {
        lastActiveAt = instant
    }
    #endif

    private func warmUpCurrentBackend(generation: Int) async {
        guard registry.loadGeneration == generation, let backend = registry.backend else { return }

        do {
            let bucketCount = try await backend.warmUp(ladderSeconds: registry.encoderLadderSeconds)
            guard !Task.isCancelled, registry.loadGeneration == generation else { return }
            lastActiveAt = .now
            logger.info("ASR warm-up completed buckets=\(bucketCount, privacy: .public)")
        } catch is CancellationError {
            return
        } catch {
            logger.warning("ASR warm-up skipped or failed errorSummary=\(privacySafeErrorSummary(error), privacy: .public)")
        }
    }

    func transcribe(
        samples: consuming [Float],
        using configuration: ModelsConfiguration? = nil,
        reuse: BatchWindowReuseContext? = nil,
        request: InferenceRequest = .init(.final)
    ) async throws -> ASRTranscript {
        var pcm = consume samples
        defer { pcm.secureZero() }
        // A cancelled request must leave the active model and warmup alone.
        try Task.checkCancellation()
        if let testTranscriber {
            let selection = configuration?.asrSelection ?? registry.currentSelection
            guard let selection, registry.currentSelection == selection else { throw ASRError.notInitialized }
            let options = configuration.map { ASRTranscriptionOptions(cleanupConfig: $0.textCleanup) } ?? .default
            let turn = try await acquireInference(request)
            defer { releaseInference(turn) }
            try Task.checkCancellation()
            return try await testTranscriber(pcm, reuse, options)
        }
        let config = configuration ?? ModelsConfiguration.load()
        try await initialize(using: config)
        guard registry.currentSelection == config.asrSelection, let backend = registry.backend else { throw ASRError.notInitialized }
        let options = ASRTranscriptionOptions(cleanupConfig: config.textCleanup)
        return try await recognize(pcm, with: backend, reuse: reuse, options: options, request: request)
    }

    func transcribe(
        samples: consuming [Float],
        recordingModel: RecordingModel,
        reuse: BatchWindowReuseContext? = nil,
        options: ASRTranscriptionOptions = .default,
        request: InferenceRequest = .init(.final)
    ) async throws -> ASRTranscript {
        var pcm = consume samples
        defer { pcm.secureZero() }
        if let testTranscriber = recordingModel.testTranscriber {
            try Task.checkCancellation()
            let turn = try await acquireInference(request)
            defer { releaseInference(turn) }
            try Task.checkCancellation()
            return try await testTranscriber(pcm, reuse, options)
        }
        guard let backend = await recordingModel.backend else { throw ASRError.notInitialized }
        return try await recognize(pcm, with: backend, reuse: reuse, options: options, request: request)
    }

    /// The preview preparation actor owns and wipes this PCM. Borrowing the
    /// array keeps the prepared prefix available after FluidAudio returns.
    func primeWindowReuse(samples: [Float], context: BatchWindowReuseContext, session: InferenceSession? = nil) async {
        let request = InferenceRequest(.speculative, session: session)
        if let testTranscriber {
            guard !Task.isCancelled, registry.currentSelection?.version.supportsBatchWindowReuse != false else { return }
            guard let turn = try? await acquireInference(request) else { return }
            defer { releaseInference(turn) }
            guard !Task.isCancelled else { return }
            _ = try? await testTranscriber(samples, context, .default)
            return
        }
        guard let backend = registry.backend, backend.supportsBatchWindowReuse else { return }
        _ = try? await recognize(samples, with: backend, reuse: context, options: .priming, request: request)
    }

    func primeWindowReuse(samples: [Float], context: BatchWindowReuseContext, recordingModel: RecordingModel,
                          session: InferenceSession? = nil) async {
        let request = InferenceRequest(.speculative, session: session)
        if let testTranscriber = recordingModel.testTranscriber {
            guard !Task.isCancelled, recordingModel.selection.version.supportsBatchWindowReuse else { return }
            guard let turn = try? await acquireInference(request) else { return }
            defer { releaseInference(turn) }
            guard !Task.isCancelled else { return }
            _ = try? await testTranscriber(samples, context, .default)
            return
        }
        guard let backend = await recordingModel.backend, backend.supportsBatchWindowReuse else { return }
        _ = try? await recognize(samples, with: backend, reuse: context, options: .priming, request: request)
    }

    private func recognize(
        _ pcm: [Float],
        with backend: any ASRBackend,
        reuse: BatchWindowReuseContext?,
        options: ASRTranscriptionOptions,
        request: InferenceRequest
    ) async throws -> ASRTranscript {
        try Task.checkCancellation()
        // An older recording must not cancel the replacement model's warmup.
        if backend === registry.backend {
            warmupTask?.task.cancel()
            warmupTask = nil
        }
        let turn = try await acquireInference(request)
        defer { releaseInference(turn) }
        try Task.checkCancellation()
        let transcript = try await backend.transcribe(pcm: pcm, reuse: reuse, options: options)
        lastActiveAt = .now
        return transcript
    }

    static func decode(
        _ pcm: [Float], with manager: AsrManager, version: ASRModelVersion?, reuse: BatchWindowReuseContext? = nil
    ) async throws -> ASRTranscript {
        @Sendable func pass(_ samples: [Float], reuse: BatchWindowReuseContext?) async throws -> ASRTranscript {
            var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
            try Task.checkCancellation()
            let result = try await manager.transcribe(samples, decoderState: &state, reuse: reuse)
            return ASRTranscript(text: result.text, duration: result.duration, tokenTimings: result.tokenTimings)
        }

        let base = try await pass(pcm, reuse: reuse)
        // A slice has a new time origin. Never reuse full-clip encoder windows.
        let recovered = try await UltraGapRecovery.recover(base, samples: pcm, version: version) { edge in
            try await pass(edge, reuse: nil)
        }
        guard version == .ultra,
              let restored = GreekFinalSigma.restore(text: recovered.text, timings: recovered.timings, hasSibilant: {
                  GreekSibilant.detected(in: pcm, windowSeconds: $0)
              }) else { return recovered }
        return ASRTranscript(text: restored.text, timings: restored.timings, confidences: recovered.confidences)
    }
}
