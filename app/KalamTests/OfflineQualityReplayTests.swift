import AVFoundation
import KalamTextEngine
import XCTest
@testable import Kalam_test

final class OfflineQualityReplayTests: XCTestCase {
    func testScoringCountsEditsAndMissingEndsIncludingRejectedAudio() {
        let score = ReplayScore("Middle two three!", reference: "One middle two three.")
        XCTAssertEqual(score.words, 4)
        XCTAssertEqual(score.edits, 1)
        XCTAssertFalse(score.first)
        XCTAssertTrue(score.last)
        XCTAssertFalse(score.punctuation)
        let empty = ReplayScore("", reference: "One two")
        XCTAssertEqual(empty.edits, 2)
        XCTAssertFalse(empty.first)
        XCTAssertFalse(empty.last)
        XCTAssertFalse(empty.punctuation)
        XCTAssertEqual(ReplayScore("one two three", reference: "one").edits, 2)
    }

    func testReportUsesCorpusCountsAndSkipsAbsentFormattingTargets() {
        let scores = [
            ReplayScore("at 2:30", reference: "at 2:30"),
            ReplayScore("", reference: "today")
        ]
        XCTAssertEqual(ReplayScore.summary(scores),
            "clips=2 edits=1 words=4 first=1 last=1 punctuation=1 numbers=1/1 dates=0/0 times=1/1")
    }

    func testFormattingScoresCompareWholeSequencesAndExcludeAbsentTargets() {
        let reference = "May 17th at 2:30, room 5."
        let score = ReplayScore("May 17th at 2:30, room 6.", reference: reference)
        XCTAssertEqual(score.dates, true)
        XCTAssertEqual(score.times, true)
        XCTAssertEqual(score.numbers, false)
        XCTAssertEqual(score.edits, 1)
        XCTAssertTrue(score.punctuation)
        let wrong = ReplayScore("June 17th at 2.30, room 5.", reference: reference)
        XCTAssertEqual(wrong.dates, false)
        XCTAssertEqual(wrong.times, false)
        XCTAssertEqual(wrong.numbers, false)
        let plain = ReplayScore("Call tomorrow", reference: "Call tomorrow")
        XCTAssertNil(plain.numbers)
        XCTAssertNil(plain.dates)
        XCTAssertNil(plain.times)
        XCTAssertTrue(plain.punctuation)
    }
}

// Keep only counts and comparisons after scoring a clip.
private struct ReplayScore {
    let words: Int
    let edits: Int
    let first: Bool
    let last: Bool
    let punctuation: Bool
    let numbers: Bool?
    let dates: Bool?
    let times: Bool?

    init(_ text: String, reference: String) {
        let actual = Self.tokens(text)
        let expected = Self.tokens(reference)
        words = expected.count
        edits = Self.distance(actual, expected)
        first = !actual.isEmpty && actual.first == expected.first
        last = !actual.isEmpty && actual.last == expected.last
        punctuation = !actual.isEmpty && text.filter(\.isPunctuation) == reference.filter(\.isPunctuation)

        // Score a category only when the target includes it. Compare every
        // occurrence in order so additional numbers also count as a mismatch.
        func matches(_ pattern: Regex<Substring>) -> Bool? {
            let targets = reference.matches(of: pattern).map(\.output)
            guard !targets.isEmpty else { return nil }
            return targets == text.matches(of: pattern).map(\.output)
        }
        numbers = matches(/\d+(?:[.,:\/-]\d+)*/)
        dates = matches(/\b(?:January|February|March|April|May|June|July|August|September|October|November|December)\s+\d{1,2}(?:st|nd|rd|th)?\b/)
        times = matches(/\b\d{1,2}:\d{2}\b/)
    }

    static func summary(_ scores: [Self]) -> String {
        func hits(_ field: KeyPath<Self, Bool?>) -> String {
            let eligible = scores.compactMap { $0[keyPath: field] }
            return "\(eligible.filter { $0 }.count)/\(eligible.count)"
        }
        return "clips=\(scores.count) edits=\(scores.map(\.edits).reduce(0, +)) words=\(scores.map(\.words).reduce(0, +)) " +
            "first=\(scores.filter(\.first).count) last=\(scores.filter(\.last).count) " +
            "punctuation=\(scores.filter(\.punctuation).count) " +
            "numbers=\(hits(\.numbers)) dates=\(hits(\.dates)) times=\(hits(\.times))"
    }

    static func tokens(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isNumber && !$0.isLetter }
    }

    private static func distance(_ actual: [Substring], _ expected: [Substring]) -> Int {
        var row = Array(0...expected.count)
        for (i, word) in actual.enumerated() {
            var next = [i + 1]
            for (j, target) in expected.enumerated() {
                let substitution = row[j] + (word == target ? 0 : 1)
                next.append(min(substitution, next[j] + 1, row[j + 1] + 1))
            }
            row = next
        }
        return row[expected.count]
    }
}

