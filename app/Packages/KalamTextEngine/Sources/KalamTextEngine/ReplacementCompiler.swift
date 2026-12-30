import Foundation

public struct CompiledRule: @unchecked Sendable {
    public let entry: DictionaryEntry
    public let regex: NSRegularExpression
    public let isWordRule: Bool
}

public struct CompiledReplacementEngine: @unchecked Sendable {
    public let rules: [CompiledRule]
    public let protectedTerms: [String]
    public let protectedLeadingWords: Set<String>
    public let protectedLowercaseTerms: Set<String>
    public let soundAlikeIndex: SoundAlikeIndex
    private let rulesByAnchorToken: [String: [Int]]
    private let alwaysCheckRuleIndices: [Int]

    public static let empty = CompiledReplacementEngine(rules: [], soundAlikeIndex: .empty)

    public init(rules: [CompiledRule] = [], soundAlikeIndex: SoundAlikeIndex? = nil) {
        self.rules = rules
        protectedTerms = rules.filter(\.entry.isEnabled).flatMap { [$0.entry.replacement, $0.entry.trigger] }
        protectedLeadingWords = SmartSpacing.protectedLeadingWords(rules: rules)
        protectedLowercaseTerms = ProperNounRestorer.caseSensitiveTriggerWords(rules: rules)
        self.soundAlikeIndex = soundAlikeIndex ?? (
            rules.isEmpty ? .empty : SoundAlikeIndex.compile(entries: rules.map(\.entry))
        )
        var byToken: [String: [Int]] = [:]
        var alwaysCheck: [Int] = []
        byToken.reserveCapacity(rules.count)
        for (index, rule) in rules.enumerated() {
            if let anchor = Self.anchorToken(for: rule.entry.trigger) {
                byToken[anchor, default: []].append(index)
            } else {
                alwaysCheck.append(index)
            }
        }
        self.rulesByAnchorToken = byToken
        self.alwaysCheckRuleIndices = alwaysCheck
    }

    /// Protect literal matches before a shorter screen alias consumes their prefix.
    public func triggerRanges(in text: String) -> [NSRange] {
        guard !rules.isEmpty else { return [] }
        let input = MatchInput(text)
        return candidateRuleIndices(for: input.normalized, minIndex: 0).flatMap { index in
            rules[index].regex.matches(in: input.normalized, range: input.searchRange)
                .compactMap { input.originalRange($0.range) }
        }
    }

    public func apply(to text: String, initialLockedRanges: [NSRange] = []) -> (String, Int) {
        guard !text.isEmpty, (!rules.isEmpty || !soundAlikeIndex.isEmpty) else { return (text, 0) }
        var total = 0
        var out = text
        var lockedRanges = initialLockedRanges

        if !rules.isEmpty {
            var input = MatchInput(out)
            var minIndex = 0

            while minIndex < rules.count {
                let candidates = candidateRuleIndices(for: input.normalized, minIndex: minIndex)
                var mutated = false
                for idx in candidates {
                    let rule = rules[idx]
                    if let (updated, count, edits) = Self.apply(rule: rule, to: input) {
                        out = updated
                        total += count
                        if !soundAlikeIndex.isEmpty {
                            lockedRanges = Self.shiftAndLockRanges(lockedRanges, edits: edits)
                        }
                        input = MatchInput(out)
                        minIndex = idx + 1
                        mutated = true
                        break
                    }
                }
                if !mutated {
                    break
                }
            }
        }

        if !soundAlikeIndex.isEmpty {
            let (fuzzyOut, fuzzyCount) = SoundAlikeMatcher.apply(
                index: soundAlikeIndex,
                to: out,
                lockedRanges: lockedRanges
            )
            return (fuzzyOut, total + fuzzyCount)
        }

        return (out, total)
    }

    private struct AppliedEdit {
        let originalRange: NSRange
        let replacementLength: Int
    }

