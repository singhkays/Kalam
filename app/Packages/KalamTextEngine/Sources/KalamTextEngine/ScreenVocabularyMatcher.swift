import Foundation

/// Deterministic, non-fuzzy restorer that applies an ephemeral
/// `ScreenVocabularySnapshot` to post-ASR text:
///   1. Longest-first multi-word identifier & `<stem> dot <ext>` filename rejoining
///      (guarded against ordinary 2-word prose pairs and ambiguous collisions).
///   2. Single-word exact casing restoration for identifiers, acronyms, filenames,
///      and uncommon proper nouns.
/// Never modifies URLs, emails, or slash-delimited paths.
public enum ScreenVocabularyMatcher {
    public struct Result: Equatable, Sendable {
        public let text: String
        public let replacements: Int

        public let lockedRanges: [NSRange]

        public init(text: String, replacements: Int, lockedRanges: [NSRange] = []) {
            self.lockedRanges = lockedRanges
            self.text = text
            self.replacements = replacements
        }
    }

    private struct WordToken {
        let range: Range<String.Index>
        let nsRange: NSRange
        let raw: String
        let lower: String
        let startsWithUpper: Bool
    }

    private enum JoinKind {
        case spaceOnly
        case trailingPeriodSpace
    }

    private struct Edit {
        let range: NSRange
        let replacement: String
    }

