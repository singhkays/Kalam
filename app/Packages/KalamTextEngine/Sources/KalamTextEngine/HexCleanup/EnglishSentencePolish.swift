import Foundation

/// Inspect original case before capitalizing anything, since lowercase
/// continuations carry evidence. Limit edits to plain English prose.
public enum EnglishSentencePolish {
    /// Keep Hex's wording while repairing questions, detached fragments and pause commas.
    public static func afterHex(_ text: String, input: TranscriptInput) -> String {
        apply(text, input: input, questionsOnly: true).0
    }

    private static let sentence = try! NSRegularExpression(
        pattern: #"(?:^|(?<=[.?!] )|(?<=\n))(?![A-Za-z]+[-(])[A-Za-z](?:[A-Za-z0-9'’(), -]|\.(?=\d))*[.?!]?(?=$|\n|(?<=[.?!]) )"#
    )
    private static let question = try! NSRegularExpression(
        pattern: #"(?ix)^ (?: what \s happened [.?]?$ | (?:"# +
            #"(?:what|where|when|why|how|who|which) \s (?:is|are|was|were|can|could|will|would|should|do|does|did|has|have|had)"# +
            #"|what \s happened (?! .* \s (?:is|was|has|will) \s )"# +
            #"|(?:what|where|how|who)['’]s"# +
            #"|(?:do|have) \s (?:i|you|we|they)"# +
            #"|(?:is|are|was|were|can|could|will|would|should|does|did|has) \s (?:i|you|we|they|he|she|it|that|this|there|the)"# +
            #") \s [a-z] )"#
    )
    // ASR can split a relative clause after a statement. In "which can
    // break", which is itself the subject. "Which can we use" has a
    // separate subject after the modal and still signals a question.
    private static let relativeModal = try! NSRegularExpression(
        pattern: #"(?i)^which (?:can|could|will|would|should) (?!(?:i|you|we|they|he|she|it|this|that|the|a|an|our|your|my|their)\b)"#
    )
    private static let continuation = try! NSRegularExpression(
        pattern: #"^(?:so|but|and) (?:I|we|it|he|she|they|you|there|that|this|the)(?:['’][a-z]+)? [a-z]"#
    )
    private static let gerundTail = try! NSRegularExpression(
        pattern: #"(?i)^[A-Za-z]{2,}ing(?:\s+[A-Za-z0-9'’-]+){0,5}[.?]?$"#
    )
    private static let prepTail = try! NSRegularExpression(
        pattern: #"(?i)^(?:with|without|about|for|from|on|in|using|to|before|after|while|during|instead\s+of|over|under|through|into|at)\s+[A-Za-z0-9'’-]+(?:\s+[A-Za-z0-9'’-]+){0,8}[.?]?$"#
    )
    private static let orTail = try! NSRegularExpression(
        pattern: #"(?i)^or\s+[A-Za-z0-9'’-]+(?:\s+[A-Za-z0-9'’-]+){0,7}[.?]?$"#
    )
    private static let invertedOrQuestion = try! NSRegularExpression(
        pattern: #"(?i)^or\s+(?:is|are|was|were|can|could|will|would|should|do|does|did|has|have|had)\s+[A-Za-z]"#
    )
    private static let finiteVerb = try! NSRegularExpression(
        pattern: #"(?i)\b(?:am|is|are|was|were|has|have|had|will|would|can|could|should|do|does|did|might|must|shall|think|know|want|need|agree|looks|seems)\b|['’](?:m|re|s|ve|ll|d)\b|n['’]t\b"#
    )
    private static let independentStarter = try! NSRegularExpression(
        pattern: #"(?i)^(?:i|we|you|he|she|they|it|yes|no|yeah|yep|nope|sure|ok|okay|thanks|please|there|here|that|this|these|those)\b"#
    )
    private static let followUp = try! NSRegularExpression(
        pattern: #"^(?:and|or) (?:(?:the|our|your|those|these) )?[a-z-]+s ((?:what|when|where|why|how|who) .+)$"#
    )
    private static let starters: Set<String> = [
        "i", "i'm", "i'll", "i've", "i'd", "we", "we're", "you", "he", "she", "they", "it", "it's",
        "this", "that", "these", "those", "there", "the", "please", "hello", "hi", "thanks", "thank",
        "send", "call", "review", "check", "keep", "yes", "no", "let", "let's", "here", "now", "today", "tomorrow"
    ]

