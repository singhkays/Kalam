import Foundation
import NaturalLanguage

public struct TextCleanupStats: Equatable, Sendable {
    public var fillerRemovals: Int = 0
    public var backtrackEdits: Int = 0
    public var listItemsFormatted: Int = 0
    public var punctuationEdits: Int = 0
    /// Subset of punctuationEdits.
    public var sentenceBoundaryEdits: Int = 0
    public var properNounEdits: Int = 0

    public var durationMs: Double = 0

    public var hexCleanupApplied: Bool = false

    public var totalEdits: Int {
        fillerRemovals + backtrackEdits + listItemsFormatted + punctuationEdits + properNounEdits
    }

    public init() {}
}

public struct TextCleanupResult: Sendable {
    public var text: String
    public var stats: TextCleanupStats

    public init(text: String, stats: TextCleanupStats) {
        self.text = text
        self.stats = stats
    }
}

public struct TextCleanupEngine: Sendable {
    public var repairSentenceBoundaries = false
    /// Also consider English infinitive fragments and dangling-word periods when boundary repair is enabled.
    public var linguisticPolish = false
    /// Restore capitalization of unambiguous proper nouns (days, months, languages, places).
    public var restoreProperNouns = false
    /// Lowercased word tokens that proper-noun restoration must skip (e.g. case-sensitive dictionary triggers).
    public var protectedLowercaseTerms: Set<String> = []
    /// Lowercased leading word tokens whose capitalization survives mid-sentence boundary joins.
    public var protectedLeadingWords: Set<String> = []

    public init() {}

    /// Production preset with §2.4 polish enabled (dangling-word pause-period
    /// repair and conservative proper-noun restoration). Default `init()` keeps
    /// opt-in flags `false` for backward compatibility with existing unit tests.
    public static func production(
        protectedLeadingWords: Set<String> = [],
        protectedLowercaseTerms: Set<String> = []
    ) -> TextCleanupEngine {
        var engine = TextCleanupEngine()
        engine.repairSentenceBoundaries = true
        engine.linguisticPolish = true
        engine.restoreProperNouns = true
        engine.protectedLeadingWords = protectedLeadingWords
        engine.protectedLowercaseTerms = protectedLowercaseTerms
        return engine
    }

    public func clean(
        _ text: String, configuration: TextCleanupConfiguration, timings: [TranscriptTiming] = []
    ) -> TextCleanupResult {
        clean(TranscriptInput(text: text, timings: timings), configuration: configuration)
    }

    public func clean(_ transcript: TranscriptInput, configuration: TextCleanupConfiguration) -> TextCleanupResult {
        clean(transcript, configuration: configuration, now: { .now })
    }

    func clean(
        _ transcript: TranscriptInput,
        configuration: TextCleanupConfiguration,
        now: @Sendable () -> ContinuousClock.Instant
    ) -> TextCleanupResult {
        let started = now()
        let input = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)

        guard configuration.enabled, !input.isEmpty else {
            return TextCleanupResult(text: input, stats: TextCleanupStats())
        }

        var out = input
        var stats = TextCleanupStats()
        var sharedTagger: NLTagger? = nil
        var pauses = TranscriptPauses(
            alignedTo: transcript,
            enabled: configuration.backtrack,
            repairBoundaries: repairSentenceBoundaries && configuration.punctuation,
            linguisticPolish: linguisticPolish,
            protectedLeadingWords: protectedLeadingWords,
            tagger: &sharedTagger
        )

        if configuration.backtrack {
            Self.repairChoice(in: &out, pauses: &pauses)
        }

        if configuration.removeFillers {
            let (updated, count) = removeFillers(in: out, pauses: &pauses)
            out = updated
            stats.fillerRemovals = count
        }

        if configuration.backtrack {
            let (updated, count) = applyBacktrack(in: out, pauses: &pauses)
            out = updated
            stats.backtrackEdits = count
        }

        // Keep original clause boundaries available to spoken corrections.
        stats.sentenceBoundaryEdits = pauses.repairBoundaries(in: &out)

        if configuration.listFormatting {
            let (updated, count) = formatNumberedList(in: out)
            out = updated
            stats.listItemsFormatted = count
        }