    /// Common everyday English words. A 2-word split sequence is skipped if BOTH
    /// words belong to this set (unless both words were spoken capitalized or an
    /// explicit `dot <ext>` filename cue is present).
    private static let commonProseWords: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those", "my", "your", "our", "their", "his", "her", "its",
        "in", "on", "at", "to", "for", "of", "with", "from", "by", "as", "into", "onto", "up", "out", "off", "over", "under",
        "and", "or", "but", "if", "so", "no", "not", "is", "are", "was", "were", "be", "been", "being", "do", "does", "did",
        "has", "have", "had", "can", "may", "will", "would", "should", "could",
        "new", "old", "big", "small", "all", "any", "one", "two", "set", "get", "put", "add", "end", "run",
        "file", "files", "view", "page", "line", "text", "name", "type", "time", "date", "data", "list", "item",
        "read", "only", "write", "open", "close", "save", "load", "show", "hide", "edit", "copy", "move", "find",
        "click", "press", "tap", "send", "back", "next", "last", "first", "main", "home", "menu", "form", "mode",
        "case", "word", "code", "user", "test", "work", "make", "take", "give", "keep", "look", "need", "want",
        "good", "bad", "true", "false", "left", "right", "top", "down", "high", "low", "fast", "slow", "full", "empty",
        "start", "stop", "check", "clear", "reset", "state", "value", "count", "size", "link", "path", "node", "key"
    ]

    private static let linkDetector = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let slashPathPattern = try! NSRegularExpression(
        pattern: #"[^\s,;!?()\"“”']*/[^\s,;!?()\"“”']+"#
    )
    private static let wordTokenPattern = try! NSRegularExpression(
        pattern: #"[A-Za-z0-9]+(?:[._\-][A-Za-z0-9]+)*"#
    )
    private static let horizontalSpacePattern = try! NSRegularExpression(
        pattern: #"^[ \t]+$"#
    )
    private static let periodSpacePattern = try! NSRegularExpression(
        pattern: #"^\.[ \t]+$"#
    )

    public static func apply(_ snapshot: ScreenVocabularySnapshot, to text: String, excluding ranges: [NSRange] = []) -> Result {
        guard !snapshot.isEmpty, !text.isEmpty else {
            return Result(text: text, replacements: 0)
        }

        let protected = protectedRanges(in: text) + ranges
        let tokens = tokenize(text)
        guard !tokens.isEmpty else {
            return Result(text: text, replacements: 0)
        }

        let tables = buildLookupTables(from: snapshot.terms)
        var consumed = Array(repeating: false, count: tokens.count)
        var edits: [Edit] = []

        // Pass 1: longest-first multi-word sequence matching (2..6 tokens including spoken "dot").
        let maxSeqLen = tables.maxSequenceLength
        if maxSeqLen >= 2 {
            var i = 0
            while i < tokens.count {
                if consumed[i] || isProtected(tokens[i].nsRange, by: protected) {
                    i += 1
                    continue
                }

                var matched = false
                let upperLen = min(maxSeqLen, tokens.count - i)
                if upperLen >= 2 {
                    for len in stride(from: upperLen, through: 2, by: -1) {
                        let spanEnd = i + len
                        guard let kind = joinKind(for: tokens[i..<spanEnd], in: text, consumed: consumed[i..<spanEnd], protected: protected) else {
                            continue
                        }
                        let key = tokens[i..<spanEnd].map(\.lower)
                        let lookupResult: String??
                        let isDotFilename: Bool
                        switch kind {
                        case .spaceOnly:
                            lookupResult = tables.multiWord[key]
                            isDotFilename = (key.count >= 3 && key[key.count - 2] == "dot")
                                || (key.last?.contains(".") == true)
                        case .trailingPeriodSpace:
                            let suffix = tokens[spanEnd - 1]
                            guard !suffix.startsWithUpper,
                                  !["go", "sh", "as", "is", "in", "md", "c", "h", "m"].contains(suffix.lower)
                            else { continue }
                            lookupResult = tables.dotSpaceFilename[key]
                            isDotFilename = true
                        }
                        guard let canonical = lookupResult, let replacement = canonical else {
                            continue
                        }
                        if !isDotFilename && len == 2 {
                            let allCommon = key.allSatisfy { commonProseWords.contains($0) }
                            let bothCapitalized = tokens[i].startsWithUpper && tokens[i + 1].startsWithUpper
                            if allCommon && !bothCapitalized {
                                continue
                            }
                        }

                        let combinedRange = NSRange(
                            location: tokens[i].nsRange.location,
                            length: NSMaxRange(tokens[spanEnd - 1].nsRange) - tokens[i].nsRange.location
                        )
                        edits.append(Edit(range: combinedRange, replacement: replacement))
                        for idx in i..<spanEnd {
                            consumed[idx] = true
                        }
                        i = spanEnd
                        matched = true
                        break
                    }
                }
                if !matched {
                    i += 1
                }
            }
        }

        // Pass 2: single-word exact casing restoration.
        for i in tokens.indices {
            guard !consumed[i] else { continue }
            let token = tokens[i]
            guard !isProtected(token.nsRange, by: protected) else { continue }
            guard let canonical = tables.singleWord[token.lower], let replacement = canonical else {
                continue
            }
            // Exact screen names also protect their output range from fuzzy matching.
            edits.append(Edit(range: token.nsRange, replacement: replacement))
        }

        guard !edits.isEmpty else {
            return Result(text: text, replacements: 0)
        }

        let mutable = NSMutableString(string: text)
        var changed = 0
        for edit in edits.sorted(by: { $0.range.location > $1.range.location }) {
            guard mutable.substring(with: edit.range) != edit.replacement else { continue }
            changed += 1
            mutable.replaceCharacters(in: edit.range, with: edit.replacement)
        }
        var shift = 0
        let ranges = edits.sorted { $0.range.location < $1.range.location }.map { edit in
            let length = edit.replacement.utf16.count
            defer { shift += length - edit.range.length }
            return NSRange(location: edit.range.location + shift, length: length)
        }
        return Result(text: String(mutable), replacements: changed, lockedRanges: ranges)
    }

    public static func aliases(for term: ScreenVocabularyTerm) -> Set<String> {
        let tables = buildLookupTables(from: [term])
        var keys = Set([term.text.lowercased(), term.splitWords.joined(separator: " ")])
        for words in tables.multiWord.keys { keys.insert(words.joined(separator: " ")) }
        for words in tables.dotSpaceFilename.keys {
            if let ext = words.last { keys.insert(words.dropLast().joined(separator: " ") + ". " + ext) }
        }
        return keys
    }

    private struct LookupTables {
        /// `nil` value indicates an ambiguous collision that must be skipped.
        let multiWord: [[String]: String?]
        let dotSpaceFilename: [[String]: String?]
        let singleWord: [String: String?]
        let maxSequenceLength: Int
    }

    private static func buildLookupTables(from terms: [ScreenVocabularyTerm]) -> LookupTables {
        var multiWord: [[String]: String?] = [:]
        var dotSpaceFilename: [[String]: String?] = [:]
        var singleWord: [String: String?] = [:]
        var maxSeq = 0

        func insertMulti(_ key: [String], value: String) {
            guard key.count >= 2, key.count <= 7 else { return }
            if let existing = multiWord[key] {
                if existing != value {
                    multiWord[key] = .some(nil)
                }
            } else {
                multiWord[key] = .some(value)
                if key.count > maxSeq { maxSeq = key.count }
            }
        }

        func insertDotSpaceFilename(_ key: [String], value: String) {
            guard key.count >= 2, key.count <= 6 else { return }
            if let existing = dotSpaceFilename[key] {
                if existing != value {
                    dotSpaceFilename[key] = .some(nil)
                }
            } else {
                dotSpaceFilename[key] = .some(value)
                if key.count > maxSeq { maxSeq = key.count }
            }
        }

        func insertSingle(_ key: String, value: String) {
            guard !key.isEmpty else { return }
            if let existing = singleWord[key] {
                if existing != value {
                    singleWord[key] = .some(nil)
                }
            } else {
                singleWord[key] = .some(value)
            }
        }

        for term in terms {
            if term.kind == .filename {
                // Spoken "<stem> dot <ext>" cue (e.g. "dictation runtime dot swift" -> "DictationRuntime.swift").
                if let dot = term.text.lastIndex(of: "."), dot > term.text.startIndex {
                    let stem = String(term.text[..<dot])
                    let ext = String(term.text[term.text.index(after: dot)...]).lowercased()
                    let stemWords = ScreenVocabularyExtractor.splitIdentifier(stem)
                    if !stemWords.isEmpty && !ext.isEmpty {
                        insertMulti(stemWords + ["dot", ext], value: term.text)
                        insertDotSpaceFilename(stemWords + [ext], value: term.text)
                        if stemWords.count >= 2 {
                            let attachedExt = Array(stemWords.dropLast()) + ["\(stemWords.last!).\(ext)"]
                            insertMulti(attachedExt, value: term.text)
                        }
                    }
                }
                if term.isUncommonSingleWord {
                    insertSingle(term.text.lowercased(), value: term.text)
                }
                continue
            }

            if term.splitWords.count >= 2 && term.splitWords.count <= 5 {
                insertMulti(term.splitWords, value: term.text)
            }

            if term.isUncommonSingleWord {
                insertSingle(term.text.lowercased(), value: term.text)
            }
        }

        return LookupTables(
            multiWord: multiWord,
            dotSpaceFilename: dotSpaceFilename,
            singleWord: singleWord,
            maxSequenceLength: maxSeq
        )
    }

    private static func tokenize(_ text: String) -> [WordToken] {
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return wordTokenPattern.matches(in: text, range: fullRange).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let raw = String(text[range])
            return WordToken(
                range: range,
                nsRange: match.range,
                raw: raw,
                lower: raw.lowercased(),
                startsWithUpper: raw.first?.isUppercase == true
            )
        }
    }

    private static func joinKind(
        for slice: ArraySlice<WordToken>,
        in text: String,
        consumed: ArraySlice<Bool>,
        protected: [NSRange]
    ) -> JoinKind? {
        if consumed.contains(true) { return nil }
        for token in slice {
            if isProtected(token.nsRange, by: protected) { return nil }
        }
        let lastGapStart = slice.index(before: slice.endIndex)
        var iter = slice.startIndex
        while iter < lastGapStart {
            let nextIdx = slice.index(after: iter)
            let cur = slice[iter]
            let nxt = slice[nextIdx]
            let betweenRange = cur.range.upperBound..<nxt.range.lowerBound
            let between = String(text[betweenRange])
            let nsBetween = NSRange(betweenRange, in: text)
            if isProtected(nsBetween, by: protected) {
                return nil
            }
            let betweenNSRange = NSRange(between.startIndex..<between.endIndex, in: between)
            let isSpacesOnly = horizontalSpacePattern.firstMatch(in: between, range: betweenNSRange) != nil
            if nextIdx < lastGapStart {
                if !isSpacesOnly { return nil }
            } else {
                if isSpacesOnly { return .spaceOnly }
                let isPeriodSpace = periodSpacePattern.firstMatch(in: between, range: betweenNSRange) != nil
                if isPeriodSpace { return .trailingPeriodSpace }
                return nil
            }
            iter = nextIdx
        }
        return nil
    }

    private static func protectedRanges(in text: String) -> [NSRange] {
        var ranges: [NSRange] = []
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        if text.contains(".") || text.contains("@") || text.contains("://") {
            ranges.append(contentsOf: linkDetector.matches(in: text, range: fullRange).map(\.range))
        }
        if text.contains("/") {
            ranges.append(contentsOf: slashPathPattern.matches(in: text, range: fullRange).map(\.range))
        }
        return ranges
    }

    private static func isProtected(_ range: NSRange, by protected: [NSRange]) -> Bool {
        protected.contains { NSIntersectionRange($0, range).length > 0 }
    }
}