    static func apply(_ text: String, input: TranscriptInput, questionsOnly: Bool = false) -> (String, Int) {
        guard !text.contains("`"), !text.contains("()") else { return (text, 0) }
        let source = text as NSString
        let matches = sentence.matches(in: text, range: NSRange(location: 0, length: source.length))
        let joins = matches.count > 1 ? TranscriptPauses.allowedJoins(in: text, input: input) : nil
        var output = ""
        var end = 0
        var edits = 0
        var previous = ""
        for match in matches {
            let gap = source.substring(with: NSRange(location: end, length: match.range.location - end))
            end = NSMaxRange(match.range)
            var current = source.substring(with: match.range)
            let adjacent = gap == " " && !previous.isEmpty
            let canJoin = adjacent && (joins?.contains(match.range.location) ?? true)
            let abbreviation = adjacent && isAbbreviation(previous)
            if adjacent && !abbreviation, let joined = joinQuestionTail(previous, current) {
                output.removeLast(joined.remove)
                output += joined.insert
                current = joined.rest
                edits += 1
            } else if canJoin && !abbreviation, let joined = join(previous, current, questionsOnly: questionsOnly) {
                output.removeLast(joined.remove)
                output += joined.insert
                current = joined.rest
                edits += 1
            } else {
                output += gap
                if !abbreviation && (adjacent || match.range.location == 0 || gap.hasSuffix("\n")) {
                    let relative = adjacent && previous.hasSuffix(".") && !current.hasSuffix("?")
                        && relativeModal.firstMatch(in: current, range: NSRange(location: 0, length: current.utf16.count)) != nil
                    let direct = !relative && isQuestion(current)
                    let start = current.prefix { $0.isLetter || $0 == "'" || $0 == "’" }
                    if !questionsOnly, current.first?.isLowercase == true,
                       direct || starters.contains(start.replacingOccurrences(of: "’", with: "'")) {
                        current = current.prefix(1).uppercased() + current.dropFirst()
                        edits += 1
                    }
                    if direct && !current.hasSuffix("?") {
                        current = asking(current)
                        edits += 1
                    }
                }
            }
            // Only edit the rendered statement. Changing the tagger input
            // can change which words survive, even for a single comma.
            if questionsOnly, current.contains(","), !current.hasSuffix("?"), !current.hasSuffix("!") {
                // If Hex removed a leading hesitation, preserve the
                // introductory pause it chose for the new opening.
                if match.range.location != 0 || input.text.hasPrefix("So, ") {
                    current = current.replacing(/^So, (?=(?:I|we|you|they|he|she|it) [a-z])/, with: "So ")
                }
                current = current.replacing(/[ ]at, (?=(?:a|an|the) [a-z])/, with: " at ")
            }
            output += current
            previous = current
        }
        output += source.substring(from: end)
        return (output, edits)
    }

    private static func isAbbreviation(_ text: String) -> Bool {
        guard text.hasSuffix("."), let last = text.split(separator: " ").last else { return false }
        return last.count == 2 || ["dr.", "mr.", "mrs.", "ms.", "prof.", "etc.", "vs.", "st."].contains(last.lowercased())
    }

    private static func isQuestion(_ text: String) -> Bool {
        !text.hasSuffix("!") && !text.contains("question mark") && !text.contains(",")
            && question.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    private static func asking(_ text: String) -> String {
        if text.hasSuffix("?") { return text }
        return (text.hasSuffix(".") ? String(text.dropLast()) : text) + "?"
    }

    private static func hasFiniteVerb(_ text: String) -> Bool {
        finiteVerb.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    private static func hasIndependentClause(_ text: String) -> Bool {
        let range = NSRange(location: 0, length: text.utf16.count)
        return hasFiniteVerb(text) || independentStarter.firstMatch(in: text, range: range) != nil
    }

    private static func lowercasedFirstWord(_ text: String) -> String {
        guard let first = text.first, first.isUppercase else { return text }
        let word = text.prefix { !$0.isWhitespace }
        if word == "I" || word.hasPrefix("I'") || word.hasPrefix("I’") {
            return text
        }
        let letters = word.filter(\.isLetter)
        if letters.count >= 2 && letters.allSatisfy(\.isUppercase) {
            return text
        }
        return first.lowercased() + text.dropFirst()
    }

    private static func joinQuestionTail(_ left: String, _ right: String) -> (remove: Int, insert: String, rest: String)? {
        guard left.hasSuffix("?"), left.count > 1,
              !right.hasSuffix("!"), !right.contains(",") else {
            return nil
        }
        let range = NSRange(location: 0, length: right.utf16.count)
        let wordCount = right.split(whereSeparator: \.isWhitespace).count

        // 1. Lowercase continuation (Hex or ASR already preserved continuation case).
        if right.first?.isLowercase == true, (1...10).contains(wordCount), !hasIndependentClause(right) {
            return (1, " ", asking(right))
        }
        // 2. Gerund / participial tail ("Updating it.").
        if gerundTail.firstMatch(in: right, range: range) != nil, !hasFiniteVerb(right) {
            return (1, " ", lowercasedFirstWord(asking(right)))
        }
        // A declarative answer ("To the store.") must stay separate.
        let asksForDetail = ["where", "when", "who", "what", "how"].contains(
            left.prefix(while: { $0.isLetter }).lowercased()
        )
        if (!asksForDetail || right.hasSuffix("?")), prepTail.firstMatch(in: right, range: range) != nil, !hasIndependentClause(right) {
            return (1, " ", lowercasedFirstWord(asking(right)))
        }
        // 4. Alternative "Or ..." tail ("Or some other model?", "Or did it fail on CI.").
        if orTail.firstMatch(in: right, range: range) != nil,
           !hasIndependentClause(right) || invertedOrQuestion.firstMatch(in: right, range: range) != nil {
            return (1, " ", lowercasedFirstWord(asking(right)))
        }
        return nil
    }

    private static func join(_ left: String, _ right: String, questionsOnly: Bool) -> (remove: Int, insert: String, rest: String)? {
        let range = NSRange(location: 0, length: right.utf16.count)
        guard left.hasSuffix("."), left.contains(" ") else { return nil }
        if !questionsOnly, continuation.firstMatch(in: right, range: range) != nil, !right.hasSuffix("?") {
            return (1, ", ", right)
        }
        if let match = followUp.firstMatch(in: right, range: range) {
            let question = (right as NSString).substring(with: match.range(at: 1))
            if isQuestion(question) {
                let fragment = (right as NSString).substring(to: match.range(at: 1).location - 1)
                return (1, ", " + fragment + ". ", asking(question.prefix(1).uppercased() + question.dropFirst()))
            }
        }
        return nil
    }
}
