import Foundation

/// Protects spoken-number spans that the ITN tagger mis-normalizes, so that
/// natural dictation like "one of us" or "a two to three pager" survives
/// inverse text normalization unchanged.
///
/// ITN (NemoTextProcessing) converts number words to digits, and its taggers
/// misfire on:
/// - numeric ranges:   "two to three pager" -> "02:58 pager"
/// - partitive idioms: "one of us"          -> "1 of us"
/// - digit sequences:  "five five five..."  -> "16 9"
/// - spoken times:     "at ten thirty"      -> "40" (sum composition, spoken-time ITN composition misfire)
/// - bare conjunctions: "one and four"     -> "5" (sum composition; also
///   "between five and ten" -> "between 15", "twenty and five" -> "2005")
///   Quantities ("one hundred and five" -> "105") and currency
///   ("five dollars and fifty cents" -> "$5.50") are Nemo-correct and stay
///   unmasked.
///
/// digit-shaped ITN protection (2026-08-24, probed against the real library): ASR also emits
/// comma/period-separated and mixed word+digit runs; whitespace-only joins
/// missed those. Separators now include ", ." and runs may mix words with
/// 1-2 digit tokens.
///
/// Temporal spans ("at ten thirty") are RENDERED by us as "H:MM" instead of
/// being restored verbatim: Nemo composes the pair as a sum ("40"), so the
/// only deterministic dodge is to not let Nemo see it.
///
/// Patterns below are built by CONCATENATION, not string interpolation, so
/// no regex fragment depends on "\(...)" surviving a shared-mount edit.
public struct ITNSpanProtector: Sendable {
    public struct ProtectedSpan: Equatable, Sendable {
        public let token: String
        public let original: String
        /// What `restore` puts back. Equal to `original` except for temporal
        /// spans, which render as clock time ("at ten thirty" -> "at 10:30").
        public let rendered: String

        public init(token: String, original: String, rendered: String? = nil) {
            self.token = token
            self.original = original
            self.rendered = rendered ?? original
        }
    }

    public init() {}

    /// Replaces every protectable span with a unique placeholder token.
    public func protect(_ text: String, preserveFinalPeriodWord: Bool = false) -> (text: String, spans: [ProtectedSpan]) {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var tagged: [(range: NSRange, temporal: Bool)] = []
        for pattern in Self.protectionPatterns {
            let isTemporal = pattern === Self.temporalPattern
            for m in pattern.matches(in: text, options: [], range: nsRange) {
                tagged.append((m.range, isTemporal))
            }
        }
        for match in Self.literalPeriod.matches(in: text, range: nsRange) {
            tagged.append((match.range(at: 1), false))
        }
        if preserveFinalPeriodWord, let match = Self.finalPeriod.firstMatch(in: text, range: nsRange) {
            tagged.append((match.range, false))
        }
        guard !tagged.isEmpty else { return (text, []) }

        tagged.sort { $0.range.location < $1.range.location }
        var merged: [(range: NSRange, temporal: Bool)] = []
        for item in tagged {
            if let last = merged.last, item.range.location <= last.range.location + last.range.length {
                let end = max(last.range.location + last.range.length, item.range.location + item.range.length)
                merged[merged.count - 1] = (NSRange(location: last.range.location, length: end - last.range.location),
                                            last.temporal || item.temporal)
            } else {
                merged.append(item)
            }
        }

        var spans: [ProtectedSpan] = []
        var masked = ""
        var cursor = text.startIndex
        var nextTokenIndex = 0
        // A token's final letter may share a grapheme with a trailing joiner.
        // Check literal UTF-16 ranges, just as restore does, even inside a grapheme.
        let source = text as NSString
        for item in merged {
            guard let swiftRange = Range(item.range, in: text) else { continue }
            masked += text[cursor..<swiftRange.lowerBound]
            let original = String(text[swiftRange])
            var token: String
            repeat {
                token = "XXKALAMSPAN\(nextTokenIndex)XX"
                nextTokenIndex += 1
            } while source.range(of: token, options: .literal).location != NSNotFound
            // An overlapping conjunction can extend beyond the clock expression.
            var rendered = original
            if item.temporal {
                for clock in Self.temporalPattern.matches(in: original, range: NSRange(original.startIndex..., in: original)).reversed() {
                    guard let range = Range(clock.range, in: rendered),
                          let time = Self.renderClockTime(String(rendered[range])) else { continue }
                    rendered.replaceSubrange(range, with: time)
                }
            }
            spans.append(ProtectedSpan(token: token, original: original, rendered: rendered))
            masked += token
            cursor = swiftRange.upperBound
        }
        masked += text[cursor...]
        return (masked, spans)
    }

