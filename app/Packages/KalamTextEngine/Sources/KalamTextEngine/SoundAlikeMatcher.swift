import Foundation
import NaturalLanguage

/// Precompiled, immutable, `Sendable` index of eligible single-word sound-alike
/// and split-compound targets derived from enabled `Smart` dictionary entries.
public struct SoundAlikeIndex: Sendable {
    struct Target: Equatable, Hashable, Sendable {
        let canonical: String
        let folded: String
        let phonetic: PhoneticEncoder.Key
    }

    public static let empty = SoundAlikeIndex(
        singleByFolded: [:],
        singleByPhonetic: [:],
        compoundByFolded: [:],
        compoundByPhonetic: [:]
    )

    let singleByFolded: [String: Set<String>]
    let singleByPhonetic: [String: [Target]]
    let compoundByFolded: [String: Set<String>]
    let compoundByPhonetic: [String: [Target]]

    public var isEmpty: Bool {
        singleByFolded.isEmpty
            && singleByPhonetic.isEmpty
            && compoundByFolded.isEmpty
            && compoundByPhonetic.isEmpty
    }

    private static let functionWordStopwords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "nor", "for", "with", "from",
        "into", "onto", "upon", "over", "under", "about", "after", "before",
        "between", "without", "within", "through", "during", "against",
        "because", "although", "though", "unless", "until", "while", "where",
        "when", "what", "which", "whose", "their", "there", "these", "those",
        "that", "this", "have", "been", "being", "were", "will", "would",
        "could", "should", "shall", "might", "must", "other", "another",
        "some", "more", "most", "many", "much", "also", "just", "only",
        "very", "even", "still", "never", "always", "every", "each", "both",
        "today", "tomorrow", "yesterday", "tonight", "maybe"
    ]

    public static func compile(entries: [DictionaryEntry]) -> SoundAlikeIndex {
        var singleByFolded: [String: Set<String>] = [:]
        var singlePhoneticSets: [String: Set<Target>] = [:]
        var compoundByFolded: [String: Set<String>] = [:]
        var compoundPhoneticSets: [String: Set<Target>] = [:]

        let tagger = NLTagger(tagSchemes: [.lemma])

        for entry in entries where entry.isEnabled && !entry.isLiteral {
            let replacement = entry.replacement
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .precomposedStringWithCanonicalMapping
            guard !replacement.isEmpty, replacement.allSatisfy(\.isLetter) else {
                continue
            }

            let folded = PhoneticEncoder.foldDiacritics(replacement)
            guard !folded.isEmpty else { continue }
            let phonetic = PhoneticEncoder.encode(replacement)
            let target = Target(canonical: replacement, folded: folded, phonetic: phonetic)

            // Single-word sound-alike target: pure letters, len >= 3, has uppercase.
            if replacement.count >= 3 && replacement.contains(where: \.isUppercase) {
                singleByFolded[folded, default: []].insert(replacement)
                for code in phonetic.allCodes where !code.isEmpty {
                    singlePhoneticSets[code, default: []].insert(target)
                }
            }

            // Split-compound target: not a stopword and matches one of the 3 eligibility rules.
            if !functionWordStopwords.contains(folded) {
                let triggerFolded = PhoneticEncoder.foldDiacritics(
                    entry.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                let internalUpper = hasInternalUppercase(replacement)
                let eligibleCompound =
                    (internalUpper && replacement.count >= 4)
                    || (replacement.count >= 5 && triggerFolded == folded)
                    || (replacement.count >= 5 && isUnknownWord(folded, using: tagger))

                if eligibleCompound {
                    compoundByFolded[folded, default: []].insert(replacement)
                    for code in phonetic.allCodes where code.count >= 4 {
                        compoundPhoneticSets[code, default: []].insert(target)
                    }
                }
            }
        }

        return SoundAlikeIndex(
            singleByFolded: singleByFolded,
            singleByPhonetic: singlePhoneticSets.mapValues(Array.init),
            compoundByFolded: compoundByFolded,
            compoundByPhonetic: compoundPhoneticSets.mapValues(Array.init)
        )
    }

    private static func hasInternalUppercase(_ word: String) -> Bool {
        guard word.count > 1 else { return false }
        return word.dropFirst().contains(where: \.isUppercase)
    }

    private static func isUnknownWord(_ lowerWord: String, using tagger: NLTagger) -> Bool {
        tagger.string = lowerWord
        let (tag, _) = tagger.tag(at: lowerWord.startIndex, unit: .word, scheme: .lemma)
        guard let lemma = tag?.rawValue, !lemma.isEmpty else {
            return true
        }
        // Treat unchanged words only as unknown when lemma tag is absent; non-nil lemma means known.
        return false
    }
}

