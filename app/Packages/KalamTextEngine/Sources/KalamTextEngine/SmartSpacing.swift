import Foundation
import NaturalLanguage

public enum SmartSpacing {
    private static let closingNoSpacePunctuation: Set<Character> = [
        ",", ".", "?", "!", ";", ":", ")", "]", "}",
        "，", "。", "？", "！", "；", "：", "、", "」", "』", "】", "）"
    ]

    private static let leadingSpaceAfterPunctuation: Set<Character> = [
        ".", ",", ";", ":", "!", "?", "…", ")", "]", "}", "”", "’", "»"
    ]

    private static let sentenceEndingPunctuation: Set<Character> = [
        ".", "?", "!", "…", "。", "？", "！", ":"
    ]

    private static let closingQuotesAndBrackets: Set<Character> = [
        "”", "’", ")", "]", "}", "»", "」", "』", "】", "）", "\"", "'"
    ]

    private static let openingQuotesAndBrackets: Set<Character> = [
        "(", "[", "{", "“", "‘", "«", "「", "『", "【", "（"
    ]

    private static let midSentenceContinuingPunctuation: Set<Character> = [
        ",", ";", "،", "、"
    ]

    private static let cjkPunctuation: Set<Character> = [
        "。", "，", "！", "？", "；", "：", "、",
        "「", "」", "『", "』", "【", "】", "（", "）",
        "《", "》", "〈", "〉", "・", "～"
    ]

    private static let horizontalWhitespace: Set<Character> = [
        " ", "\t", "\u{00A0}", "\u{2007}", "\u{202F}"
    ]

    /// Everyday-word brand, product, and language names whose `NLTagger` lemma
    /// is lowercase (or whose capitalization should always survive mid-sentence).
    static let builtInProtectedBrands: Set<String> = [
        "slack", "linear", "chrome", "rust", "docker", "notion", "swift",
        "apple", "safari", "python", "metal", "claude", "gemini", "cursor",
        "xcode", "postgres", "redis", "stripe", "zoom", "figma", "teams",
        "word", "excel", "outlook", "arc", "brave", "obsidian", "raycast",
        "kalam", "github", "gitlab", "vercel", "cloudflare", "supabase",
        "mail", "notes", "finder", "terminal", "messages", "calendar",
        "keynote", "pages", "numbers", "preview"
    ]

    /// Layer 1 fast path: unambiguous English glue words and contractions that
    /// are never standalone sentence-internal proper nouns (excludes `i`, `may`, `will`).
    private static let unambiguousContinuationWords: Set<String> = [
        // Articles & determiners
        "a", "an", "the", "this", "that", "these", "those", "another",
        "each", "every", "either", "neither", "both", "some", "any", "several",
        "such", "my", "your", "his", "her", "its", "our", "their",
        // Conjunctions
        "and", "or", "but", "nor", "yet", "so", "because", "although",
        "though", "unless", "until", "whereas", "while", "whether", "if",
        "since", "once", "before", "after", "whenever", "wherever",
        // Prepositions
        "in", "on", "at", "to", "for", "of", "with", "from", "by", "about",
        "into", "onto", "upon", "over", "under", "between", "among", "through",
        "during", "without", "within", "against", "across", "around", "behind",
        "below", "beside", "beyond", "toward", "towards", "via", "per",
        // Pronouns (excluding `I` and `I'…`)
        "me", "you", "he", "him", "she", "it", "we", "us", "they", "them",
        "myself", "yourself", "himself", "herself", "itself", "ourselves", "themselves",
        "who", "whom", "whose", "which", "what", "whatever", "whichever",
        "someone", "anyone", "everyone", "noone", "something", "anything", "everything",
        "nothing", "somewhere", "anywhere", "everywhere", "nowhere",
        // Auxiliaries, copulas, and modals (excluding `may` and `will`)
        "is", "are", "was", "were", "be", "been", "being", "am",
        "has", "have", "had", "having", "do", "does", "did", "doing",
        "can", "could", "should", "would", "shall", "might", "must",
        // Common unambiguous adverbs / discourse glue
        "also", "just", "not", "never", "always", "often", "already", "still",
        "even", "only", "really", "actually", "probably", "definitely",
        "maybe", "perhaps", "usually", "normally", "generally", "especially",
        "particularly", "specifically", "however", "therefore", "moreover",
        "furthermore", "meanwhile", "otherwise", "instead", "almost", "nearly",
        "quite", "rather", "very", "too", "here", "there", "where", "when", "why", "how",
        "then", "now", "else", "again",
        // Extra unambiguous continuation tokens safe for chunk-boundary joining
        // without NLTagger fallback (where open-class sentence starters stay capped).
        "no", "various", "yeah",
        // Contractions (normalized straight apostrophe; excludes `i'…`)
        "it's", "that's", "there's", "here's", "what's", "who's", "where's",
        "when's", "why's", "how's", "he's", "she's", "let's",
        "we're", "you're", "they're",
        "we've", "you've", "they've", "could've", "should've", "would've",
        "we'll", "you'll", "they'll", "he'll", "she'll", "it'll", "that'll",
        "we'd", "you'd", "they'd", "he'd", "she'd", "it'd", "that'd",
        "don't", "doesn't", "didn't", "can't", "couldn't", "shouldn't",
        "wouldn't", "won't", "isn't", "aren't", "wasn't", "weren't",
        "hasn't", "haven't", "hadn't", "mustn't", "needn't", "ain't"
    ]

