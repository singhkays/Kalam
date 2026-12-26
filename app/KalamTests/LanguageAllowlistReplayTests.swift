import AVFoundation
import XCTest
@preconcurrency import FluidAudio
import KalamTextEngine
@testable import Kalam_test

/// Run docs/experiments/language-allowlist/fixtures.py first. Only counts leave the test.
final class LanguageAllowlistReplayTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/tmp/kalam23-replay")

    private func makeManager() async throws -> AsrManager {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let library = ProcessInfo.processInfo.environment["KALAM_MODEL_LIBRARY"]
            .map { URL(fileURLWithPath: $0) } ?? repo.appendingPathComponent("Models")
        let dir = ASRModelVersion.ultra.directory(in: library)
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("en.wav").path),
              AsrModels.modelsExist(at: dir, version: .ultra) else {
            throw XCTSkip("Requires local Ultra model and synthetic language fixtures")
        }
        guard ModelHub.offlineMode else { throw Kalam_test.ASRError.notInitialized }
        let models = try await AsrModels.load(from: dir, version: .ultra)
        return AsrManager(config: .default, models: models)
    }

    func testFinalSigma() async throws {
        let manager = try await makeManager()
        // Zero-based word positions in the Greek synthesis scripts.
        let controls: [String: [Int]] = ["sigma_neuter": [], "sigma_object": [], "sigma_next": [],
                                         "sigma_noun": [1, 4], "sigma_plural": [2], "sigma_end": [3]]
        let preparation = AudioPreparation()
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("sigma_end.wav").path) else {
            throw XCTSkip("Regenerate the Greek final sigma fixtures")
        }
        var rows = ["fixture,expected,raw,restored,prepared,positionsMatch"]
        for name in controls.keys.sorted() + ["el", "mixed_el", "reverse_el", "interior_el", "continuous_el", "first_el", "last_el", "innerLocal_el", "joinedLocal_el"] {
            let file = try AVAudioFile(forReading: root.appendingPathComponent(name + ".wav"))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            let data = try XCTUnwrap(buffer.floatChannelData?[0])
            let count = Int(buffer.frameLength)
            var samples = Array(UnsafeBufferPointer(start: data, count: count))
            defer { samples.secureZero(); data.update(repeating: 0, count: count) }
            let output = try await ASRService.decode(samples, with: manager, version: .ultra)
            let raw = try await ASRService.decode(samples, with: manager, version: nil)
            guard var audio = await preparation.prepare(samples: samples, padMs: 300) else {
                return XCTFail("Cancelled preparation")
            }
            defer { audio.samples.secureZero() }
            let prepared = try await ASRService.decode(audio.samples, with: manager, version: .ultra)
            func positions(_ result: ASRTranscript) -> [Int] {
                let words = result.text.split(whereSeparator: { !$0.isLetter }).filter {
                    $0.range(of: #"\p{Greek}"#, options: .regularExpression) != nil
                }
                return words.indices.filter { words[$0].last == "ς" }
            }
            let expected = controls[name] ?? (["interior_el", "continuous_el"].contains(name)
                ? [1, 4, 7, 14, 17, 20] : [1, 4, 7])
            let direct = positions(output)
            let normalized = positions(prepared)
            XCTAssertTrue(output.text.range(of: #"\p{Greek}"#, options: .regularExpression) != nil, name)
            XCTAssertEqual(direct, expected, name)
            XCTAssertEqual(normalized, expected, name)
            if expected.isEmpty { XCTAssertTrue(output.text.utf8.elementsEqual(raw.text.utf8), name) }
            rows.append("\(name),\(expected.count),\(positions(raw).count),\(direct.count),\(normalized.count),\(direct == expected && normalized == expected ? 1 : 0)")
        }
        try rows.joined(separator: "\n").write(to: root.appendingPathComponent("sigma.csv"), atomically: true, encoding: .utf8)
    }

    func testInteriorAndContinuousSwitches() async throws {
        let manager = try await makeManager()
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("interior_ru.wav").path) else {
            throw XCTSkip("Regenerate the expanded offline fixtures")
        }
        func words(_ text: String) -> [String] {
            text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        }
        let preparation = AudioPreparation()
        var references = [String: [String]]()
        var rows = ["fixture,seconds,first,last,gapStart,gapEnd,firstLatin,expectedWords,firstWords,firstComplete,firstExactWords,recoveredComplete,exactWords,preparedComplete,preparedExactWords"]
        let languages = ["ru", "el", "uk", "fr"]
        let cases = ["interior", "continuous", "first", "last", "innerLocal", "joinedLocal"]
        for name in ["en"] + languages + languages.flatMap({ code in cases.map { $0 + "_" + code } }) {
            let file = try AVAudioFile(forReading: root.appendingPathComponent(name + ".wav"))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                       frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            let data = try XCTUnwrap(buffer.floatChannelData?[0])
            let count = Int(buffer.frameLength)
            var samples = Array(UnsafeBufferPointer(start: data, count: count))
            defer { samples.secureZero(); data.update(repeating: 0, count: count) }
            let output = try await ASRService.decode(samples, with: manager, version: .ultra)
            let parts = name.split(separator: "_")
            let actual = words(output.text)
            guard parts.count == 2 else {
                XCTAssertFalse(actual.isEmpty)
                if name == "el" {
                    XCTAssertTrue(actual == words("Καλημέρα σας. Σήμερα ο καιρός είναι πολύ καλός και θα πάμε στο πάρκο."))
                }
                references[name] = actual
                continue
            }
            let en = try XCTUnwrap(references["en"])
            let local = try XCTUnwrap(references[String(parts[1])])
            let localInside = parts[0] == "innerLocal" || parts[0] == "joinedLocal"
            let expected = localInside ? en + local + en : (parts[0] == "first" ? [] : local) + en + (parts[0] == "last" ? [] : local)
            let first = try await ASRService.decode(samples, with: manager, version: nil)
            let ts = first.timings
            let gap = zip(ts, ts.dropFirst()).max { a, b in a.1.start - a.0.end < b.1.start - b.0.end }
            let latin = first.text.filter { $0.isLatinReplayLetter }.count
            guard var audio = await preparation.prepare(samples: samples, padMs: 300) else {
                return XCTFail("Cancelled preparation")
            }
            defer { audio.samples.secureZero() }
            let prepared = try await ASRService.decode(audio.samples, with: manager, version: .ultra)
            let preparedWords = words(prepared.text)
            let offsets = localInside ? [0, en.count + local.count] : [parts[0] == "first" ? 0 : local.count]
            func complete(_ tokens: [String]) -> Bool {
                tokens.count == expected.count && offsets.allSatisfy {
                    tokens.dropFirst($0).prefix(en.count).elementsEqual(en)
                }
            }
            let intact = complete(words(first.text))
            // Preserve correct first passes. A complete but misspelled result must
            // now match the independent decodes, including both Greek turns.
            if words(first.text) == expected {
                XCTAssertTrue(output.text.utf8.elementsEqual(first.text.utf8), name)
            }
            XCTAssertTrue(actual == expected, name)
            XCTAssertTrue(preparedWords == expected, name)
            if name == "interior_el" {
                let source = words("Καλημέρα σας. Σήμερα ο καιρός είναι πολύ καλός και θα πάμε στο πάρκο.")
                XCTAssertTrue(actual.prefix(source.count).elementsEqual(source))
                XCTAssertTrue(actual.suffix(source.count).elementsEqual(source))
                XCTAssertTrue(preparedWords.prefix(source.count).elementsEqual(source))
                XCTAssertTrue(preparedWords.suffix(source.count).elementsEqual(source))
                XCTAssertTrue(zip(first.timings, output.timings).allSatisfy {
                    $0.start == $1.start && $0.end == $1.end
                })
                XCTAssertEqual(first.timings.count, output.timings.count)
            }
            rows.append("\(name),\(Double(count)/16000),\(ts.first?.start ?? -1),\(ts.last?.end ?? -1),\(gap?.0.end ?? -1),\(gap?.1.start ?? -1),\(latin),\(expected.count),\(words(first.text).count),\(intact ? 1 : 0),\(words(first.text) == expected ? 1 : 0),\(complete(actual) ? 1 : 0),\(actual == expected ? 1 : 0),\(complete(preparedWords) ? 1 : 0),\(preparedWords == expected ? 1 : 0)")
        }
        try rows.joined(separator: "\n").write(to: root.appendingPathComponent("switches.csv"),
                                               atomically: true, encoding: .utf8)
    }

    func testUltraScriptFiltering() async throws {
        let manager = try await makeManager()
        let preparation = AudioPreparation()
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func processor(_ languages: [String]) -> TranscriptPostProcessor {
            defaults.set(languages, forKey: ASRModelVersion.ultraLanguagesKey)
            return TranscriptPostProcessor(cleanupConfig: .defaults,
                dictionaryEngine: ReplacementCompiler.compile(entries: []), defaults: defaults, modelVersion: .ultra)
        }
        let auto = processor([])
        let english = processor(["English"])
        let languages = ["ru": "Russian", "uk": "Ukrainian", "el": "Greek", "fr": "French"]
        var names = ["en", "short", "digit"] + languages.keys.sorted().flatMap { [$0, "mixed_" + $0] }
        names += languages.keys.sorted().map { "reverse_" + $0 }
        names += (0..<160).map { "noise_partial_\($0)" }
        for name in ["en", "short", "digit"] {
            for seed in 0..<4 {
                for db in [10, 5, 0, -5, -10, -15] { names.append("noise_\(name)_\(seed)_\(db)") }
            }
        }
        var diagnostics = ["fixture,seconds,first,last,tokenLatin,tokenCount"]
        var standalone: [String: String] = [:]
        var noisyHits = 0
        var rows = ["fixture,rawLetters,autoOther,englishOther,allowedChanged,latinChanged,expectedScript,rawLatin,autoGreek,autoCyrillic,englishEmpty,onlyPunctuation"]
        for name in names {
            let file = try AVAudioFile(forReading: root.appendingPathComponent(name + ".wav"))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                       frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            let data = try XCTUnwrap(buffer.floatChannelData?[0])
            let count = Int(buffer.frameLength)
            var samples = Array(UnsafeBufferPointer(start: data, count: count))
            defer { samples.secureZero(); data.update(repeating: 0, count: count) }
            let recovered = try await ASRService.decode(samples, with: manager, version: .ultra)
            let raw = recovered.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let baseline = auto.process(raw).text
            let restricted = english.process(raw).text
            let code = name.replacingOccurrences(of: "mixed_", with: "").replacingOccurrences(of: "reverse_", with: "")
            let selected = languages[code].map { processor(["English", $0]) } ?? english
            let allowed = selected.process(raw).text
            func latin(_ text: String) -> String {
                String(text.filter { $0.isLetter && $0.isLatinReplayLetter })
            }
            func other(_ text: String) -> Int { text.filter(\.isLetter).count - latin(text).count }
            let expected = code == "el" ? #"\p{Greek}"# : ["ru", "uk"].contains(code) ? #"\p{Cyrillic}"# : #"\p{Latin}"#
            let matched = baseline.range(of: expected, options: .regularExpression) != nil
            let changed = baseline.utf8.elementsEqual(allowed.utf8) ? 0 : 1
            let latinChanged = latin(baseline) == latin(restricted) ? 0 : 1
            let greek = baseline.filter { String($0).range(of: #"\p{Greek}"#, options: .regularExpression) != nil }.count
            let cyrillic = baseline.filter { String($0).range(of: #"\p{Cyrillic}"#, options: .regularExpression) != nil }.count
            let punctuationOnly = !restricted.isEmpty && restricted.allSatisfy { $0.isPunctuation || $0.isWhitespace }
            rows.append("\(name),\(raw.filter(\.isLetter).count),\(other(baseline)),\(other(restricted)),\(changed),\(latinChanged),\(matched ? 1 : 0),\(latin(raw).count),\(greek),\(cyrillic),\(restricted.isEmpty ? 1 : 0),\(punctuationOnly ? 1 : 0)")
            XCTAssertEqual(other(restricted), 0, name)
            if other(raw) > 0 && latin(raw).isEmpty &&
                raw.allSatisfy({ $0.isLetter || $0.isWhitespace || $0.isPunctuation }) {
                XCTAssertTrue(restricted.isEmpty, name)
            }
            if name.hasPrefix("noise_") {
                if other(baseline) > 0 { noisyHits += 1 }
                else { XCTAssertEqual(changed, 0, name) }
                XCTAssertEqual(latinChanged, 0, name)
            } else {
                XCTAssertTrue(matched, name)
                XCTAssertEqual(changed, 0, name)
                if code != name {
                    var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
                    let firstPass = try await manager.transcribe(samples, decoderState: &state)
                    let tokens = firstPass.tokenTimings ?? []
                    let pieces = tokens.map(\.token).joined()
                    diagnostics.append("\(name),\(Double(count)/16000),\(tokens.first?.startTime ?? -1),\(tokens.last?.endTime ?? -1),\(latin(pieces).count),\(tokens.count)")
                    let reference = try XCTUnwrap(standalone["en"])
                    let local = try XCTUnwrap(standalone[code])
                    let ordered = name.hasPrefix("mixed_") ? reference + " " + local : local + " " + reference
                    func letters(_ text: String) -> [String] {
                        text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
                    }
                    XCTAssertTrue(letters(raw) == letters(ordered), name)
                    XCTAssertTrue(letters(allowed) == letters(ordered), name)
                    guard var audio = await preparation.prepare(samples: samples, padMs: 300) else {
                        return XCTFail("Cancelled preparation")
                    }
                    defer { audio.samples.secureZero() }
                    let final = try await ASRService.decode(audio.samples, with: manager, version: .ultra)
                    let output = selected.process(final.text, timings: final.timings)
                    XCTAssertTrue(letters(output.text) == letters(ordered), name)
                }
                if code == name { standalone[code] = raw }
            }
        }
        // Use actual independently decoded segments so mixed-script preservation
        // cannot pass vacuously when the recognizer omits one of the languages.
        for (code, language) in languages {
            let en = try XCTUnwrap(standalone["en"])
            let local = try XCTUnwrap(standalone[code])
            for pair in [[en, local], [local, en]] {
                let input = TranscriptInput(chunks: pair.map { (text: $0, timings: []) })
                let baseline = await auto.processOffMain(input).text
                let selected = processor(["English", language])
                let allowed = await selected.processOffMain(input).text
                XCTAssertTrue(baseline.utf8.elementsEqual(allowed.utf8), code)
                XCTAssertTrue(allowed.contains(where: \.isLatinReplayLetter), code)
                if code != "fr" {
                    XCTAssertTrue(allowed.contains { $0.isLetter && !$0.isLatinReplayLetter }, code)
                } else {
                    XCTAssertGreaterThan(allowed.count, max(en.count, local.count))
                }
            }
        }
        try diagnostics.joined(separator: "\n").write(to: root.appendingPathComponent("diagnostics.csv"),
                                                      atomically: true, encoding: .utf8)
        try rows.joined(separator: "\n").write(to: root.appendingPathComponent("counts.csv"),
                                               atomically: true, encoding: .utf8)
        try XCTSkipIf(noisyHits == 0, "No noisy baseline produced a non-Latin letter on this model")
    }
}

private extension Character {
    var isLatinReplayLetter: Bool {
        String(self).range(of: #"\p{Latin}"#, options: .regularExpression) != nil
    }
}
