import Foundation

/// Inspect original case before capitalizing anything, since lowercase
/// continuations carry evidence. Limit edits to plain English prose.
public enum EnglishSentencePolish {
    /// Keep Hex's casing and wording. Only repair questions and their detached fragments.
    public static func afterHex(_ text: String, input: TranscriptInput) -> String {
        apply(text, input: input, questionsOnly: true).0
    }

    private static let sentence = try! NSRegularExpression(
        pattern: #"(?:^|(?<=[.?!] )|(?<=\n))(?![A-Za-z]+[-(])[A-Za-z][A-Za-z'’(), -]*[.?!]?(?=$|\n|(?<=[.?!]) )"#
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
    private static let tail = try! NSRegularExpression(
        pattern: #"^(?:with|without|about|for|from|on|in|using) (?:the|a|an|our|your|their|this|that)(?: [a-z-]+){1,10}[.?]?$"#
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
            if canJoin && !abbreviation, let joined = join(previous, current, questionsOnly: questionsOnly) {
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

    private static func join(_ left: String, _ right: String, questionsOnly: Bool) -> (remove: Int, insert: String, rest: String)? {
        let range = NSRange(location: 0, length: right.utf16.count)
        if left.hasSuffix("?"), isQuestion(left), tail.firstMatch(in: right, range: range) != nil {
            return (1, " ", asking(right))
        }
        guard left.hasSuffix("."), left.contains(" ") else { return nil }
        // The app name disambiguates the homophone. Keep "build-off"
        // as dictated in every other context.
        if !questionsOnly, left.hasSuffix(" build-off."),
           let modifier = left.split(separator: " ").dropLast().last,
           ["new", "latest", "previous", "test", "current"].contains(modifier.lowercased()),
           let name = right.split(separator: " ").first,
           let product = ["latency": "Latency", "kalam": "Kalam"][name.lowercased()],
           right.dropFirst(name.count).hasPrefix(" app ") {
            return ("-off.".count, " of the ", product + right.dropFirst(name.count))
        }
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
