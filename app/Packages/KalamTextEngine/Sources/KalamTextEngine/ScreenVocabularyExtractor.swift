import Foundation
import NaturalLanguage

/// Pure deterministic extractor converting bounded Accessibility window strings
/// into an ephemeral `ScreenVocabularySnapshot` (capped at 24 ranked terms).
public enum ScreenVocabularyExtractor {
    public static let maxTerms = 24
    public static let maxInputCharacters = 16_384

    public struct RawWindowContext: Equatable, Sendable {
        public let documentPathOrURL: String?
        public let filename: String?
        public let windowTitle: String?
        public let visibleTextFragments: [String]

        public init(
            documentPathOrURL: String? = nil,
            filename: String? = nil,
            windowTitle: String? = nil,
            visibleTextFragments: [String] = []
        ) {
            self.documentPathOrURL = documentPathOrURL
            self.filename = filename
            self.windowTitle = windowTitle
            self.visibleTextFragments = visibleTextFragments
        }
    }

    private struct RankedCandidate {
        let term: ScreenVocabularyTerm
        let priority: Int
        let firstSeenIndex: Int
        let sourcePriority: Int
    }

    private static let genericFilenames: Set<String> = [
        "untitled", "untitled.txt", "untitled.md", "untitled.rtf",
        "index.ts", "index.tsx", "index.js", "index.jsx", "index.html", "index.css",
        "readme.md", "readme.txt", "readme",
        "main.swift", "main.rs", "main.go", "main.py", "main.c", "main.cpp",
        "app.swift", "app.tsx", "app.ts", "app.js", "app.py",
        "license", "license.md", "license.txt",
        "changelog.md", "todo.md", "notes.md", "notes.txt",
        ".ds_store", ".gitignore"
    ]

    private static let knownExtensions: Set<String> = [
        "swift", "rs", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "rb", "go",
        "java", "kt", "kts", "c", "h", "cc", "cpp", "hpp", "m", "mm", "cs", "php",
        "sh", "zsh", "bash", "json", "yaml", "yml", "toml", "xml", "plist", "html",
        "css", "scss", "sql", "md", "txt", "cfg", "conf", "ini", "tla", "csv",
        "xcodeproj", "xcworkspace", "xcframework", "mlmodelc", "dmg", "zip", "pdf", "png", "jpg", "svg", "wav"
    ]

    private static let stopAcronyms: Set<String> = [
        "OK", "NO", "YES", "THE", "AND", "FOR", "BUT", "NOT", "YOU", "ARE", "WAS",
        "CMD", "ESC", "OPT", "ALT", "CTL", "CTRL", "TAB", "DEL", "INS", "END", "NUM",
        "RUN", "SET", "GET", "NEW", "ALL", "ANY", "ONE", "TWO", "OFF", "OUT", "MAX",
        "MIN", "ADD", "SUM", "AVG", "LOG", "END", "TOP", "OLD", "NOW", "HOW", "WHY",
        "WHO", "ITS", "HIS", "HER", "OUR", "DAY", "MON", "TUE", "WED", "THU", "FRI",
        "SAT", "SUN", "JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP",
        "OCT", "NOV", "DEC", "AM", "PM", "US", "UK", "EU", "ID", "VS", "OR", "IF", "IN",
        "ON", "AT", "TO", "OF", "BY", "AS", "IS", "IT", "BE", "DO", "GO", "SO", "UP", "AN"
    ]

    private static let uiChromeWords: Set<String> = [
        "file", "edit", "view", "window", "help", "settings", "preferences",
        "cancel", "save", "open", "close", "search", "inbox", "drafts",
        "messages", "threads", "channels", "bookmarks", "history", "downloads",
        "extensions", "profiles", "share", "export", "import", "print", "undo",
        "redo", "copy", "paste", "cut", "select", "delete", "remove", "rename",
        "reload", "refresh", "back", "forward", "home", "menu", "sidebar",
        "toolbar", "inspector", "navigator", "console", "output", "terminal",
        "debug", "build", "project", "target", "scheme", "workspace", "folder",
        "document", "documents", "desktop", "library", "applications", "account",
        "profile", "notifications", "general", "appearance", "privacy", "security",
        "network", "system", "about", "quit", "hide", "show", "done", "apply",
        "submit", "continue", "skip", "next", "previous", "retry", "reset", "clear",
        "filter", "sort", "status", "error", "warning", "info", "loading", "ready",
        "today", "yesterday", "tomorrow", "monday", "tuesday", "wednesday",
        "thursday", "friday", "saturday", "sunday", "january", "february",
        "march", "april", "june", "july", "august", "september", "october",
        "november", "december", "english", "spanish", "french", "german",
        "japanese", "chinese", "korean", "portuguese", "italian", "russian",
        "new", "old", "active", "inactive", "enabled", "disabled", "default",
        "custom", "title", "name", "type", "value", "size", "date", "time",
        "line", "column", "page", "tab", "panel", "section", "list", "table",
        "button", "label", "field", "input", "note", "notes", "mail", "calendar",
        "reminders", "finder", "safari", "chrome", "slack", "zoom", "teams",
        "untitled", "draft", "sent", "spam", "trash", "archive", "starred",
        "unread", "pinned", "mentions", "replies", "activity", "files", "links",
        "welcome", "overview", "summary", "details", "options", "advanced",
        "support", "feedback", "update", "updates", "version", "release",
        "commit", "branch", "merge", "diff", "staged", "unstaged", "tracked",
        "review", "comment", "comments", "issue", "issues", "pull", "request"
    ]