    private static let maxWindowCharacters = 80
    private static let maxWindowWords = 8

    /// Keep ellipses and punctuation-only dictations intact.
    public static func searchQuery(_ text: String) -> String {
        guard text.last == "." else { return text }
        let query = text.dropLast()
        guard query.last != ".", query.contains(where: { !$0.isWhitespace }) else { return text }
        return String(query)
    }

    /// Adjusts `text` for insertion at a collapsed caret in `document` given by UTF-16 `selection`.
    /// Returns `text` unchanged for non-empty selections, document start, or invalid/mid-surrogate ranges.
    public static func adjust(
        _ text: String,
        in document: String,
        selection: NSRange,
        protectedLeadingWords: Set<String> = []
    ) -> String {
        guard !text.isEmpty, selection.length == 0, selection.location > 0 else {
            return text
        }
        let utf16 = document.utf16
        guard selection.location <= utf16.count else {
            return text
        }
        let utf16Index = utf16.index(utf16.startIndex, offsetBy: selection.location)
        // Require an exact Unicode Character boundary so mid-surrogate or
        // mid-grapheme offsets return `text` unchanged instead of rounding.
        guard let cursor = utf16Index.samePosition(in: document),
              cursor > document.startIndex else {
            return text
        }
        let prefix = document[..<cursor]
        guard let immediatePrev = prefix.last else {
            return text
        }

        let addSpace = needsLeadingSpace(after: immediatePrev, before: text, preceding: prefix)
        let body = adjustMidSentenceCase(
            text,
            preceding: prefix,
            protectedLeadingWords: protectedLeadingWords,
            allowLeadingQuote: false
        ).text
        return addSpace ? " " + body : body
    }

    /// Whether a single leading space should be inserted between `previous` and `text`.
    public static func needsLeadingSpace(after previous: Character, before text: String) -> Bool {
        needsLeadingSpace(after: previous, before: text, preceding: nil)
    }

    static func needsLeadingSpace(
        after previous: Character,
        before text: String,
        preceding prefix: Substring?
    ) -> Bool {
        guard let first = text.first else { return false }
        if first.isWhitespace || closingNoSpacePunctuation.contains(first) {
            return false
        }
        if cjkPunctuation.contains(previous) {
            return false
        }
        let prevCJK = isCJKCharacter(previous)
        let firstCJK = isCJKCharacter(first)
        if prevCJK && firstCJK {
            return false
        }
        if prevCJK && isASCIIAlphanumeric(first) {
            return true
        }
        if isASCIIAlphanumeric(previous) && firstCJK {
            return true
        }
        if (previous == "\"" || previous == "'"), let prefix {
            // Only treat a straight quote as closing (space-after) when the
            // character immediately before it is non-whitespace and not an opener.
            let end = prefix.index(before: prefix.endIndex)
            guard end > prefix.startIndex else { return false }
            let beforeQuote = prefix[prefix.index(before: end)]
            if beforeQuote.isWhitespace || beforeQuote.isNewline ||
                openingQuotesAndBrackets.contains(beforeQuote) {
                return false
            }
            return true
        }
        if previous.isLetter || previous.isNumber || leadingSpaceAfterPunctuation.contains(previous) {
            return true
        }
        return isEmoji(previous)
    }

