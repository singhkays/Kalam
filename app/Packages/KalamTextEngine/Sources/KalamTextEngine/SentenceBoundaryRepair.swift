import Foundation
import NaturalLanguage

/// Only recase a known continuation after a compatible unfinished phrase.
/// Keep the whole match so edits to its supporting words can invalidate the repair.
struct SentenceBoundaryRepair {
    var context: NSRange
    let wordOffset: Int
    let replacement: String

    var range: NSRange {
        // Replace the period, separator and captured word together.
        NSRange(location: context.location + wordOffset - 2, length: replacement.utf16.count + 1)
    }

    // A matched pair needs evidence for both boundaries. Bound the first
    // alternative to plain words, excluding other sentences, links and lists.
    private static let patterns = [
        #"(?:from|with|for|to) (?:this|that|it)\. ([Ee]ither) (?:using|by|with)(?: [A-Za-z'’]+){1,16}\. ([Oo]r)(?= (?:the|a|an|by|using|with) )"#,
        #"(?:[Ww]ondering|[Ww]onder|[Cc]heck|[Vv]erify|[Cc]onfirm|[Ff]ind out)\. ([Ii]f|[Ww]hether)"#,
        #"(?:[Ww]e|[Yy]ou|[Tt]hey|[Hh]e|[Ss]he|I) (?:should|could|might|must|will)\. ([Pp]robably|[Rr]eally|[Aa]lso|[Dd]efinitely|[Jj]ust)"#,
        #"(?:(?:issue|problem|point|reason|fact|idea|concern|trouble) (?:is|was)|means) that\. ([Tt]he|[Ww]e|[Yy]ou|[Tt]hey|[Ii]t|[Tt]his|[Tt]here)"#
    ].map { try! NSRegularExpression(pattern: #"(?:^|(?<=\s))"# + $0 + #"(?= [A-Za-z])"#) }

    private static let infinitive = try! NSRegularExpression(
        pattern: #"(?:^|(?<=\s))(?:(?:I|[Ww]e) (?:need|want|plan|hope|intend|would like)|(?:I am|I['’]m|[Ww]e are|[Ww]e['’]re) (?:trying|going|planning|hoping)) to\. ([A-Za-z][a-z]{1,15}) ([a-z]{1,12})(?=\s|[.!?,]|$)"#
    )

    private static let danglingCandidate = try! NSRegularExpression(
        pattern: #"(?:^|(?<=[\s(\["“]))([A-Za-z][A-Za-z'’]*)\. ([A-Za-z][A-Za-z]{0,30})(?= [A-Za-z])"#
    )

    private static let danglingPrepositions: Set<String> = [
        "for", "with", "from", "into", "onto", "about", "between", "through",
        "during", "without", "against", "toward", "towards", "of", "at", "to", "by"
    ]

    private static let danglingDeterminers: Set<String> = [
        "the", "a", "an", "my", "your", "our", "their", "his", "its"
    ]

    private static let danglingConjunctions: Set<String> = [
        "and", "or", "but", "because", "although", "unless", "until", "while",
        "whether", "since"
    ]

    private static let whWords: Set<String> = [
        "what", "who", "whom", "which", "where", "when", "why", "how"
    ]

    private static let transitionAdverbs: Set<String> = [
        "then", "now", "next", "however", "meanwhile", "otherwise", "instead", "finally"
    ]

    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "st", "jr", "sr", "vs", "etc",
        "jan", "feb", "mar", "apr", "aug", "sep", "sept", "oct", "nov", "dec"
    ]

    // The tagger can label names and inflected forms as verbs too. Only
    // permit common base forms and tag the original, still-capitalized text.
    private static let verbs: Set<String> = [
        "add", "build", "change", "check", "compare", "confirm", "create", "delete",
        "explain", "find", "finish", "fix", "get", "improve", "keep", "make", "move",
        "open", "read", "remove", "replace", "review", "run", "save", "send", "ship",
        "show", "test", "try", "understand", "update", "use", "verify", "write"
    ]

    private static func supportsInfinitive(
        _ match: NSTextCheckingResult,
        in source: NSString,
        tagger sharedTagger: inout NLTagger?
    ) -> Bool {
        let fragment = source.substring(with: match.range)
        let tagger = sharedTagger ?? {
            let created = NLTagger(tagSchemes: [.lemma, .nameType, .nameTypeOrLexicalClass])
            sharedTagger = created
            return created
        }()
        tagger.string = fragment
        tagger.setLanguage(.english, range: fragment.startIndex..<fragment.endIndex)
        func tag(_ capture: Int) -> NLTag? {
            var word = match.range(at: capture)
            word.location -= match.range.location
            guard let range = Range(word, in: fragment) else { return nil }
            let (tag, token) = tagger.tag(at: range.lowerBound, unit: .word, scheme: .nameTypeOrLexicalClass)
            return token == range ? tag : nil
        }
        guard tag(1) == .verb else { return false }
        switch tag(2) {
        case .determiner: return true
        case .pronoun:
            let pronoun = source.substring(with: match.range(at: 2))
            return ["it", "me", "us", "them", "him", "her", "you", "this", "that"].contains(pronoun)
        default: return false
        }
    }

    static func candidates(
        in text: String,
        baseOffset: Int,
        shortGaps: Set<Int>?,
        linguisticPolish: Bool = false,
        protectedSpans: [ProtectedSpan]? = nil,
        protectedLeadingWords: Set<String> = []
    ) -> [Self] {
        var tagger: NLTagger? = nil
        return candidates(
            in: text,
            baseOffset: baseOffset,
            shortGaps: shortGaps,
            linguisticPolish: linguisticPolish,
            protectedSpans: protectedSpans,
            protectedLeadingWords: protectedLeadingWords,
            tagger: &tagger
        )
    }

    static func candidates(
        in text: String,
        baseOffset: Int,
        shortGaps: Set<Int>?,
        linguisticPolish: Bool = false,
        protectedSpans: [ProtectedSpan]? = nil,
        protectedLeadingWords: Set<String> = [],
        tagger: inout NLTagger?
    ) -> [Self] {
        let range = NSRange(location: 0, length: text.utf16.count)
        let source = text as NSString
        var repairs: [Self] = []
        var coveredDotLocations = Set<Int>()
        for pattern in patterns {
            for match in pattern.matches(in: text, range: range) {
                let words = (1..<match.numberOfRanges).map { match.range(at: $0) }
                guard words.allSatisfy({ shortGaps?.contains($0.location) ?? true }) else { continue }
                var context = match.range
                context.location += baseOffset
                for word in words {
                    repairs.append(Self(
                        context: context, wordOffset: word.location - match.range.location,
                        replacement: " " + source.substring(with: word).lowercased()
                    ))
                    coveredDotLocations.insert(word.location - 2)
                }
            }
        }
        if linguisticPolish, text.contains(". ") {
            if text.contains(" to. ") {
                for match in infinitive.matches(in: text, range: range) {
                    let word = match.range(at: 1)
                    guard shortGaps?.contains(word.location) ?? true else { continue }
                    let verb = source.substring(with: word).lowercased()
                    guard verbs.contains(verb), supportsInfinitive(match, in: source, tagger: &tagger) else { continue }
                    let offset = match.range.location
                    repairs.append(Self(
                        context: NSRange(location: baseOffset + offset, length: match.range.length),
                        wordOffset: word.location - offset, replacement: " " + verb
                    ))
                    coveredDotLocations.insert(word.location - 2)
                }
            }
            repairs += danglingCandidates(
                in: text,
                source: source,
                range: range,
                baseOffset: baseOffset,
                shortGaps: shortGaps,
                coveredDotLocations: &coveredDotLocations,
                protectedSpans: protectedSpans,
                protectedLeadingWords: protectedLeadingWords,
                tagger: &tagger
            )
        }
        return repairs.sorted { $0.range.location < $1.range.location }
    }

    private static func danglingCandidates(
        in text: String,
        source: NSString,
        range: NSRange,
        baseOffset: Int,
        shortGaps: Set<Int>?,
        coveredDotLocations: inout Set<Int>,
        protectedSpans: [ProtectedSpan]?,
        protectedLeadingWords: Set<String>,
        tagger sharedTagger: inout NLTagger?
    ) -> [Self] {
        var found: [Self] = []
        let matches = danglingCandidate.matches(in: text, range: range)
        guard !matches.isEmpty else { return [] }

        // Lazily compute spans and tagger only when a match passes all cheap guards.
        var cachedSpans = protectedSpans
        var taggerBoundToText = false

        for match in matches {
            let prevRange = match.range(at: 1)
            let nextRange = match.range(at: 2)
            let dotLocation = nextRange.location - 2

            guard !coveredDotLocations.contains(dotLocation) else { continue }
            guard shortGaps?.contains(nextRange.location) ?? true else { continue }
            guard !isDomainOrPathAdjacent(prevRange: prevRange, nextRange: nextRange, in: text) else { continue }

            let prevWord = source.substring(with: prevRange)
            let prevLower = prevWord.lowercased()
            guard !abbreviations.contains(prevLower) else { continue }

            let isPrep = danglingPrepositions.contains(prevLower)
            let isDet = danglingDeterminers.contains(prevLower)
            let isConj = danglingConjunctions.contains(prevLower)
            guard isPrep || isDet || isConj else { continue }

            let nextWord = source.substring(with: nextRange)
            guard isJoinableFollower(nextWord, protectedLeadingWords: protectedLeadingWords) else { continue }

            let nextLower = nextWord.lowercased()
            if isPrep {
                if transitionAdverbs.contains(nextLower) { continue }
                if clauseStartsWithWhWord(before: prevRange.location, in: text) { continue }
            }

            let spans = cachedSpans ?? {
                let detected = ProtectedSpanDetector.detect(in: text)
                cachedSpans = detected
                return detected
            }()
            let spanRange = NSRange(location: prevRange.location, length: NSMaxRange(nextRange) - prevRange.location)
            guard !ProtectedSpanDetector.containsIntersection(spans, with: spanRange) else { continue }

            guard let prevSwiftRange = Range(prevRange, in: text),
                  let nextSwiftRange = Range(nextRange, in: text) else { continue }

            let tagger = sharedTagger ?? {
                let created = NLTagger(tagSchemes: [.lemma, .nameType, .nameTypeOrLexicalClass])
                sharedTagger = created
                return created
            }()
            if !taggerBoundToText {
                tagger.string = text
                tagger.setLanguage(.english, range: text.startIndex..<text.endIndex)
                taggerBoundToText = true
            }

            let (prevTag, _) = tagger.tag(at: prevSwiftRange.lowerBound, unit: .word, scheme: .nameTypeOrLexicalClass)
            let classMatches: Bool
            if prevLower == "to" {
                // Leave infinitive "to." (tagged .particle) to the dedicated infinitive pass.
                classMatches = prevTag == .preposition
            } else if isPrep {
                classMatches = prevTag == .preposition || prevTag == .particle
            } else if isDet {
                classMatches = prevTag == .determiner || prevTag == .pronoun
            } else {
                classMatches = prevTag == .conjunction || prevTag == .preposition
            }
            guard classMatches else { continue }

            if prevLower == "to" {
                let (nextTag, _) = tagger.tag(at: nextSwiftRange.lowerBound, unit: .word, scheme: .nameTypeOrLexicalClass)
                if nextTag == .verb { continue }
            }

            let dotSwiftIndex = text.index(prevSwiftRange.upperBound, offsetBy: 0)
            let clauseBeforeDot = text[..<dotSwiftIndex]
            let tailSlice = String(text[nextSwiftRange.lowerBound...])
            let adjusted = SmartSpacing.adjustMidSentenceCase(
                tailSlice,
                preceding: clauseBeforeDot,
                protectedLeadingWords: protectedLeadingWords,
                allowLeadingQuote: false,
                allowNLTaggerFallback: true,
                guardTitleCaseFollower: false,
                tagger: &sharedTagger
            )
            // SmartSpacing may have reassigned sharedTagger.string to a bounded window.
            taggerBoundToText = false
            let joinedNextWord = String(adjusted.text.prefix(nextWord.count))
            guard joinedNextWord.utf16.count == nextWord.utf16.count else { continue }

            let contextRange = NSRange(
                location: baseOffset + prevRange.location,
                length: NSMaxRange(nextRange) - prevRange.location
            )
            found.append(Self(
                context: contextRange,
                wordOffset: nextRange.location - prevRange.location,
                replacement: " " + joinedNextWord
            ))
            coveredDotLocations.insert(dotLocation)
        }
        return found
    }

    private static func isJoinableFollower(_ word: String, protectedLeadingWords: Set<String>) -> Bool {
        if word == "A" || word == "I" { return true }
        let lower = word.lowercased().replacingOccurrences(of: "’", with: "'")
        if protectedLeadingWords.contains(lower) { return true }
        guard word.count >= 2, let first = word.first, first.isUppercase else { return false }
        return word.dropFirst().allSatisfy { $0.isLetter && $0.isLowercase }
    }

    private static func isDomainOrPathAdjacent(prevRange: NSRange, nextRange: NSRange, in text: String) -> Bool {
        if let prevSwift = Range(prevRange, in: text), prevSwift.lowerBound > text.startIndex {
            let before = text[text.index(before: prevSwift.lowerBound)]
            if before == "." || before == "/" || before == "@" || before == "_" {
                return true
            }
        }
        if let nextSwift = Range(nextRange, in: text), nextSwift.upperBound < text.endIndex {
            if text[nextSwift.upperBound] == "." {
                let afterDot = text.index(after: nextSwift.upperBound)
                if afterDot < text.endIndex && text[afterDot].isLetter {
                    return true
                }
            }
        }
        return false
    }

    private static func clauseStartsWithWhWord(before prevLocation: Int, in text: String) -> Bool {
        guard let prevSwift = Range(NSRange(location: prevLocation, length: 0), in: text)?.lowerBound else {
            return false
        }
        let prefix = text[..<prevSwift]
        var clauseStart = prefix.startIndex
        if let boundary = prefix.lastIndex(where: { ".!?\n;".contains($0) }) {
            clauseStart = prefix.index(after: boundary)
        }
        let clause = prefix[clauseStart...].trimmingCharacters(in: .whitespaces)
        guard let firstWord = clause.split(whereSeparator: { $0.isWhitespace }).first else {
            return false
        }
        let normalized = firstWord.lowercased().trimmingCharacters(in: .punctuationCharacters)
        return whWords.contains(normalized)
    }
}
