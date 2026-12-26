import Foundation

/// Ultra exposes no decoder language prompt. Restrict only the scripts of ASR letters.
public struct LanguageAllowlist: Sendable {
    private let blocked: NSRegularExpression?

    public init(languages: Set<String>) {
        guard !languages.isEmpty else {
            blocked = nil
            return
        }
        let greek = languages.contains("Greek")
        let cyrillic = !languages.isDisjoint(with: ["Russian", "Bulgarian", "Ukrainian"])
        blocked = Self.patterns[(greek ? 1 : 0) + (cyrillic ? 2 : 0)]
    }

    private static let patterns = (0..<4).map { mask in
        var allowed = #"\p{sc=Latin}"#
        if mask & 1 != 0 { allowed += #"\p{sc=Greek}"# }
        if mask & 2 != 0 { allowed += #"\p{sc=Cyrillic}"# }
        // Remove the preceding gap only for a whole removed word. Eating the
        // following gap unconditionally would join "aЖ b" into "ab".
        let letters = #"(?:[\p{L}&&[^\#(allowed)]]\p{M}*)++"#
        let pattern = #"\h+\#(letters)(?=\s|\p{P}|$)|\#(letters)"#
        return try! NSRegularExpression(pattern: pattern)
    }

    public func filter(_ text: String) -> String {
        guard let blocked, !text.utf8.allSatisfy({ $0 < 128 }) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        guard blocked.firstMatch(in: text, range: range) != nil else { return text }
        let filtered = blocked.stringByReplacingMatches(in: text, range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // A match removed letters. Suppress stranded punctuation before recovery or paste.
        return filtered.allSatisfy { $0.isPunctuation || $0.isWhitespace } ? "" : filtered
    }
}
