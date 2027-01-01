import Foundation

/// Orchestrates the hybrid Hex cleanup pipeline:
///   1. Deterministic pause-aware explicit backtracks (`scratch that`, `delete that`, ...)
///   2. English-only Hex `CleanupTaggerV3` neural tagger (with fail-open fallback)
///   3. Deterministic numbered lists, spacing/punctuation, leading capitalization, and question repair
///
/// Inverse text normalization (NeMo ITN), `ValidationGate`, and custom dictionary replacements
/// run downstream in `TranscriptPostProcessor` (strict single-ITN posture).
public enum HexHybridCleanupPipeline {
    public static func clean(
        _ transcript: TranscriptInput,
        configuration: TextCleanupConfiguration,
        isEnglishOnlyModel: Bool,
        protectedTerms: [String],
        engine: TextCleanupEngine = .production(),
        runHex: @Sendable (String, [String]) async -> String?
    ) async -> TextCleanupResult {
        let trimmed = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)

        guard configuration.enabled, !trimmed.isEmpty else {
            return TextCleanupResult(text: trimmed, stats: TextCleanupStats())
        }

        guard configuration.hexCleanupEnabled else {
            return engine.clean(transcript, configuration: configuration)
        }

        guard HexLanguageGate.isEligible(trimmed, isEnglishOnlyModel: isEnglishOnlyModel) else {
            // Do not let Kalam's English filler list delete non-English words (e.g. German "um" = "at").
            var nonEnglishConfig = configuration
            if !isEnglishOnlyModel {
                nonEnglishConfig.removeFillers = false
            }
            return engine.clean(transcript, configuration: nonEnglishConfig)
        }

        let started = ContinuousClock.now
        let (afterBacktrack, backtrackEdits) = engine.applyBacktrackStage(transcript, configuration: configuration)
        let candidateInput = afterBacktrack.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidateInput.isEmpty else {
            return engine.clean(transcript, configuration: configuration)
        }

        let shouldRepunctuate = configuration.punctuation
        let hexInput = shouldRepunctuate && HexRepunctuationPreparer.needsRepunctuation(candidateInput)
            ? HexRepunctuationPreparer.prepare(candidateInput, protectedTerms: protectedTerms)
            : candidateInput

        guard let rawHex = await runHex(hexInput, protectedTerms) else {
            return engine.clean(transcript, configuration: configuration)
        }
        let hexText = rawHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hexText.isEmpty,
              !hexText.contains("\0"),
              !hexText.contains("\u{FFFD}") else {
            return engine.clean(transcript, configuration: configuration)
        }

        // Keep a literal assertion if the tagger mistook its verb for a filler.
        if candidateInput.range(of: #"(?i)^I\h+mean\h+(?:every|it|what|to|no)\b"#,
                                options: .regularExpression) != nil,
           !hexText.lowercased().hasPrefix("i mean ") {
            return engine.clean(transcript, configuration: configuration)
        }

        let result = engine.applyPostHexFormatting(
            hexText,
            originalInput: transcript,
            configuration: configuration,
            backtrackEdits: backtrackEdits,
            startedAt: started
        )
        if shouldRepunctuate && result.stats.hexCleanupApplied {
            let restored = HexRepunctuationPreparer.restoreTerminalPunctuation(result.text, rawInput: candidateInput)
            if restored != result.text {
                var stats = result.stats
                stats.punctuationEdits += 1
                return TextCleanupResult(text: restored, stats: stats)
            }
        }
        return result
    }
}