/// Pure, single-pass, non-overlapping fuzzy dictionary matcher:
/// 3-word split compound -> 2-word split compound -> mid-sentence capitalized
/// single-word sound-alike, with fail-closed ambiguity rejection and strict
/// protection masking over Phase 1 locked spans, URLs, emails, paths, and identifiers.
public enum SoundAlikeMatcher {
    private struct WordToken {
        let baseRange: Range<String.Index>
        let baseNSRange: NSRange
        let fullEnd: String.Index
        let base: String
        let folded: String
        let hasPossessive: Bool
        let sepBeforeIsSpace: Bool
        let sentenceStart: Bool
        let isMidSentenceProperNounShape: Bool
    }

    private struct Edit {
        let range: NSRange
        let replacement: String
    }

    private static let linkDetector = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let wordTokenPattern = try! NSRegularExpression(
        pattern: #"(\p{L}[\p{L}\p{M}]*)(['’][sS])?(?!\p{L}|\p{M}|\p{N})"#
    )
    private static let nonWhitespacePattern = try! NSRegularExpression(pattern: #"[^\s—–]+"#)
    private static let titleAbbreviations: Set<String> = ["mr", "mrs", "ms", "dr", "prof"]
    /// Deterministic O(1) guard protecting calendar words, major places/languages,
    /// and well-known tech brands from Tier 2 fuzzy phonetic rewrites (Tier 1 exact
    /// diacritic matches like `Zurich -> Zürich` remain allowed).
    /// Avoids `NLTagger(.nameType)`, which mis-tags human first names (`Jeff`, `Stacy`,
    /// `Stephen`, `Bryan`, `Jocelyn`) as `.placeName` on macOS.
    private static let protectedKnownEntities: Set<String> = [
        // Calendar days, months, and abbreviations
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july",
        "august", "september", "october", "november", "december",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
        // Major cities, countries, regions, and languages
        "london", "paris", "tokyo", "austin", "boston", "seattle", "chicago", "miami",
        "denver", "atlanta", "dallas", "houston", "phoenix", "detroit", "portland",
        "berlin", "munich", "madrid", "rome", "milan", "dublin", "sydney", "melbourne",
        "toronto", "vancouver", "montreal", "singapore", "seoul", "beijing", "shanghai",
        "mumbai", "delhi", "bangalore", "china", "france", "germany", "italy", "spain",
        "japan", "india", "canada", "mexico", "brazil", "england", "scotland", "ireland",
        "russia", "korea", "taiwan", "australia", "europe", "asia", "africa", "america",
        "california", "texas", "florida", "virginia", "georgia", "oregon",
        "english", "spanish", "french", "german", "chinese", "japanese", "korean",
        "italian", "russian", "arabic", "hindi",
        // Well-known tech brands and products
        "apple", "google", "amazon", "microsoft", "meta", "netflix", "tesla", "nvidia",
        "intel", "adobe", "oracle", "slack", "linear", "chrome", "safari", "firefox",
        "docker", "notion", "stripe", "figma", "zoom", "github", "gitlab", "vercel",
        "cloudflare", "supabase", "raycast", "obsidian"
    ]
    private static let leadingEdgePunctuation: Set<Character> = ["\"", "'", "(", "[", "{", "“", "‘", "«"]
    private static let trailingEdgePunctuation: Set<Character> = ["\"", "'", ")", "]", "}", ",", ".", "!", "?", ";", ":", "”", "’", "»", "。", "，", "！", "？", "；", "："]
    private static let sentenceBreakers: Set<Character> = [".", "!", "?", "…", "。", "？", "！", ":", "\n", "\r"]

    public static func apply(
        index: SoundAlikeIndex,
        to text: String,
        lockedRanges: [NSRange] = []
    ) -> (text: String, replacements: Int) {
        guard !index.isEmpty, !text.isEmpty else {
            return (text, 0)
        }

        let protected = buildProtectedMask(in: text, lockedRanges: lockedRanges)
        let tokens = tokenize(text, protected: protected)
        guard !tokens.isEmpty else {
            return (text, 0)
        }

        var edits: [Edit] = []
        var i = 0

        while i < tokens.count {
            let current = tokens[i]
            if isProtected(current.baseNSRange, by: protected) {
                i += 1
                continue
            }

            // 1. Try 4-word Tier 1 exact split compound (spoken acronyms like "fast a p i" -> "FastAPI").
            if let outcome = evaluateSplitCompound(tokens: tokens, start: i, length: 4, allowPhonetic: false, index: index, protected: protected) {
                switch outcome {
                case .unique(let range, let replacement):
                    edits.append(Edit(range: range, replacement: replacement))
                    i += 4
                    continue
                case .ambiguous:
                    i += 1
                    continue
                case .none:
                    break
                }
            }

            // 2. Try 3-word split compound (longest-first).
            if let outcome = evaluateSplitCompound(tokens: tokens, start: i, length: 3, allowPhonetic: true, index: index, protected: protected) {
                switch outcome {
                case .unique(let range, let replacement):
                    edits.append(Edit(range: range, replacement: replacement))
                    i += 3
                    continue
                case .ambiguous:
                    // Fail closed: do not fall through to 2-word or single-word rewrite.
                    i += 1
                    continue
                case .none:
                    break
                }
            }

            // 3. Try 2-word split compound.
            if let outcome = evaluateSplitCompound(tokens: tokens, start: i, length: 2, allowPhonetic: true, index: index, protected: protected) {
                switch outcome {
                case .unique(let range, let replacement):
                    edits.append(Edit(range: range, replacement: replacement))
                    i += 2
                    continue
                case .ambiguous:
                    i += 1
                    continue
                case .none:
                    break
                }
            }

            // 4. Try single-word sound-alike:
            //    Tier 1 exact diacritic match is allowed even at sentence start for proper-noun shape;
            //    Tier 2 fuzzy phonetic match requires mid-sentence position and non-known entity.
            if current.isMidSentenceProperNounShape {
                if case .unique(let replacement) = evaluateSingleWord(
                    token: current,
                    allowTier2: !current.sentenceStart,
                    index: index
                ) {
                    edits.append(Edit(range: current.baseNSRange, replacement: replacement))
                }
            }

            i += 1
        }

        guard !edits.isEmpty else {
            return (text, 0)
        }

        let mutable = NSMutableString(string: text)
        for edit in edits.sorted(by: { $0.range.location > $1.range.location }) {
            mutable.replaceCharacters(in: edit.range, with: edit.replacement)
        }
        return (String(mutable), edits.count)
    }

    private enum SplitOutcome {
        case none
        case unique(range: NSRange, replacement: String)
        case ambiguous
    }

    private enum SingleOutcome {
        case none
        case unique(String)
        case ambiguous
    }

    /// A phonetic code alone loses vowels and can turn ordinary phrases into
    /// names. Require spelling evidence at the join for uncapitalized prose.
    private static func supportedJoin(_ first: String, _ last: String, target: String) -> Bool {
        if first == "ex", target == "x" + last { return true }
        if first.hasSuffix("ie"), target == first.dropLast(2) + "y" + last { return true }

        // A soft c can share the preceding s sound. Ignore duplicated letters
        // only when the target actually changes the spelling at the join.
        let tail = PhoneticEncoder.collapseDoubleLetters(last)
        if last != tail && (last.hasPrefix("ce") || last.hasPrefix("ci")) {
            let stem = first.hasSuffix("se") ? String(first.dropLast(2)) : first
            if stem.count >= 3 && target == stem + tail { return true }
        }
        // Abbreviated consonant endings need a complete long phonetic match
        // plus the same leading syllable and final consonant.
        return target.count >= 6 && target.suffix(3).allSatisfy { !"aeiouy".contains($0) }
            && first.count >= 4 && first.dropFirst() == target.dropFirst().prefix(first.count - 1)
            && target.last == last.dropLast(last.last == "e" ? 1 : 0).last
    }

    private static func evaluateSplitCompound(
        tokens: [WordToken],
        start: Int,
        length: Int,
        allowPhonetic: Bool,
        index: SoundAlikeIndex,
        protected: [NSRange]
    ) -> SplitOutcome? {
        let end = start + length
        guard end <= tokens.count else { return nil }

        for k in start..<end {
            if isProtected(tokens[k].baseNSRange, by: protected) {
                return nil
            }
            if k > start && !tokens[k].sepBeforeIsSpace {
                return nil
            }
            if k < end - 1 && tokens[k].hasPossessive {
                return nil
            }
        }

        let slice = tokens[start..<end]
        let joinedFolded = slice.map(\.folded).joined()
        let first = tokens[start]
        let last = tokens[end - 1]
        let combinedNSRange = NSRange(
            location: first.baseNSRange.location,
            length: NSMaxRange(last.baseNSRange) - first.baseNSRange.location
        )

        // Tier 1: exact normalized (diacritic-folded) join.
        if let tier1 = index.compoundByFolded[joinedFolded], !tier1.isEmpty {
            if tier1.count > 1 { return .ambiguous }
            if let canonical = tier1.first {
                return .unique(range: combinedNSRange, replacement: canonical)
            }
        }

        // Tier 2: phonetic join (each constituent word must have length >= 2, non-ALL-CAPS, code length >= 4).
        guard allowPhonetic, slice.allSatisfy({ $0.base.count >= 2 && !isAllCapsToken($0.base) }) else {
            return SplitOutcome.none
        }

        let phonetic = PhoneticEncoder.encode(joinedFolded)
        let codes = phonetic.allCodes.filter { $0.count >= 4 }
        guard !codes.isEmpty else { return SplitOutcome.none }

        var matchedCanonicals = Set<String>()
        var hasSpellingEvidence = false
        for code in codes {
            guard let targets = index.compoundByPhonetic[code] else { continue }
            for target in targets {
                if length == 2, supportedJoin(first.folded, last.folded, target: target.folded) {
                    hasSpellingEvidence = true
                    matchedCanonicals.insert(target.canonical)
                    continue
                }
                let limit = min(joinedFolded.count, target.folded.count) >= 6 ? 2 : 1
                guard PhoneticEncoder.firstVowelCompatible(joinedFolded, target.folded),
                      PhoneticEncoder.damerauLevenshtein(joinedFolded, target.folded, maxDistance: limit) <= limit
                else { continue }
                matchedCanonicals.insert(target.canonical)
            }
        }

        if matchedCanonicals.count > 1 { return .ambiguous }
        if let canonical = matchedCanonicals.first {
            guard hasSpellingEvidence || slice.contains(where: {
                !$0.sentenceStart && $0.base.first?.isUppercase == true
            }) else { return SplitOutcome.none }
            return .unique(range: combinedNSRange, replacement: canonical)
        }
        return SplitOutcome.none
    }

    private static func evaluateSingleWord(
        token: WordToken,
        allowTier2: Bool,
        index: SoundAlikeIndex
    ) -> SingleOutcome {
        let folded = token.folded
        guard folded.count >= 3 else { return .none }

        // Tier 1: diacritic-folded exact match (allowed at sentence start only when target has diacritics/special folding).
        if let tier1 = index.singleByFolded[folded], !tier1.isEmpty {
            if tier1.count > 1 { return .ambiguous }
            if let canonical = tier1.first {
                if token.sentenceStart && canonical.lowercased() == folded {
                    return .none
                }
                return canonical == token.base.precomposedStringWithCanonicalMapping ? .none : .unique(canonical)
            }
        }

        // Tier 2: mid-sentence only, non-known-entity, overlapping phonetic key + first-vowel compatibility + edit budget.
        guard allowTier2, !protectedKnownEntities.contains(folded) else { return .none }

        let phonetic = PhoneticEncoder.encode(folded)
        var candidates = Set<SoundAlikeIndex.Target>()
        for code in phonetic.allCodes {
            if let targets = index.singleByPhonetic[code] {
                candidates.formUnion(targets)
            }
        }
        guard !candidates.isEmpty else { return .none }

        let collapsedInput = PhoneticEncoder.collapseDoubleLetters(folded)
        var matchedCanonicals = Set<String>()
        for target in candidates {
            guard PhoneticEncoder.firstVowelCompatible(folded, target.folded) else {
                continue
            }
            let minLen = min(folded.count, target.folded.count)
            let maxLen = max(folded.count, target.folded.count)
            if minLen == 3 && maxLen >= 4 {
                if PhoneticEncoder.damerauLevenshtein(folded, target.folded, maxDistance: 1) <= 1 {
                    matchedCanonicals.insert(target.canonical)
                }
            } else if minLen >= 4 {
                let rawDist = PhoneticEncoder.damerauLevenshtein(folded, target.folded, maxDistance: 3)
                if rawDist <= 2 {
                    matchedCanonicals.insert(target.canonical)
                } else if rawDist <= 3 && abs(folded.count - target.folded.count) <= 2 {
                    let collapsedTarget = PhoneticEncoder.collapseDoubleLetters(target.folded)
                    if PhoneticEncoder.damerauLevenshtein(collapsedInput, collapsedTarget, maxDistance: 2) <= 2 {
                        matchedCanonicals.insert(target.canonical)
                    }
                }
            }
        }

        if matchedCanonicals.count > 1 { return .ambiguous }
        if let canonical = matchedCanonicals.first {
            return canonical == token.base.precomposedStringWithCanonicalMapping ? .none : .unique(canonical)
        }
        return .none
    }

    private static func buildProtectedMask(in text: String, lockedRanges: [NSRange]) -> [NSRange] {
        var ranges = lockedRanges
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)

        if text.contains(".") || text.contains("@") || text.contains("://") {
            ranges.append(contentsOf: linkDetector.matches(in: text, range: fullRange).map(\.range))
        }

        for match in nonWhitespacePattern.matches(in: text, range: fullRange) {
            guard let rawRange = Range(match.range, in: text) else { continue }
            var start = rawRange.lowerBound
            var end = rawRange.upperBound

            while start < end && leadingEdgePunctuation.contains(text[start]) {
                start = text.index(after: start)
            }
            while end > start && trailingEdgePunctuation.contains(text[text.index(before: end)]) {
                end = text.index(before: end)
            }
            guard start < end else { continue }

            // Strip trailing possessive before classifying identifier shape.
            let strippedSlice = text[start..<end]
            var coreEnd = end
            if strippedSlice.hasSuffix("'s") || strippedSlice.hasSuffix("’s")
                || strippedSlice.hasSuffix("'S") || strippedSlice.hasSuffix("’S") {
                coreEnd = text.index(end, offsetBy: -2)
            }
            guard start < coreEnd else { continue }

            let core = text[start..<coreEnd]
            if isProtectedIdentifierCore(core) {
                ranges.append(NSRange(start..<coreEnd, in: text))
            }
        }

        return ranges
    }

