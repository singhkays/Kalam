import Foundation
import NaturalLanguage

#if canImport(AppKit)
import AppKit
#endif

public struct TextCleanupStats: Equatable, Sendable {
    public var fillerRemovals: Int = 0
    public var backtrackEdits: Int = 0
    public var listItemsFormatted: Int = 0
    public var punctuationEdits: Int = 0
    public var grammarEdits: Int = 0

    public var durationMs: Double = 0

    public var grammarAttempted: Bool = false
    public var grammarTimedOut: Bool = false
    public var grammarSkippedForLength: Bool = false
    public var hexCleanupApplied: Bool = false

    public var totalEdits: Int {
        fillerRemovals + backtrackEdits + listItemsFormatted + punctuationEdits + grammarEdits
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
    public init() {}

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
        var pauses = TranscriptPauses(alignedTo: transcript, enabled: configuration.backtrack)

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

        if configuration.listFormatting {
            let (updated, count) = formatNumberedList(in: out)
            out = updated
            stats.listItemsFormatted = count
        }

        if configuration.punctuation {
            let (updated, count) = normalizePunctuation(in: out)
            out = updated
            stats.punctuationEdits = count
        }

        if configuration.grammarMode != .off {
            stats.grammarAttempted = true
            #if canImport(AppKit)
            if out.count > Self.maxGrammarInputCharacters {
                stats.grammarSkippedForLength = true
            } else {
                let deadline = now().advanced(by: .milliseconds(configuration.boundedGrammarTimeoutMs))
                let grammarResult = runGrammar(text: out, mode: configuration.grammarMode, deadline: deadline, now: now)
                stats.grammarTimedOut = grammarResult.timedOut
                if !grammarResult.timedOut {
                    out = grammarResult.text
                    stats.grammarEdits = grammarResult.edits
                }
            }
            #endif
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
        return applyBacktrack(in: input, pauses: &pauses)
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

        if configuration.punctuation {
            let (updated, count) = normalizePunctuation(in: out)
            out = updated
            stats.punctuationEdits += count

            let (capitalized, capCount) = normalizeLeadingSentenceCapitalization(in: out)
            out = capitalized
            stats.punctuationEdits += capCount

            let polished = EnglishSentencePolish.afterHex(out, input: originalInput)
            if polished != out {
                out = polished
                stats.punctuationEdits += 1
            }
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
        let links = Self.linkRanges(in: text)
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
                    let inLink = links.contains { NSIntersectionRange($0, tokenRange).length > 0 }
                    let isMixedOrProtected = token.contains(where: { $0.isUppercase || $0.isNumber })
                        || token.contains("@") || token.contains("/") || token.contains("_")
                        || token.dropLast().contains(".")
                    if !inLink && !isMixedOrProtected {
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
        var out = text
        var edits = 0

        let transformations: [(NSRegularExpression, String)] = [
            (Self.spaceBeforePunctuationPattern, "$1"),
            (Self.missingSpaceAfterPunctuationPattern, "$1 "),
            (Self.repeatedPunctuationPattern, "$1"),
            (Self.spaceAroundNewlinePattern, "\n"),
            (Self.multiSpacePattern, " ")
        ]

        var links: [NSRange]?
        for (regex, template) in transformations {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            let matches = regex.matches(in: out, range: range)
            guard !matches.isEmpty else { continue }

            let protected = links ?? Self.linkRanges(in: out)
            var shiftedLinks = protected
            let replacements = matches.filter { match in
                !protected.contains { NSIntersectionRange($0, match.range).length > 0 }
            }
            links = protected
            guard !replacements.isEmpty else { continue }

            let updated = NSMutableString(string: out)
            for match in replacements.reversed() {
                let replacement = regex.replacementString(for: match, in: out, offset: 0, template: template)
                updated.replaceCharacters(in: match.range, with: replacement)
                Self.shiftLinkRanges(&shiftedLinks, after: match.range, replacementLength: replacement.utf16.count)
            }
            out = String(updated)
            edits += replacements.count
            links = shiftedLinks
        }

        return (out, edits)
    }

    private static let linkDetector = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private static func linkRanges(in text: String) -> [NSRange] {
        guard text.contains(".") || text.contains("@") || text.contains("://") else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return linkDetector.matches(in: text, range: range).map(\.range)
    }

    private static func shiftLinkRanges(_ links: inout [NSRange], after edit: NSRange, replacementLength: Int) {
        let delta = replacementLength - edit.length
        guard delta != 0 else { return }
        for index in links.indices where links[index].location >= NSMaxRange(edit) {
            links[index].location += delta
        }
    }

    // MARK: - Grammar pass (AppKit-only)

#if canImport(AppKit)

    private func runGrammar(
        text: String,
        mode: TextCleanupGrammarMode,
        deadline: ContinuousClock.Instant,
        now: @Sendable () -> ContinuousClock.Instant
    ) -> (text: String, edits: Int, timedOut: Bool) {
        let checker = NSSpellChecker.shared
        let docTag = NSSpellChecker.uniqueSpellDocumentTag()
        let language = Locale.current.identifier
        defer { checker.closeSpellDocument(withTag: docTag) }

        var out = text
        var edits = 0

        var links = Self.linkRanges(in: out)
        let correctionCap = mode == .light ? 12 : 28
        let passCap = mode == .light ? 1 : 2

        for _ in 0..<passCap {
            if now() >= deadline {
                return (text, 0, true)
            }
            var location = 0
            while location < (out as NSString).length, edits < correctionCap {
                if now() >= deadline {
                    return (text, 0, true)
                }
                let misspelledRange = checker.checkSpelling(
                    of: out, startingAt: location, language: nil, wrap: false,
                    inSpellDocumentWithTag: docTag, wordCount: nil
                )
                guard misspelledRange.location != NSNotFound else { break }

                let nsOut = out as NSString
                let originalWord = nsOut.substring(with: misspelledRange)
                if Self.isProtectedTerm(originalWord) ||
                    links.contains(where: { NSIntersectionRange($0, misspelledRange).length > 0 }) {
                    location = misspelledRange.location + misspelledRange.length
                    continue
                }

                let replacement = checker.correction(
                    forWordRange: misspelledRange,
                    in: out,
                    language: language,
                    inSpellDocumentWithTag: docTag
                ) ?? checker.guesses(
                    forWordRange: misspelledRange,
                    in: out,
                    language: language,
                    inSpellDocumentWithTag: docTag
                )?.first

                guard let replacement else {
                    location = misspelledRange.location + misspelledRange.length
                    continue
                }

                if replacement.caseInsensitiveCompare(originalWord) == .orderedSame {
                    location = misspelledRange.location + misspelledRange.length
                    continue
                }

                out = nsOut.replacingCharacters(in: misspelledRange, with: replacement)
                edits += 1
                let replacementLength = replacement.utf16.count
                Self.shiftLinkRanges(&links, after: misspelledRange, replacementLength: replacementLength)
                location = misspelledRange.location + replacementLength
            }
        }

        if now() >= deadline {
            return (text, 0, true)
        }
        let punctuationResult = normalizePunctuation(in: out)
        out = punctuationResult.0
        edits += punctuationResult.1

        if mode == .full {
            if now() >= deadline {
                return (text, 0, true)
            }
            let sentenceResult = normalizeSentenceStarts(in: out)
            out = sentenceResult.0
            edits += sentenceResult.1
        }

        return (out, edits, false)
    }

    func normalizeSentenceStarts(in text: String) -> (String, Int) {
        guard !text.isEmpty else { return (text, 0) }

        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text

        var output = text
        var editCount = 0
        var offset = 0
        let links = Self.linkRanges(in: text)

        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let sentence = text[range]
            guard let letterIndex = sentence.firstIndex(where: { $0.isLetter }) else { return true }
            let ch = sentence[letterIndex]
            guard ch.isLowercase else { return true }

            let originalRange = NSRange(letterIndex..<text.index(after: letterIndex), in: text)
            guard !links.contains(where: { NSIntersectionRange($0, originalRange).length > 0 }) else { return true }
            let replaceRange = NSRange(location: originalRange.location + offset, length: originalRange.length)

            let nsOutput = output as NSString
            let replacement = String(ch).uppercased()
            output = nsOutput.replacingCharacters(in: replaceRange, with: replacement)
            editCount += 1
            offset += replacement.utf16.count - originalRange.length
            return true
        }

        return (output, editCount)
    }

    /// True when the token must never be rewritten by the grammar pass:
    /// numbers, URLs/paths, all-caps acronyms, and mixed-case words (brands, APIKeys).
    /// Internal (not private) so headless tests can pin the rules.
    static func isProtectedTerm(_ token: String) -> Bool {
        if token.count <= 1 { return false }
        if token.contains(where: { $0.isNumber }) { return true }
        if token.contains("@") || token.contains("/") || token.contains("_") || token.contains(".") { return true }

        let letters = token.filter { $0.isLetter }
        if letters.count >= 2 && letters.allSatisfy({ $0.isUppercase }) {
            return true
        }

        var sawUpper = false
        var sawLower = false
        for ch in letters {
            if ch.isUppercase { sawUpper = true }
            if ch.isLowercase { sawLower = true }
        }
        return sawUpper && sawLower
    }

    private static let maxGrammarInputCharacters = 1200

#endif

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
    private static let singleWordFillerSet: Set<String> = [
        "um", "umm", "uh", "uhh", "uhm", "erm", "ah"
    ]

    private static let multiWordFillerPatterns: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: "(?i)\\byou\\s+know\\b", options: []),
        try! NSRegularExpression(pattern: "(?i)\\bi\\s+mean\\b", options: []),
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

    private static let spaceBeforePunctuationPattern = try! NSRegularExpression(pattern: "\\s+([,.;:!?])", options: [])
    private static let missingSpaceAfterPunctuationPattern = try! NSRegularExpression(pattern: "(?<![\\p{N}])([,.;:!?])(?=[\\p{L}\\p{N}])", options: [])
    private static let repeatedPunctuationPattern = try! NSRegularExpression(pattern: "([,.;:!?]){2,}", options: [])
    private static let multiSpacePattern = try! NSRegularExpression(pattern: "[\\t ]{2,}", options: [])
    private static let spaceAroundNewlinePattern = try! NSRegularExpression(pattern: "[\\t ]*\\n[\\t ]*", options: [])

    private static let clauseBoundaryCharacters: Set<Character> = [".", "!", "?", ";", "\n"]
    private static let nonTerminalAbbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "st", "vs", "etc", "e.g", "i.e"
    ]
    private static let listTrimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:.!-"))
}
