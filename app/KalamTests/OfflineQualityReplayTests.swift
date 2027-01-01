import AVFoundation
import KalamTextEngine
import XCTest
@testable import Kalam_test

final class OfflineQualityReplayTests: XCTestCase {
    func testCommaPlacementFollowsAlignedWordsRatherThanCommaTotals() {
        let moved = ReplayScore("Let's eat Grandma, now.", reference: "Let's eat, Grandma now.")
        XCTAssertTrue(moved.punctuation)
        XCTAssertTrue(ReplayScore.summary([moved]).contains("commas=0/1/1"))
        let inserted = ReplayScore("Well then, buy 1,000 apples.", reference: "Then, buy 1,000 apples.")
        XCTAssertEqual(inserted.edits, 1)
        XCTAssertTrue(ReplayScore.summary([inserted]).contains("commas=1/1/1"))
        let extra = ReplayScore("One, two, three.", reference: "One two three.")
        let missing = ReplayScore("", reference: "Yes, please.")
        XCTAssertTrue(ReplayScore.summary([moved, inserted, extra, missing]).contains("commas=1/4/3"))
    }

    func testCommaAfterClosingDelimitersBelongsToTheLastWord() {
        for phrase in ["“wait”, please", "\"wait\", please", "(wait), please", "[wait], please",
                       "‘wait’, please", "«wait», please", "(“wait”), please", "“wait,” please"] {
            let score = ReplayScore(phrase, reference: phrase)
            XCTAssertEqual(score.commas.matched, 1)
            XCTAssertEqual(score.commas.produced, 1)
            XCTAssertEqual(score.commas.expected, 1)
        }
        XCTAssertEqual(ReplayScore("“wait”, please", reference: "wait, please").commas.matched, 1)
        XCTAssertEqual(ReplayScore("wait, please", reference: "(wait), please").commas.matched, 1)
        XCTAssertEqual(ReplayScore("(wait) please,", reference: "(wait), please").commas.matched, 0)
        XCTAssertEqual(ReplayScore("wait , please", reference: "wait, please").commas.matched, 0)
        XCTAssertEqual(ReplayScore("1,200", reference: "1,200").commas.produced, 0)
    }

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
            "clips=2 edits=1 words=4 first=1 last=1 punctuation=1 numbers=1/1 dates=0/0 times=1/1 commas=0/0/0")
    }

    func testFormattingDiagnosticsPreserveStrictFailuresAndSeparatePresentation() {
        let ref = "May 17th at 2:30, budget 1,200."
        let variant = ReplayScore("may 17 at 02:30, budget 1200.", reference: ref)
        XCTAssertEqual(variant.numbers, false)
        XCTAssertEqual(variant.dates, false)
        XCTAssertEqual(variant.times, false)
        XCTAssertEqual(variant.numericAgreement, true)
        XCTAssertEqual(variant.dateAgreement, true)
        XCTAssertEqual(variant.clockAgreement, true)
        let wrong = ReplayScore("May 18 at 2:03, budget 12.00.", reference: ref)
        XCTAssertEqual(wrong.numericAgreement, false)
        XCTAssertEqual(wrong.dateAgreement, false)
        XCTAssertEqual(wrong.clockAgreement, false)
        XCTAssertEqual(ReplayScore("ID 007", reference: "ID 7").numericAgreement, false)
        XCTAssertEqual(ReplayScore("1,23", reference: "123").numericAgreement, false)
        XCTAssertEqual(ReplayScore("1:45 and 2:30", reference: "2:30").clockAgreement, false)
        XCTAssertNil(ReplayScore("02:30", reference: "no target").clockAgreement)
    }

    func testPresentationComparisonKeepsExplicitValueQualifiers() {
        for changed in ["5", "+5", "£5", "5%"] {
            XCTAssertEqual(ReplayScore(changed, reference: "-5").numericAgreement, false)
        }
        XCTAssertEqual(ReplayScore("−5", reference: "-5").numericAgreement, true)
        XCTAssertEqual(ReplayScore("£5", reference: "$5").numericAgreement, false)
        XCTAssertEqual(ReplayScore("5", reference: "5%").numericAgreement, false)
        XCTAssertEqual(ReplayScore("$ 1,000", reference: "$1000").numericAgreement, true)
        XCTAssertEqual(ReplayScore("02:10 P.M.", reference: "2:10pm").clockAgreement, true)
        XCTAssertEqual(ReplayScore("2:10 am", reference: "2:10 p.m.").clockAgreement, false)
        XCTAssertEqual(ReplayScore("2:10", reference: "2:10 pm").clockAgreement, false)
        XCTAssertEqual(ReplayScore("July 4th, 2027", reference: "july 04 2027").dateAgreement, true)
        XCTAssertEqual(ReplayScore("July 4, 2026", reference: "July 4, 2027").dateAgreement, false)
        XCTAssertEqual(ReplayScore("July 4", reference: "July 4, 2027").dateAgreement, false)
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
    let commas: (matched: Int, produced: Int, expected: Int)
    let numbers: Bool?
    let dates: Bool?
    let times: Bool?
    let numericAgreement: Bool?
    let dateAgreement: Bool?
    let clockAgreement: Bool?

    // Compare presentation variants separately. Keep IDs, decimals, minute
    // digits and the order and multiplicity of all values intact.
    private static func presentation(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "−", with: "-")
            .replacing(/(\p{Sc})\h+(?=\d)/) { String($0.1) }
            .replacing(/\b(\d{1,2}:\d{2})\h*([ap])\.?m\b\.?/) { "\($0.1) \($0.2)m" }
            .replacing(/\b0([1-9]:[0-5]\d)\b/) { String($0.1) }
            .replacing(/\b[1-9]\d{0,2}(?:,\d{3})+\b(?!,\d)/) {
                $0.output.replacingOccurrences(of: ",", with: "")
            }
            .replacing(/\b(january|february|march|april|may|june|july|august|september|october|november|december)\s+0?(\d{1,2})(?:st|nd|rd|th)?\b(?:,?\h+(\d{4})\b)?/) {
                "\($0.1) \($0.2)" + ($0.3.map { " \($0)" } ?? "")
            }
    }

    init(_ text: String, reference: String) {
        let actual = Self.tokens(text)
        let expected = Self.tokens(reference)
        words = expected.count
        let alignment = Self.align(actual, expected)
        edits = alignment.edits
        commas = (alignment.matches, Self.commaCount(text), Self.commaCount(reference))
        first = !actual.isEmpty && actual.first == expected.first
        last = !actual.isEmpty && actual.last == expected.last
        punctuation = !actual.isEmpty && text.filter(\.isPunctuation) == reference.filter(\.isPunctuation)

        // Score a category only when the target includes it. Compare every
        // occurrence in order so additional numbers also count as a mismatch.
        func matches(_ pattern: Regex<Substring>, in text: String, against reference: String) -> Bool? {
            let targets = reference.matches(of: pattern).map(\.output)
            guard !targets.isEmpty else { return nil }
            return targets == text.matches(of: pattern).map(\.output)
        }
        let numeric = /\d+(?:[.,:\/-]\d+)*/
        let date = /\b(?:January|February|March|April|May|June|July|August|September|October|November|December)\s+\d{1,2}(?:st|nd|rd|th)?\b/
        let clock = /\b\d{1,2}:\d{2}\b/
        numbers = matches(numeric, in: text, against: reference)
        dates = matches(date, in: text, against: reference)
        times = matches(clock, in: text, against: reference)
        let output = Self.presentation(text)
        let target = Self.presentation(reference)
        let value = /[+-]?\p{Sc}?\d+(?:[.,:\/-]\d+)*%?/
        let calendar = /\b(?:january|february|march|april|may|june|july|august|september|october|november|december) \d{1,2}\b(?: \d{4}\b)?/
        let time = /\b\d{1,2}:\d{2}\b(?: [ap]m\b)?/
        numericAgreement = matches(value, in: output, against: target)
        dateAgreement = matches(calendar, in: output, against: target)
        clockAgreement = matches(time, in: output, against: target)
    }

    static func summary(_ scores: [Self]) -> String {
        func hits(_ field: KeyPath<Self, Bool?>) -> String {
            let eligible = scores.compactMap { $0[keyPath: field] }
            return "\(eligible.filter { $0 }.count)/\(eligible.count)"
        }
        let totals = scores.reduce(into: (0, 0, 0)) { sum, score in
            sum.0 += score.commas.matched
            sum.1 += score.commas.produced
            sum.2 += score.commas.expected
        }
        return "clips=\(scores.count) edits=\(scores.map(\.edits).reduce(0, +)) words=\(scores.map(\.words).reduce(0, +)) " +
            "first=\(scores.filter(\.first).count) last=\(scores.filter(\.last).count) " +
            "punctuation=\(scores.filter(\.punctuation).count) " +
            "numbers=\(hits(\.numbers)) dates=\(hits(\.dates)) times=\(hits(\.times)) " +
            "commas=\(totals.0)/\(totals.1)/\(totals.2)"
    }

    static func tokens(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isNumber && !$0.isLetter }
    }

    // A comma inside a number is formatting, not a clause boundary.
    private static func isComma(in text: String, at index: String.Index) -> Bool {
        guard index < text.endIndex, text[index] == "," else { return false }
        let next = text.index(after: index)
        return index == text.startIndex || next == text.endIndex ||
            !text[text.index(before: index)].isNumber || !text[next].isNumber
    }

    private static func commaCount(_ text: String) -> Int {
        text.indices.count { isComma(in: text, at: $0) }
    }

    // The comma may follow closing delimiters, including nested ones.
    // Stay on the same word so punctuation cannot migrate across whitespace.
    private static func followedByComma(_ word: Substring) -> Bool {
        let text = word.base
        var index = word.endIndex
        while index < text.endIndex, "\"'”’»)]}".contains(text[index]) {
            text.formIndex(after: &index)
        }
        return isComma(in: text, at: index)
    }

    private struct Alignment {
        var edits: Int
        var matches = 0
    }

    // Score a comma only after the same aligned word. Resolve equal-cost paths
    // in favor of the diagonal so punctuation cannot influence word alignment.
    private static func align(_ actual: [Substring], _ expected: [Substring]) -> Alignment {
        let targets = expected.map(followedByComma)
        var row = (0...expected.count).map { Alignment(edits: $0) }
        for (i, word) in actual.enumerated() {
            let comma = followedByComma(word)
            var next = [Alignment(edits: i + 1)]
            for (j, target) in expected.enumerated() {
                let equal = word == target
                var best = row[j]
                if !equal { best.edits += 1 }
                if equal && comma && targets[j] { best.matches += 1 }
                let gap = next[j].edits <= row[j + 1].edits ? next[j] : row[j + 1]
                if gap.edits + 1 < best.edits {
                    best = gap
                    best.edits += 1
                }
                next.append(best)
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
                    let written = stage == 0 ? ReplayScore(text, reference: clip.intended_text) : score
                    let agreement = [written.numericAgreement, written.dateAgreement, written.clockAgreement]
                        .map { $0.map { $0 ? 1 : 0 } ?? -1 }
                    print("Formatting \(version.rawValue) \(([index, stage] + agreement).map(String.init).joined(separator: ","))")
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
