import Foundation

/// Deterministic cleanup for three recurring real-ASR formatting errors:
/// 1. Dangling pause commas after unambiguous conjunctions (protecting parenthetical asides).
/// 2. Dot/space 12-hour clock times with explicit meridiem (`10.30 a.m.`, `9.15am`, `10 30 a.m.`).
/// 3. Spelled-out honorifics before capitalized surnames (`mister Quilter` → `Mr. Quilter`).
public enum ASRFormatPolish {
    private static let linkAndPhoneKinds: Set<ProtectedSpan.Kind> = [.link, .phoneNumber]

    private static let danglingCommaPattern = try! NSRegularExpression(
        pattern: #"(?:^|(?<=[\s(\["“]))([A-Za-z]+), (?=([A-Za-z][A-Za-z'’]*))"#
    )

    private static let danglingCommaGlueWords: Set<String> = [
        "because", "and", "or", "but", "although", "unless", "until", "whether"
    ]

    private static let parentheticalStarters: Set<String> = [
        "honestly", "frankly", "actually", "basically", "obviously", "clearly",
        "unfortunately", "fortunately", "interestingly", "importantly", "surprisingly",
        "admittedly", "personally", "generally", "typically", "naturally", "evidently",
        "apparently", "arguably", "technically", "specifically", "especially",
        "particularly", "notably", "ironically", "however", "meanwhile", "moreover",
        "furthermore", "nevertheless", "nonetheless", "otherwise", "instead", "indeed",
        "still", "though", "yet", "also", "too", "anyway", "anyhow", "well", "yes",
        "no", "sure", "okay", "ok", "please", "thanks", "wait", "look", "listen",
        "if", "when", "whenever", "where", "wherever", "while", "although", "unless",
        "until", "since", "before", "after", "as", "even", "once", "given", "assuming",
        "supposing", "considering", "and", "or", "but", "so"
    ]

