import Foundation

public struct CompiledRule: @unchecked Sendable {
    public let entry: DictionaryEntry
    public let regex: NSRegularExpression
    public let isWordRule: Bool
}

public struct CompiledReplacementEngine: @unchecked Sendable {
    public var rules: [CompiledRule] = []
    private let rulesByAnchorToken: [String: [Int]]
    private let alwaysCheckRuleIndices: [Int]

    public static let empty = CompiledReplacementEngine(rules: [])

    public init(rules: [CompiledRule] = []) {
        self.rules = rules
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

    public func apply(to text: String) -> (String, Int) {
        guard !rules.isEmpty, !text.isEmpty else { return (text, 0) }
        var total = 0
        var out = text
        var input = MatchInput(out)
        var minIndex = 0

        while minIndex < rules.count {
            let candidates = candidateRuleIndices(for: input.normalized, minIndex: minIndex)
            var mutated = false
            for idx in candidates {
                let rule = rules[idx]
                if let (updated, count) = Self.apply(rule: rule, to: input) {
                    out = updated
                    total += count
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
        return (out, total)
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

    private static func apply(rule: CompiledRule, to input: MatchInput) -> (String, Int)? {
        let nsText = input.original
        let matches = rule.regex.matches(in: input.normalized, range: input.searchRange)
        guard !matches.isEmpty else { return nil }
        let normalized = input.normalized as NSString

        var result = String()
        var lastLocation = 0
        var count = 0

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
            count += 1
            lastLocation = NSMaxRange(matchRange)
        }

        guard count > 0 else { return nil }
        result.append(nsText.substring(from: lastLocation))
        return (result, count)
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

        // Per-compile logging removed: compile() runs on every transcription
        // (via TranscriptPostProcessor), so one line per dictation. Rule counts
        // are derivable from the compiled engine when debugging.
        return CompiledReplacementEngine(rules: rules)
    }

    private static func compilePhraseRule(_ e: DictionaryEntry) -> CompiledRule? {
        let tokens = e.trigger.precomposedStringWithCanonicalMapping
            .split(whereSeparator: { $0.isWhitespace })
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
        guard !tokens.isEmpty else { return nil }
        let pattern = "\\b" + tokens.joined(separator: "\\s+") + "\\b"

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
        let pattern = "\\b(" + trigger + ")" + suffix + "\\b"

        var opts: NSRegularExpression.Options = [.useUnicodeWordBoundaries]
        if e.caseInsensitive { opts.insert(.caseInsensitive) }

        guard let re = try? NSRegularExpression(pattern: pattern, options: opts) else { return nil }
        return CompiledRule(entry: e, regex: re, isWordRule: true)
    }
}
