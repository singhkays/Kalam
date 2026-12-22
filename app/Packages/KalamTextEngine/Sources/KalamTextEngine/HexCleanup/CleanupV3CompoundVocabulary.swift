import Foundation

/// Compound vocabulary joining and short-term guards extracted from Hex's schema-3 post-tagger
/// (`src/dictation/cleanup/v2/post.rs`, `src/dictation/short_terms.rs`).
///
/// Omits email and developer-filename ITN regexes so NeMo ITN remains Kalam's sole ITN engine.
public enum CleanupV3CompoundVocabulary {
    private static let openQuotesBrackets: Set<Character> = ["(", "[", "{", "\"", "'", "\u{201c}", "\u{2018}"]

    // MARK: Short-term guards (`src/dictation/short_terms.rs`)

    private static let knownShortTechTerms: Set<String> = [
        "abi", "aot", "api", "asr", "ast", "awk", "cdn", "cli", "cpp", "cpu", "cuda", "deno", "dns",
        "dom", "env", "eof", "ffi", "gguf", "git", "gpu", "grpc", "hmac", "hpp", "ide", "ipc", "itn",
        "jest", "jit", "json", "jsx", "jwt", "lldb", "llm", "lua", "mcp", "mdx", "nan", "nix", "npm",
        "nvim", "nvme", "oidc", "onnx", "orm", "pnpm", "rgba", "rocm", "rpc", "saml", "scp", "sdk",
        "sed", "simd", "sql", "srgb", "ssh", "ssl", "tcp", "tdt", "tls", "tmux", "toml", "totp",
        "trpc", "tsx", "udp", "ulid", "uri", "url", "utf8", "uuid", "vad", "vite", "wasm", "wer",
        "wgsl", "yaml", "yml", "zer", "zig", "zod", "zsh", "zstd",
    ]

