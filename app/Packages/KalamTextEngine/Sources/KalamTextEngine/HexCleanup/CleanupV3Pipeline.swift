import Foundation

/// Per-dictation deadline calculation (`src/dictation/cleanup/v2/budget.rs`).
public enum CleanupV3Budget: Equatable, Sendable {
    case warm(TimeInterval)
    case loading

    public static let warmFirstWindow: TimeInterval = 0.350
    public static let perAdditionalWindow: TimeInterval = 0.250
    public static let loadingCap: TimeInterval = 1.000
    public static let wordsPerWindow = 300

    public static func forText(_ text: String, loaded: Bool) -> CleanupV3Budget {
        guard loaded else { return .loading }
        let windows = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { acc, line in
                let wordCount = line.split(whereSeparator: \.isWhitespace).count
                let lineWindows = wordCount == 0 ? 0 : ((wordCount + wordsPerWindow - 1) / wordsPerWindow)
                return acc + lineWindows
            }
        let extra = Double(max(0, windows - 1)) * perAdditionalWindow
        return .warm(min(loadingCap, warmFirstWindow + extra))
    }

    public var duration: TimeInterval {
        switch self {
        case .warm(let seconds): seconds
        case .loading: Self.loadingCap
        }
    }
}

public enum CleanupV3EngineError: Error, Equatable, LocalizedError {
    case emptyInput
    case deadlineExpired
    case badOutputShape(String)
    case missingAtomScores

    public var errorDescription: String? {
        switch self {
        case .emptyInput:
            "the cleanup v3 model was given no words"
        case .deadlineExpired:
            "cleanup deadline expired"
        case .badOutputShape(let name):
            "the cleanup v3 model's \(name) has the wrong shape"
        case .missingAtomScores:
            "cleanup v3 missing atom scores"
        }
    }
}

/// CoreML-agnostic schema-3 Hex cleanup pipeline, headless-testable via `runWindow` / `scoreLine`.
public enum CleanupV3Pipeline {
    public static let warmUpLine =
        "Um, so I was going to send the notes at two thirty, actually let's meet tomorrow."

    public static func scoreWords(
        _ words: [String],
        tokenizer: BpeTokenizer,
        config: CleanupV3Config,
        asr: CleanupV3Asr,
        casual: Bool,
        deadline: ContinuousClock.Instant? = nil,
        runWindow: ([Int32]) throws -> [[Float]]
    ) throws -> [CleanupV3Logits] {
        guard !words.isEmpty else { return [] }
        let prefix: [Int32]
        if config.prefixTokens {
            prefix = [
                try tokenizer.prefixID("<asr:\(asr.name)>"),
                try tokenizer.prefixID(casual ? "<style:casual>" : "<style:prose>"),
            ]
        } else {
            prefix = []
        }
        let maxTokens = min(512, config.maxSeqLen)
        var logits = [CleanupV3Logits](repeating: CleanupV3Logits(), count: words.count)
        var margins = [Int](repeating: 0, count: words.count)

        for window in tokenizer.overlapping(words: words, maxTokens: maxTokens, prefix: prefix, overlap: 16) {
            if let deadline, ContinuousClock.now >= deadline {
                throw CleanupV3EngineError.deadlineExpired
            }
            let heads = try runWindow(window.inputIDs)
            if let deadline, ContinuousClock.now >= deadline {
                throw CleanupV3EngineError.deadlineExpired
            }
            let tokenLogits = try CleanupV3Logits.fromHeads(heads, count: window.inputIDs.count)
            let windowCount = window.firstTokenPositions.count
            for (local, at) in window.firstTokenPositions.enumerated() {
                let wordIndex = window.wordRange.lowerBound + local
                let margin = min(local, windowCount - 1 - local) + 1
                if margin > margins[wordIndex] {
                    logits[wordIndex] = tokenLogits[at]
                    margins[wordIndex] = margin
                }
            }
        }

        if margins.contains(0) {
            throw CleanupV3EngineError.missingAtomScores
        }
        return logits
    }

    public static func cleanText(
        _ text: String,
        asr: CleanupV3Asr,
        casual: Bool,
        protectedTerms: [String],
        deadline: ContinuousClock.Instant,
        scoreLine: (_ words: [String], _ asr: CleanupV3Asr, _ casual: Bool, _ deadline: ContinuousClock.Instant) throws -> ([CleanupV3Logits], CleanupV3Config)
    ) throws -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let hasWords = lines.contains { line in
            line.unicodeScalars.contains { !$0.properties.isWhitespace }
        }
        guard hasWords else { return text }

        let protected = CleanupV3ProtectedTerms(protectedTerms)
        let compounds = CleanupV3CompoundVocabulary.CompoundVocabulary(terms: protectedTerms)

        var cleanedLines: [String] = []
        cleanedLines.reserveCapacity(lines.count)
        for line in lines {
            let atoms = CleanupV3Atoms(line)
            if atoms.items.isEmpty {
                cleanedLines.append(line)
                continue
            }
            let modelWords = atoms.modelWords()
            let (logits, config) = try scoreLine(modelWords, asr, casual, deadline)
            let (rendered, _, _) = try CleanupV3Decoder.decode(
                atoms: atoms,
                logits: logits,
                config: config,
                asr: asr,
                protectedTerms: protected
            )
            cleanedLines.append(compounds.join(rendered))
        }

        return cleanedLines.joined(separator: "\n")
    }
}