    private static let clockTimePattern = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}\p{Sc}./#@_:+−-])(1[0-2]|0?[1-9])(?:\.|\p{Zs})([0-5][0-9])\p{Zs}?(a\.m\.|p\.m\.|am|pm)(?![\p{L}\p{N}])"#,
        options: .caseInsensitive
    )

    private static let honorificPattern = try! NSRegularExpression(
        pattern: #"(?:^|(?<=[\s(\["“]))([Mm]ister|[Mm]issus) ([A-Z][A-Za-z'’\-]*)(?![A-Za-z])"#
    )

    public static func apply(
        in text: String,
        protectedSpans: inout [ProtectedSpan]?,
        protectedLowercaseTerms: Set<String> = []
    ) -> (text: String, edits: Int) {
        guard !text.isEmpty else { return (text, 0) }

        let hasComma = text.contains(",")
        let hasDigitAndM = containsDigitAndM(text)
        let hasHonorific = text.range(of: "mister", options: .caseInsensitive) != nil
            || text.range(of: "missus", options: .caseInsensitive) != nil
        guard hasComma || hasDigitAndM || hasHonorific else { return (text, 0) }

        var out = text
        var totalEdits = 0

        if hasComma {
            let (updated, count) = removeDanglingPauseCommas(in: out, protectedSpans: &protectedSpans)
            out = updated
            totalEdits += count
        }

        if hasDigitAndM {
            let (updated, count) = normalizeClockTimes(in: out, protectedSpans: &protectedSpans)
            out = updated
            totalEdits += count
        }

        if hasHonorific {
            let (updated, count) = normalizeHonorifics(
                in: out,
                protectedSpans: &protectedSpans,
                protectedLowercaseTerms: protectedLowercaseTerms
            )
            out = updated
            totalEdits += count
        }

        return (out, totalEdits)
    }

    // MARK: - Pass A: Dangling Pause Commas

    private static func removeDanglingPauseCommas(
        in text: String,
        protectedSpans: inout [ProtectedSpan]?
    ) -> (String, Int) {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = danglingCommaPattern.matches(in: text, range: range)
        guard !matches.isEmpty else { return (text, 0) }

        let nsText = text as NSString
        var editsToApply: [NSRange] = []

        for match in matches {
            let glueRange = match.range(at: 1)
            let nextRange = match.range(at: 2)
            let glueLower = nsText.substring(with: glueRange).lowercased()
            guard danglingCommaGlueWords.contains(glueLower) else { continue }

            let nextLower = nsText.substring(with: nextRange).lowercased()
            guard !parentheticalStarters.contains(nextLower) else { continue }
            guard !hasClosingCommaSoon(after: nextRange, in: text) else { continue }

            let spans = ensureSpans(for: text, cache: &protectedSpans)
            let fullRange = NSRange(location: glueRange.location, length: NSMaxRange(nextRange) - glueRange.location)
            guard !ProtectedSpanDetector.containsIntersection(spans, with: fullRange) else { continue }

            let commaRange = NSRange(location: NSMaxRange(glueRange), length: 1)
            editsToApply.append(commaRange)
        }

        guard !editsToApply.isEmpty else { return (text, 0) }

        var spans = protectedSpans ?? []
        let updated = NSMutableString(string: text)
        for commaRange in editsToApply.reversed() {
            updated.replaceCharacters(in: commaRange, with: "")
            ProtectedSpanDetector.shift(&spans, after: commaRange, replacementLength: 0)
        }
        if protectedSpans != nil {
            protectedSpans = spans
        }
        return (String(updated), editsToApply.count)
    }

    /// Returns `true` if a closing comma appears within the next 6 words after `firstWordRange`
    /// before any sentence terminator (`.`, `!`, `?`, `;`, `:`, `\n`).
    private static func hasClosingCommaSoon(after firstWordRange: NSRange, in text: String) -> Bool {
        guard let swiftRange = Range(firstWordRange, in: text) else { return false }
        var wordsSeen = 1
        var inWord = false
        var index = swiftRange.upperBound

        while index < text.endIndex {
            let ch = text[index]
            if ch == "," {
                return wordsSeen <= 6
            }
            if ch == "." || ch == "!" || ch == "?" || ch == ";" || ch == ":" || ch == "\n" {
                return false
            }
            if ch.isWhitespace {
                inWord = false
            } else if !inWord {
                inWord = true
                wordsSeen += 1
                if wordsSeen > 6 {
                    return false
                }
            }
            index = text.index(after: index)
        }
        return false
    }

    // MARK: - Pass B: Clock Times

    private static func normalizeClockTimes(
        in text: String,
        protectedSpans: inout [ProtectedSpan]?
    ) -> (String, Int) {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = clockTimePattern.matches(in: text, range: range)
        guard !matches.isEmpty else { return (text, 0) }

        let nsText = text as NSString
        var editsToApply: [(range: NSRange, replacement: String)] = []

        for match in matches {
            // Prices may have spaces (including narrow no-break spaces)
            // between the currency symbol and the amount.
            guard let range = Range(match.range, in: text) else { continue }
            let prefix = text[..<range.lowerBound].unicodeScalars
            if prefix.last(where: { $0.properties.generalCategory != .spaceSeparator })?
                .properties.generalCategory == .currencySymbol { continue }

            let spans = ensureSpans(for: text, cache: &protectedSpans)
            // Deliberately allow .date spans because NSDataDetector tags "10.30 a.m." as .date.
            guard !ProtectedSpanDetector.containsIntersection(spans, with: match.range, kinds: linkAndPhoneKinds) else {
                continue
            }

            let hour = nsText.substring(with: match.range(at: 1))
            let minute = nsText.substring(with: match.range(at: 2))
            let meridiem = nsText.substring(with: match.range(at: 3))
            editsToApply.append((match.range, "\(hour):\(minute) \(meridiem)"))
        }

        guard !editsToApply.isEmpty else { return (text, 0) }

        var spans = protectedSpans ?? []
        let updated = NSMutableString(string: text)
        for edit in editsToApply.reversed() {
            updated.replaceCharacters(in: edit.range, with: edit.replacement)
            ProtectedSpanDetector.shift(&spans, after: edit.range, replacementLength: edit.replacement.utf16.count)
        }
        if protectedSpans != nil {
            protectedSpans = spans
        }
        return (String(updated), editsToApply.count)
    }

    // MARK: - Pass C: Spelled-Out Honorifics

    private static func normalizeHonorifics(
        in text: String,
        protectedSpans: inout [ProtectedSpan]?,
        protectedLowercaseTerms: Set<String>
    ) -> (String, Int) {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = honorificPattern.matches(in: text, range: range)
        guard !matches.isEmpty else { return (text, 0) }

        let nsText = text as NSString
        var editsToApply: [(range: NSRange, replacement: String)] = []

        for match in matches {
            let honorificRange = match.range(at: 1)
            let surnameRange = match.range(at: 2)
            let honorificLower = nsText.substring(with: honorificRange).lowercased()
            let surname = nsText.substring(with: surnameRange)

            // Skip single-letter pronouns ("I") and ALL-CAPS acronyms ("NASA").
            guard surname.contains(where: \.isLowercase) else { continue }

            let baseSurnameLower = stripPossessive(surname).lowercased()
            if protectedLowercaseTerms.contains(honorificLower)
                || protectedLowercaseTerms.contains(baseSurnameLower) {
                continue
            }

            let spans = ensureSpans(for: text, cache: &protectedSpans)
            guard !ProtectedSpanDetector.containsIntersection(spans, with: match.range, kinds: linkAndPhoneKinds) else {
                continue
            }

            let replacement = honorificLower == "mister" ? "Mr." : "Mrs."
            editsToApply.append((honorificRange, replacement))
        }

        guard !editsToApply.isEmpty else { return (text, 0) }

        var spans = protectedSpans ?? []
        let updated = NSMutableString(string: text)
        for edit in editsToApply.reversed() {
            updated.replaceCharacters(in: edit.range, with: edit.replacement)
            ProtectedSpanDetector.shift(&spans, after: edit.range, replacementLength: edit.replacement.utf16.count)
        }
        if protectedSpans != nil {
            protectedSpans = spans
        }
        return (String(updated), editsToApply.count)
    }

    // MARK: - Helpers

    private static func containsDigitAndM(_ text: String) -> Bool {
        var hasDigit = false
        var hasM = false
        for byte in text.utf8 {
            if (0x30...0x39).contains(byte) {
                hasDigit = true
            } else if byte == 0x6D || byte == 0x4D {
                hasM = true
            }
            if hasDigit && hasM {
                return true
            }
        }
        return false
    }

    private static func ensureSpans(for text: String, cache: inout [ProtectedSpan]?) -> [ProtectedSpan] {
        if let existing = cache {
            return existing
        }
        let detected = ProtectedSpanDetector.detect(in: text)
        cache = detected
        return detected
    }

    private static func stripPossessive(_ surname: String) -> String {
        if surname.hasSuffix("'s") || surname.hasSuffix("’s") {
            return String(surname.dropLast(2))
        }
        return surname
    }
}