    private static func shiftAndLockRanges(_ existing: [NSRange], edits: [AppliedEdit]) -> [NSRange] {
        guard !edits.isEmpty else { return existing }

        var outputEdits: [(orig: NSRange, out: NSRange, delta: Int)] = []
        outputEdits.reserveCapacity(edits.count)
        var cumDelta = 0
        for edit in edits {
            let outRange = NSRange(location: edit.originalRange.location + cumDelta, length: edit.replacementLength)
            let delta = edit.replacementLength - edit.originalRange.length
            outputEdits.append((orig: edit.originalRange, out: outRange, delta: delta))
            cumDelta += delta
        }

        var merged: [NSRange] = []
        merged.reserveCapacity(existing.count + outputEdits.count)

        for r in existing {
            let rStart = r.location
            let rEnd = NSMaxRange(r)
            var newStart = rStart
            var newEnd = rEnd
            var startShift = 0
            var endShift = 0
            var startClamped = false
            var endClamped = false

            for e in outputEdits {
                let eStart = e.orig.location
                let eEnd = NSMaxRange(e.orig)

                if !startClamped {
                    if eEnd <= rStart {
                        startShift += e.delta
                    } else if eStart < rStart && eEnd > rStart {
                        newStart = e.out.location
                        startClamped = true
                    }
                }

                if !endClamped {
                    if eEnd <= rEnd {
                        endShift += e.delta
                    } else if eStart < rEnd && eEnd > rEnd {
                        newEnd = NSMaxRange(e.out)
                        endClamped = true
                    }
                }
            }

            let finalStart = startClamped ? newStart : (rStart + startShift)
            let finalEnd = endClamped ? newEnd : (rEnd + endShift)
            if finalEnd > finalStart {
                merged.append(NSRange(location: finalStart, length: finalEnd - finalStart))
            }
        }

        for e in outputEdits where e.out.length > 0 {
            merged.append(e.out)
        }

        guard merged.count > 1 else { return merged }
        merged.sort { lhs, rhs in
            if lhs.location != rhs.location { return lhs.location < rhs.location }
            return lhs.length < rhs.length
        }

        var compact: [NSRange] = [merged[0]]
        compact.reserveCapacity(merged.count)
        for next in merged.dropFirst() {
            let last = compact[compact.count - 1]
            let lastEnd = NSMaxRange(last)
            if next.location <= lastEnd {
                let end = max(lastEnd, NSMaxRange(next))
                compact[compact.count - 1] = NSRange(location: last.location, length: end - last.location)
            } else {
                compact.append(next)
            }
        }
        return compact
    }

    @inline(__always)
    private static func isWordCharacter(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_"
    }

    /// Extracts the lowercased NFC leading word token used to index a rule, or
    /// `nil` if the trigger does not start with a Unicode word character (those
    /// rules fall back to `alwaysCheckRuleIndices`).
    private static func anchorToken(for trigger: String) -> String? {
        let normalized = trigger.precomposedStringWithCanonicalMapping
        guard let first = normalized.first, isWordCharacter(first) else {
            return nil
        }
        var prefix = ""
        for ch in normalized {
            if isWordCharacter(ch) {
                prefix.append(ch)
            } else {
                break
            }
        }
        return prefix.isEmpty ? nil : prefix.lowercased()
    }

    private func candidateRuleIndices(for normalizedText: String, minIndex: Int) -> [Int] {
        var seenTokens = Set<String>()
        var indices: [Int] = []
        var tokenBuffer = ""

        @inline(__always)
        func collectIndices(for key: String) {
            guard let bucket = rulesByAnchorToken[key] else { return }
            for idx in bucket where idx >= minIndex {
                indices.append(idx)
            }
        }

        func flushToken() {
            guard !tokenBuffer.isEmpty else { return }
            let lower = tokenBuffer.lowercased()
            tokenBuffer.removeAll(keepingCapacity: true)
            guard seenTokens.insert(lower).inserted else { return }

            collectIndices(for: lower)
            if lower.count > 1, lower.hasSuffix("s") {
                let stemS = String(lower.dropLast(1))
                collectIndices(for: stemS)
            }
            if lower.count > 2, lower.hasSuffix("es") {
                let stemES = String(lower.dropLast(2))
                collectIndices(for: stemES)
            }
        }

        for ch in normalizedText {
            if Self.isWordCharacter(ch) {
                tokenBuffer.append(ch)
            } else {
                flushToken()
            }
        }
        flushToken()

        for idx in alwaysCheckRuleIndices where idx >= minIndex {
            indices.append(idx)
        }
        guard indices.count > 1 else { return indices }
        indices.sort()
        var deduped: [Int] = []
        deduped.reserveCapacity(indices.count)
        var last = -1
        for idx in indices where idx != last {
            deduped.append(idx)
            last = idx
        }
        return deduped
    }

