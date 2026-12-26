import Foundation
import NaturalLanguage

/// Shared pure helpers for Kalam backlog items §2.1 (focused-window screen
/// vocabulary) and §2.2 (accent/spelling-tolerant dictionary matching).
public enum LinguisticHelpers {
    private static let maxVocabularyInputCharacters = 8_000
    private static let stopAcronyms: Set<String> = ["OK", "AM", "PM", "US", "UK", "EU", "TV", "ID"]

    private static let urlPattern = try! NSRegularExpression(pattern: #"(?i)https?://\S+"#)
    private static let kebabPattern = try! NSRegularExpression(pattern: #"\b[A-Za-z][A-Za-z0-9]*(?:-[A-Za-z0-9]+)+\b"#)
    private static let snakePattern = try! NSRegularExpression(pattern: #"\b[A-Za-z][A-Za-z0-9]*(?:_[A-Za-z0-9]+)+\b"#)
    private static let camelOrPascalPattern = try! NSRegularExpression(
        pattern: #"\b(?:[A-Za-z]*[a-z][A-Z][A-Za-z0-9]*|[A-Z]{2,}[a-z][A-Za-z0-9]*)\b"#
    )
    private static let filenamePattern = try! NSRegularExpression(pattern: #"\b([A-Za-z][A-Za-z0-9_-]{2,})\.[a-z]{1,6}\b"#)
    private static let acronymPattern = try! NSRegularExpression(pattern: #"\b[A-Z]{2,10}\b"#)

    /// Diacritic- and script-folded lowercase key for accent/spelling-tolerant matching (§2.2).
    public static func foldForMatching(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let mutable = NSMutableString(string: trimmed)
        CFStringTransform(mutable, nil, "Any-Latin; Latin-ASCII; [:Nonspacing Mark:] Remove" as CFString, false)
        return (mutable as String).lowercased()
    }

    /// Extracts up to `limit` unique domain vocabulary terms (identifiers, filenames,
    /// acronyms, proper nouns, and OOV tokens) from bounded text using in-process `NLTagger` (§2.1).
    public static func extractScreenVocabulary(from text: String, limit: Int = 24) -> [String] {
        guard limit > 0, !text.isEmpty else { return [] }

        let bounded: String
        if text.count > maxVocabularyInputCharacters {
            bounded = String(text.prefix(maxVocabularyInputCharacters))
        } else {
            bounded = text
        }

        let sanitized = urlPattern.stringByReplacingMatches(
            in: bounded,
            range: NSRange(bounded.startIndex..<bounded.endIndex, in: bounded),
            withTemplate: " "
        )
        let nsRange = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
        let nsText = sanitized as NSString

        var results: [String] = []
        var seen: Set<String> = []
        results.reserveCapacity(min(limit, 32))

        func appendTerm(_ raw: String) -> Bool {
            guard results.count < limit else { return false }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2 else { return true }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                results.append(trimmed)
            }
            return results.count < limit
        }

        // Pass 1: structured identifiers, filenames, and acronyms.
        for pattern in [filenamePattern, kebabPattern, snakePattern, camelOrPascalPattern, acronymPattern] {
            for match in pattern.matches(in: sanitized, range: nsRange) {
                let captureIndex = pattern === filenamePattern ? 1 : 0
                let captured = nsText.substring(with: match.range(at: captureIndex))
                if pattern === acronymPattern && stopAcronyms.contains(captured) {
                    continue
                }
                if !appendTerm(captured) {
                    return results
                }
            }
        }

        // Pass 2: NLTagger named entities and OOV tokens (lemma == nil).
        let tagger = NLTagger(tagSchemes: [.nameType, .lemma])
        tagger.string = sanitized
        tagger.setLanguage(.english, range: sanitized.startIndex..<sanitized.endIndex)

        tagger.enumerateTags(
            in: sanitized.startIndex..<sanitized.endIndex,
            unit: .word,
            scheme: .nameType,
            options: [.omitWhitespace, .omitPunctuation, .omitOther]
        ) { nameTag, range in
            let token = String(sanitized[range])
            let isEntity = nameTag == .personalName || nameTag == .organizationName || nameTag == .placeName
            if isEntity {
                return appendTerm(token)
            }
            guard token.count >= 3,
                  token.contains(where: \.isLetter),
                  !token.allSatisfy(\.isNumber) else {
                return true
            }
            let (lemmaTag, _) = tagger.tag(at: range.lowerBound, unit: .word, scheme: .lemma)
            if lemmaTag == nil {
                return appendTerm(token)
            }
            return true
        }

        return results
    }
}