    private static let shortEnglishStopwords: Set<String> = [
        "a", "act", "add", "age", "ago", "aid", "aim", "air", "all", "also", "am", "an", "and", "any",
        "are", "area", "arm", "army", "art", "as", "ask", "at", "away", "baby", "back", "bad", "bag",
        "ball", "band", "bank", "bar", "base", "bath", "be", "bear", "beat", "bed", "been", "bell",
        "belt", "best", "bet", "bid", "big", "bill", "bird", "bit", "blow", "blue", "boat", "body",
        "bond", "bone", "book", "born", "boss", "both", "bowl", "box", "boy", "bug", "burn", "bus",
        "busy", "but", "buy", "by", "cab", "call", "calm", "came", "camp", "can", "cap", "car", "card",
        "care", "case", "cash", "cast", "cat", "cell", "chat", "chip", "city", "club", "coal", "coat",
        "code", "cold", "come", "cook", "cool", "cope", "copy", "core", "cost", "cow", "crew", "crop",
        "cry", "cup", "cut", "dad", "dark", "data", "date", "dawn", "day", "days", "dead", "deal",
        "dear", "debt", "deep", "deny", "desk", "dial", "did", "die", "diet", "dig", "dim", "dip",
        "dirt", "disc", "disk", "do", "does", "dog", "done", "door", "dose", "dot", "down", "draw",
        "drew", "drop", "dry", "dual", "due", "dust", "duty", "each", "ear", "earn", "ease", "east",
        "easy", "eat", "edge", "edit", "egg", "else", "end", "era", "even", "ever", "exit", "eye",
        "face", "fact", "fail", "fair", "fall", "fan", "far", "farm", "fast", "fat", "fate", "fear",
        "fed", "fee", "feed", "feel", "feet", "fell", "felt", "few", "file", "fill", "film", "find",
        "fine", "fire", "firm", "fish", "fit", "five", "fix", "flat", "flew", "flow", "fly", "fog",
        "folk", "food", "foot", "for", "form", "fort", "four", "fox", "free", "from", "fuel", "full",
        "fun", "fund", "fur", "gain", "game", "gap", "gas", "gate", "gave", "gear", "gene", "get",
        "gift", "girl", "give", "glad", "go", "goal", "goes", "gold", "gone", "good", "got", "gray",
        "grew", "grey", "grow", "gulf", "gum", "gun", "guy", "gym", "had", "hair", "half", "hall",
        "ham", "hand", "hang", "hard", "harm", "has", "hat", "hate", "have", "he", "head", "hear",
        "heat", "held", "help", "hen", "her", "here", "hero", "hey", "hi", "high", "hill", "him",
        "hip", "hire", "his", "hit", "hold", "hole", "home", "hop", "hope", "host", "hot", "hour",
        "how", "hug", "huge", "hung", "hunt", "hurt", "hut", "i", "iam", "ice", "idea", "if", "ill",
        "in", "inch", "info", "ink", "inn", "into", "iron", "is", "it", "item", "its", "jam", "jar",
        "jaw", "jet", "job", "join", "joy", "jug", "jump", "jury", "just", "keen", "keep", "kept",
        "key", "kick", "kid", "kind", "king", "knee", "knew", "know", "lack", "lady", "laid", "lake",
        "land", "lane", "last", "late", "law", "lay", "lead", "left", "leg", "less", "let", "lie",
        "life", "lift", "like", "line", "link", "lip", "list", "live", "load", "loan", "lock", "log",
        "long", "look", "lose", "loss", "lost", "lot", "love", "low", "luck", "mad", "made", "mail",
        "main", "make", "male", "man", "many", "map", "mass", "may", "me", "meal", "mean", "meat",
        "meet", "men", "menu", "mere", "mile", "milk", "mill", "mind", "mine", "miss", "mix", "mode",
        "mom", "mood", "moon", "more", "most", "move", "much", "mud", "must", "my", "name", "navy",
        "near", "neck", "need", "net", "new", "news", "next", "nice", "nine", "no", "none", "noon",
        "nor", "nose", "not", "note", "now", "of", "off", "oil", "ok", "okay", "old", "on", "once",
        "one", "only", "onto", "open", "or", "oral", "our", "out", "over", "own", "pace", "pack",
        "pad", "page", "paid", "pain", "pair", "palm", "pan", "park", "part", "pass", "past", "path",
        "pay", "peak", "pen", "per", "pet", "pick", "pie", "pig", "pin", "pink", "pipe", "pit", "plan",
        "play", "plot", "plug", "plus", "poem", "poet", "poll", "pool", "poor", "pop", "port", "post",
        "pot", "pull", "pure", "push", "put", "quit", "race", "rail", "rain", "rank", "rare", "rate",
        "raw", "read", "real", "rear", "red", "rely", "rent", "rest", "rice", "rich", "rid", "ride",
        "ring", "rise", "risk", "road", "rock", "rod", "role", "roll", "roof", "room", "root", "rope",
        "rose", "row", "rub", "rule", "run", "rush", "sad", "safe", "said", "sake", "sale", "salt",
        "same", "sand", "save", "say", "sea", "seat", "see", "seed", "seek", "seem", "seen", "self",
        "sell", "send", "sent", "set", "she", "ship", "shop", "shot", "show", "shut", "sick", "side",
        "sign", "sir", "sit", "site", "six", "size", "skin", "sky", "slip", "slow", "snow", "so",
        "soft", "soil", "sold", "sole", "some", "son", "song", "soon", "sort", "soul", "spot", "star",
        "stay", "step", "stop", "such", "suit", "sum", "sun", "sure", "sync", "tab", "tabs", "tail",
        "take", "tale", "talk", "tall", "tank", "tap", "tape", "task", "tax", "tea", "team", "tell",
        "ten", "tend", "term", "test", "text", "than", "that", "the", "them", "then", "they", "thin",
        "this", "thus", "tide", "tie", "tier", "till", "time", "tiny", "tip", "to", "toe", "told",
        "toll", "ton", "tone", "too", "took", "tool", "top", "tour", "town", "toy", "tree", "trip",
        "true", "try", "tune", "turn", "twin", "two", "type", "unit", "up", "upon", "us", "use",
        "used", "user", "uses", "van", "vary", "vast", "very", "via", "view", "vote", "wage", "wait",
        "wake", "walk", "wall", "want", "war", "ward", "warm", "warn", "was", "wash", "wave", "way",
        "ways", "we", "weak", "wear", "week", "well", "went", "were", "west", "wet", "what", "when",
        "who", "whom", "why", "wide", "wife", "wild", "will", "win", "wind", "wine", "wing", "wire",
        "wise", "wish", "with", "won", "wood", "word", "wore", "work", "worn", "wrap", "yard", "yeah",
        "year", "yes", "yet", "you", "your", "zero", "zip", "zone",
    ]

