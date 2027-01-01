import Foundation

/// Vocabulary protection shared with the schema-3 safety kernel (`src/dictation/cleanup/guard.rs`).
public struct CleanupV3ProtectedTerms: Equatable, Sendable {
    private let terms: Set<String>

    public init(_ rawTerms: [String] = []) {
        var collected: Set<String> = []
        for phrase in rawTerms {
            for piece in phrase.split(whereSeparator: { $0.unicodeScalars.allSatisfy(\.properties.isWhitespace) }) {
                let normalized = Self.bare(String(piece))
                if normalized.unicodeScalars.count >= 2 {
                    collected.insert(normalized)
                }
            }
        }
        self.terms = collected
    }

    public func contains(_ word: String) -> Bool {
        terms.contains(Self.bare(word))
    }

    static func bare(_ word: String) -> String {
        let lowered = word.lowercased().precomposedStringWithCanonicalMapping
        let scalars = Array(lowered.unicodeScalars)
        var start = 0
        while start < scalars.count {
            let ch = scalars[start]
            if isWordScalar(ch) || ch == "$" || ch == "#" { break }
            start += 1
        }
        var end = scalars.count
        while end > start {
            let ch = scalars[end - 1]
            if isWordScalar(ch) || ch == "%" { break }
            end -= 1
        }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start..<end])
        return String(view)
    }

    fileprivate static func isNumericScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber:
            true
        default:
            false
        }
    }

    fileprivate static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || isNumericScalar(scalar) || scalar == "_"
    }
}

/// Permanent pure safety invariants (`src/dictation/cleanup/v2/safety.rs`).
public enum CleanupV3Safety {
    private static let quoteBracketScalars: Set<Unicode.Scalar> = [
        "\"", "'", "(", ")", "[", "]", "{", "}", "\u{201c}", "\u{201d}", "\u{2018}", "\u{2019}", "`",
    ]
    private static let trailingPunctScalars: Set<Unicode.Scalar> = [
        ",", ".", "?", "!", ";", ":",
    ]
    private static let fullwidthPunct: Set<Unicode.Scalar> = [
        "。", "、", "，", "！", "？", "：", "；",
    ]
    private static let codeSurfaceMarks: Set<Unicode.Scalar> = [
        "@", "/", "\\", "_", "`", "-",
    ]
    private static let negations: Set<String> = [
        "no", "not", "never", "none", "nothing", "nobody", "cannot", "neither", "nor", "without",
    ]
    private static let quotativeLeft: Set<String> = [
        "am", "is", "are", "was", "were", "be", "been",
        "i'm", "he's", "she's", "it's", "we're", "they're", "you're",
        "say", "says", "said", "go", "goes", "went",
    ]
    private static let quotativeRight: Set<String> = [
        "i", "we", "you", "he", "she", "they", "it",
        "let's", "wait", "stop", "hey", "wow", "oh", "what", "why", "how",
    ]