    /// Match and classify case in NFC, with source UTF-16 ranges for edits and suffixes.
    private struct MatchInput {
        let original: NSString
        let normalized: String
        let searchRange: NSRange
        private let originalOffsets: [Int]?

        init(_ text: String) {
            original = text as NSString
            normalized = text.precomposedStringWithCanonicalMapping
            searchRange = NSRange(location: 0, length: normalized.utf16.count)
            guard !text.utf8.elementsEqual(normalized.utf8) else {
                originalOffsets = nil
                return
            }

            // Canonically equivalent text has the same grapheme boundaries (Unicode UAX #29).
            // Only unchanged graphemes can also map offsets inside the grapheme.
            var offsets = [0]
            offsets.reserveCapacity(searchRange.length + 1)
            var originalEnd = 0
            for (before, after) in zip(text, normalized) {
                let source = String(before).utf16
                let target = String(after).utf16
                let sourceLength = source.count
                let targetLength = target.count
                let unchanged = source.elementsEqual(target)
                for offset in 1..<targetLength {
                    offsets.append(unchanged ? originalEnd + offset : -1)
                }
                originalEnd += sourceLength
                offsets.append(originalEnd)
            }
            originalOffsets = offsets
        }

        func originalRange(_ range: NSRange) -> NSRange? {
            guard range.location != NSNotFound else { return nil }
            guard let originalOffsets else { return range }
            let end = NSMaxRange(range)
            guard end < originalOffsets.count else { return nil }
            let lower = originalOffsets[range.location]
            let upper = originalOffsets[end]
            guard lower >= 0, upper >= lower else { return nil }
            return NSRange(location: lower, length: upper - lower)
        }
    }

    private static func apply(rule: CompiledRule, to input: MatchInput) -> (String, Int, [AppliedEdit])? {
        let nsText = input.original
        let matches = rule.regex.matches(in: input.normalized, range: input.searchRange)
        guard !matches.isEmpty else { return nil }
        let normalized = input.normalized as NSString

        var result = String()
        var lastLocation = 0
        var count = 0
        var edits: [AppliedEdit] = []
        edits.reserveCapacity(matches.count)

        for match in matches {
            guard let matchRange = input.originalRange(match.range) else { continue }
            let entry = rule.entry
            let replacement: String

            if rule.isWordRule {
                let base = match.range(at: 1)
                let baseText = normalized.substring(with: base.location == NSNotFound ? match.range : base)
                var suffixText = ""
                if !entry.isLiteral, match.numberOfRanges > 2 {
                    let suffix = match.range(at: 2)
                    if suffix.location != NSNotFound {
                        guard let suffixRange = input.originalRange(suffix) else { continue }
                        suffixText = nsText.substring(with: suffixRange)
                    }
                }
                let baseReplacement = entry.preserveCase
                    ? CaseHelper.adjustCase(of: entry.replacement, toMatch: baseText)
                    : entry.replacement
                replacement = baseReplacement + suffixText
            } else if entry.preserveCase {
                replacement = CaseHelper.adjustCaseForPhrase(
                    of: entry.replacement, toMatch: normalized.substring(with: match.range)
                )
            } else {
                replacement = entry.replacement
            }

            let before = NSRange(location: lastLocation, length: matchRange.location - lastLocation)
            result.append(nsText.substring(with: before))
            result.append(replacement)
            edits.append(AppliedEdit(originalRange: matchRange, replacementLength: replacement.utf16.count))
            count += 1
            lastLocation = NSMaxRange(matchRange)
        }

        guard count > 0 else { return nil }
        result.append(nsText.substring(from: lastLocation))
        return (result, count, edits)
    }
}

