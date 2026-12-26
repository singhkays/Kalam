import Foundation

/// A single term extracted from the frontmost window for one dictation session.
/// Kept strictly in memory — never persisted or logged.
public struct ScreenVocabularyTerm: Equatable, Hashable, Sendable {
    public enum Kind: String, Equatable, Hashable, Sendable {
        case filename
        case identifier
        case acronym
        case properNoun
    }

    public let text: String
    public let kind: Kind
    /// Lowercased sub-word components for split-identifier/filename matching
    /// (e.g. `["dictation", "runtime"]` for `DictationRuntime`).
    public let splitWords: [String]
    /// True when a single-word term is safe for case restoration in prose
    /// without risking rewriting ordinary lowercase English words.
    public let isUncommonSingleWord: Bool

    public init(
        text: String,
        kind: Kind,
        splitWords: [String],
        isUncommonSingleWord: Bool
    ) {
        self.text = text
        self.kind = kind
        self.splitWords = splitWords
        self.isUncommonSingleWord = isUncommonSingleWord
    }
}

/// Ephemeral generation-tagged snapshot of vocabulary terms captured from the
/// frontmost window at hotkey press. Never persisted or logged.
public struct ScreenVocabularySnapshot: Equatable, Sendable {
    public static let empty = ScreenVocabularySnapshot(generation: 0, terms: [])

    public let generation: UInt64
    public let terms: [ScreenVocabularyTerm]
    /// Lowercased single tokens and stems shielded from `NSSpellChecker`.
    public let protectedTerms: Set<String>
    /// Lowercased leading words shielded from mid-sentence lowercasing in
    /// `SmartSpacing` and `ChunkTranscriptJoiner`.
    public let protectedLeadingWords: Set<String>

    public var isEmpty: Bool {
        terms.isEmpty
    }

    public init(generation: UInt64, terms: [ScreenVocabularyTerm]) {
        self.generation = generation
        self.terms = terms

        var protected: Set<String> = []
        var leading: Set<String> = []
        protected.reserveCapacity(terms.count * 2)
        leading.reserveCapacity(terms.count)

        for term in terms {
            let lower = term.text.lowercased()
            protected.insert(lower)

            if term.kind == .filename {
                let stem = Self.filenameStem(term.text)
                if !stem.isEmpty {
                    let stemLower = stem.lowercased()
                    protected.insert(stemLower)
                    let compacted = term.splitWords.joined()
                    if !compacted.isEmpty {
                        protected.insert(compacted)
                    }
                    if let first = stem.split(whereSeparator: { $0.isWhitespace || $0 == "_" || $0 == "-" }).first,
                       let ch = first.first, ch.isUppercase {
                        leading.insert(first.lowercased())
                    }
                }
            } else {
                let compacted = term.splitWords.joined()
                if compacted.count >= 2 {
                    protected.insert(compacted)
                }
                if let firstChar = term.text.first, firstChar.isUppercase {
                    if let firstPart = term.splitWords.first, !firstPart.isEmpty {
                        leading.insert(firstPart)
                    }
                    leading.insert(lower)
                }
            }
        }

        self.protectedTerms = protected
        self.protectedLeadingWords = leading
    }

    static func filenameStem(_ filename: String) -> String {
        guard let dot = filename.lastIndex(of: "."), dot > filename.startIndex else {
            return filename
        }
        return String(filename[..<dot])
    }
}
