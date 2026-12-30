import Foundation
import NaturalLanguage

/// Conservatively restores capitalization for unambiguous proper nouns (days,
/// unambiguous months, languages, and `NLTagger`-verified places) when ASR
/// emits them lowercase. Deliberately leaves sentence starts, personal names,
/// pronouns, and ambiguous common words untouched.
public enum ProperNounRestorer {
    private static let unambiguousProperNouns: Set<String> = [
        // Days of the week
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        // 9 unambiguous months (excludes march, may, august)
        "january", "february", "april", "june", "july",
        "september", "october", "november", "december",
        // Unambiguous languages (excludes polish, china, turkey, etc.)
        "english", "french", "spanish", "german", "japanese", "korean",
        "chinese", "mandarin", "cantonese", "arabic", "hindi", "italian",
        "portuguese", "russian", "swedish", "norwegian", "danish", "finnish",
        "greek", "hebrew", "latin", "vietnamese", "thai", "turkish",
        "ukrainian", "czech", "hungarian", "romanian", "indonesian", "swahili",
        "bengali", "urdu", "punjabi", "tamil", "telugu", "persian", "farsi",
        "tagalog"
    ]

    private static let blockedKinds: Set<ProtectedSpan.Kind> = [.link, .phoneNumber]

    public static func restore(
        in text: String,
        protectedSpans: [ProtectedSpan] = [],
        protectedLowercaseTerms: Set<String> = []
    ) -> (text: String, edits: Int) {
        var tagger: NLTagger? = nil
        return restore(
            in: text,
            protectedSpans: protectedSpans,
            protectedLowercaseTerms: protectedLowercaseTerms,
            tagger: &tagger
        )
    }

    static func restore(
        in text: String,
        protectedSpans: [ProtectedSpan] = [],
        protectedLowercaseTerms: Set<String> = [],
        tagger: inout NLTagger?
    ) -> (text: String, edits: Int) {
        guard !text.isEmpty else { return (text, 0) }

        let hasBlockedSpans = !protectedSpans.isEmpty && protectedSpans.contains { blockedKinds.contains($0.kind) }
        var replacements: [(nsRange: NSRange, capitalized: String)] = []
        var nonAllowlistCandidates: [(range: Range<String.Index>, nsRange: NSRange, word: String)] = []

        // Lightweight direct word-span scan avoids NLTokenizer allocation per call.
        var cursor = text.startIndex
        while cursor < text.endIndex {
            while cursor < text.endIndex && !text[cursor].isLetter {
                cursor = text.index(after: cursor)
            }
            let wordStart = cursor
            var allLowerLatin = true
            while cursor < text.endIndex {
                let ch = text[cursor]
                if ch.isLetter {
                    if allLowerLatin && !isLowercaseLatinChar(ch) {
                        allLowerLatin = false
                    }
                    cursor = text.index(after: cursor)
                } else {
                    break
                }
            }
            guard allLowerLatin else { continue }
            let wordEnd = cursor
            let range = wordStart..<wordEnd
            let word = String(text[range])
            guard word.count >= 2 else { continue }
            // Keep contractions like "don't" or "let's" intact (apostrophe-attached tokens).
            if isContractionOrApostropheAdjacent(range, in: text) { continue }
            guard !isAdjacentToIdentifierOrPath(range, in: text) else { continue }
            guard !protectedLowercaseTerms.contains(word) else { continue }

            let nsRange = NSRange(range, in: text)
            if hasBlockedSpans && ProtectedSpanDetector.containsIntersection(protectedSpans, with: nsRange, kinds: blockedKinds) {
                continue
            }

            if unambiguousProperNouns.contains(word) {
                replacements.append((nsRange, capitalizeFirst(word)))
            } else if word.count >= 3 {
                nonAllowlistCandidates.append((range, nsRange, word))
            }
        }

        if !nonAllowlistCandidates.isEmpty {
            let sharedTagger = tagger ?? {
                let created = NLTagger(tagSchemes: [.lemma, .nameType, .nameTypeOrLexicalClass])
                tagger = created
                return created
            }()
            sharedTagger.string = text
            sharedTagger.setLanguage(.english, range: text.startIndex..<text.endIndex)

            let placeCandidates = nonAllowlistCandidates.filter { candidate in
                let (lemmaTag, _) = sharedTagger.tag(at: candidate.range.lowerBound, unit: .word, scheme: .lemma)
                guard let lemma = lemmaTag?.rawValue,
                      let first = lemma.first,
                      first.isUppercase,
                      lemma.lowercased() == candidate.word else {
                    return false
                }
                return true
            }

            var pending = placeCandidates
            var acceptedAnyInPass = true
            var workingText = text
            while acceptedAnyInPass && !pending.isEmpty {
                acceptedAnyInPass = false
                var stillPending: [(range: Range<String.Index>, nsRange: NSRange, word: String)] = []
                var newlyAccepted: [(nsRange: NSRange, capitalized: String)] = []
                for candidate in pending {
                    if let currentRange = Range(candidate.nsRange, in: workingText),
                       isVerifiedPlaceName(currentRange, word: candidate.word, in: workingText, using: sharedTagger) {
                        newlyAccepted.append((candidate.nsRange, capitalizeFirst(candidate.word)))
                        acceptedAnyInPass = true
                    } else {
                        stillPending.append(candidate)
                    }
                }
                if !newlyAccepted.isEmpty {
                    replacements.append(contentsOf: newlyAccepted)
                    if !stillPending.isEmpty {
                        // Re-check rejected place candidates with newly accepted places capitalized
                        // so lists like "india brazil canada australia" converge in one call (idempotent).
                        let buffer = NSMutableString(string: workingText)
                        for item in newlyAccepted.sorted(by: { $0.nsRange.location > $1.nsRange.location }) {
                            buffer.replaceCharacters(in: item.nsRange, with: item.capitalized)
                        }
                        workingText = String(buffer)
                    }
                }
                pending = stillPending
            }
        }

        guard !replacements.isEmpty else { return (text, 0) }
        replacements.sort { $0.nsRange.location < $1.nsRange.location }

        let updated = NSMutableString(string: text)
        for replacement in replacements.reversed() {
            updated.replaceCharacters(in: replacement.nsRange, with: replacement.capitalized)
        }
        return (String(updated), replacements.count)
    }

