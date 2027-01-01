import Foundation
import KalamTextEngine
import XCTest
@testable import Kalam_test

/// End-to-end validation against the real `HexCleanupTagger-3-macos.zip` Core ML model when
/// `KALAM_HEX_MODEL_ZIP` points to the archive (auto-skips on CI / machines without the env var).
final class HexRealModelValidationTests: XCTestCase {
    private func locateRealArchive() -> URL? {
        guard let path = ProcessInfo.processInfo.environment["KALAM_HEX_MODEL_ZIP"],
              !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    func testRealCoreMLModelPinnedVerificationCachingAndHybridQuality() async throws {
        guard let zipURL = locateRealArchive() else {
            throw XCTSkip("Local HexCleanupTagger-3-macos.zip archive not present.")
        }
        try requireNemoTextProcessing()

        let fm = FileManager.default
        let libraryDir = fm.temporaryDirectory.appendingPathComponent("hex-real-lib-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = fm.temporaryDirectory.appendingPathComponent("hex-real-cache-\(UUID().uuidString)", isDirectory: true)
        let suite = "HexRealModelValidationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try fm.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: libraryDir)
            try? fm.removeItem(at: cacheDir)
            defaults.removePersistentDomain(forName: suite)
        }

        // Unpack the verified archive into our temporary model library.
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-q", zipURL.path, "-d", libraryDir.path]
        try unzip.run()
        unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0, "Failed to unzip Hex model archive")

        let verifier = ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults))
        let status = HexCleanupModelSupport.verify(libraryURL: libraryDir, forceFullHash: true, verifier: verifier)
        guard case .verified(let digest) = status else {
            return XCTFail("Pinned 5-file manifest failed against official archive: \(status)")
        }

        let service = HexCleanupService(cacheRoot: cacheDir, verifier: verifier)
        let config = TextCleanupConfiguration.load(from: defaults)

        // 1. Cold load + cache compiled .mlmodelc inside cacheDir (never leaks temp dir).
        let first = await service.clean("Um, hello there.", protectedTerms: [], libraryURL: libraryDir)
        XCTAssertEqual(first, "Hello there.")
        let cachedCompiled = cacheDir
            .appendingPathComponent(digest, isDirectory: true)
            .appendingPathComponent("CleanupTaggerV3.mlmodelc", isDirectory: true)
        XCTAssertTrue(fm.fileExists(atPath: cachedCompiled.path), "Expected cached .mlmodelc in cacheRoot")

        // 2. Second actor instance reuses cached .mlmodelc without recompiling.
        let warmService = HexCleanupService(cacheRoot: cacheDir, verifier: verifier)
        let warmed = await warmService.clean("Um, I think we should ship tomorrow.", protectedTerms: [], libraryURL: libraryDir)
        XCTAssertEqual(warmed, "I think we should ship tomorrow.")

        // 3. Full hybrid pipeline through TranscriptPostProcessor (default .parakeet mode when punctuation is on).
        let hybridProcessor = TranscriptPostProcessor(
            cleanupConfig: config,
            dictionaryEngine: .empty,
            defaults: defaults,
            isEnglishOnlyModel: false,
            hexAsrMode: .parakeet,
            libraryURL: libraryDir,
            hexCleaner: { text, terms in
                await warmService.clean(text, asr: .parakeet, protectedTerms: terms, libraryURL: libraryDir)
            }
        )

        // 3a. Currency single-ITN (no ValidationGate false reject).
        let money = await hybridProcessor.processOffMain("That costs five dollars and fifty cents.")
        XCTAssertTrue(money.stats.hexCleanupApplied)
        XCTAssertFalse(money.gateRawFallback)
        XCTAssertEqual(money.text, "That costs $5.50.")

        // 3b. German "um" preserved.
        let german = "Hallo, wir sollten das Meeting morgen um drei Uhr nachmittags planen."
        let germanOut = await hybridProcessor.processOffMain(german)
        XCTAssertFalse(germanOut.stats.hexCleanupApplied)
        XCTAssertTrue(germanOut.text.contains(" um "))

        // 3c. Hybrid backtrack + filler + numbered list golden case.
        let listOut = await hybridProcessor.processOffMain("um I think we should scratch that we must ship one logs two bugs")
        XCTAssertFalse(listOut.gateRawFallback)
        XCTAssertEqual(listOut.text, "We must ship:\n1. logs\n2. bugs")

        // 3d. Warm latency check (< 50 ms).
        let started = ContinuousClock.now
        let latencyOut = await hybridProcessor.processOffMain("Um, so I think we should, uh, ship the release tomorrow morning.")
        let elapsedMs = started.duration(to: .now).millisecondsDouble
        XCTAssertFalse(latencyOut.gateRawFallback)
        XCTAssertEqual(latencyOut.text, "So, I think we should ship the release tomorrow morning.")
        XCTAssertLessThan(elapsedMs, 50.0, "Warm hybrid Hex latency exceeded 50 ms: \(elapsedMs)")

        // 3e. Default re-punctuation with Hex (.parakeet mode, punctuation = true).
        let repunctProcessor = TranscriptPostProcessor(
            cleanupConfig: config,
            dictionaryEngine: .empty,
            defaults: defaults,
            isEnglishOnlyModel: true,
            hexAsrMode: .parakeet,
            libraryURL: libraryDir,
            hexCleaner: { text, terms in
                await warmService.clean(text, asr: .parakeet, protectedTerms: terms, libraryURL: libraryDir)
            }
        )
        let repunctCases: [(String, String)] = [
            ("In 2024, sales grew.", "In 2024, sales grew."),
            ("The build is ready. We can ship it.", "The build is ready. We can ship it."),
            ("We need QA, API, and README updates. We can start today.",
             "We need QA, API, and README updates. We can start today."),
            (
                "I still see the same blurry pioneer town photo. Is there a caching issue or did you miss. Updating it.",
                "I still see the same blurry pioneer town photo. Is there a caching issue or did you miss updating it?"
            ),
            (
                "Can we ship this today? With the new screens?",
                "Can we ship this today with the new screens?"
            ),
            (
                "Is there something going on with our hex cleanup model? Or some other model?",
                "Is there something going on with our hex cleanup model or some other model?"
            ),
            (
                "Did you check the logs? I think so.",
                "Did you check the logs? I think so."
            ),
            (
                "That costs $5.50. Should we refund it.",
                "That costs $5.50. Should we refund it?"
            ),
        ]
        for (raw, expected) in repunctCases {
            let out = await repunctProcessor.processOffMain(raw)
            XCTAssertFalse(out.gateRawFallback, "Unexpected ValidationGate fallback for: \(raw)")
            XCTAssertEqual(out.text, expected)
        }

        // 3f. Escape hatch: punctuation = false routes to .qwen3 and preserves ASR punctuation verbatim.
        var noPunctConfig = config
        noPunctConfig.punctuation = false
        let preservePunctProcessor = TranscriptPostProcessor(
            cleanupConfig: noPunctConfig,
            dictionaryEngine: .empty,
            defaults: defaults,
            isEnglishOnlyModel: true,
            hexAsrMode: .qwen3,
            libraryURL: libraryDir,
            hexCleaner: { text, terms in
                await warmService.clean(text, asr: .qwen3, protectedTerms: terms, libraryURL: libraryDir)
            }
        )
        let preserved = await preservePunctProcessor.processOffMain(
            "I still see the same blurry pioneer town photo. Is there a caching issue or did you miss. Updating it."
        )
        XCTAssertFalse(preserved.gateRawFallback)
        // Hex .qwen3 locks ASR's period; with punctuation = false neither HexRepunctuationPreparer
        // nor EnglishSentencePolish runs, so "miss." stays intact (Hex still applies its casing head).
        XCTAssertEqual(
            preserved.text,
            "I still see the same blurry pioneer town photo. Is there a caching issue or did you miss. updating it."
        )

        // 4. Tampering 1 byte blocks loading and fails open cleanly.
        let modelFile = HexCleanupModelSupport.directory(in: libraryDir).appendingPathComponent("runtime.json")
        var runtimeData = try Data(contentsOf: modelFile)
        runtimeData.append(0x20)
        try runtimeData.write(to: modelFile)
        let tamperedOut = await warmService.clean("Um, hello there.", protectedTerms: [], libraryURL: libraryDir)
        XCTAssertNil(tamperedOut, "Tampered model must be refused before loading Core ML")
    }
}