    private static func isProtectedIdentifierCore(_ core: Substring) -> Bool {
        var hasInternalUpper = false
        var hasLower = false
        for (idx, ch) in core.enumerated() {
            if ch == "/" || ch == "\\" || ch == "@" || ch == "_" || ch == "-" || ch == "." || ch.isNumber {
                return true
            }
            if ch.isLowercase {
                hasLower = true
            }
            if idx > 0 && ch.isUppercase {
                hasInternalUpper = true
            }
        }
        // Protect mixed-case code identifiers (`HiveMindConfig`, `camelCase`).
        // Pure ALL-CAPS tokens (`API`, `QL`, `SQL`) remain eligible for Tier 1 exact
        // split-compound joins (`fast API` -> `FastAPI`), while standalone single-word
        // sound-alike and Tier 2 phonetic split joins explicitly exclude ALL-CAPS.
        return hasInternalUpper && hasLower
    }

    private static func isAllCapsToken(_ word: String) -> Bool {
        word.count >= 2 && word.allSatisfy { $0.isLetter && $0.isUppercase }
    }

    private static func tokenize(_ text: String, protected: [NSRange]) -> [WordToken] {
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = wordTokenPattern.matches(in: text, range: fullRange)
        guard !matches.isEmpty else { return [] }

        var tokens: [WordToken] = []
        tokens.reserveCapacity(matches.count)

        for (idx, match) in matches.enumerated() {
            let baseNSRange = match.range(at: 1)
            let possessiveNSRange = match.range(at: 2)
            guard let baseRange = Range(baseNSRange, in: text),
                  let fullRange = Range(match.range, in: text) else {
                continue
            }

            let base = String(text[baseRange])
            let folded = PhoneticEncoder.foldDiacritics(base)
            let hasPossessive = possessiveNSRange.location != NSNotFound

            let sepBeforeIsSpace: Bool
            let sentenceStart: Bool

            if idx == 0 {
                sepBeforeIsSpace = false
                sentenceStart = true
            } else {
                let prev = tokens[tokens.count - 1]
                let gapRange = prev.fullEnd..<baseRange.lowerBound
                let gap = text[gapRange]
                let nsGap = NSRange(gapRange, in: text)

                sepBeforeIsSpace = !prev.hasPossessive
                    && !gap.isEmpty
                    && gap.allSatisfy { $0 == " " || $0 == "\t" }
                    && !isProtected(nsGap, by: protected)

                if gap.contains(where: { sentenceBreakers.contains($0) }) {
                    let hasNewline = gap.contains(where: { $0 == "\n" || $0 == "\r" })
                    let isTitleAbbrev = !hasNewline
                        && titleAbbreviations.contains(prev.base.lowercased())
                        && gap.hasPrefix(".")
                        && gap.dropFirst().allSatisfy { $0 == " " || $0 == "\t" }
                    sentenceStart = !isTitleAbbrev
                } else {
                    sentenceStart = false
                }
            }

            let isProperShape = isMidSentenceProperNounShape(base)
            tokens.append(WordToken(
                baseRange: baseRange,
                baseNSRange: baseNSRange,
                fullEnd: fullRange.upperBound,
                base: base,
                folded: folded,
                hasPossessive: hasPossessive,
                sepBeforeIsSpace: sepBeforeIsSpace,
                sentenceStart: sentenceStart,
                isMidSentenceProperNounShape: isProperShape
            ))
        }

        return tokens
    }

    private static func isMidSentenceProperNounShape(_ word: String) -> Bool {
        guard let first = word.first, first.isLetter, first.isUppercase else {
            return false
        }
        return word.dropFirst().contains(where: \.isLowercase)
    }

    private static func isProtected(_ range: NSRange, by protected: [NSRange]) -> Bool {
        protected.contains { NSIntersectionRange($0, range).length > 0 }
    }
}