    private static let secretPrefixes: [String] = [
        "sk-", "sk_", "pk_", "rk_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_",
        "xoxb-", "xoxp-", "xoxa-", "xoxr-", "akia", "asia", "aiza", "eyj",
        "bearer", "token_", "secret_", "pass_", "pwd_"
    ]

    private static let urlPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:https?|ftp|file|ssh|ws|wss)://\S+"#
    )
    private static let emailPattern = try! NSRegularExpression(
        pattern: #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#
    )
    private static let filenameInTitlePattern = try! NSRegularExpression(
        pattern: #"\b([A-Za-z0-9][A-Za-z0-9._\-]*\.(?:"# + knownExtensions.sorted().joined(separator: "|") + #"))\b"#,
        options: [.caseInsensitive]
    )
    private static let rawTokenPattern = try! NSRegularExpression(
        pattern: #"[A-Za-z][A-Za-z0-9_\-]*"#
    )
    private static let digitRunPattern = try! NSRegularExpression(
        pattern: #"\d{5,}"#
    )
    private static let hexHashPattern = try! NSRegularExpression(
        pattern: #"(?i)^[0-9a-f]{12,}$"#
    )

    public static func extract(
        from context: RawWindowContext,
        generation: UInt64
    ) -> ScreenVocabularySnapshot {
        var candidatesByKey: [String: RankedCandidate] = [:]
        var seenIndex = 0

        func record(_ term: ScreenVocabularyTerm, priority: Int, sourcePriority: Int) {
            let key = term.text.lowercased()
            guard !key.isEmpty else { return }
            if let existing = candidatesByKey[key] {
                let betterKind = priority > existing.priority
                let sameKindBetterSource = priority == existing.priority && sourcePriority > existing.sourcePriority
                let sameRankMoreSpecificCase = priority == existing.priority
                    && sourcePriority == existing.sourcePriority
                    && existing.term.text == existing.term.text.lowercased()
                    && term.text != term.text.lowercased()
                if betterKind || sameKindBetterSource || sameRankMoreSpecificCase {
                    candidatesByKey[key] = RankedCandidate(
                        term: term,
                        priority: priority,
                        firstSeenIndex: existing.firstSeenIndex,
                        sourcePriority: sourcePriority
                    )
                }
            } else {
                candidatesByKey[key] = RankedCandidate(
                    term: term,
                    priority: priority,
                    firstSeenIndex: seenIndex,
                    sourcePriority: sourcePriority
                )
                seenIndex += 1
            }
        }

        // Source 1 (highest priority): AXDocument URL/path
        if let doc = context.documentPathOrURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !doc.isEmpty,
           let extractedName = extractBasename(from: doc) {
            recordFilename(extractedName, sourcePriority: 3, record: record)
        }

        // Source 2: AXFilename
        if let filename = context.filename?.trimmingCharacters(in: .whitespacesAndNewlines),
           !filename.isEmpty {
            recordFilename(filename, sourcePriority: 3, record: record)
        }

        // Source 3: Window title (filenames + tokens)
        if let title = context.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            let boundedTitle = truncate(title, limit: 512)
            let sanitizedTitle = stripURLsAndEmails(boundedTitle)
            for fname in matchFilenames(in: sanitizedTitle) {
                recordFilename(fname, sourcePriority: 2, record: record)
            }
            extractTextTokens(from: sanitizedTitle, sourcePriority: 2, record: record)
        }

        // Source 4: Visible text fragments (bounded total character budget)
        var remaining = maxInputCharacters
        var combinedChunks: [String] = []
        for fragment in context.visibleTextFragments {
            guard remaining > 0 else { break }
            let trimmed = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let bounded = truncate(trimmed, limit: remaining)
            remaining -= bounded.count
            combinedChunks.append(bounded)
        }

        if !combinedChunks.isEmpty {
            let combined = combinedChunks.joined(separator: "\n")
            let sanitized = stripURLsAndEmails(combined)
            for fname in matchFilenames(in: sanitized) {
                recordFilename(fname, sourcePriority: 1, record: record)
            }
            extractTextTokens(from: sanitized, sourcePriority: 1, record: record)
        }

        let sorted = candidatesByKey.values.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            if lhs.sourcePriority != rhs.sourcePriority { return lhs.sourcePriority > rhs.sourcePriority }
            return lhs.firstSeenIndex < rhs.firstSeenIndex
        }

        let capped = sorted.prefix(maxTerms).map(\.term)
        return ScreenVocabularySnapshot(generation: generation, terms: Array(capped))
    }

    private static func recordFilename(
        _ rawName: String,
        sourcePriority: Int,
        record: (ScreenVocabularyTerm, Int, Int) -> Void
    ) {
        let name = rawName.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r/\\\"'`()[]{}<>.,;:!?"))
        guard !name.isEmpty, name.count >= 3, name.count <= 80 else { return }
        guard !genericFilenames.contains(name.lowercased()) else { return }
        guard !looksLikeSecretOrNoise(name) else { return }

        let stem = ScreenVocabularySnapshot.filenameStem(name)
        let ext: String?
        if let dot = name.lastIndex(of: "."), dot > name.startIndex {
            ext = String(name[name.index(after: dot)...]).lowercased()
        } else {
            ext = nil
        }

        let stemWords = splitIdentifier(stem)
        guard !stemWords.isEmpty else { return }
        let fullSplitWords = ext.map { stemWords + [$0] } ?? stemWords

        record(
            ScreenVocabularyTerm(
                text: name,
                kind: .filename,
                splitWords: fullSplitWords,
                isUncommonSingleWord: true
            ),
            400,
            sourcePriority
        )

        if stem.count >= 3,
           !stem.contains(where: { $0.isWhitespace }),
           !genericFilenames.contains(stem.lowercased()),
           !uiChromeWords.contains(stem.lowercased()) {
            let kind: ScreenVocabularyTerm.Kind
            let isUncommon: Bool
            if stemWords.count >= 2 || stem.contains("_") || stem.contains("-") || isCamelOrPascalCase(stem) {
                kind = .identifier
                isUncommon = true
            } else if isAcronym(stem) {
                kind = .acronym
                isUncommon = true
            } else {
                kind = .properNoun
                isUncommon = stem.first?.isUppercase == true && !uiChromeWords.contains(stem.lowercased())
            }
            record(
                ScreenVocabularyTerm(
                    text: stem,
                    kind: kind,
                    splitWords: stemWords,
                    isUncommonSingleWord: isUncommon
                ),
                kind == .identifier ? 350 : 250,
                sourcePriority
            )
        }
    }

    private static func extractTextTokens(
        from sanitizedText: String,
        sourcePriority: Int,
        record: (ScreenVocabularyTerm, Int, Int) -> Void
    ) {
        // 1. Structural code identifiers & acronyms via regex (fast, exact).
        let nsRange = NSRange(sanitizedText.startIndex..<sanitizedText.endIndex, in: sanitizedText)
        let matches = rawTokenPattern.matches(in: sanitizedText, range: nsRange)

        var sentenceStartOffsets: Set<Int> = []
        let sentenceTokenizer = NLTokenizer(unit: .sentence)
        sentenceTokenizer.string = sanitizedText
        sentenceTokenizer.enumerateTokens(in: sanitizedText.startIndex..<sanitizedText.endIndex) { range, _ in
            if let firstLetter = sanitizedText[range].firstIndex(where: { $0.isLetter }) {
                sentenceStartOffsets.insert(sanitizedText.utf16.distance(from: sanitizedText.startIndex, to: firstLetter))
            }
            return true
        }

        for match in matches {
            guard let range = Range(match.range, in: sanitizedText) else { continue }
            let token = String(sanitizedText[range]).trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
            guard token.count >= 2, token.count <= 64 else { continue }
            guard !looksLikeSecretOrNoise(token) else { continue }

            // Skip hyphenated/underscored fragments that are part of a larger file extension match
            if isSnakeOrKebabCase(token) {
                let parts = splitIdentifier(token)
                guard parts.count >= 2 else { continue }
                // Reject generic secret-like tokens or all-digit parts
                if parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) { continue }
                record(
                    ScreenVocabularyTerm(
                        text: token,
                        kind: .identifier,
                        splitWords: parts,
                        isUncommonSingleWord: true
                    ),
                    320,
                    sourcePriority
                )
                continue
            }

            if isCamelOrPascalCase(token) {
                let parts = splitIdentifier(token)
                guard parts.count >= 2 else { continue }
                record(
                    ScreenVocabularyTerm(
                        text: token,
                        kind: .identifier,
                        splitWords: parts,
                        isUncommonSingleWord: true
                    ),
                    340,
                    sourcePriority
                )
                continue
            }

            if isAcronym(token) {
                record(
                    ScreenVocabularyTerm(
                        text: token,
                        kind: .acronym,
                        splitWords: [token.lowercased()],
                        isUncommonSingleWord: true
                    ),
                    280,
                    sourcePriority
                )
            }
        }

        // 2. Uncommon proper nouns via local NLTagger (Swift 6 safe: not shared across threads).
        let tagger = NLTagger(tagSchemes: [.nameType, .lemma])
        tagger.string = sanitizedText
        let options: NLTagger.Options = [.omitWhitespace, .omitPunctuation, .omitOther]
        tagger.enumerateTags(
            in: sanitizedText.startIndex..<sanitizedText.endIndex,
            unit: .word,
            scheme: .nameType,
            options: options
        ) { nameTag, tokenRange in
            let token = String(sanitizedText[tokenRange])
            guard token.count >= 3, token.count <= 48 else { return true }
            guard let first = token.first, first.isUppercase else { return true }
            guard token.allSatisfy({ $0.isLetter }) else { return true }
            guard !token.allSatisfy(\.isUppercase), !isCamelOrPascalCase(token) else { return true }
            let lower = token.lowercased()
            guard !uiChromeWords.contains(lower) else { return true }
            guard !looksLikeSecretOrNoise(token) else { return true }

            let isNamedEntity = nameTag == .personalName || nameTag == .placeName || nameTag == .organizationName
            let (lemmaTag, _) = tagger.tag(at: tokenRange.lowerBound, unit: .word, scheme: .lemma)
            let lemma = lemmaTag?.rawValue
            let utf16Offset = sanitizedText.utf16.distance(from: sanitizedText.startIndex, to: tokenRange.lowerBound)
            let isSentenceStart = sentenceStartOffsets.contains(utf16Offset)

            // Accept if:
            // - NLTagger identifies it as a named entity, OR
            // - NLTagger has no dictionary lemma (unknown product/project/person name),
            //   provided it isn't merely an ordinary capitalized sentence starter.
            let isUnknownWord = lemma == nil
            let isCapitalizedLemma = lemma.map { $0.first?.isUppercase == true } ?? false

            if isNamedEntity || isCapitalizedLemma || (isUnknownWord && (!isSentenceStart || !commonSentenceStarters.contains(lower))) {
                // Skip if NLTagger returned a lowercase dictionary lemma for a non-entity word.
                if !isNamedEntity && !isCapitalizedLemma, let lemma, lemma.first?.isLowercase == true {
                    return true
                }
                record(
                    ScreenVocabularyTerm(
                        text: token,
                        kind: .properNoun,
                        splitWords: [lower],
                        isUncommonSingleWord: true
                    ),
                    isNamedEntity ? 220 : 180,
                    sourcePriority
                )
            }
            return true
        }
    }

    private static let commonSentenceStarters: Set<String> = [
        "the", "this", "that", "these", "those", "when", "where", "what", "which",
        "who", "how", "why", "while", "after", "before", "since", "because",
        "although", "please", "thank", "thanks", "hello", "hey", "hi", "sorry",
        "also", "just", "here", "there", "now", "then", "today", "some", "many",
        "most", "all", "each", "every", "both", "neither", "either", "only",
        "use", "using", "check", "run", "running", "make", "let", "try", "see",
        "note", "keep", "add", "update", "fix", "build", "test", "start", "stop"
    ]

    private static func extractBasename(from pathOrURL: String) -> String? {
        if let url = URL(string: pathOrURL), url.isFileURL {
            let name = url.lastPathComponent
            if !name.isEmpty && name != "/" {
                return name
            }
        }
        let decoded = pathOrURL.removingPercentEncoding ?? pathOrURL
        let trimmed = decoded.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let last = trimmed.split(separator: "/").last else { return nil }
        let name = String(last)
        return name.isEmpty ? nil : name
    }

    private static func matchFilenames(in text: String) -> [String] {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return filenameInTitlePattern.matches(in: text, range: nsRange).compactMap { match in
            guard let range = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[range])
        }
    }

    private static func stripURLsAndEmails(_ text: String) -> String {
        var out = text
        for pattern in [urlPattern, emailPattern] {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = pattern.stringByReplacingMatches(in: out, range: range, withTemplate: " ")
        }
        return out
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let end = text.index(text.startIndex, offsetBy: limit)
        return String(text[..<end])
    }

    private static func isCamelOrPascalCase(_ token: String) -> Bool {
        let letters = token.filter(\.isLetter)
        guard letters.count >= 3 else { return false }
        let hasLower = letters.contains(where: \.isLowercase)
        guard hasLower else { return false }
        // camelCase: lowercase start followed later by uppercase
        if let first = token.first, first.isLowercase, token.dropFirst().contains(where: \.isUppercase) {
            return true
        }
        // PascalCase: uppercase start with at least 2 uppercase letters AND at least one lowercase-to-uppercase boundary
        // or acronym-to-word boundary (e.g. ASRService, KalamTextEngine)
        let chars = Array(token)
        var upperCount = 0
        for ch in chars where ch.isUppercase { upperCount += 1 }
        if upperCount >= 2 {
            for i in 1..<chars.count {
                if chars[i - 1].isLowercase && chars[i].isUppercase { return true }
                if i + 1 < chars.count && chars[i - 1].isUppercase && chars[i].isUppercase && chars[i + 1].isLowercase {
                    return true
                }
            }
        }
        return false
    }

    private static func isSnakeOrKebabCase(_ token: String) -> Bool {
        (token.contains("_") || token.contains("-")) && token.count >= 3
    }

    private static func isAcronym(_ token: String) -> Bool {
        guard token.count >= 2, token.count <= 8 else { return false }
        guard token.allSatisfy({ $0.isLetter && $0.isUppercase && $0.isASCII }) else { return false }
        guard !stopAcronyms.contains(token) else { return false }
        return true
    }

    private static func looksLikeSecretOrNoise(_ token: String) -> Bool {
        let lower = token.lowercased()
        for prefix in secretPrefixes where lower.hasPrefix(prefix) {
            return true
        }
        if lower.contains("@") || lower.contains("://") { return true }
        let nsRange = NSRange(token.startIndex..<token.endIndex, in: token)
        if digitRunPattern.firstMatch(in: token, range: nsRange) != nil { return true }
        if hexHashPattern.firstMatch(in: token, range: nsRange) != nil { return true }
        // High-entropy-like mixed token (long alphanumeric with both upper, lower, digits, no separators)
        if token.count >= 20, !token.contains("_"), !token.contains("-"), !token.contains(".") {
            let digits = token.filter(\.isNumber).count
            if digits >= 4 { return true }
        }
        return false
    }

    /// Splits `camelCase`, `PascalCase`, `ASRService`, `snake_case`, `kebab-case`,
    /// or spaced stems into lowercased sub-words.
    public static func splitIdentifier(_ input: String) -> [String] {
        var words: [String] = []
        var current = ""

        let chars = Array(input)
        for i in chars.indices {
            let ch = chars[i]
            if ch == "_" || ch == "-" || ch == "." || ch.isWhitespace {
                if !current.isEmpty {
                    words.append(current.lowercased())
                    current.removeAll(keepingCapacity: true)
                }
                continue
            }
            guard ch.isLetter || ch.isNumber else {
                if !current.isEmpty {
                    words.append(current.lowercased())
                    current.removeAll(keepingCapacity: true)
                }
                continue
            }

            if !current.isEmpty {
                let prev = chars[i - 1]
                let startsWordAfterLower = prev.isLowercase && ch.isUppercase
                let startsWordAfterAcronym = i + 1 < chars.count
                    && prev.isUppercase
                    && ch.isUppercase
                    && chars[i + 1].isLowercase
                let startsWordAfterDigit = prev.isNumber && ch.isLetter
                let startsDigitAfterLetter = prev.isLetter && ch.isNumber
                if startsWordAfterLower || startsWordAfterAcronym || startsWordAfterDigit || startsDigitAfterLetter {
                    words.append(current.lowercased())
                    current.removeAll(keepingCapacity: true)
                }
            }
            current.append(ch)
        }
        if !current.isEmpty {
            words.append(current.lowercased())
        }
        return words.filter { !$0.isEmpty }
    }
}