        var cachedProtectedSpans: [ProtectedSpan]? = nil
        if configuration.punctuation {
            let (updated, count, spans) = normalizePunctuationWithSpans(in: out)
            out = updated
            stats.punctuationEdits = count + stats.sentenceBoundaryEdits
            cachedProtectedSpans = spans
        }

        if configuration.punctuation && linguisticPolish {
            let (updated, count) = ASRFormatPolish.apply(
                in: out,
                protectedSpans: &cachedProtectedSpans,
                protectedLowercaseTerms: protectedLowercaseTerms
            )
            out = updated
            stats.punctuationEdits += count
        }

        if restoreProperNouns {
            let protected = cachedProtectedSpans ?? ProtectedSpanDetector.detect(in: out, kinds: [.link, .phoneNumber])
            let (updated, count) = ProperNounRestorer.restore(
                in: out,
                protectedSpans: protected,
                protectedLowercaseTerms: protectedLowercaseTerms,
                tagger: &sharedTagger
            )
            out = updated
            stats.properNounEdits = count
        }

        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.isEmpty {
            out = input
        }

        let elapsed = started.duration(to: now()).components
        stats.durationMs = Double(elapsed.seconds) * 1_000.0 + Double(elapsed.attoseconds) / 1e15
        return TextCleanupResult(text: out, stats: stats)
    }

    /// Stage 1 of the hybrid Hex pipeline: pause-aware deterministic backtrack cues.
    public func applyBacktrackStage(
        _ transcript: TranscriptInput,
        configuration: TextCleanupConfiguration
    ) -> (text: String, backtrackEdits: Int) {
        let input = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard configuration.enabled, configuration.backtrack, !input.isEmpty else {
            return (input, 0)
        }
        var pauses = TranscriptPauses(alignedTo: transcript, enabled: true)
        var choice = input
        Self.repairChoice(in: &choice, pauses: &pauses)
        return applyBacktrack(in: choice, pauses: &pauses)
    }

    /// Stage 3 of the hybrid Hex pipeline: deterministic list formatting, punctuation/spacing,
    /// leading sentence capitalization after filler/backtrack deletion, and question repair.
    public func applyPostHexFormatting(
        _ text: String,
        originalInput: TranscriptInput,
        configuration: TextCleanupConfiguration,
        backtrackEdits: Int,
        startedAt: ContinuousClock.Instant = .now
    ) -> TextCleanupResult {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var stats = TextCleanupStats()
        stats.backtrackEdits = backtrackEdits
        stats.hexCleanupApplied = true

        if configuration.listFormatting {
            let (updated, count) = formatNumberedList(in: out)
            out = updated
            stats.listItemsFormatted = count
        }

        var spans: [ProtectedSpan]?
        if configuration.punctuation {
            let (updated, count) = normalizePunctuation(in: out)
            out = updated
            stats.punctuationEdits += count

            // Inspect Hex's original casing BEFORE normalizing sentence starts,
            // since lowercase continuations ("with the new screens.") are evidence
            // that a detached tail belongs to the preceding question.
            let polished = EnglishSentencePolish.afterHex(out, input: originalInput)
            if polished != out {
                out = polished
                stats.punctuationEdits += 1
            }

            if linguisticPolish {
                let (formatted, count) = ASRFormatPolish.apply(in: out, protectedSpans: &spans,
                    protectedLowercaseTerms: protectedLowercaseTerms)
                out = formatted
                stats.punctuationEdits += count
            }
        }
        if restoreProperNouns {
            var tagger: NLTagger?
            let protected = spans ?? ProtectedSpanDetector.detect(in: out, kinds: [.link, .phoneNumber])
            let (updated, count) = ProperNounRestorer.restore(in: out, protectedSpans: protected,
                protectedLowercaseTerms: protectedLowercaseTerms, tagger: &tagger)
            out = updated
            stats.properNounEdits += count
        }
        if configuration.punctuation {
            let (capitalized, capCount) = normalizeLeadingSentenceCapitalization(in: out)
            out = capitalized
            stats.punctuationEdits += capCount
        }

        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.isEmpty {
            out = originalInput.text.trimmingCharacters(in: .whitespacesAndNewlines)
            stats.hexCleanupApplied = false
        }

        let elapsed = startedAt.duration(to: .now).components
        stats.durationMs = Double(elapsed.seconds) * 1_000.0 + Double(elapsed.attoseconds) / 1e15
        return TextCleanupResult(text: out, stats: stats)
    }

    /// Capitalizes a lowercase first letter at utterance start or immediately after a sentence
    /// terminator / newline while preserving list items (`1. logs`), ALL CAPS, URLs/emails,
    /// and mixed-case branded identifiers (`iPad`, `eBay`, `macOS`).
    func normalizeLeadingSentenceCapitalization(in text: String) -> (String, Int) {
        guard !text.isEmpty else { return (text, 0) }
        let protectedSpans = ProtectedSpanDetector.detect(in: text)
        var chars = Array(text)
        var edits = 0
        var atSentenceStart = true
        var utf16Offset = 0
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if atSentenceStart {
                if ch.isWhitespace {
                    utf16Offset += String(ch).utf16.count
                    i += 1
                    continue
                }
                if ch.isLowercase {
                    // Identify the full whitespace-delimited token starting here.
                    var tokenEnd = i
                    var tokenUTF16Len = 0
                    while tokenEnd < chars.count && !chars[tokenEnd].isWhitespace {
                        tokenUTF16Len += String(chars[tokenEnd]).utf16.count
                        tokenEnd += 1
                    }
                    let token = String(chars[i..<tokenEnd])
                    let tokenRange = NSRange(location: utf16Offset, length: tokenUTF16Len)
                    let inLink = ProtectedSpanDetector.containsIntersection(protectedSpans, with: tokenRange)
                    let isMixedOrProtected = token.contains(where: { $0.isUppercase || $0.isNumber })
                        || token.contains("@") || token.contains("/") || token.contains("_")
                        || token.dropLast().contains(".")
                    let word = token.prefix(while: { $0.isLetter }).lowercased()
                    if !inLink && !isMixedOrProtected && !protectedLowercaseTerms.contains(word) {
                        let upper = String(ch).uppercased()
                        if upper.count == 1, let upperChar = upper.first {
                            chars[i] = upperChar
                            edits += 1
                        }
                    }
                }
                atSentenceStart = false
            }

            if ch == "\n" || ch == "." || ch == "?" || ch == "!" {
                if ch == "\n" {
                    atSentenceStart = true
                } else if i + 1 < chars.count && chars[i + 1].isWhitespace {
                    // Do not treat numbered list markers ("1.", "10.") or common abbreviations ("Dr.") as sentence endings.
                    var wordStart = i
                    while wordStart > 0 && !chars[wordStart - 1].isWhitespace {
                        wordStart -= 1
                    }
                    let isListMarker = ch == "." && wordStart < i && chars[wordStart..<i].allSatisfy(\.isNumber)
                    var isAbbreviation = false
                    if ch == "." && wordStart < i && !isListMarker {
                        let word = String(chars[wordStart..<i]).lowercased()
                        isAbbreviation = Self.nonTerminalAbbreviations.contains(word)
                    }
                    if !isListMarker && !isAbbreviation {
                        atSentenceStart = true
                    }
                }
            }
            utf16Offset += String(chars[i]).utf16.count
            i += 1
        }

        return (edits == 0 ? text : String(chars), edits)
    }

    // Require a complete command and matching choices. A bare "no",
    // "sorry" or "actually" is never sufficient to remove earlier text.
    // Keep the usual validation gate active, unlike explicit "scratch that".
    private static let choiceRepair = try! NSRegularExpression(
        pattern: #"(?i)^(?:use|choose|select|take|bring)\h+the\h+((\p{L}+)\h+(\p{L}+),\h+(?:actually|I\h+mean|sorry),?\h+the\h+)(\p{L}+)\h+\3[.!]?$"#
    )
    private static let directions: Set<String> = ["north", "south", "east", "west", "left", "right"]
    private static let colors: Set<String> = [
        "black", "white", "gray", "grey", "red", "orange", "yellow", "green", "blue", "purple", "pink", "brown"
    ]

    // Group 1 covers only the superseded value and cue. Keep the original
    // preposition, replacement spelling and sentence punctuation.
    private static let partySize = #"(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|[1-9]|1[0-2])"#
    private static let weekday = #"(?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday)"#
    // The replacement supplies a new count, while the rate and unit
    // belong to the original phrase. Only carry the rate across a
    // recipient qualifier, never across a possible change of time unit.
    private static let rateCount = #"(?:[2-9]|[1-9][0-9]{1,3}|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)"#
    private static let rateCorrection = try! NSRegularExpression(
        pattern: #"(?i)\b(?:to|allow|limit|use)\h+("# + rateCount
            + #")(\h+\p{L}+s\h+(?:a|per)\h+(?:second|minute|day|week|month|year))(,\h+make\h+that\h+("#
            + rateCount + #"))(?=\h+per\h+(?:account|client|customer|device|IP|key|person|team|tenant|user)\b|[.!?]?$)"#
    )
    private static let quantity = #"(?:[1-9][0-9]{0,2}(?:,[0-9]{3})+|[0-9]+)"#
    private static let correctedQuantity = try! NSRegularExpression(
        pattern: #"(?i)(?<!\S)("# + quantity
            + #"\h+(pounds|dollars|euros|tickets|people|units|items|orders|copies|miles|meters)[.,]\h+sorry,\h+no,\h+)"#
            + quantity + #"\h+\2\b"#
    )

    private static let commandCorrections = [
        correctedQuantity,
        try! NSRegularExpression(
            pattern: #"^(?i:send|forward)\h+(?i:it|this|that)\h+to\h+(\p{Lu}\p{Ll}+,\h+sorry,\h+to\h+)\p{Lu}\p{Ll}+[.!]?$"#
        ),
        try! NSRegularExpression(
            pattern: #"(?i)^(?:book|reserve)\h+a\h+table\h+for\h+("# + partySize + #",\h+no,\h+for\h+)"# + partySize + #"[.!]?$"#
        ),
        try! NSRegularExpression(
            pattern: #"(?i)^meet\h+(?:me|us)\h+on\h+("# + weekday + #",\h+I\h+mean\h+)"# + weekday + #"[.!]?$"#
        )
    ]

    private static func repairChoice(in text: inout String, pauses: inout TranscriptPauses) {
        guard text.contains(",") else { return }
        let range = NSRange(text.startIndex..., in: text)
        if let match = rateCorrection.firstMatch(in: text, range: range),
           let unit = Range(match.range(at: 2), in: text),
           let phrase = Range(NSUnionRange(match.range(at: 1), match.range(at: 3)), in: text),
           let value = Range(match.range(at: 4), in: text) {
            let replacement = String(text[value] + text[unit])
            pauses.replace(NSRange(phrase, in: text), withLength: replacement.utf16.count)
            text.replaceSubrange(phrase, with: replacement)
            return
        }
        for pattern in commandCorrections {
            if let match = pattern.firstMatch(in: text, range: range),
               let deletion = Range(match.range(at: 1), in: text) {
                pauses.removeCorrection(match.range(at: 1))
                text.removeSubrange(deletion)
                return
            }
        }
        guard let match = choiceRepair.firstMatch(in: text, range: range),
              let old = Range(match.range(at: 2), in: text),
              let new = Range(match.range(at: 4), in: text),
              let deletion = Range(match.range(at: 1), in: text) else { return }
        let before = text[old].lowercased()
        let after = text[new].lowercased()
        guard before != after,
              (colors.contains(before) && colors.contains(after)) ||
              (directions.contains(before) && directions.contains(after)) else { return }
        pauses.removeCorrection(match.range(at: 1))
        text.removeSubrange(deletion)
    }

    private func removeFillers(in text: String, pauses: inout TranscriptPauses) -> (String, Int) {
        let searchRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var ranges = Self.multiWordFillerPatterns.flatMap { regex in
            regex.matches(in: text, range: searchRange).compactMap { Range($0.range, in: text) }
        }

        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            if Self.singleWordFillerSet.contains(text[range].lowercased()) {
                ranges.append(range)
            }
            return true
        }

        guard !ranges.isEmpty else { return (text, 0) }
        // NLTokenizer splits paths and identifiers at punctuation. Check both
        // the single-word and phrase candidates before expanding over commas.
        let protected = ProtectedSpanDetector.detect(in: text, kinds: [.link, .phoneNumber])
        ranges.removeAll { range in
            Self.isTechnicalComponent(range, in: text)
                || ProtectedSpanDetector.containsIntersection(protected, with: NSRange(range, in: text))
        }
        guard !ranges.isEmpty else { return (text, 0) }
        var out = ""
        var cursor = text.startIndex
        var edits: [(range: NSRange, replacementLength: Int)] = []
        for filler in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            let before = text[..<filler.lowerBound].lastIndex(where: { !$0.isWhitespace || $0.isNewline })
            let after = text[filler.upperBound...].firstIndex(where: { !$0.isWhitespace || $0.isNewline })
            let followedByComma = after.map { text[$0] == "," } ?? false
            let endsClause = after.map { Self.clauseBoundaryCharacters.contains(text[$0]) } ?? true
            var start = filler.lowerBound
            var end = filler.upperBound

            // A lone preceding comma can separate prose, as in "If it works, uh ship it."
            if let before, text[before] == ",", followedByComma || endsClause {
                start = before
            }
            if let after, followedByComma {
                end = text.index(after: after)
            }

            if cursor <= start {
                out += text[cursor..<start]
                out += " "
                edits.append((NSRange(start..<end, in: text), 1))
            } else if cursor < end {
                // Adjacent fillers may share a comma.
                edits.append((NSRange(cursor..<end, in: text), 0))
            }
            cursor = max(cursor, end)
        }
        for edit in edits.reversed() {
            pauses.replace(edit.range, withLength: edit.replacementLength)
        }
        out += text[cursor...]
        return (out, ranges.count)
    }

    private static func isTechnicalComponent(_ range: Range<String.Index>, in text: String) -> Bool {
        func attached(_ separator: Character, _ neighbor: Character?) -> Bool {
            switch separator {
            case "/", "\\", "_", "@": return true
            case ".", "-":
                // A terminal period or a spaced dash can still delimit a filler.
                guard let neighbor else { return false }
                return neighbor.isLetter || neighbor.isNumber
            default: return false
            }
        }
        let before = text[..<range.lowerBound]
        let after = text[range.upperBound...]
        if let previous = before.last, attached(previous, before.dropLast().last) { return true }
        if let next = after.first, attached(next, after.dropFirst().first) { return true }
        return false
    }

    private func applyBacktrack(in text: String, pauses: inout TranscriptPauses) -> (String, Int) {
        var out = text
        var edits = 0

        while true {
            let nsRange = NSRange(out.startIndex..<out.endIndex, in: out)
            guard
                let match = Self.backtrackCuePattern.firstMatch(in: out, options: [], range: nsRange),
                let cueRange = Range(match.range, in: out)
            else {
                break
            }

            var end = cueRange.upperBound
            var cueCount = 1
            // Consecutive cues cancel the same text, even when each cue has a full stop.
            while let next = Self.backtrackCuePattern.firstMatch(
                in: out, options: [.anchored, .withTransparentBounds], range: NSRange(end..<out.endIndex, in: out)
            ), let nextRange = Range(next.range, in: out) {
                end = nextRange.upperBound
                cueCount += 1
            }

            let delimited = match.range(at: 1).location != NSNotFound || cueRange.upperBound == out.endIndex
            let clauseStart = startOfPreviousClause(before: cueRange.lowerBound, in: out, crossTerminator: delimited)
            let listStart = listAwareBacktrackStart(before: cueRange.lowerBound, clauseStart: clauseStart, in: out)
            var start = listStart
                ?? pauses.lastBoundary(in: out, after: clauseStart, before: cueRange.lowerBound)
                ?? clauseStart
            if start != out.startIndex {
                // Keep the separator after any retained clause or line.
                start = out[start..<cueRange.lowerBound].drop(while: \.isWhitespace).startIndex
            }
            let removal = start..<end
            pauses.removeCorrection(NSRange(removal, in: out))
            out.removeSubrange(removal)
            edits += cueCount
        }

        return (out, edits)
    }

    private static func isFalsePositiveMarker(match: NSTextCheckingResult, in text: String) -> Bool {
        guard let markerRange = Range(match.range, in: text) else { return true }

        let afterMarker = text[markerRange.upperBound...]
        if let firstChar = afterMarker.first(where: { !$0.isWhitespace }) {
            if firstChar == "." || firstChar == ")" || firstChar == "-" {
                return false
            }
        }

        let textBefore = text[..<markerRange.lowerBound]
        let wordsBefore = textBefore.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        let lastWordBefore = wordsBefore.last?.lowercased().trimmingCharacters(in: .punctuationCharacters)
        let previousWordBefore = wordsBefore.dropLast().last?.lowercased().trimmingCharacters(in: .punctuationCharacters)

        let prepositions: Set<String> = ["at", "in", "of", "to", "for", "with", "by", "on", "from", "than", "about", "under", "over"]
        if let w = lastWordBefore, prepositions.contains(w) {
            let listLeadIns: Set<String> = ["and", "then", "plus"]
            if let previousWordBefore, listLeadIns.contains(previousWordBefore) {
                return false
            }
            return true
        }

        let wordsAfter = afterMarker.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        let firstWordAfter = wordsAfter.first?.lowercased().trimmingCharacters(in: .punctuationCharacters)

        // Decimal construction ("one point two" → ITN's "1.2"): "one" followed
        // by point/dot is a decimal lead, never a list marker. Rejecting here
        // breaks the expected-number chain (a later "two" no longer counts),
        // so "How's the one point two release CI doing" survives for ITN
        // instead of becoming "1. Point / 2. Release CI doing" (2026-10-08).
        if String(text[markerRange]).lowercased() == "one",
           let w = firstWordAfter, w == "point" || w == "dot" {
            return true
        }

        let multipliers: Set<String> = ["hundred", "thousand", "million", "billion", "trillion", "percent", "dollars", "times"]
        if let w = firstWordAfter, multipliers.contains(w) {
            return true
        }

        return false
    }

    private func formatNumberedList(in text: String) -> (String, Int) {
        let validMarkers = Self.sequentialNumberMarkers(in: text, range: text.startIndex..<text.endIndex)
        guard let first = validMarkers.first, validMarkers.count >= 2 else { return (text, 0) }

        let prefix = String(text[..<first.range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let maxPrefixCount = validMarkers.count >= 3 ? 200 : 40
        if prefix.count > maxPrefixCount {
            return (text, 0)
        }

        var items: [(number: Int, item: String)] = []
        for index in validMarkers.indices {
            let (markerRange, number) = validMarkers[index]
            let next = index + 1
            let nextStart = next < validMarkers.count ? validMarkers[next].range.lowerBound : text.endIndex
            let item = String(text[markerRange.upperBound..<nextStart])
                .trimmingCharacters(in: Self.listTrimSet)
            let wordCount = item.split(whereSeparator: { $0.isWhitespace }).count
            guard (1...20).contains(wordCount), !Self.isLikelyContinuationFragment(item) else {
                // An incomplete list must leave all of the dictation available.
                return (text, 0)
            }
            items.append((number, item))
        }

        var parts: [String] = []
        if !prefix.isEmpty {
            parts.append(Self.shouldAppendListIntroColon(to: prefix) ? "\(prefix):" : prefix)
        }
        parts.append(contentsOf: items.map { "\($0.number). \($0.item)" })

        return (parts.joined(separator: "\n"), items.count)
    }

    private static func sequentialNumberMarkers(in text: String, range: Range<String.Index>) -> [(range: Range<String.Index>, number: Int)] {
        let nsRange = NSRange(range, in: text)
        let matches = numberMarkerPattern.matches(in: text, options: [], range: nsRange)
        guard !matches.isEmpty else { return [] }

        var validMarkers: [(range: Range<String.Index>, number: Int)] = []
        var expectedNumber = 1
        for match in matches {
            guard let markerRange = Range(match.range, in: text) else { continue }
            let markerStr = String(text[markerRange]).lowercased()
            let number: Int
            if let mapped = numberWords[markerStr] {
                number = mapped
            } else if let parsed = Int(markerStr.filter { $0.isNumber }) {
                number = parsed
            } else {
                continue
            }

            if number == expectedNumber, !isFalsePositiveMarker(match: match, in: text) {
                validMarkers.append((markerRange, number))
                expectedNumber += 1
            }
        }
        return validMarkers
    }

    private func normalizePunctuation(in text: String) -> (String, Int) {
        let result = normalizePunctuationWithSpans(in: text)
        return (result.text, result.edits)
    }

    private func normalizePunctuationWithSpans(in text: String) -> (text: String, edits: Int, protectedSpans: [ProtectedSpan]?) {
        var out = text
        var edits = 0

        let transformations: [(NSRegularExpression, String)] = [
            (Self.spaceBeforePunctuationPattern, "$1"),
            (Self.missingSpaceAfterPunctuationPattern, "$1 "),
            (Self.repeatedPunctuationPattern, "$1"),
            (Self.spaceAroundNewlinePattern, "\n"),
            (Self.multiSpacePattern, " ")
        ]

        var protectedSpans: [ProtectedSpan]?
        for (regex, template) in transformations {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            let matches = regex.matches(in: out, range: range)
            guard !matches.isEmpty else { continue }

            let protected = protectedSpans ?? Self.punctuationSpans(in: out, range: range)
            protectedSpans = protected
            var shiftedSpans = protected
            let replacements = matches.filter { match in
                !ProtectedSpanDetector.containsIntersection(protected, with: match.range)
            }
            guard !replacements.isEmpty else { continue }

            let updated = NSMutableString(string: out)
            for match in replacements.reversed() {
                let replacement = regex.replacementString(for: match, in: out, offset: 0, template: template)
                updated.replaceCharacters(in: match.range, with: replacement)
                ProtectedSpanDetector.shift(&shiftedSpans, after: match.range, replacementLength: replacement.utf16.count)
            }
            out = String(updated)
            edits += replacements.count
            protectedSpans = shiftedSpans
        }

        return (out, edits, protectedSpans)
    }

    private func listAwareBacktrackStart(before index: String.Index, clauseStart: String.Index, in text: String) -> String.Index? {
        guard clauseStart < index else { return nil }
        let validRanges = Self.sequentialNumberMarkers(in: text, range: clauseStart..<index)
        guard let lastRange = validRanges.last, lastRange.number > 1 else {
            return nil
        }
        return lastRange.range.lowerBound
    }

    private func startOfPreviousClause(
        before index: String.Index, in text: String, crossTerminator: Bool
    ) -> String.Index {
        let prefix = text[..<index]
        if crossTerminator,
           let last = prefix.lastIndex(where: { !$0.isWhitespace || $0.isNewline }),
           Self.clauseBoundaryCharacters.contains(text[last]), !text[last].isNewline {
            // Skip the corrected clause's own terminator, staying on the same line.
            let contentEnd = text[..<text.index(after: last)].lastIndex {
                !Self.clauseBoundaryCharacters.contains($0) || $0.isNewline
            }.map { text.index(after: $0) } ?? last
            let searchRange = NSRange(text.startIndex..<contentEnd, in: text)
            let boundaries = Self.completedClauseBoundaryPattern.matches(in: text, range: searchRange)
            return boundaries.last.flatMap { Range($0.range, in: text)?.upperBound } ?? text.startIndex
        }
        if let boundary = prefix.lastIndex(where: { Self.clauseBoundaryCharacters.contains($0) }) {
            return text.index(after: boundary)
        }
        return text.startIndex
    }

    private static func isLikelyContinuationFragment(_ item: String) -> Bool {
        let words = item
            .split(whereSeparator: { $0.isWhitespace })
            .map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }

        guard let lastWord = words.last else { return true }
        // Dangling conjunctions, prepositions, articles and possessives signal
        // a genuinely incomplete item ("pack socks and", "call your").
        // Demonstrative pronouns (that/this/these/those) are NOT in the set:
        // "let's do that" is a complete imperative, and excluding it missed
        // real lists (2026-10-08) to prevent hypothetical dangling-"that"
        // fragments. A missed list degrades to a plain readable sentence;
        // a mangled one does not — but "that"-final items are complete.
        let continuationWords: Set<String> = [
            "and", "or", "to", "for", "with", "of", "the", "a", "an",
            "my", "your", "our", "their", "even"
        ]
        return continuationWords.contains(lastWord)
    }

    private static func shouldAppendListIntroColon(to prefix: String) -> Bool {
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard let lastCharacter = trimmed.last, !Self.clauseBoundaryCharacters.contains(lastCharacter), lastCharacter != ":" else {
            return false
        }

        let words = trimmed.split(whereSeparator: { $0.isWhitespace }).map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        guard words.count <= 4 else { return false }

        let phrases: Set<String> = [
            "plan is",
            "plans are",
            "we must ship",
            "requirements are",
            "tasks are",
            "steps are"
        ]
        let candidate = words.joined(separator: " ")
        return phrases.contains(candidate)
    }

    /// Explicit allow-list of known filler words and their elongated variants.
    /// Previously used a character-set heuristic (`allSatisfy { $0 == "u" || $0 == "m" }`)
    /// that matched real words like "mum", "huh", and "muumuu". Replaced with an
    /// explicit set to eliminate false positives on common nouns.
    static let singleWordFillerSet: Set<String> = [
        "um", "umm", "uh", "uhh", "uhm", "erm", "ah"
    ]

    private static let multiWordFillerPatterns: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: "(?i)\\byou\\s+know\\b(?!\\h+(?:the|a|an|my|your|our|his|her|their|this|that|these|those|what|where|when|why|how|who|it)\\b)", options: []),
        try! NSRegularExpression(pattern: "(?i)\\bi\\s+mean\\b(?!\\h+(?:every|it|what|to|no)\\b)", options: []),
        try! NSRegularExpression(pattern: "(?i)\\bkind\\s+of\\b", options: []),
        try! NSRegularExpression(pattern: "(?i)\\bsort\\s+of\\b", options: [])
    ]

    /// Matches correction cues like "scratch that", "ignore that", "delete that".
    /// Bare "no" and "actually" were removed because they appear in ordinary
    /// prose ("there is no way", "actually that's right") and would delete the
    /// preceding clause, destroying valid text. The multi-word cues are
    /// unambiguous self-correction markers.
    private static let backtrackCuePattern = try! NSRegularExpression(
        pattern: "(?i)\\b(?:scratch\\s+that|ignore\\s+that|delete\\s+that)\\b(?:\\h*([,;:\\-–—]+|\\.(?=\\s|$)))?\\s*",
        options: []
    )

    // Periods inside numbers and common titles do not end a clause.
    private static let completedClauseBoundaryPattern = try! NSRegularExpression(
        pattern: #"\R|[!?;]|(?<!\b(?:Mr|Mrs|Ms|Dr|Prof))\.(?=\s)"#,
        options: .caseInsensitive
    )

    private static let numberMarkerPattern = try! NSRegularExpression(
        pattern: "(?i)\\b(one|two|three|four|five|first|second|third|fourth|fifth|\\d+(?:st|nd|rd|th)?)\\b",
        options: []
    )

    private static let numberWords: [String: Int] = [
        "one": 1,
        "two": 2,
        "three": 3,
        "four": 4,
        "five": 5,
        "first": 1,
        "second": 2,
        "third": 3,
        "fourth": 4,
        "fifth": 5
    ]

    // Keep the leading space and both dots in relative paths such as ../src.
    private static let prosePunctuation = #"((?!\.{1,2}/)[,.;:!?])"#
    private static let spaceBeforePunctuationPattern = try! NSRegularExpression(pattern: #"\s+"# + prosePunctuation)
    private static let repeatedPunctuationPattern = try! NSRegularExpression(pattern: prosePunctuation + "{2,}")
    // Both whitespace edits must leave the leading dot and the rest of a
    // hidden filename intact. Ordinary prose like "First.Second" still splits.
    private static func punctuationSpans(in text: String, range: NSRange) -> [ProtectedSpan] {
        var spans = ProtectedSpanDetector.detect(in: text)
        if text.contains(".") {
            spans += filenamePattern.matches(in: text, range: range).map {
                ProtectedSpan(range: $0.range, kind: .filename)
            }
        }
        return spans
    }

    private static let filenamePattern = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_.-])(?:"# +
            #"\.[\p{L}_][\p{L}\p{N}_-]*(?:\.[\p{L}\p{N}_-]+)*"# +
            #"|(?:[\p{L}\p{N}_-]+\.)+(?:swift|md|json|csv|txt|pdf|py|js|ts|html|css|xml|yaml|yml|png|jpg|zip|tsx|jsx|rs|toml|sh|dmg|app|plist|xcodeproj|gz)\b)"#,
        options: .caseInsensitive
    )
    private static let missingSpaceAfterPunctuationPattern = try! NSRegularExpression(
        pattern: #"(?<!\p{N})([,.;:!?])(?=[\p{L}\p{N}])"#
    )
    private static let multiSpacePattern = try! NSRegularExpression(pattern: "[\\t ]{2,}", options: [])
    private static let spaceAroundNewlinePattern = try! NSRegularExpression(pattern: "[\\t ]*\\n[\\t ]*", options: [])

    private static let clauseBoundaryCharacters: Set<Character> = [".", "!", "?", ";", "\n"]
    private static let nonTerminalAbbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "st", "vs", "etc", "e.g", "i.e"
    ]
    private static let listTrimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:.!-"))
}
