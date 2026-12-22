import Foundation
import NaturalLanguage

/// Restricts Hex neural cleanup to English text so non-English words (such as German "um" = "at")
/// are never deleted as English fillers.
public enum HexLanguageGate {
    private static let shortUtteranceWordLimit = 3
    private static let shortNonEnglishConfidenceFloor = 0.70
    private static let shortEnglishConfidenceCeiling = 0.30
    private static let longEnglishConfidenceFloor = 0.50

    public static func isEligible(_ text: String, isEnglishOnlyModel: Bool) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        var hasLetter = false
        for scalar in trimmed.unicodeScalars {
            if isDisallowedNonLatinScript(scalar) {
                return false
            }
            if scalar.properties.isAlphabetic {
                hasLetter = true
            }
        }
        guard hasLetter else { return false }

        if isEnglishOnlyModel {
            return true
        }

        let wordCount = countWords(in: trimmed)
        // Strip leading hesitation fillers ("um") because they collide with Portuguese/Indonesian
        // words on short or brand-containing English phrases (e.g. "Um, please open kalam app today.").
        // Mid-sentence words (such as German "um" = "at") remain untouched.
        // Only strip when at least one alphabetic word remains; never strip "um" from "um 3".
        let stripped = stripLeadingFillers(from: trimmed)
        let strippedHasLetter = stripped.unicodeScalars.contains(where: \.properties.isAlphabetic)
        let didStrip = stripped != trimmed
        if didStrip && !strippedHasLetter {
            // Cannot disambiguate e.g. German "um 3" ("at 3") from English "um 3".
            return false
        }
        let recognitionText = didStrip ? stripped : trimmed

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(recognitionText)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 3)
        let englishScore = hypotheses[.english] ?? 0
        let dominant = recognizer.dominantLanguage

        if wordCount < shortUtteranceWordLimit {
            // If we stripped a leading "um" from a 2-word phrase (e.g. "um gato" vs "Um, hello."),
            // require that the remaining token is not classified as non-English with moderate confidence.
            if didStrip {
                return dominant == .english || englishScore >= 0.40
            }
            if let dominant,
               dominant != .english,
               (hypotheses[dominant] ?? 0) >= shortNonEnglishConfidenceFloor,
               englishScore < shortEnglishConfidenceCeiling {
                return false
            }
            return true
        }

        return dominant == .english || englishScore >= longEnglishConfidenceFloor
    }

    private static let leadingFillerPattern = try! NSRegularExpression(
        pattern: #"(?i)^(?:(?:um|umm|uh|uhh|uhm|erm|ah)(?:[,.;:\s]+|$))+"#
    )

    private static func stripLeadingFillers(from text: String) -> String {
        let range = NSRange(location: 0, length: text.utf16.count)
        let stripped = leadingFillerPattern.stringByReplacingMatches(in: text, range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? text : stripped
    }

    private static func countWords(in text: String) -> Int {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var count = 0
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { _, _ in
            count += 1
            return true
        }
        return count
    }

    /// Rejects scripts outside Latin/Common/Inherited (CJK, Kana, Hangul, Arabic, Cyrillic,
    /// Greek, Hebrew, Devanagari, Thai, etc.).
    private static func isDisallowedNonLatinScript(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v < 0x0370 { return false }
        // General punctuation, arrows, currency, letterlike, math, dashes, smart quotes, etc.
        if (0x1E00...0x1EFF).contains(v) { return false } // Latin Extended Additional
        if (0x2000...0x2BFF).contains(v) { return false } // General Punctuation, Symbols, Currency
        if (0x2C60...0x2C7F).contains(v) { return false } // Latin Extended-C
        if (0xA720...0xA7FF).contains(v) { return false } // Latin Extended-D
        if (0xAB30...0xAB6F).contains(v) { return false } // Latin Extended-E
        if (0xFE00...0xFE0F).contains(v) { return false } // Variation Selectors
        if v >= 0x1F000 { return false } // Emoji & supplementary symbols

        return (0x0370...0x03FF).contains(v)     // Greek & Coptic
            || (0x0400...0x052F).contains(v)     // Cyrillic
            || (0x0530...0x058F).contains(v)     // Armenian
            || (0x0590...0x05FF).contains(v)     // Hebrew
            || (0x0600...0x06FF).contains(v)     // Arabic
            || (0x0750...0x077F).contains(v)     // Arabic Supplement
            || (0x08A0...0x08FF).contains(v)     // Arabic Extended-A
            || (0x0900...0x0D7F).contains(v)     // Indic scripts (Devanagari..Malayalam)
            || (0x0E00...0x0EFF).contains(v)     // Thai & Lao
            || (0x0F00...0x0FFF).contains(v)     // Tibetan
            || (0x10A0...0x10FF).contains(v)     // Georgian
            || (0x1100...0x11FF).contains(v)     // Hangul Jamo
            || (0x3040...0x30FF).contains(v)     // Hiragana & Katakana
            || (0x3130...0x318F).contains(v)     // Hangul Compatibility Jamo
            || (0x3400...0x4DBF).contains(v)     // CJK Unified Extension A
            || (0x4E00...0x9FFF).contains(v)     // CJK Unified Ideographs
            || (0xAC00...0xD7AF).contains(v)     // Hangul Syllables
            || (0xF900...0xFAFF).contains(v)     // CJK Compatibility Ideographs
            || (0xFB50...0xFDFF).contains(v)     // Arabic Presentation Forms-A
            || (0xFE70...0xFEFF).contains(v)     // Arabic Presentation Forms-B
            || (0xFF01...0xFFEF).contains(v)     // Fullwidth & Halfwidth Forms
    }
}
