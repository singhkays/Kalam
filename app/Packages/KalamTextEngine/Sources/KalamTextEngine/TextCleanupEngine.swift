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

    public var fillerMs: Double = 0
    public var backtrackMs: Double = 0
    public var listMs: Double = 0
    public var punctuationMs: Double = 0
    public var grammarMs: Double = 0
    public var durationMs: Double = 0

    public var grammarAttempted: Bool = false
    public var grammarTimedOut: Bool = false
    public var grammarSkippedForLength: Bool = false

    public var totalEdits: Int {
        fillerRemovals + backtrackEdits + listItemsFormatted + punctuationEdits + grammarEdits
    }

    public init() {}
}

public struct TextCleanupResult: Sendable {
    public var text: String
    public var stats: TextCleanupStats

    public var didChange: Bool {
        stats.totalEdits > 0
    }

    public init(text: String, stats: TextCleanupStats) {
        self.text = text
        self.stats = stats
    }
}

public struct TextCleanupEngine: Sendable {
    public init() {}

    public func clean(_ text: String, configuration: TextCleanupConfiguration) -> TextCleanupResult {
        let started = CFAbsoluteTimeGetCurrent()
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)

        guard configuration.enabled, !input.isEmpty else {
            return TextCleanupResult(text: input, stats: TextCleanupStats())
        }

        var out = input
        var stats = TextCleanupStats()

        if configuration.removeFillers {
            let stageStart = CFAbsoluteTimeGetCurrent()
            let (updated, count) = removeFillers(in: out)
            out = updated
            stats.fillerRemovals = count
            stats.fillerMs = (CFAbsoluteTimeGetCurrent() - stageStart) * 1000
        }

        if configuration.backtrack {
            let stageStart = CFAbsoluteTimeGetCurrent()
            let (updated, count) = applyBacktrack(in: out)
            out = updated
            stats.backtrackEdits = count
            stats.backtrackMs = (CFAbsoluteTimeGetCurrent() - stageStart) * 1000
        }

        if configuration.listFormatting {
            let stageStart = CFAbsoluteTimeGetCurrent()
            let (updated, count) = formatNumberedList(in: out)
            out = updated
            stats.listItemsFormatted = count
            stats.listMs = (CFAbsoluteTimeGetCurrent() - stageStart) * 1000
        }

        if configuration.punctuation {
            let stageStart = CFAbsoluteTimeGetCurrent()
            let (updated, count) = normalizePunctuation(in: out)
            out = updated
            stats.punctuationEdits = count
            stats.punctuationMs = (CFAbsoluteTimeGetCurrent() - stageStart) * 1000
        }

        if configuration.grammarMode != .off {
            stats.grammarAttempted = true
            #if canImport(AppKit)
            if out.count > Self.maxGrammarInputCharacters {
                stats.grammarSkippedForLength = true
            } else {
                let stageStart = CFAbsoluteTimeGetCurrent()
                let grammarResult = applyGrammar(
                    in: out,
                    mode: configuration.grammarMode,
                    timeoutMs: configuration.boundedGrammarTimeoutMs
                )
                stats.grammarMs = (CFAbsoluteTimeGetCurrent() - stageStart) * 1000
                stats.grammarTimedOut = grammarResult.timedOut
                if !grammarResult.timedOut {
                    out = grammarResult.text
                    stats.grammarEdits = grammarResult.editCount
                }
            }
            #endif
        }

        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.isEmpty {
            out = input
        }