    /// Extracts lowercased leading word tokens (and apostrophe-stripped bases) from
    /// enabled dictionary entries whose replacement begins with an uppercase letter.
    public static func protectedLeadingWords(from engine: CompiledReplacementEngine) -> Set<String> {
        engine.protectedLeadingWords
    }

    static func protectedLeadingWords(rules: [CompiledRule]) -> Set<String> {
        var protected = Set<String>()
        for rule in rules where rule.entry.isEnabled {
            let trimmed = rule.entry.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = trimmed.first, first.isLetter, first.isUppercase else { continue }
            let token = leadingWordToken(in: trimmed)
            guard !token.isEmpty else { continue }
            let lowerToken = token.lowercased().replacingOccurrences(of: "’", with: "'")
            let lowerBase = baseToken(from: lowerToken)
            protected.insert(lowerToken)
            protected.insert(lowerBase)
        }
        return protected
    }

    static func adjustMidSentenceCase(
        _ text: String,
        preceding prefix: Substring,
        protectedLeadingWords: Set<String>,
        allowLeadingQuote: Bool = false,
        allowNLTaggerFallback: Bool = true,
        guardTitleCaseFollower: Bool = false
    ) -> (text: String, lowercasedUTF16Offset: Int?) {
        var tagger: NLTagger? = nil
        return adjustMidSentenceCase(
            text,
            preceding: prefix,
            protectedLeadingWords: protectedLeadingWords,
            allowLeadingQuote: allowLeadingQuote,
            allowNLTaggerFallback: allowNLTaggerFallback,
            guardTitleCaseFollower: guardTitleCaseFollower,
            tagger: &tagger
        )
    }