    /// Quotes and brackets off both ends, trailing punctuation off, lowercased (`itn.rs::norm`).
    static func norm(_ token: String) -> String {
        let scalars = Array(token.unicodeScalars)
        var start = 0
        while start < scalars.count && quoteBracketScalars.contains(scalars[start]) {
            start += 1
        }
        var end = scalars.count
        while end > start && quoteBracketScalars.contains(scalars[end - 1]) {
            end -= 1
        }
        while end > start && trailingPunctScalars.contains(scalars[end - 1]) {
            end -= 1
        }
        guard start < end else { return "" }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start..<end])
        return String(view).lowercased()
    }

    public static func surfaceLocked(_ word: String) -> Bool {
        let scalars = Array(word.unicodeScalars)
        if scalars.contains(where: CleanupV3Atoms.cjk)
            || scalars.contains(where: { fullwidthPunct.contains($0) })
            || scalars.contains(where: { codeSurfaceMarks.contains($0) })
            || word.hasPrefix("--") {
            return true
        }
        let hasNumeric = scalars.contains(where: CleanupV3ProtectedTerms.isNumericScalar)
        if hasNumeric {
            let normalized = norm(word)
            let allAsciiDigits = normalized.unicodeScalars.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
            if !allAsciiDigits {
                return true
            }
        }
        if zip(scalars, scalars.dropFirst()).contains(where: { $0.properties.isLowercase && $1.properties.isUppercase }) {
            return true
        }
        if word.contains(".") {
            let alnumParts = word.split(separator: ".", omittingEmptySubsequences: false).filter { part in
                part.unicodeScalars.contains {
                    $0.properties.isAlphabetic || CleanupV3ProtectedTerms.isNumericScalar($0)
                }
            }
            if alnumParts.count > 1 {
                return true
            }
        }
        return false
    }

    public static func caseLocked(_ word: String) -> Bool {
        surfaceLocked(word) || word.unicodeScalars.contains(where: CleanupV3ProtectedTerms.isNumericScalar)
    }

    private static func isProtected(_ word: String, terms: CleanupV3ProtectedTerms) -> Bool {
        let bare = norm(word).replacingOccurrences(of: "\u{2019}", with: "'")
        return terms.contains(word)
            || caseLocked(word)
            || word.unicodeScalars.contains(where: CleanupV3Atoms.cjk)
            || word.contains("-")
            || negations.contains(bare)
            || bare.hasSuffix("n't")
    }

    private static func isQuotative(_ words: [String], at index: Int) -> Bool {
        guard index > 0, index + 1 < words.count, norm(words[index]) == "like" else {
            return false
        }
        let left = norm(words[index - 1]).replacingOccurrences(of: "\u{2019}", with: "'")
        let right = norm(words[index + 1]).replacingOccurrences(of: "\u{2019}", with: "'")
        guard quotativeLeft.contains(left) else { return false }
        let nextWord = words[index + 1]
        if let first = nextWord.unicodeScalars.first, first == "\"" || first == "\u{201c}" || first == "\u{2018}" {
            return true
        }
        return quotativeRight.contains(right)
    }

    // A command before a name ("Listen, Dr. Patel, ...") can look like
    // a disposable opener. Keep genuine hesitations eligible for removal.
    private static func startsWithDirectAddress(_ words: [String]) -> Bool {
        guard words.count >= 3, words[0].hasSuffix(","),
              !TextCleanupEngine.singleWordFillerSet.contains(norm(words[0])) else { return false }
        let name = words[1].hasSuffix(".") ? 2 : 1
        return name + 1 < words.count && words[name].first?.isUppercase == true
            && words[name].contains(where: \.isLowercase) && words[name].hasSuffix(",")
    }

    // Hex can label "I rather" as a correction and drop the subject
    // together with its modifier. "Or rather" is a genuine correction.
    private static func startsWithAdverbialRather(_ words: [String], end: Int) -> Bool {
        guard end < words.count, end == 2 || (end == 3 && words[0].hasSuffix(",")),
              words[end - 1].lowercased() == "rather", norm(words[end]) != "than" else {
            return false
        }
        let subject = words[end - 2].lowercased().replacingOccurrences(of: "’", with: "'")
        switch subject {
        case "i", "we", "you", "he", "she", "they", "it",
             "i'd", "we'd", "you'd", "he'd", "she'd", "they'd":
            return true
        default:
            return false
        }
    }

    @discardableResult
    public static func enforce(
        words: [String],
        actions: inout [CleanupV3Action],
        paired: [Bool],
        terms: CleanupV3ProtectedTerms
    ) -> Int {
        var restored = 0
        var start = 0
        while start < actions.count {
            guard actions[start].isDelete else {
                start += 1
                continue
            }
            var end = start
            while end < actions.count && actions[end].isDelete {
                end += 1
            }
            let len = end - start

            var repeatEnd: Int?
            for split in stride(from: end, through: start + 1, by: -1) {
                let n = split - start
                guard end + n <= words.count,
                      actions[split..<end].allSatisfy({ $0 == .deleteFiller }),
                      actions[end..<(end + n)].allSatisfy({ !$0.isDelete }) else {
                    continue
                }
                let exactMatch = zip(words[start..<split], words[end..<(end + n)]).allSatisfy { left, right in
                    let nl = norm(left)
                    return !nl.isEmpty && nl == norm(right)
                }
                guard exactMatch else { continue }
                let firstNorm = norm(words[start])
                if n == 1 && (firstNorm == "no" || firstNorm == "not" || firstNorm == "never") {
                    continue
                }
                repeatEnd = split
                break
            }

            let falseCorrection = start == 0 && repeatEnd == nil
                && startsWithAdverbialRather(words, end: end)
                && actions[start..<end].allSatisfy { $0 == .deleteCorrection }
            let veto = falseCorrection || (start..<end).contains { i in
                if isQuotative(words, at: i) && actions[i] == .deleteFiller {
                    return true
                }
                let inRepeat = repeatEnd.map { i < $0 } ?? false
                guard !paired[i], !inRepeat else { return false }
                return isProtected(words[i], terms: terms)
                    || (i == 0 && len == 1 && startsWithDirectAddress(words))
            }
            if veto {
                for index in start..<end {
                    actions[index] = .keep
                }
                restored += len
            }
            start = end
        }

        if !actions.isEmpty && actions.allSatisfy(\.isDelete) {
            restored += actions.count
            for index in actions.indices {
                actions[index] = .keep
            }
        }
        return restored
    }
}