        stats.durationMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
        return TextCleanupResult(text: out, stats: stats)
    }

    private func removeFillers(in text: String) -> (String, Int) {
        var out = text
        var total = 0

        for regex in Self.multiWordFillerPatterns {
            let (updated, count) = replacingMatches(in: out, regex: regex, with: " ")
            out = updated
            total += count
        }

        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = out

        var ranges: [Range<String.Index>] = []
        tokenizer.enumerateTokens(in: out.startIndex..<out.endIndex) { range, _ in
            let token = out[range].lowercased()
            if Self.isSingleWordFiller(token) {
                ranges.append(range)
            }
            return true
        }

        if !ranges.isEmpty {
            for range in ranges.reversed() {
                out.replaceSubrange(range, with: " ")
            }
            total += ranges.count
        }

        return (out, total)
    }

    private func applyBacktrack(in text: String) -> (String, Int) {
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

            let clauseStart = startOfPreviousClause(before: cueRange.lowerBound, in: out)
            let removalStart = listAwareBacktrackStart(before: cueRange.lowerBound, clauseStart: clauseStart, in: out) ?? clauseStart
            out.removeSubrange(removalStart..<cueRange.upperBound)
            edits += 1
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
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = Self.numberMarkerPattern.matches(in: text, options: [], range: nsRange)

        var validMarkers: [(range: Range<String.Index>, number: Int)] = []
        var expectedNumber = 1
        for match in matches {
            guard let markerRange = Range(match.range, in: text) else { continue }
            let markerStr = String(text[markerRange]).lowercased()
            let number: Int
            if let mapped = Self.numberWords[markerStr] {
                number = mapped
            } else if let parsed = Int(markerStr.filter { $0.isNumber }) {
                number = parsed
            } else {
                continue
            }

            if number == expectedNumber {
                if Self.isFalsePositiveMarker(match: match, in: text) {
                    continue
                }
                validMarkers.append((markerRange, number))
                expectedNumber += 1
            }
        }

        guard let first = validMarkers.first, validMarkers.count >= 2 else { return (text, 0) }

        let prefixRaw = String(text[..<first.range.lowerBound])
        let prefix = prefixRaw.trimmingCharacters(in: .whitespacesAndNewlines)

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
            if Self.shouldAppendListIntroColon(to: prefix) {
                parts.append("\(prefix):")
            } else {
                parts.append(prefix)
            }
        }
        parts.append(contentsOf: items.map { "\($0.number). \($0.item)" })

        return (parts.joined(separator: "\n"), items.count)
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

    private func applyGrammar(in text: String, mode: TextCleanupGrammarMode, timeoutMs: Int) -> (text: String, editCount: Int, timedOut: Bool) {
        let deadline = CFAbsoluteTimeGetCurrent() + (Double(timeoutMs) / 1000.0)
        let result = runGrammar(text: text, mode: mode, deadline: deadline)
        if result.timedOut {
            return (text, 0, true)
        }
        return (result.text, result.edits, false)
    }

    private func runGrammar(text: String, mode: TextCleanupGrammarMode, deadline: CFAbsoluteTime) -> (text: String, edits: Int, timedOut: Bool) {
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
            if CFAbsoluteTimeGetCurrent() >= deadline {
                return (text, 0, true)
            }
            var location = 0
            while location < (out as NSString).length, edits < correctionCap {
                if CFAbsoluteTimeGetCurrent() >= deadline {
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

        if CFAbsoluteTimeGetCurrent() >= deadline {
            return (text, 0, true)
        }
        let punctuationResult = normalizePunctuation(in: out)
        out = punctuationResult.0
        edits += punctuationResult.1

        if mode == .full {
            if CFAbsoluteTimeGetCurrent() >= deadline {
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

        let clauseRange = NSRange(clauseStart..<index, in: text)
        let matches = Self.numberMarkerPattern.matches(in: text, options: [], range: clauseRange)
        guard matches.count >= 2 else { return nil }

        var validRanges: [(range: Range<String.Index>, number: Int)] = []
        var expectedNumber = 1

        for match in matches {
            guard let markerRange = Range(match.range, in: text) else { continue }
            let marker = String(text[markerRange]).lowercased()
            let number: Int
            if let mapped = Self.numberWords[marker] {
                number = mapped
            } else if let parsed = Int(marker.filter { $0.isNumber }) {
                number = parsed
            } else {
                continue
            }

            guard number == expectedNumber else { continue }
            guard !Self.isFalsePositiveMarker(match: match, in: text) else { continue }
            validRanges.append((markerRange, number))
            expectedNumber += 1
        }

        guard let lastRange = validRanges.last, lastRange.number > 1 else {
            return nil
        }

        return lastRange.range.lowerBound
    }

    private func startOfPreviousClause(before index: String.Index, in text: String) -> String.Index {
        let prefix = text[..<index]
        if let boundary = prefix.lastIndex(where: { Self.clauseBoundaryCharacters.contains($0) }) {
            return text.index(after: boundary)
        }
        return text.startIndex
    }

    private func replacingMatches(in text: String, regex: NSRegularExpression, with template: String) -> (String, Int) {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let count = regex.numberOfMatches(in: text, options: [], range: nsRange)
        guard count > 0 else { return (text, 0) }
        let updated = regex.stringByReplacingMatches(in: text, options: [], range: nsRange, withTemplate: template)
        return (updated, count)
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

    private static func isSingleWordFiller(_ token: String) -> Bool {
        singleWordFillerSet.contains(token)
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
        pattern: "(?i)(?:\\b(?:scratch\\s+that|ignore\\s+that|delete\\s+that)\\b[,;:\\-]*\\s*)",
        options: []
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
    private static let listTrimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:.!-"))
}