// MARK: - Local replay

extension OfflineQualityReplayTests {
    private struct Clip: Decodable {
        let wav: String
        let ref: String
        let intended_text: String
    }

    @MainActor
    func testLocalDictationQuality() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["KALAM_QUALITY_CORPUS"] else {
            throw XCTSkip("Set TEST_RUNNER_KALAM_QUALITY_CORPUS to run the local quality comparison")
        }
        let corpus = URL(fileURLWithPath: path, isDirectory: true)
        let models = URL(fileURLWithPath: try XCTUnwrap(env["KALAM_MODEL_LIBRARY"]), isDirectory: true)
        let library = URL(fileURLWithPath: try XCTUnwrap(env["KALAM_HEX_LIBRARY"]), isDirectory: true)
        let manifest = try String(contentsOf: corpus.appendingPathComponent("manifest.jsonl"), encoding: .utf8)
        let clips = try manifest.split(whereSeparator: \.isNewline).map {
            try JSONDecoder().decode(Clip.self, from: Data($0.utf8))
        }
        guard !clips.isEmpty, Set(clips.map(\.wav)).count == clips.count,
              clips.allSatisfy({ $0.wav.wholeMatch(of: /[0-9]+\.wav/) != nil &&
                  !ReplayScore.tokens($0.ref).isEmpty && !ReplayScore.tokens($0.intended_text).isEmpty }) else {
            return XCTFail("Expected unique numeric WAV names and nonempty spoken and written references")
        }

        ASRService.enforceOfflineMode()
        let suite = "QualityReplay.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cache)
        }
        let verifier = ModelIntegrityVerifier(store: ModelIntegrityStore(defaults: defaults))
        let hex = HexCleanupService(cacheRoot: cache, verifier: verifier)
        let service = ASRService(integrityVerifier: verifier)
        let preparation = AudioPreparation()
        for version in [ASRModelVersion.v2, .ultra] {
            var config = ModelsConfiguration.defaults
            config.asrVersion = version
            try config.setModelLibraryURL(models)
            config.save(to: defaults)
            try await service.initialize(using: config)
            var settings = TextCleanupConfiguration.defaults
            settings.hexCleanupEnabled = false
            let deterministic = TranscriptPostProcessor(
                cleanupConfig: settings, dictionaryEngine: .empty, defaults: defaults,
                isEnglishOnlyModel: !version.isMultilingual
            )
            settings.hexCleanupEnabled = true
            let hybrid = TranscriptPostProcessor(
                cleanupConfig: settings, dictionaryEngine: .empty, defaults: defaults,
                isEnglishOnlyModel: !version.isMultilingual, hexCleaner: { text, terms in
                    await hex.clean(text, protectedTerms: terms, libraryURL: library)
                }
            )
            var applied = 0
            var stages = Array(repeating: [ReplayScore](), count: 3)
            for (index, clip) in clips.enumerated() {
                let samples = try Self.read(corpus.appendingPathComponent(clip.wav))
                var prepared = await preparation.prepare(samples: consume samples, padMs: 300)
                defer { prepared?.samples.secureZero() }
                let audio = prepared?.samples ?? []
                let raw = audio.isEmpty ? nil : try await service.transcribe(samples: consume audio, using: config)
                let input = raw?.text ?? ""
                let timings = raw?.timings ?? []
                let plain = await deterministic.processOffMain(input, timings: timings)
                let cleaned = await hybrid.processOffMain(input, timings: timings)
                if cleaned.stats.hexCleanupApplied { applied += 1 }
                for (stage, text) in [input, plain.text, cleaned.text].enumerated() {
                    let score = ReplayScore(text, reference: stage == 0 ? clip.ref : clip.intended_text)
                    stages[stage].append(score)
                    let flags = [score.first, score.last, score.punctuation].map { $0 ? 1 : 0 }
                    let formats = [score.numbers, score.dates, score.times].map { $0.map { $0 ? 1 : 0 } ?? -1 }
                    let counts = [index, stage, score.words, score.edits] + flags + formats
                    print("Quality \(version.rawValue) " + counts.map(String.init).joined(separator: ","))
                }
            }
            for (stage, scores) in stages.enumerated() {
                print("Quality \(version.rawValue) stage=\(stage) \(ReplayScore.summary(scores))")
            }
            print("Quality \(version.rawValue) clips=\(clips.count) hexApplied=\(applied)")
            XCTAssertGreaterThan(applied, 0, "No real Hex results. Check the local cleanup-v3 library.")
        }
    }

    private static func read(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
              file.length > 0, let frames = AVAudioFrameCount(exactly: file.length) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        defer { channel.update(repeating: 0, count: Int(frames)) }
        try file.read(into: buffer)
        guard buffer.frameLength == frames else { throw CocoaError(.fileReadCorruptFile) }
        return Array(UnsafeBufferPointer(start: channel, count: Int(frames)))
    }
}