    static func adjustMidSentenceCase(
        _ text: String,
        preceding prefix: Substring,
        protectedLeadingWords: Set<String>,
        allowLeadingQuote: Bool = false,
        allowNLTaggerFallback: Bool = true,
        guardTitleCaseFollower: Bool = false,
        tagger sharedTagger: inout NLTagger?
    ) -> (text: String, lowercasedUTF16Offset: Int?) {
        guard isMidSentencePreceding(prefix), !text.isEmpty else {
            return (text, nil)
        }

        var wordStart = text.startIndex
        var utf16Offset = 0
        if allowLeadingQuote, let lead = text.first, lead == "\"" || lead == "“" || lead == "'" || lead == "‘" {
            wordStart = text.index(after: wordStart)
            utf16Offset = lead.utf16.count
        }
        guard wordStart < text.endIndex else {
            return (text, nil)
        }

        let candidateSlice = text[wordStart...]
        guard let first = candidateSlice.first, first.isLetter, first.isUppercase, isLatinCharacter(first) else {
            return (text, nil)
        }
        let lowerFirst = String(first).lowercased()
        // Require identical UTF-16 width so aligned TranscriptTiming offsets never shift.
        guard lowerFirst.utf16.count == String(first).utf16.count else {
            return (text, nil)
        }

        let candidateText = String(candidateSlice)
        let token = leadingWordToken(in: candidateText)
        guard !token.isEmpty else {
            return (text, nil)
        }

        // Only plain title-case words are candidates (skip ALL-CAPS acronyms and camelCase).
        for ch in token.dropFirst() where ch.isLetter && !ch.isLowercase {
            return (text, nil)
        }

        let lowerToken = token.lowercased().replacingOccurrences(of: "’", with: "'")
        let lowerBase = baseToken(from: lowerToken)

        if lowerBase == "i" {
            return (text, nil)
        }
        if protectedLeadingWords.contains(lowerToken) ||
            protectedLeadingWords.contains(lowerBase) ||
            builtInProtectedBrands.contains(lowerToken) ||
            builtInProtectedBrands.contains(lowerBase) {
            return (text, nil)
        }

        if guardTitleCaseFollower, hasTitleCaseFollower(in: candidateText, after: token) {
            return (text, nil)
        }

        // Layer 1: fast path for unambiguous glue words and contractions.
        if unambiguousContinuationWords.contains(lowerToken) {
            let afterFirst = text.index(after: wordStart)
            return (String(text[..<wordStart]) + lowerFirst + text[afterFirst...], utf16Offset)
        }

        guard allowNLTaggerFallback else {
            return (text, nil)
        }

        // Layer 2: bounded in-process NLTagger context check.
        let beforeWindow = extractBeforeWindow(from: prefix)
        guard !beforeWindow.isEmpty else { return (text, nil) }
        let afterWindow = extractAfterWindow(from: candidateText)
        guard !afterWindow.isEmpty else { return (text, nil) }

        let joined = beforeWindow + " " + afterWindow
        let targetIndex = joined.index(joined.startIndex, offsetBy: beforeWindow.count + 1)

        let tagger = sharedTagger ?? {
            let created = NLTagger(tagSchemes: [.lemma, .nameType, .nameTypeOrLexicalClass])
            sharedTagger = created
            return created
        }()
        tagger.string = joined
        tagger.setLanguage(.english, range: joined.startIndex..<joined.endIndex)

        let (nameTag, _) = tagger.tag(at: targetIndex, unit: .word, scheme: .nameType)
        if nameTag == .personalName || nameTag == .organizationName || nameTag == .placeName {
            return (text, nil)
        }

        let (lemmaTag, _) = tagger.tag(at: targetIndex, unit: .word, scheme: .lemma)
        guard let lemma = lemmaTag?.rawValue, let lemmaFirst = lemma.first, lemmaFirst.isLowercase else {
            return (text, nil)
        }

        let afterFirst = text.index(after: wordStart)
        return (String(text[..<wordStart]) + lowerFirst + text[afterFirst...], utf16Offset)
    }

    private static func isMidSentencePreceding(_ prefix: Substring) -> Bool {
        var idx = prefix.endIndex
        while idx > prefix.startIndex {
            let prev = prefix.index(before: idx)
            if horizontalWhitespace.contains(prefix[prev]) {
                idx = prev
            } else {
                break
            }
        }
        guard idx > prefix.startIndex else { return false }

        idx = prefix.index(before: idx)
        var current = prefix[idx]
        if current.isNewline || sentenceEndingPunctuation.contains(current) {
            return false
        }

        while closingQuotesAndBrackets.contains(current) {
            guard idx > prefix.startIndex else { return false }
            idx = prefix.index(before: idx)
            current = prefix[idx]
            if current.isWhitespace || current.isNewline ||
                openingQuotesAndBrackets.contains(current) ||
                sentenceEndingPunctuation.contains(current) {
                return false
            }
        }

        return current.isLetter || current.isNumber || midSentenceContinuingPunctuation.contains(current)
    }

    private static func extractBeforeWindow(from prefix: Substring) -> String {
        var end = prefix.endIndex
        while end > prefix.startIndex {
            let prev = prefix.index(before: end)
            if horizontalWhitespace.contains(prefix[prev]) {
                end = prev
            } else {
                break
            }
        }
        guard end > prefix.startIndex else { return "" }

        var start = end
        var charCount = 0
        var wordCount = 0
        var inWord = false

        while start > prefix.startIndex && charCount < maxWindowCharacters {
            let prev = prefix.index(before: start)
            let ch = prefix[prev]
            if ch.isNewline || sentenceEndingPunctuation.contains(ch) {
                break
            }
            if ch.isWhitespace {
                if inWord {
                    wordCount += 1
                    inWord = false
                    if wordCount >= maxWindowWords {
                        break
                    }
                }
            } else {
                inWord = true
            }
            start = prev
            charCount += 1
        }

        return prefix[start..<end].trimmingCharacters(in: .whitespaces)
    }