    /// Restores spans, substituting the rendered form for temporal ones.
    public func restore(_ text: String, spans: [ProtectedSpan]) -> String {
        var out = text
        for span in spans {
            out = out.replacingOccurrences(of: span.token, with: span.rendered, options: .literal)
        }
        return out
    }

    private static let percentSource = try! NSRegularExpression(pattern: #"(?i)\bpercent\b|%"#)
    private static let percentOutput = try! NSRegularExpression(pattern: #"(?:(?<=\d)\h+)?%"#)

    /// Pair percent signs by occurrence. If NeMo changes their count, leave
    /// spacing alone rather than guessing which literal operator it represents.
    public static func attachSpokenPercent(in output: String, original: String) -> String {
        guard output.contains("%"), original.localizedCaseInsensitiveContains("percent") else { return output }
        let source = percentSource.matches(in: original, range: NSRange(original.startIndex..., in: original))
        let signs = percentOutput.matches(in: output, range: NSRange(output.startIndex..., in: output))
        guard source.count == signs.count else { return output }
        let result = NSMutableString(string: output)
        for (word, sign) in zip(source, signs).reversed() where word.range.length > 1 && sign.range.length > 1 {
            result.replaceCharacters(in: sign.range, with: "%")
        }
        return result as String
    }

    // MARK: - Clock-time rendering (spoken-time ITN composition misfire)

    private static let hourWords: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6,
        "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12
    ]
    private static let tensWords: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90
    ]
    private static let teensWords: [String: Int] = [
        "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19
    ]
    private static let timePrepositions: Set<String> = ["at", "until", "by", "around"]

    /// "ten thirty" -> "10:30", "at twelve fifteen" -> "at 12:15" (preposition preserved).
    /// Nil for anything else — caller restores verbatim (fail-open, never corrupts).
    static func renderClockTime(_ spoken: String) -> String? {
        var words = spoken.split(whereSeparator: { $0.isWhitespace || ",.".contains($0) })
        var prefix = ""
        if let first = words.first, timePrepositions.contains(first.lowercased()) {
            prefix = String(words.removeFirst()) + " "
        }
        let tokens = words.map { $0.lowercased() }
        guard tokens.count == 2,
              let hour = hourWords[tokens[0]],
              let minutes = teensWords[tokens[1]] ?? tensWords[tokens[1]],
              minutes < 60
        else { return nil }
        return prefix + String(format: "%02d:%02d", hour, minutes)
    }

    // MARK: - Regex fragments (concatenated, never interpolated)

    private static let simpleNumberWords = "one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve"
    private static let teensWordsPattern = "thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen"
    private static let tensWordsPattern = "twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety"

    private static let simpleNumberWord = "(?:" + simpleNumberWords + ")"
    private static let ordinalWord = "(?:first|second|third|fourth|fifth)"
    private static let tensWord = "(?:" + tensWordsPattern + ")"
    private static let teensWord = "(?:" + teensWordsPattern + ")"
    /// Bare-conjunction left/right words: full cardinals WITHOUT the
    /// multipliers (hundred/thousand/million/billion) so "one hundred and
    /// five" (Nemo-correct "105") never matches. Currency never matches
    /// either: "dollars"/"cents" sits between the number and "and".
    private static let andNumberWord =
        "(?:" + simpleNumberWords + "|" + teensWordsPattern + "|" + tensWordsPattern + ")"
    private static let numberWord =
        "(?:" + simpleNumberWords + "|" + teensWordsPattern + "|" + tensWordsPattern + "|hundred|thousand|million|billion)"

    /// Dictation separators: spaces, commas, periods (Parakeet punctuates
    /// sequences: "five, five, five, ...").
    private static let sep = "[,\\s.]+"
    /// Run tokens: simple words or short standalone digits (mixed sequences).
    private static let runToken = "(?:" + simpleNumberWord + "|\\d{1,2})"
    /// Conjunction/ranges may mix words with digit runs (Parakeet emits both
    /// shapes: "five to 10", "one and 4").
    private static let andToken = "(?:" + andNumberWord + "|\\d+)"
    private static let rangeNumber = "(?:" + numberWord + "|\\d+)"