public enum ReplacementCompiler {
    public static func compile(entries: [DictionaryEntry]) -> CompiledReplacementEngine {
        let cleaned = entries
            .filter { $0.isEnabled }
            .map { e -> DictionaryEntry in
                var e = e
                e.trigger = e.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
                e.replacement = e.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
                return e
            }
            .filter { !$0.trigger.isEmpty && !$0.replacement.isEmpty }

        var seen = Set<String>()
        var deduped: [DictionaryEntry] = []
        for e in cleaned.reversed() {
            let trigger = e.caseInsensitive ? e.trigger.lowercased() : e.trigger
            let k = "\(trigger)|\(e.caseInsensitive)|\(e.preserveCase)|\(e.isPhrase)"
            if !seen.contains(k) {
                deduped.append(e)
                seen.insert(k)
            }
        }
        deduped.reverse()

        let phrases = deduped.filter { $0.isPhrase }.sorted { $0.trigger.count > $1.trigger.count }
        let words = deduped.filter { !$0.isPhrase }.sorted { $0.trigger.count > $1.trigger.count }

        let rules = phrases.compactMap(compilePhraseRule) + words.compactMap(compileWordRule)
        let soundAlikeIndex = SoundAlikeIndex.compile(entries: deduped)

        // Per-compile logging removed: compile() runs on every transcription
        // (via TranscriptPostProcessor), so one line per dictation. Rule counts
        // are derivable from the compiled engine when debugging.
        return CompiledReplacementEngine(rules: rules, soundAlikeIndex: soundAlikeIndex)
    }

    // ICU treats punctuation as a word boundary even inside a path or symbol.
    // Keep its Unicode behavior for lexical edges, including contractions.
    private static func bounded(_ pattern: String, trigger: String) -> String {
        guard let first = trigger.first, let last = trigger.last else { return pattern }
        // ICU can put a boundary between repeated symbols in the same token.
        var left = #"\b"#
        var right = #"\b"#
        if !first.isLetter && !first.isNumber {
            let symbol = NSRegularExpression.escapedPattern(for: String(first))
            left = #"(?<![\p{L}\p{M}\p{N}_/\\.@#+])(?<!\#(symbol))\b"#
        }
        if !last.isLetter && !last.isNumber {
            let symbol = NSRegularExpression.escapedPattern(for: String(last))
            right = #"\b(?![\p{L}\p{M}\p{N}_/\\@#+])(?!\#(symbol))"#
        }
        return left + pattern + right
    }

    private static func compilePhraseRule(_ e: DictionaryEntry) -> CompiledRule? {
        let tokens = e.trigger.precomposedStringWithCanonicalMapping
            .split(whereSeparator: { $0.isWhitespace })
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
        guard !tokens.isEmpty else { return nil }
        let pattern = bounded(tokens.joined(separator: "\\s+"), trigger: e.trigger)

        var opts: NSRegularExpression.Options = [.useUnicodeWordBoundaries]
        if e.caseInsensitive {
            opts.insert(.caseInsensitive)
        }
        guard let re = try? NSRegularExpression(pattern: pattern, options: opts) else { return nil }
        return CompiledRule(entry: e, regex: re, isWordRule: false)
    }

    private static func compileWordRule(_ e: DictionaryEntry) -> CompiledRule? {
        let trigger = NSRegularExpression.escapedPattern(for: e.trigger.precomposedStringWithCanonicalMapping)
        let suffix = e.isLiteral ? "" : "('s|’s|s'|es|s)?"
        let pattern = bounded("(" + trigger + ")" + suffix, trigger: e.trigger)

        var opts: NSRegularExpression.Options = [.useUnicodeWordBoundaries]
        if e.caseInsensitive { opts.insert(.caseInsensitive) }

        guard let re = try? NSRegularExpression(pattern: pattern, options: opts) else { return nil }
        return CompiledRule(entry: e, regex: re, isWordRule: true)
    }
}