    /// Extracts lowercased word tokens from enabled case-sensitive dictionary
    /// triggers so proper-noun restoration never prevents an exact trigger match.
    public static func caseSensitiveTriggerWords(from engine: CompiledReplacementEngine) -> Set<String> {
        engine.protectedLowercaseTerms
    }

    static func caseSensitiveTriggerWords(rules: [CompiledRule]) -> Set<String> {
        var words: Set<String> = []
        for rule in rules where rule.entry.isEnabled && !rule.entry.caseInsensitive {
            let trigger = rule.entry.trigger.lowercased()
            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.string = trigger
            tokenizer.enumerateTokens(in: trigger.startIndex..<trigger.endIndex) { range, _ in
                let word = String(trigger[range])
                if !word.isEmpty {
                    words.insert(word)
                }
                return true
            }
        }
        return words
    }

    private static func isVerifiedPlaceName(
        _ range: Range<String.Index>,
        word: String,
        in text: String,
        using tagger: NLTagger
    ) -> Bool {
        let before = surroundingWords(before: range.lowerBound, in: text, maxWords: 3)
        let after = surroundingWords(after: range.upperBound, in: text, maxWords: 3)
        let titleWord = capitalizeFirst(word)

        let prefix = before.isEmpty ? "" : before + " "
        let suffix = after.isEmpty ? "" : " " + after
        let window = prefix + titleWord + suffix

        tagger.string = window
        tagger.setLanguage(.english, range: window.startIndex..<window.endIndex)
        let targetIndex = window.index(window.startIndex, offsetBy: prefix.count)
        let (nameTag, _) = tagger.tag(at: targetIndex, unit: .word, scheme: .nameType)
        return nameTag == .placeName
    }

    private static func surroundingWords(before index: String.Index, in text: String, maxWords: Int) -> String {
        var start = index
        var wordsSeen = 0
        var inWord = false
        while start > text.startIndex {
            let prev = text.index(before: start)
            let ch = text[prev]
            if ch.isNewline || ".!?;".contains(ch) {
                break
            }
            if ch.isWhitespace {
                if inWord {
                    wordsSeen += 1
                    inWord = false
                    if wordsSeen >= maxWords { break }
                }
            } else {
                inWord = true
            }
            start = prev
        }
        return text[start..<index].trimmingCharacters(in: .whitespaces)
    }

    private static func surroundingWords(after index: String.Index, in text: String, maxWords: Int) -> String {
        var end = index
        var wordsSeen = 0
        var inWord = false
        while end < text.endIndex {
            let ch = text[end]
            if ch.isNewline || ".!?;".contains(ch) {
                break
            }
            if ch.isWhitespace {
                if inWord {
                    wordsSeen += 1
                    inWord = false
                    if wordsSeen >= maxWords { break }
                }
            } else {
                inWord = true
            }
            end = text.index(after: end)
        }
        return text[index..<end].trimmingCharacters(in: .whitespaces)
    }

    private static func isContractionOrApostropheAdjacent(_ range: Range<String.Index>, in text: String) -> Bool {
        if range.lowerBound > text.startIndex {
            let prev = text[text.index(before: range.lowerBound)]
            if prev == "'" || prev == "’" {
                let prevIdx = text.index(before: range.lowerBound)
                if prevIdx > text.startIndex && text[text.index(before: prevIdx)].isLetter {
                    return true
                }
            }
        }
        if range.upperBound < text.endIndex {
            let next = text[range.upperBound]
            if next == "'" || next == "’" {
                let afterIdx = text.index(after: range.upperBound)
                if afterIdx < text.endIndex && text[afterIdx].isLetter {
                    return true
                }
            }
        }
        return false
    }

    private static func isAdjacentToIdentifierOrPath(_ range: Range<String.Index>, in text: String) -> Bool {
        if range.lowerBound > text.startIndex {
            let prevIdx = text.index(before: range.lowerBound)
            let prev = text[prevIdx]
            if prev.isNumber || prev == "/" || prev == "\\" || prev == "_" || prev == "@" {
                return true
            }
            if prev == ".", prevIdx > text.startIndex {
                let beforeDot = text[text.index(before: prevIdx)]
                if beforeDot.isLetter || beforeDot.isNumber {
                    return true
                }
            }
        }
        if range.upperBound < text.endIndex {
            let next = text[range.upperBound]
            if next.isNumber || next == "/" || next == "\\" || next == "_" || next == "@" {
                return true
            }
            if next == "." {
                let afterDotIdx = text.index(after: range.upperBound)
                if afterDotIdx < text.endIndex && text[afterDotIdx].isLetter {
                    return true
                }
            }
        }
        return false
    }

    @inline(__always)
    private static func isLowercaseLatinChar(_ ch: Character) -> Bool {
        guard ch.isLowercase, let scalar = ch.unicodeScalars.first else {
            return false
        }
        let v = scalar.value
        return (0x0061...0x007A).contains(v)
            || (0x00DF...0x00FF).contains(v)
            || (0x0100...0x024F).contains(v)
    }

    private static func capitalizeFirst(_ word: String) -> String {
        guard let first = word.first else { return word }
        return String(first).uppercased() + word[word.index(after: word.startIndex)...]
    }
}
