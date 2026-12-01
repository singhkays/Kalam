import Foundation

public struct CompiledRule: @unchecked Sendable {
    public let entry: DictionaryEntry
    public let regex: NSRegularExpression
    public let isWordRule: Bool
    public let baseGroupIndex: Int
    public let suffixGroupIndex: Int?
}

public struct CompiledReplacementEngine: @unchecked Sendable {
    public var phraseRules: [CompiledRule] = []
    public var wordRules: [CompiledRule] = []

    public static let empty = CompiledReplacementEngine(phraseRules: [], wordRules: [])

    public init(phraseRules: [CompiledRule] = [], wordRules: [CompiledRule] = []) {
        self.phraseRules = phraseRules
        self.wordRules = wordRules
    }

    public func apply(to text: String) -> (String, Int) {
        var total = 0
        var out = text
        var cachedInput: MatchInput?
        for rules in [phraseRules, wordRules] {
            for rule in rules {
                let input = cachedInput ?? MatchInput(out)
                if let (updated, count) = Self.apply(rule: rule, to: input) {
                    out = updated
                    total += count
                    cachedInput = nil
                } else {
                    cachedInput = input
                }
            }
        }
        return (out, total)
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
                let base = match.range(at: rule.baseGroupIndex)
                let baseText = normalized.substring(with: base.location == NSNotFound ? match.range : base)
                var suffixText = ""
                if let index = rule.suffixGroupIndex {
                    let suffix = match.range(at: index)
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

        var phraseRules: [CompiledRule] = []
        var wordRules: [CompiledRule] = []

        for e in phrases {
            if let r = compilePhraseRule(e) {
                phraseRules.append(r)
            }
        }
        for e in words {
            if let r = compileWordRule(e) {
                wordRules.append(r)
            }
        }

        // Per-compile logging removed: compile() runs on every transcription
        // (via TranscriptPostProcessor), so one line per dictation. Rule counts
        // are derivable from the compiled engine when debugging.
        return CompiledReplacementEngine(phraseRules: phraseRules, wordRules: wordRules)
    }

    private static func compilePhraseRule(_ e: DictionaryEntry) -> CompiledRule? {
        let tokens = e.trigger.precomposedStringWithCanonicalMapping
            .split(whereSeparator: { $0.isWhitespace })
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
        guard !tokens.isEmpty else { return nil }
        var pattern = tokens.joined(separator: "\\s+")
        pattern = "\\b" + pattern + "\\b"

        var opts: NSRegularExpression.Options = [.useUnicodeWordBoundaries]
        if e.caseInsensitive {
            opts.insert(.caseInsensitive)
        }
        guard let re = try? NSRegularExpression(pattern: pattern, options: opts) else { return nil }
        return CompiledRule(entry: e, regex: re, isWordRule: false, baseGroupIndex: 0, suffixGroupIndex: nil)
    }

    private static func compileWordRule(_ e: DictionaryEntry) -> CompiledRule? {
        let trigger = NSRegularExpression.escapedPattern(for: e.trigger.precomposedStringWithCanonicalMapping)
        let baseGroupIndex = 1

        let suffix = e.isLiteral ? "" : "('s|’s|s'|es|s)?"
        let pattern = "\\b(" + trigger + ")" + suffix + "\\b"
        let suffixIndex = e.isLiteral ? nil : 2

        var opts: NSRegularExpression.Options = [.useUnicodeWordBoundaries]
        if e.caseInsensitive { opts.insert(.caseInsensitive) }

        guard let re = try? NSRegularExpression(pattern: pattern, options: opts) else { return nil }
        return CompiledRule(entry: e, regex: re, isWordRule: true, baseGroupIndex: baseGroupIndex, suffixGroupIndex: suffixIndex)
    }
}