    private static func extractAfterWindow(from text: String) -> String {
        var end = text.startIndex
        var charCount = 0
        var wordCount = 0
        var inWord = false

        while end < text.endIndex && charCount < maxWindowCharacters {
            let ch = text[end]
            if ch.isNewline {
                break
            }
            if ch.isWhitespace {
                if inWord {
                    wordCount += 1
                    inWord = false
                    if wordCount >= maxWindowWords {
                        break
                    }
                }
            } else {
                inWord = true
            }
            end = text.index(after: end)
            charCount += 1
        }

        return text[text.startIndex..<end].trimmingCharacters(in: .whitespaces)
    }

    private static func hasTitleCaseFollower(in candidateText: String, after leadingToken: String) -> Bool {
        guard let tokenEnd = candidateText.index(
            candidateText.startIndex,
            offsetBy: leadingToken.count,
            limitedBy: candidateText.endIndex
        ) else {
            return false
        }
        let remainder = candidateText[tokenEnd...].split(whereSeparator: \.isWhitespace)
        guard let rawNext1 = remainder.first else { return false }
        let next1 = stripTokenEdgePunctuation(rawNext1)
        if isSingleCapitalTitleWord(next1) {
            return true
        }
        if (next1 == "the" || next1 == "a" || next1 == "an"), remainder.count >= 2 {
            let next2 = stripTokenEdgePunctuation(remainder[remainder.index(after: remainder.startIndex)])
            if isSingleCapitalTitleWord(next2) {
                return true
            }
        }
        return false
    }

    private static func stripTokenEdgePunctuation(_ raw: Substring) -> String {
        var slice = raw
        while let first = slice.first, openingQuotesAndBrackets.contains(first) || first == "\"" || first == "'" {
            slice = slice.dropFirst()
        }
        while let last = slice.last, closingNoSpacePunctuation.contains(last) || closingQuotesAndBrackets.contains(last) {
            slice = slice.dropLast()
        }
        return String(slice)
    }

    private static func isSingleCapitalTitleWord(_ word: String) -> Bool {
        guard word.count >= 2,
              let first = word.first, first.isLetter, first.isUppercase, isLatinCharacter(first) else {
            return false
        }
        let normalized = word.lowercased().replacingOccurrences(of: "’", with: "'")
        if normalized == "i'm" || normalized == "i'll" || normalized == "i've" || normalized == "i'd" {
            return false
        }
        return word.dropFirst().allSatisfy { ch in
            (ch.isLetter && ch.isLowercase) || ch == "'" || ch == "’"
        }
    }

    private static func leadingWordToken(in text: String) -> String {
        var end = text.startIndex
        while end < text.endIndex {
            let ch = text[end]
            if ch.isLetter {
                end = text.index(after: end)
            } else if (ch == "'" || ch == "’") && end > text.startIndex {
                let next = text.index(after: end)
                if next < text.endIndex && text[next].isLetter {
                    end = next
                } else {
                    break
                }
            } else {
                break
            }
        }
        return String(text[text.startIndex..<end])
    }

    private static func baseToken(from lowerToken: String) -> String {
        if let apostrophe = lowerToken.firstIndex(of: "'") {
            return String(lowerToken[..<apostrophe])
        }
        return lowerToken
    }

    private static func lowercaseFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        let afterFirst = text.index(after: text.startIndex)
        return String(first).lowercased() + text[afterFirst...]
    }

    private static func isASCIIAlphanumeric(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
    }

    private static func isLatinCharacter(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x0041...0x007A).contains(v) || (0x00C0...0x024F).contains(v) || (0x1E00...0x1EFF).contains(v)
    }

    private static func isEmoji(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        if scalar.isASCII { return false }
        return ch.unicodeScalars.contains { $0.properties.isEmojiPresentation || $0.properties.isEmoji }
    }

    private static func isCJKCharacter(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x20000...0x2A6DF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0x3040...0x309F).contains(v)
            || (0x30A0...0x30FF).contains(v)
            || (0xAC00...0xD7AF).contains(v)
            || (0x1100...0x11FF).contains(v)
            || (0x3130...0x318F).contains(v)
            || (0x3100...0x312F).contains(v)
    }
}