    private static let excludedShortAlnumSuffixes = [
        "st", "nd", "rd", "th", "am", "pm", "ms", "hz", "db", "px", "kb", "mb", "gb", "tb", "cm",
        "mm", "km", "kg", "mg", "ml", "ns", "us", "ps", "s", "x", "p", "m", "g", "h", "w", "v",
        "k", "b",
    ]

    private static func vocabularyLetters(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for ch in text.unicodeScalars {
            if (ch.value >= 0x41 && ch.value <= 0x5A) || (ch.value >= 0x61 && ch.value <= 0x7A) {
                out.append(contentsOf: String(ch).lowercased().unicodeScalars)
            } else if (ch.value >= 0x30 && ch.value <= 0x39) || ch.value > 0x7F {
                out.append(ch)
            }
        }
        return String(out)
    }

    static func isShortEnglishStopword(_ word: String) -> Bool {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if shortEnglishStopwords.contains(trimmed.lowercased()) {
            return true
        }
        let letters = vocabularyLetters(trimmed)
        return letters.unicodeScalars.count <= 1 || shortEnglishStopwords.contains(letters)
    }

    private static func isCorroboratedShortIdentifier(_ term: String) -> Bool {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.unicodeScalars.contains(where: \.properties.isWhitespace) {
            return false
        }
        let letters = vocabularyLetters(trimmed)
        let len = letters.unicodeScalars.count
        let alphaCount = trimmed.unicodeScalars.filter(\.properties.isAlphabetic).count
        guard (3...4).contains(len), alphaCount > 0, !isShortEnglishStopword(trimmed) else {
            return false
        }
        if (3...4).contains(trimmed.utf8.count),
           trimmed.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) }),
           trimmed.utf8.contains(where: { ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) }),
           knownShortTechTerms.contains(trimmed.lowercased()) {
            return true
        }
        let scalars = Array(trimmed.unicodeScalars)
        let hasUpper = scalars.contains(where: \.properties.isUppercase)
        let hasLower = scalars.contains(where: \.properties.isLowercase)
        let innerUpper = scalars.dropFirst().contains(where: \.properties.isUppercase)
        if (innerUpper && hasLower) || (hasUpper && !hasLower && alphaCount >= 3) {
            return true
        }
        if scalars.contains(where: { $0.value >= 0x30 && $0.value <= 0x39 }) {
            let allHex = letters.utf8.allSatisfy {
                ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66)
            }
            if allHex { return false }
            let unitLike = excludedShortAlnumSuffixes.contains { suffix in
                guard letters.hasSuffix(suffix) else { return false }
                let pre = letters.dropLast(suffix.count)
                return !pre.isEmpty && pre.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
            }
            return !unitLike
        }
        return false
    }

    // MARK: Compound Vocabulary Join

    private static let kebabMaxChars = 48
    private static let kebabPrefixStoplist: Set<String> = [
        "re", "pre", "post", "non", "sub", "co", "de", "un", "anti", "auto", "bi", "inter", "intra",
        "macro", "micro", "mid", "mini", "multi", "over", "under", "out", "self", "cross", "semi",
        "super", "ultra", "hyper", "meta", "pseudo", "quasi", "vice", "ex", "pro", "all", "well",
        "ill", "high", "low", "long", "short", "full", "part", "real", "end", "one", "two", "three",
        "four", "five", "six", "seven", "eight", "nine", "ten", "twenty", "thirty", "forty", "fifty",
        "sixty", "seventy", "eighty", "ninety", "first", "second", "third", "next", "last", "old",
        "new", "good", "bad", "hard", "soft", "fast", "slow", "open", "closed", "free", "read",
        "write", "opt", "log", "sign", "check", "set", "follow", "stand", "start", "break", "roll",
        "drop", "pick", "pop", "pull", "push", "put", "cut", "run", "hand", "hands", "side", "step",
        "day", "year", "time", "user", "client", "server", "fine", "top", "bottom", "left", "right",
        "front", "back", "in", "on", "up", "off", "by", "to", "for", "of", "at", "no", "so", "as",
    ]
    private static let kebabSuffixStoplist: Set<String> = [
        "in", "out", "up", "down", "on", "off", "by", "to", "for", "of", "at", "into", "onto", "over",
        "under", "away", "back", "through", "around", "along", "apart", "aside", "ahead", "only",
        "free", "safe", "wise", "like", "wide", "based", "driven", "oriented", "aware", "friendly",
        "ready", "specific", "related", "bound", "first", "last", "most", "less", "more", "known",
        "made", "built", "born", "grown", "held", "kept", "left", "sent", "seen", "done", "gone",
        "run", "set", "cut", "put", "led", "fed", "paid", "said", "read", "time", "term", "scale",
        "level", "grade", "style", "type", "kind", "side", "hand", "way", "day", "days", "week",
        "weeks", "month", "months", "year", "years", "hour", "hours", "minute", "minutes", "second",
        "seconds", "old", "new", "offs", "ups", "ins", "outs", "ons",
    ]
    private static let kebabNumberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen",
        "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
        "hundred", "thousand", "half", "quarter", "first", "second", "third", "fourth", "fifth",
    ]
    private static let kebabMiddlePrepositions: Set<String> = [
        "to", "by", "of", "in", "on", "or", "and", "for", "the", "a", "an", "as", "at",
    ]

    static func isTechnicalKebab(_ text: String) -> Bool {
        guard (5...kebabMaxChars).contains(text.utf8.count), text.contains("-") else { return false }
        let parts = text.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard (2...3).contains(parts.count) else { return false }
        guard parts.allSatisfy({ part in
            part.utf8.count >= 2 && part.utf8.allSatisfy { $0 >= 97 && $0 <= 122 }
        }) else { return false }
        guard parts.contains(where: { $0.utf8.count >= 3 }) else { return false }
        guard !parts.contains(where: { kebabNumberWords.contains($0) }) else { return false }
        guard !kebabPrefixStoplist.contains(parts[0]),
              !kebabSuffixStoplist.contains(parts[parts.count - 1]) else { return false }
        if parts.count == 3 && kebabMiddlePrepositions.contains(parts[1]) {
            return false
        }
        return true
    }

    public struct CompoundVocabulary: Sendable {
        private let byAlnum: [String: String]

        public init(terms: [String] = []) {
            var map: [String: String] = [:]
            for raw in terms {
                let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if term.isEmpty
                    || term.unicodeScalars.contains(where: \.properties.isWhitespace)
                    || term.contains(where: { $0 == "@" || $0 == "/" || $0 == "\\" || $0 == ":" }) {
                    continue
                }
                let scalars = Array(term.unicodeScalars)
                let mixedCase = scalars.dropFirst().contains(where: \.properties.isUppercase)
                    && scalars.contains(where: \.properties.isLowercase)
                let shortAlnumID = scalars.contains(where: { $0.value >= 0x30 && $0.value <= 0x39 })
                    && scalars.contains(where: \.properties.isAlphabetic)
                    && CleanupV3CompoundVocabulary.isCorroboratedShortIdentifier(term)
                let hyphenated = term.contains("-")
                    && !term.hasPrefix("-")
                    && !term.hasSuffix("-")
                    && (mixedCase || CleanupV3CompoundVocabulary.isTechnicalKebab(term))
                if !mixedCase && !hyphenated && !shortAlnumID { continue }
                let key = CleanupV3CompoundVocabulary.alnumLower(term)
                let len = key.unicodeScalars.count
                if len >= 5 || ((3...4).contains(len) && !CleanupV3CompoundVocabulary.isShortEnglishStopword(key)) {
                    if map[key] == nil {
                        map[key] = term
                    }
                }
            }
            self.byAlnum = map
        }

        public func join(_ rendered: String) -> String {
            guard !byAlnum.isEmpty, !rendered.isEmpty else { return rendered }
            return rendered
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { joinSubline(String($0)) }
                .joined(separator: "\n")
        }

        private func joinSubline(_ line: String) -> String {
            let leadingSpaces = line.prefix(while: { $0 == " " })
            let trimmed = String(line.dropFirst(leadingSpaces.count))
            guard !trimmed.isEmpty else { return line }
            let tokens = trimmed.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            var out: [String] = []
            out.reserveCapacity(tokens.count)
            var index = 0
            while index < tokens.count {
                var matched: (String, Int)?
                for span in [3, 2] where index + span <= tokens.count {
                    if let joined = trySpan(Array(tokens[index..<(index + span)])) {
                        matched = (joined, span)
                        break
                    }
                }
                if let (joined, span) = matched {
                    out.append(joined)
                    index += span
                } else {
                    out.append(tokens[index])
                    index += 1
                }
            }
            return String(leadingSpaces) + out.joined(separator: " ")
        }

        private func trySpan(_ span: [String]) -> String? {
            guard let first = span.first, let last = span.last, span.count >= 2 else { return nil }
            let lead = String(first.prefix(while: { CleanupV3CompoundVocabulary.openQuotesBrackets.contains($0) }))
            let firstCore = String(first.dropFirst(lead.count))
            guard CleanupV3CompoundVocabulary.isPlainAlnum(firstCore) else { return nil }
            var key = CleanupV3CompoundVocabulary.alnumLower(firstCore)
            if span.count > 2 {
                for middle in span[1..<(span.count - 1)] {
                    guard CleanupV3CompoundVocabulary.isPlainAlnum(middle) else { return nil }
                    key.append(CleanupV3CompoundVocabulary.alnumLower(middle))
                }
            }
            let trimChars: Set<Character> = [",", ".", "?", "!", ";", ":", ")", "]", "}", "\"", "\u{201d}"]
            var trimmedLast = last
            while let ch = trimmedLast.last, trimChars.contains(ch) {
                trimmedLast.removeLast()
            }
            let trail = String(last.dropFirst(trimmedLast.count))
            let lastCore: String
            let possessive: String
            if trimmedLast.hasSuffix("'s") {
                lastCore = String(trimmedLast.dropLast(2))
                possessive = "'s"
            } else if trimmedLast.hasSuffix("\u{2019}s") {
                lastCore = String(trimmedLast.dropLast(2))
                possessive = "\u{2019}s"
            } else {
                lastCore = trimmedLast
                possessive = ""
            }
            guard CleanupV3CompoundVocabulary.isPlainAlnum(lastCore) else { return nil }
            key.append(CleanupV3CompoundVocabulary.alnumLower(lastCore))
            if key.unicodeScalars.count < 5 {
                var cores = [firstCore]
                if span.count > 2 {
                    cores.append(contentsOf: span[1..<(span.count - 1)])
                }
                cores.append(lastCore)
                let hasProseWord = cores.contains { core in
                    core.unicodeScalars.count >= 2 && CleanupV3CompoundVocabulary.isShortEnglishStopword(core)
                }
                let allSingleChars = cores.allSatisfy { $0.unicodeScalars.count == 1 }
                if hasProseWord || (allSingleChars && cores.count < 3) {
                    return nil
                }
            }
            guard let canonical = byAlnum[key] else { return nil }
            return "\(lead)\(canonical)\(possessive)\(trail)"
        }
    }

    private static func isPlainAlnum(_ token: String) -> Bool {
        !token.isEmpty && token.unicodeScalars.allSatisfy {
            $0.properties.isAlphabetic || isNumeric($0)
        }
    }

    private static func alnumLower(_ text: String) -> String {
        var view = String.UnicodeScalarView()
        for ch in text.unicodeScalars where ch.properties.isAlphabetic || isNumeric(ch) {
            view.append(ch)
        }
        return String(view).lowercased()
    }

    private static func isNumeric(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber: true
        default: false
        }
    }
}
