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
            return "No model library folder selected. Open Settings > Models and choose your model library folder."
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

    init(text: String, timings: [TranscriptTiming] = []) {
        self.text = text
        self.timings = timings
    }

    init(text: String, duration: TimeInterval, tokenTimings: [TokenTiming]?) {
        self.text = text
        guard let tokenTimings, duration.isFinite, duration > 0,
              tokenTimings.allSatisfy({ $0.startTime <= duration }) else {
            timings = []
            return
        }
        timings = tokenTimings.map {
            TranscriptTiming(
                piece: $0.token.replacingOccurrences(of: "▁", with: " "),
                start: $0.startTime,
                end: $0.endTime
            )
        }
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

    private struct PendingLoad {
        let selection: ASRModelSelection
        let task: Task<Void, Error>
    }

    private var asrManager: AsrManager?
    private var currentSelection: ASRModelSelection?
    private var pendingLoad: PendingLoad?
    private var loadGeneration = 0
    var currentModelVersion: ASRModelVersion? { currentSelection?.version }
    private(set) var lastInitializationErrorDescription: String?
    private(set) var isSetupIssue = false
    private var lastASRError: ASRError?
    private var warmupTask: Task<Void, Never>?
    private var encoderLadderSeconds: [Double] = []
    var encoderLadderBucketSeconds: [Double] { encoderLadderSeconds }
    
    typealias ModelLoader = @Sendable (URL, URL, ASRModelVersion, ASRConfig) async throws -> AsrManager
    typealias WarmUpHook = @Sendable (AsrManager) async -> Void
    typealias Transcriber = @Sendable ([Float], BatchWindowReuseContext?) async throws -> ASRTranscript
    private let loadModel: ModelLoader
    private let warmUpHook: WarmUpHook?
    private let testTranscriber: Transcriber?
    private let integrityVerifier: ModelIntegrityVerifier

    init(
        loadModel: @escaping ModelLoader = ASRService.loadFromDisk,
        warmUpHook: WarmUpHook? = nil,
        integrityVerifier: ModelIntegrityVerifier = .shared
    ) {
        self.loadModel = loadModel
        self.warmUpHook = warmUpHook
        self.testTranscriber = nil
        self.integrityVerifier = integrityVerifier
    }

    init(
        testingSelection: ASRModelSelection,
        transcribe: @escaping Transcriber
    ) {
        self.loadModel = ASRService.loadFromDisk
        self.warmUpHook = nil
        self.testTranscriber = transcribe
        self.integrityVerifier = .shared
        self.currentSelection = testingSelection
    }

    struct RecordingLoad: Equatable, Sendable {
        fileprivate let generation: Int
        let selection: ASRModelSelection
    }

    enum RecordingAvailability: Equatable, Sendable {
        case ready
        case loading(RecordingLoad)
        case blocked
    }

    enum RecordingLoadResult: Equatable, Sendable {
        case ready
        case failed
        case superseded
        case timedOut
        case cancelled
    }

    private var recordingWaiters: [UUID: AsyncStream<RecordingLoadResult>.Continuation] = [:]

    func recordingAvailability(for selection: ASRModelSelection) -> RecordingAvailability {
        if currentSelection == selection, isReady { return .ready }
        if pendingLoad?.selection == selection {
            return .loading(RecordingLoad(generation: loadGeneration, selection: selection))
        }
        return .blocked
    }

    /// Observe the load credited at capture start. Cancelling or timing out a
    /// dictation releases its waiter immediately without cancelling the shared loader.
    func waitForRecordingLoad(_ load: RecordingLoad, timeout: Duration = .seconds(15)) async -> RecordingLoadResult {
        guard !Task.isCancelled else { return .cancelled }
        guard load.generation == loadGeneration else { return .superseded }
        if currentSelection == load.selection, isReady { return .ready }
        guard pendingLoad?.selection == load.selection else { return .failed }
        guard timeout > .zero else { return .timedOut }

        let id = UUID()
        let (events, continuation) = AsyncStream.makeStream(of: RecordingLoadResult.self, bufferingPolicy: .bufferingNewest(1))
        recordingWaiters[id] = continuation
        defer {
            recordingWaiters[id] = nil
            continuation.finish()
        }

        let result = await withTaskGroup(of: RecordingLoadResult.self) { group in
            group.addTask {
                var iterator = events.makeAsyncIterator()
                return await iterator.next() ?? .cancelled
            }
            group.addTask {
                do {
                    try await Task.sleep(for: timeout)
                    return .timedOut
                } catch {
                    return .cancelled
                }
            }
            defer { group.cancelAll() }
            return await group.next() ?? .cancelled
        }
        if Task.isCancelled { return .cancelled }
        return load.generation == loadGeneration ? result : .superseded
    }

    #if DEBUG
    var recordingWaiterCountForTesting: Int { recordingWaiters.count }
    #endif

    private func resolveRecordingWaiters(_ result: RecordingLoadResult) {
        for waiter in recordingWaiters.values {
            waiter.yield(result)
            waiter.finish()
        }
        recordingWaiters.removeAll()
    }

    // Public read-only property for readiness check
    var isReady: Bool {
        asrManager != nil || testTranscriber != nil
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
        if currentSelection == selection, isReady { return }

        if let pendingLoad, pendingLoad.selection == selection {
            try await waitForLoad(pendingLoad.task, generation: loadGeneration)
            return
        }

        pendingLoad?.task.cancel()
        resolveRecordingWaiters(.superseded)
        warmupTask?.cancel()
        warmupTask = nil
        encoderLadderSeconds = []
        asrManager = nil
        currentSelection = nil
        lastInitializationErrorDescription = nil
        isSetupIssue = false
        lastASRError = nil
        loadGeneration += 1
        let generation = loadGeneration
        let task = Task {
            try await self.loadAndActivate(using: config, selection: selection, generation: generation)
        }
        pendingLoad = PendingLoad(selection: selection, task: task)
        try await waitForLoad(task, generation: generation)
    }

    private func waitForLoad(_ task: Task<Void, Error>, generation: Int) async throws {
        let result = await task.result
        try Task.checkCancellation()
        guard generation == loadGeneration else { throw CancellationError() }
        try result.get()
    }

    private func loadAndActivate(
        using config: ModelsConfiguration, selection: ASRModelSelection, generation: Int
    ) async throws {
        defer {
            if generation == loadGeneration {
                pendingLoad = nil
                resolveRecordingWaiters(isReady ? .ready : .failed)
            }
        }
        do {
            try Task.checkCancellation()
            Self.enforceOfflineMode()
            let version = selection.version
            let modelDirectory: URL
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
            case .installed(let path):
                modelDirectory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            }
            guard let library = selection.library else { throw ASRError.modelLibraryNotConfigured }

            let integrity = integrityVerifier.verifyForLaunch(
                modelDirectory: modelDirectory,
                libraryURL: library,
                version: version
            )
            await MainActor.run {
                NotificationCenter.default.post(name: .modelIntegrityDidChange, object: nil)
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
            case .unavailable:
                throw ASRError.invalidModelFiles(version: version, expectedPath: modelDirectory.path)
            }

            let manager = try await loadModel(modelDirectory, library, version, Self.managerConfig(for: selection))
            guard generation == loadGeneration else { throw CancellationError() }
            let detectedLadder = await Self.detectEncoderLadderSeconds(from: modelDirectory, version: version)
            guard generation == loadGeneration else { throw CancellationError() }
            asrManager = manager
            currentSelection = selection
            encoderLadderSeconds = detectedLadder
            if detectedLadder.isEmpty {
                logger.info("ASR initialized with model=\(version.displayName, privacy: .public)")
            } else {
                let buckets = detectedLadder.map { String(format: "%.1fs", $0) }.joined(separator: ",")
                logger.info("ASR initialized with model=\(version.displayName, privacy: .public) encoderLadderBuckets=\(buckets, privacy: .public)")
            }
            let hook = warmUpHook
            warmupTask = Task(priority: .utility) {
                if let hook {
                    await hook(manager)
                } else {
                    await self.warmUpCurrentManager(generation: generation)
                }
            }
        } catch {
            guard generation == loadGeneration else { throw CancellationError() }
            lastInitializationErrorDescription = error.localizedDescription
            lastASRError = error as? ASRError
            isSetupIssue = lastASRError?.isSetupRelated ?? true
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
    static func loadSplitModelsInParallel(
        from modelDirectory: URL,
        version: ASRModelVersion
    ) async throws -> AsrModels? {
        let fluidVersion = version.fluidAudioVersion
        guard !fluidVersion.hasFusedEncoder else { return nil }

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

        if #available(macOS 15.0, *),
           let asset = try? MLModelAsset(url: encoderURL),
           let names = try? await asset.functionNames,
           names.contains(where: { $0.hasPrefix("enc_") && $0.hasSuffix("ms") }) {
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
        _ modelDirectory: URL, _ modelLibraryURL: URL, _ version: ASRModelVersion, _ asrConfig: ASRConfig
    ) async throws -> AsrManager {
        let models: AsrModels = try await ModelsConfiguration.withSecurityScopedAccess(to: modelLibraryURL) {
            do {
                if let parallel = try await loadSplitModelsInParallel(from: modelDirectory, version: version) {
                    return parallel
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall back to FluidAudio's standard loader on unexpected parallel load error.
            }
            return try await AsrModels.load(
                from: modelDirectory,
                version: version.fluidAudioVersion
            )
        }

        return AsrManager(config: asrConfig, models: models)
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

    static func detectEncoderLadderSeconds(from modelDirectory: URL, version: ASRModelVersion) async -> [Double] {
        guard #available(macOS 15.0, *),
              !version.fluidAudioVersion.hasFusedEncoder else {
            return []
        }
        let encoderURL = modelDirectory.appendingPathComponent(ModelNames.ASR.encoderFile)
        guard FileManager.default.fileExists(atPath: encoderURL.path),
              let asset = try? MLModelAsset(url: encoderURL),
              let names = try? await asset.functionNames else {
            return []
        }
        let parsed = names.compactMap { name -> Double? in
            guard name.hasPrefix("enc_"), name.hasSuffix("ms"),
                  let ms = Int(name.dropFirst(4).dropLast(2)), ms > 0 else {
                return nil
            }
            return Double(ms) / 1000.0
        }
        return Array(Set(parsed)).sorted()
    }

    private func warmUpCurrentManager(generation: Int) async {
        guard loadGeneration == generation, let asrManager else { return }

        let sampleCounts = Self.warmUpSampleCounts(forLadderSeconds: encoderLadderSeconds)
        do {
            let layers = await asrManager.decoderLayerCount
            for sampleCount in sampleCounts {
                guard !Task.isCancelled, loadGeneration == generation else { return }
                let warm = [Float](repeating: 0.0, count: sampleCount)
                var decoderState = TdtDecoderState.make(decoderLayers: layers)
                _ = try await asrManager.transcribe(warm, decoderState: &decoderState)
            }
            guard !Task.isCancelled, loadGeneration == generation else { return }
            logger.info("ASR warm-up completed buckets=\(sampleCounts.count, privacy: .public)")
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
        recordingLoad: RecordingLoad? = nil
    ) async throws -> ASRTranscript {
        var pcm = consume samples
        defer { pcm.secureZero() }
        return try await recognize(pcm, using: configuration, reuse: reuse, recordingLoad: recordingLoad)
    }

    /// The preview preparation actor owns and wipes this PCM. Borrowing the
    /// array keeps the prepared prefix available after FluidAudio returns.
    func primeWindowReuse(samples: [Float], context: BatchWindowReuseContext) async {
        _ = try? await recognize(samples, using: nil, reuse: context)
    }

    private func recognize(
        _ pcm: [Float],
        using configuration: ModelsConfiguration?,
        reuse: BatchWindowReuseContext?,
        recordingLoad: RecordingLoad? = nil
    ) async throws -> ASRTranscript {
        // A cancelled decode can reach this actor after a newer request has
        // selected a model. It must leave the active model and warmup alone.
        try Task.checkCancellation()
        let selection: ASRModelSelection
        if let recordingLoad {
            guard recordingLoad.generation == loadGeneration else { throw ASRError.notInitialized }
            selection = recordingLoad.selection
        } else if let testTranscriber {
            let _ = testTranscriber
            let configSelection = configuration?.asrSelection ?? currentSelection
            guard let configSelection else { throw ASRError.notInitialized }
            selection = configSelection
        } else {
            let config = configuration ?? ModelsConfiguration.load()
            try await initialize(using: config)
            selection = config.asrSelection
        }
        try Task.checkCancellation()
        if let testTranscriber {
            guard currentSelection == selection else { throw ASRError.notInitialized }
            return try await testTranscriber(pcm, reuse)
        }
        guard currentSelection == selection, let asrManager else {
            throw ASRError.notInitialized
        }
        // Preempt background warmup if the user starts dictating right after launch.
        if let pendingWarmup = warmupTask {
            pendingWarmup.cancel()
            warmupTask = nil
        }
        // Parakeet TDT expects 16kHz mono Float32
        var decoderState = TdtDecoderState.make(decoderLayers: await asrManager.decoderLayerCount)
        try Task.checkCancellation()
        if let recordingLoad, recordingLoad.generation != loadGeneration { throw ASRError.notInitialized }
        let result = try await asrManager.transcribe(pcm, decoderState: &decoderState, reuse: reuse)
        if let recordingLoad, recordingLoad.generation != loadGeneration { throw ASRError.notInitialized }
        return ASRTranscript(text: result.text, duration: result.duration, tokenTimings: result.tokenTimings)
    }
}
