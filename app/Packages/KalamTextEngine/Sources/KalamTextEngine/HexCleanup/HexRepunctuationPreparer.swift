import Foundation
import NaturalLanguage

/// Prepares punctuated ASR output (e.g. Parakeet 0.6b v2/Ultra, Cohere 2.0 Nano) so Hex's
/// `CleanupTaggerV3` can re-punctuate full sentences in `.parakeet` mode without locking
/// onto pause-induced mid-sentence periods or question marks.
///
/// Preserves surface-locked tokens (URLs, emails, currency, decimals, paths, camelCase),
/// abbreviations, single-letter initials, exclamations, quoted text, numbered list markers,
/// clear question/answer boundaries, proper nouns, days/months, acronyms, `I`, and user
/// dictionary protected terms.
public enum HexRepunctuationPreparer {
    private static let strippableTrailing: Set<Character> = [",", ".", "?", ";"]
    private static let terminalKeepers: Set<Character> = [".", "?", "!", ":", ";", "\"", "\u{201d}"]
    private static let edgeQuotes = CharacterSet(charactersIn: "\"\u{201c}\u{201d}'\u{2018}\u{2019}(")

    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "st", "jr", "sr",
        "vs", "etc", "inc", "ltd", "e.g", "i.e", "u.s", "a.m", "p.m",
    ]

    private static let daysAndMonths: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june",
        "july", "august", "september", "october", "november", "december",
    ]

    private static let questionLeadRegex = try! NSRegularExpression(
        pattern: #"^(?:is|are|was|were|am|do|does|did|can|could|will|would|shall|should|have|has|had|may|might|what|whats|what's|why|how|where|when|who|whom|whose|which)\b"#,
        options: [.caseInsensitive]
    )

    private static let answerLeadRegex = try! NSRegularExpression(
        pattern: #"^(?:yes|no|yeah|yep|nope|sure|ok|okay|thanks|thank|please|i|i'm|i've|i'd|i'll|we|we're|we've|we'd|we'll|you|you're|he|he's|she|she's|they|they're|it|it's|that|that's|this|there|there's)\b"#,
        options: [.caseInsensitive]
    )

    private static let finiteVerbRegex = try! NSRegularExpression(
        pattern: #"(?:'m|'s|'re|'ve|'d|'ll|\b(?:am|is|are|was|were|be|been|do|does|did|don't|doesn't|didn't|can|can't|could|couldn't|will|won't|would|wouldn't|should|shouldn't|have|has|had|haven't|hasn't|hadn't|think|know|guess|believe|hope|suppose|looks|seems|sounds|works|worked|went|got|need|want|like|love|agree|disagree|passed|failed|green|good|great|fine|right|true|false|done|ready|fixed|working|broken)\b)"#,
        options: [.caseInsensitive]
    )

    private static let numberedListPrefixRegex = try! NSRegularExpression(
        pattern: #"^\d+\.\s"#
    )

    private static let domainLikeSuffixRegex = try! NSRegularExpression(
        pattern: #"[A-Za-z0-9-]+\.[A-Za-z]{2,}$"#
    )

    // Hex uses the entire punctuation pattern to decide which words to
    // delete. Stripping even the final period can turn a valid opening
    // clause into a false start. Keep a single punctuated statement intact
    // unless it looks like a question or has a hesitation or numeric span.
    static func needsRepunctuation(_ text: String) -> Bool {
        guard text.last == ".", text.contains(/,\s/),
              !text.dropLast().contains(where: { $0.isNewline || $0.isNumber || ".?!".contains($0) }) else {
            return true
        }
        let range = NSRange(text.startIndex..., in: text)
        if questionLeadRegex.firstMatch(in: text, range: range) != nil { return true }
        return text.split(whereSeparator: \.isWhitespace).contains {
            TextCleanupEngine.singleWordFillerSet.contains(bareWord(String($0)).lowercased())
        }
    }

    public static func prepare(_ text: String, protectedTerms: [String] = []) -> String {
        guard !text.isEmpty else { return text }

        var protectedWords = Set<String>()
        for phrase in protectedTerms {
            for part in phrase.split(whereSeparator: \.isWhitespace) {
                let normalized = bareWord(String(part)).lowercased()
                if !normalized.isEmpty {
                    protectedWords.insert(normalized)
                }
            }
        }

        let lines = text.components(separatedBy: "\n")
        var tagger: NLTagger?
        return lines.map { prepareLine($0, protectedWords: protectedWords, tagger: &tagger) }.joined(separator: "\n")
    }

    /// Restores a terminal `.` or `!` when the raw input ended with sentence-ending
    /// punctuation and Hex omitted it (never appending after existing terminal marks,
    /// numbered list lines, URLs, or emails).
    public static func restoreTerminalPunctuation(_ text: String, rawInput: String) -> String {
        let textTrimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTrimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !textTrimmed.isEmpty,
              !rawTrimmed.isEmpty,
              let rawLast = rawTrimmed.last,
              rawLast == "." || rawLast == "?" || rawLast == "!" else {
            return text
        }

        if let outLast = textTrimmed.last, terminalKeepers.contains(outLast) {
            return text
        }

        if let lastLine = textTrimmed.components(separatedBy: "\n").last {
            let trimmedLine = lastLine.trimmingCharacters(in: .whitespaces)
            let lineRange = NSRange(trimmedLine.startIndex..<trimmedLine.endIndex, in: trimmedLine)
            if numberedListPrefixRegex.firstMatch(in: trimmedLine, range: lineRange) != nil {
                return text
            }
        }

        if let lastToken = textTrimmed.split(whereSeparator: \.isWhitespace).last {
            let tokenString = String(lastToken)
            if tokenString.contains("://") || tokenString.contains("@") || tokenString.contains("/") {
                return text
            }
            if !tokenString.hasPrefix("$") {
                let tokenRange = NSRange(tokenString.startIndex..<tokenString.endIndex, in: tokenString)
                if domainLikeSuffixRegex.firstMatch(in: tokenString, range: tokenRange) != nil {
                    return text
                }
            }
        }

        let suffix = rawLast == "!" ? "!" : "."
        return textTrimmed + suffix
    }

    // MARK: - Line preparation

    private static func prepareLine(_ line: String, protectedWords: Set<String>, tagger: inout NLTagger?) -> String {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return line }
        let rawTokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !rawTokens.isEmpty else { return line }

        let listCommas = acronymListCommas(in: rawTokens)
        var outputTokens: [String] = []
        outputTokens.reserveCapacity(rawTokens.count)
        var previousStrippedSentenceStop = false

        for index in rawTokens.indices {
            var token = rawTokens[index]

            if previousStrippedSentenceStop {
                token = lowercasingSentenceStartIfSafe(token, protectedWords: protectedWords, tagger: &tagger)
            }

            var strippedSentenceStop = false
            if !listCommas.contains(index), shouldStripTrailingPunctuation(token, at: index, in: rawTokens) {
                if let last = token.last {
                    strippedSentenceStop = (last == "." || last == "?")
                    token.removeLast()
                }
            }

            outputTokens.append(token)
            previousStrippedSentenceStop = strippedSentenceStop
        }

        return outputTokens.joined(separator: " ")
    }

    // Only protect runs with a final all-caps item after "and" or "or".
    // Walk back from the conjunction once, even for long lists.
    private static func acronymListCommas(in tokens: [String]) -> Set<Int> {
        var commas = Set<Int>()
        for i in tokens.indices where tokens[i] == "and" || tokens[i] == "or" {
            guard i + 1 < tokens.count,
                  bareWord(tokens[i + 1]).wholeMatch(of: /[A-Z]{2,}/) != nil else { continue }
            var start = i
            while start > 0, tokens[start - 1].wholeMatch(of: /[A-Z]{2,},/) != nil {
                start -= 1
            }
            if i - start >= 2 { commas.formUnion(start..<i) }
        }
        return commas
    }

    // A short status statement before a new subject and auxiliary is a
    // stronger boundary than a pause after "I think" or "When it is ready".
    private static func separatesStatements(_ tokens: [String], at index: Int, nextPhrase: String) -> Bool {
        let subject = /(?:I|We|You|He|She|It|They) (?:am|is|are|was|were|can|could|will|would|should|have|has|had)\b/
        guard nextPhrase.prefixMatch(of: subject) != nil else { return false }

        let left = tokens[..<index].suffix(6)
        let boundary = left.lastIndex { $0.last.map(terminalKeepers.contains) == true }
        let start = boundary.map { $0 + 1 } ?? left.startIndex
        guard start == 0 || boundary != nil else { return false }
        let statement = tokens[start...index].joined(separator: " ")
        let status = /(?:The|A|An|I|We|You|He|She|It|They|This|That)(?: \w+){0,3} (?:am|is|are|was|were) (?:ready|done|finished|complete|fixed|working|broken|open|closed|available|late|early)\./
        return statement.wholeMatch(of: status) != nil
    }

    private static func shouldStripTrailingPunctuation(
        _ token: String,
        at index: Int,
        in tokens: [String]
    ) -> Bool {
        guard let last = token.last, strippableTrailing.contains(last) else {
            return false
        }

        if token.hasSuffix("..") || token.hasSuffix("\u{2026}") {
            return false
        }
        if token.contains("\"") || token.contains("\u{201c}") || token.contains("\u{201d}") {
            return false
        }

        let stem = String(token.dropLast())
        guard !stem.isEmpty else { return false }

        if CleanupV3Safety.surfaceLocked(stem) {
            return false
        }

        // An internal comma can separate clauses, names or contractions.
        // Include standalone counts and years but leave grouped digits alone.
        if last == ",", index + 1 < tokens.count,
           stem.contains(where: \.isLowercase) || stem.allSatisfy(\.isNumber) {
            let word = bareWord(stem).lowercased()
            let fillers = TextCleanupEngine.singleWordFillerSet
            if fillers.contains(word) || fillers.contains(bareWord(tokens[index + 1]).lowercased()) {
                return true
            }
            return index > 0 && tokens[index - 1].hasSuffix("?")
                && answerLeadRegex.firstMatch(in: word, range: NSRange(word.startIndex..., in: word)) != nil
        }

        if last == "." {
            let lowerStem = stem.lowercased()
            if abbreviations.contains(lowerStem) {
                return false
            }
            if stem.count == 1, let ch = stem.first, ch.isLetter {
                return false
            }
            if !stem.isEmpty, stem.allSatisfy({ $0.isASCII && $0.isNumber }) {
                return false
            }
        }

        if (last == "." || last == "?"), index + 1 < tokens.count {
            let end = min(tokens.count, index + 5)
            let nextPhrase = tokens[(index + 1)..<end]
                .map { normalizeApostrophe($0.trimmingCharacters(in: edgeQuotes)) }
                .joined(separator: " ")
            let range = NSRange(nextPhrase.startIndex..<nextPhrase.endIndex, in: nextPhrase)

            if questionLeadRegex.firstMatch(in: nextPhrase, range: range) != nil {
                return false
            }

            if last == ".", separatesStatements(tokens, at: index, nextPhrase: nextPhrase) {
                return false
            }

            // A restarted answer still begins a new sentence. Removing
            // the question mark can make Hex retain both starts.
            if last == "?", nextPhrase.wholeMatch(of: /(I|We|You|They|She|He|It) (\w+) \1 \2/) != nil {
                return false
            }

            if last == "?",
               answerLeadRegex.firstMatch(in: nextPhrase, range: range) != nil,
               finiteVerbRegex.firstMatch(in: nextPhrase, range: range) != nil {
                return false
            }
        }

        return true
    }

    private static func lowercasingSentenceStartIfSafe(
        _ token: String,
        protectedWords: Set<String>, tagger: inout NLTagger?
    ) -> String {
        guard let firstIndex = token.firstIndex(where: { $0.isLetter }) else {
            return token
        }

        let bare = bareWord(token)
        guard !bare.isEmpty else { return token }

        // Keep "I" and its contractions capitalized.
        let normalizedBare = normalizeApostrophe(bare)
        if normalizedBare == "I" || normalizedBare.hasPrefix("I'") {
            return token
        }

        let letters = bare.filter(\.isLetter)
        guard letters.count >= 2 else { return token }

        // Require strict Title-Case: first letter uppercase, all remaining letters lowercase.
        let letterArray = Array(letters)
        guard letterArray[0].isUppercase,
              letterArray.dropFirst().allSatisfy(\.isLowercase) else {
            return token
        }

        if CleanupV3Safety.caseLocked(bare) {
            return token
        }

        let lowerBare = normalizedBare.lowercased()
        if protectedWords.contains(lowerBare) || daysAndMonths.contains(lowerBare) || SmartSpacing.builtInProtectedBrands.contains(lowerBare) {
            return token
        }

        // Preserve named entities (people, places, organizations).
        let probeTarget: String
        if let possessiveRange = normalizedBare.range(of: "'s", options: [.anchored, .backwards]) {
            probeTarget = String(normalizedBare[..<possessiveRange.lowerBound])
        } else {
            probeTarget = bare
        }
        if !probeTarget.isEmpty && isNamedEntity(probeTarget, shared: &tagger) {
            return token
        }

        var updated = token
        let lowered = String(token[firstIndex]).lowercased()
        guard lowered.count == 1 else { return token }
        updated.replaceSubrange(firstIndex...firstIndex, with: lowered)
        return updated
    }

    private static func isNamedEntity(_ word: String, shared: inout NLTagger?) -> Bool {
        let probe = "See \(word) today."
        let tagger = shared ?? NLTagger(tagSchemes: [.nameType])
        shared = tagger
        tagger.string = probe
        guard let wordRange = probe.range(of: word) else { return false }
        let tag = tagger.wordTag(atUTF16Offset: wordRange.lowerBound.utf16Offset(in: probe), scheme: .nameType)
        guard let tag else { return false }
        return tag == .personalName || tag == .placeName || tag == .organizationName
    }

    private static func bareWord(_ token: String) -> String {
        let scalars = Array(token.unicodeScalars)
        var start = 0
        while start < scalars.count {
            let ch = scalars[start]
            if ch.properties.isAlphabetic || isNumeric(ch) || ch == "_" || ch == "$" || ch == "#" {
                break
            }
            start += 1
        }
        var end = scalars.count
        while end > start {
            let ch = scalars[end - 1]
            if ch.properties.isAlphabetic || isNumeric(ch) || ch == "_" || ch == "%" {
                break
            }
            end -= 1
        }
        guard start < end else { return "" }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start..<end])
        return String(view)
    }

    private static func isNumeric(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber:
            true
        default:
            false
        }
    }

    private static func normalizeApostrophe(_ string: String) -> String {
        string.replacingOccurrences(of: "\u{2019}", with: "'")
    }
}