    // MARK: - Patterns

    /// "at ten thirty", "around twelve fifteen" — Nemo SUMS the two-token
    /// pair ("40", spoken-time ITN composition misfire). Probe-established boundary (2026-08-24): the
    /// THREE-token form ("two fifty three") is handled CORRECTLY by Nemo
    /// ("02:53"), so the mask stops after tens/teens minutes and refuses
    /// when another number word follows — those stay with Nemo's correct
    /// time handler. Hour one-twelve keeps phone sequences and years out.
    private static let clockSeparator = #"(?:[,\h]+|\h*\.\h*(?-i:(?=[a-z])))"#
    private static let clockPrefix = #"(?i)\b(?:at|until|by|around)\h+"# + simpleNumberWord + clockSeparator
    private static let clockMinuteWord = "(?:twenty|thirty|forty|fifty|" + teensWord + ")"
    private static let temporalPattern = try! NSRegularExpression(
        pattern: clockPrefix + clockMinuteWord + #"\b(?!"# + clockSeparator + numberWord + #"\b(?!\h+of\b))"#
    )

    /// A minute prefix inside a longer word is not a time. Keep the phrase
    /// verbatim because Nemo would still convert its standalone hour word.
    private static let clockLookalikePattern = try! NSRegularExpression(
        pattern: clockPrefix + clockMinuteWord + "\\w+\\b"
    )

    /// "two to three", "twelve through fourteen" — ITN reads these as times.
    /// Digit/mixed shapes ("5 to 10", "five to 10") are masked too: raw Nemo
    /// currently leaves digits alone, but the mask pins the range verbatim so
    /// a library upgrade cannot turn them into times.
    private static let rangePattern = try! NSRegularExpression(
        pattern: "(?i)\\b" + rangeNumber + sep + "(?:to|through)" + sep + rangeNumber + "\\b",
        options: []
    )

    /// "one and four", "between five and ten" — Nemo SUMS (or concatenates:
    /// "twenty and five" -> "2005") bare "<number> and <number>" pairs.
    /// Left excludes hundred/thousand/million/billion so the Nemo-correct
    /// quantity ("one hundred and five" -> "105") never matches; currency
    /// ("five dollars and fifty cents") never matches because "dollars"
    /// sits between the number and "and".
    private static let andPattern = try! NSRegularExpression(
        pattern: "(?i)\\b" + andToken + "\\s+and\\s+" + andToken + "\\b",
        options: []
    )

    /// "one of us", "first of all" — fixed-width tens lookbehind keeps
    /// compound numbers ("twenty one of us" SHOULD normalize) out.
    private static let idiomPattern = try! NSRegularExpression(
        pattern: "(?i)(?<!\\b" + tensWord + "[\\s-])\\b(?:" + simpleNumberWord + "|" + ordinalWord + ")\\s+of\\b",
        options: []
    )

    /// "five five five one two three four", "five, five, five...",
    /// "five 5 five 1 two three 4" — >=3 tokens so "twenty twenty five"
    /// and "two hundred" stay with Nemo's year/quantity handlers.
    private static let runPattern = try! NSRegularExpression(
        pattern: "(?i)\\b" + runToken + "(?:" + sep + runToken + "){2,}\\b",
        options: []
    )

    // Mask only the noun so NeMo can still normalize a preceding quantity
    // or convert a second "period" used as a punctuation command.
    private static let finalPeriod = try! NSRegularExpression(pattern: #"(?i)\bperiod$"#)
    private static let literalPeriod = try! NSRegularExpression(
        pattern: #"(?i)\b(?:a|the|this|that|each|every|another|my|your|his|her|our|their|its|"#
            + #"trial|grace|pay|waiting|notice|probationary|billing|reporting|cooling-off|menstrual|"#
            + #"fixed|quiet|short|long|brief|extended|initial|current|previous|same|first|second|third|final|"#
            + #"time|minute|hour|day|week|month|year)\h+(period)\b"#
    )

    private static let numericMultiplierPattern = try! NSRegularExpression(
        pattern: #"(?i)\b\d+\s+(?:hundred|thousand|million|billion|trillion)\b"#
    )

    private static let protectionPatterns: [NSRegularExpression] = [
        numericMultiplierPattern, temporalPattern, clockLookalikePattern, rangePattern, andPattern, idiomPattern, runPattern
    ]
}
