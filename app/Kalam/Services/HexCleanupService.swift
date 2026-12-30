import CoreML
import CryptoKit
import Foundation
import KalamTextEngine
import OSLog

/// Actor-isolated Core ML runtime for Hex's optional `CleanupTaggerV3` English cleanup tagger.
///
/// - Enforces `.cpuOnly` compute units (weight-only INT8 ModernBERT/GeGLU drops agreement on GPU/ANE).
/// - Verifies the user-provisioned model offline against the upstream-pinned SHA-256 manifest before loading.
/// - Caches the compiled `.mlmodelc` inside app `Caches/Kalam/HexCleanup/<digest>/` so relaunches skip
///   recompilation and temporary `$TMPDIR` directories never leak.
/// - Never logs transcript text or audio content (counts/timings only).
actor HexCleanupService {
    static let shared = HexCleanupService()

    private struct Loaded {
        let model: MLModel
        let tokenizer: BpeTokenizer
        let config: CleanupV3Config
        let directoryPath: String
        let manifestDigest: String
    }

    private static let maxInputUTF8Bytes = 6_000
    private static let compiledBundleName = "CleanupTaggerV3.mlmodelc"

    private let cacheRoot: URL
    private let verifier: ModelIntegrityVerifier
    private let logger = Logger(subsystem: "singhkays.Kalam", category: "HexCleanup")
    private var loaded: Loaded?

    init(
        cacheRoot: URL? = nil,
        verifier: ModelIntegrityVerifier = .shared
    ) {
        if let cacheRoot {
            self.cacheRoot = cacheRoot
        } else {
            let cachesBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.cacheRoot = cachesBase
                .appendingPathComponent("Kalam", isDirectory: true)
                .appendingPathComponent("HexCleanup", isDirectory: true)
        }
        self.verifier = verifier
    }

    func warmUpIfEnabled(cleanupConfig: TextCleanupConfiguration, libraryURL: URL?) {
        guard !Task.isCancelled, cleanupConfig.enabled, cleanupConfig.hexCleanupEnabled, let libraryURL else {
            return
        }
        let status = HexCleanupModelSupport.verify(
            libraryURL: libraryURL,
            forceFullHash: false,
            verifier: verifier
        )
        guard !Task.isCancelled else { return }
        guard case .verified(let digest) = status else {
            loaded = nil
            return
        }
        let modelDir = HexCleanupModelSupport.directory(in: libraryURL)
        _ = try? ensureLoaded(modelDirectory: modelDir, libraryURL: libraryURL, manifestDigest: digest)
    }

    func unload() {
        loaded = nil
    }

    func clean(
        _ text: String,
        asr: CleanupV3Asr = .parakeet,
        protectedTerms: [String],
        libraryURL: URL?,
        features: CleanupV3FeatureMask = .init()
    ) -> String? {
        guard !Task.isCancelled, !text.isEmpty, text.utf8.count <= Self.maxInputUTF8Bytes, let libraryURL else {
            return nil
        }

        let status = HexCleanupModelSupport.verify(
            libraryURL: libraryURL,
            forceFullHash: false,
            verifier: verifier
        )
        guard case .verified(let digest) = status else {
            loaded = nil
            logger.debug("Hex cleanup skipped: model not verified")
            return nil
        }

        let modelDir = HexCleanupModelSupport.directory(in: libraryURL)
        let started = ContinuousClock.now

        do {
            let state = try ensureLoaded(modelDirectory: modelDir, libraryURL: libraryURL, manifestDigest: digest)
            guard !Task.isCancelled else { return nil }
            // Compute the inference deadline AFTER model load/compile so a cold first dictation
            // is not prematurely rejected before line 1 begins scoring.
            let budget = CleanupV3Budget.forText(text, loaded: true).duration
            let budgetMs = Int64(max(1, (budget * 1_000).rounded()))
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(budgetMs))
            let result = try CleanupV3Pipeline.cleanText(
                text,
                asr: asr,
                casual: false,
                protectedTerms: protectedTerms,
                features: features,
                deadline: deadline
            ) { words, asr, casual, lineDeadline in
                try Task.checkCancellation()
                let logits = try CleanupV3Pipeline.scoreWords(
                    words,
                    tokenizer: state.tokenizer,
                    config: state.config,
                    asr: asr,
                    casual: casual,
                    deadline: lineDeadline
                ) { inputIDs in
                    try Task.checkCancellation()
                    return try Self.runCoreML(model: state.model, inputIDs: inputIDs)
                }
                return (logits, state.config)
            }
            let elapsedMs = Int(started.duration(to: .now).millisecondsDouble)
            let sourceLen = text.count
            let resultLen = result.count
            logger.debug("Hex cleanup done durationMs=\(elapsedMs, privacy: .public) sourceCount=\(sourceLen, privacy: .public) resultCount=\(resultLen, privacy: .public)")
            return result
        } catch {
            let elapsedMs = Int(started.duration(to: .now).millisecondsDouble)
            logger.warning("Hex cleanup fallback durationMs=\(elapsedMs, privacy: .public)")
            return nil
        }
    }

    var isLoadedForTesting: Bool {
        loaded != nil
    }

    static func verifiedJSON(_ name: String, in directory: URL) throws -> Data {
        guard let pin = HexCleanupModelSupport.pinnedManifest.entries.first(where: { $0.relativePath == name }),
              !ModelIntegrityVerifier.hasUnsafePath(directory.appendingPathComponent(name), under: directory)
        else { throw CocoaError(.fileReadCorruptFile) }
        let data = try Data(contentsOf: directory.appendingPathComponent(name))
        guard data.count == pin.byteCount,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == pin.sha256
        else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    private func ensureLoaded(
        modelDirectory: URL,
        libraryURL: URL,
        manifestDigest: String
    ) throws -> Loaded {
        let standardizedPath = modelDirectory.standardizedFileURL.path
        if let existing = loaded,
           existing.directoryPath == standardizedPath,
           existing.manifestDigest == manifestDigest {
            return existing
        }

        let started = ContinuousClock.now
        let (config, tokenizer, mlpackageURL, initialCompiledURL) = try ModelsConfiguration.withSecurityScopedAccess(to: libraryURL) {
            let runtimeData = try Self.verifiedJSON("runtime.json", in: modelDirectory)
            let config = try CleanupV3Config.parse(runtimeData)
            let tokenizerData = try Self.verifiedJSON("tokenizer.json", in: modelDirectory)
            let tokenizer = try BpeTokenizer.fromJSON(tokenizerData)

            if config.prefixTokens {
                for token in CleanupV3Config.requiredPrefixTokens {
                    _ = try tokenizer.prefixID(token)
                }
            }

            let pkgURL = modelDirectory.appendingPathComponent("CleanupTaggerV3.mlpackage")
            let compiledURL = try cachedOrCompiledModelURL(
                mlpackageURL: pkgURL,
                manifestDigest: manifestDigest
            )
            return (config, tokenizer, pkgURL, compiledURL)
        }

        let configuration = MLModelConfiguration()
        // Weight-only INT8 ModernBERT/GeGLU gives only 44% fixture agreement on
        // GPU/ANE versus 100% on CPU_ONLY. This is a correctness lock, not a preference.
        configuration.computeUnits = .cpuOnly

        let model: MLModel
        do {
            model = try MLModel(contentsOf: initialCompiledURL, configuration: configuration)
        } catch {
            // Self-heal if a crash or interrupted copy left a corrupt cached .mlmodelc.
            let rebuiltURL = try ModelsConfiguration.withSecurityScopedAccess(to: libraryURL) {
                try cachedOrCompiledModelURL(mlpackageURL: mlpackageURL, manifestDigest: manifestDigest, rebuild: true)
            }
            model = try MLModel(contentsOf: rebuiltURL, configuration: configuration)
        }
        let warmWords = CleanupV3Atoms(CleanupV3Pipeline.warmUpLine).modelWords()
        _ = try CleanupV3Pipeline.scoreWords(
            warmWords,
            tokenizer: tokenizer,
            config: config,
            asr: .parakeet,
            casual: false
        ) { ids in
            try Self.runCoreML(model: model, inputIDs: ids)
        }

        let state = Loaded(
            model: model,
            tokenizer: tokenizer,
            config: config,
            directoryPath: standardizedPath,
            manifestDigest: manifestDigest
        )
        loaded = state
        let elapsedMs = Int(started.duration(to: .now).millisecondsDouble)
        logger.info("Hex cleanup model loaded durationMs=\(elapsedMs, privacy: .public)")
        return state
    }

    func cachedOrCompiledModelURL(mlpackageURL: URL, manifestDigest: String, rebuild: Bool = false) throws -> URL {
        guard manifestDigest == HexCleanupModelSupport.pinnedManifest.manifestDigest else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let fm = FileManager.default
        let digestDir = cacheRoot.appendingPathComponent(manifestDigest, isDirectory: true)
        let destinationURL = digestDir.appendingPathComponent(Self.compiledBundleName, isDirectory: true)

        guard !ModelIntegrityVerifier.hasUnsafePath(destinationURL, under: cacheRoot) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if !rebuild, verifier.matchesCompiledBundle(destinationURL, sourceDigest: manifestDigest) {
            return destinationURL
        }

        let library = mlpackageURL.deletingLastPathComponent().deletingLastPathComponent()
        guard mlpackageURL.lastPathComponent == "CleanupTaggerV3.mlpackage",
              mlpackageURL.deletingLastPathComponent().lastPathComponent == HexCleanupModelSupport.folderName,
              case .verified(let digest) = HexCleanupModelSupport.verify(
                libraryURL: library, forceFullHash: true, verifier: verifier
              ), digest == manifestDigest else { throw CocoaError(.fileReadCorruptFile) }

        try fm.createDirectory(at: digestDir, withIntermediateDirectories: true)
        let tempCompiledURL = try MLModel.compileModel(at: mlpackageURL)
        defer {
            if fm.fileExists(atPath: tempCompiledURL.path) {
                try? fm.removeItem(at: tempCompiledURL)
            }
        }

        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }
        try fm.moveItem(at: tempCompiledURL, to: destinationURL)
        try verifier.recordCompiledBundle(destinationURL, sourceDigest: manifestDigest)
        pruneOldCacheDirectories(keeping: manifestDigest)
        return destinationURL
    }

    private func pruneOldCacheDirectories(keeping activeDigest: String) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: cacheRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for child in children where child.lastPathComponent != activeDigest {
            try? fm.removeItem(at: child)
        }
    }

    private static func runCoreML(model: MLModel, inputIDs: [Int32]) throws -> [[Float]] {
        let count = inputIDs.count
        guard count > 0 else { throw CleanupV3EngineError.emptyInput }

        let ids = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
        let mask = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
        ids.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, strides in
            let step = strides[1]
            for position in 0..<count {
                buffer[position * step] = inputIDs[position]
            }
        }
        mask.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, strides in
            let step = strides[1]
            for position in 0..<count {
                buffer[position * step] = 1
            }
        }

        let input = try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: ids),
            "attention_mask": MLFeatureValue(multiArray: mask),
        ])
        let output = try model.prediction(from: input)

        return try zip(CleanupV3Config.outputs, CleanupV3Config.widths).map { name, width in
            try readHeadFlat(output, name: name, length: count, classes: width)
        }
    }

    private static func readHeadFlat(
        _ output: MLFeatureProvider,
        name: String,
        length: Int,
        classes: Int
    ) throws -> [Float] {
        guard let scores = output.featureValue(for: name)?.multiArrayValue,
              scores.shape.count == 3,
              scores.shape[0].intValue == 1,
              scores.shape[1].intValue == length,
              scores.shape[2].intValue == classes else {
            throw CleanupV3EngineError.badOutputShape(name)
        }
        let rowStride = scores.strides[1].intValue
        let classStride = scores.strides[2].intValue
        var flat = [Float](repeating: 0, count: length * classes)
        if scores.dataType == .float32 {
            scores.withUnsafeBufferPointer(ofType: Float.self) { buffer in
                for row in 0..<length {
                    let dstBase = row * classes
                    let srcBase = row * rowStride
                    for col in 0..<classes {
                        flat[dstBase + col] = buffer[srcBase + col * classStride]
                    }
                }
            }
        } else {
            for row in 0..<length {
                let dstBase = row * classes
                for col in 0..<classes {
                    flat[dstBase + col] = scores[[0, NSNumber(value: row), NSNumber(value: col)]].floatValue
                }
            }
        }
        return flat
    }
}
