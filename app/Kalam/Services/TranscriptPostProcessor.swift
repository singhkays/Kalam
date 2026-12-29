import Foundation
import KalamTextEngine

/// off-main post-processing: the pure post-ASR text stages (cleanup -> ITN -> dictionary),
/// extracted from the MainActor-inherited transcription task so they run
/// off-main. Holds only Sendable snapshots; the caller captures them on the
/// main actor and hops via a nonisolated async call. Never logs
/// transcript text (privacy invariant) — callers log counts/timings only.
struct TranscriptPostProcessor: Sendable {
    struct Output: Sendable {
        let text: String
        let replacements: Int
        let screenVocabMatches: Int
        let stats: TextCleanupStats
        let itnEnabled: Bool
        let itnAvailable: Bool
        let itnChanged: Bool
        let itnSpansMasked: Int
        let itnMs: Int
        // K-55 ValidationGate: raw vs cleaned divergence
        let gateVerdict: GateVerdict
        let gateMetrics: GateMetrics
        let gateRawFallback: Bool
    }

    let languageAllowlist: LanguageAllowlist
    private let cleanupConfig: TextCleanupConfiguration
    private let dictionaryEngine: CompiledReplacementEngine
    private let itnSpanLimit: UInt32
    private let isEnglishOnlyModel: Bool
    private let protectedTerms: [String]
    let protectedLeadingWords: Set<String>
    let protectedLowercaseTerms: Set<String>
    private let hexCleaner: (@Sendable (String, [String]) async -> String?)?

    init(
        cleanupConfig: TextCleanupConfiguration,
        dictionaryEngine: CompiledReplacementEngine,
        defaults: UserDefaults = .standard,
        modelVersion: ASRModelVersion? = nil,
        isEnglishOnlyModel: Bool = true,
        hexAsrMode: CleanupV3Asr? = nil,
        libraryURL: URL? = nil,
        hexCleaner: (@Sendable (String, [String]) async -> String?)? = nil
    ) {
        let languages = ASRModelVersion.ultraLanguages(from: defaults)
        languageAllowlist = LanguageAllowlist(
            languages: !languages.isEmpty && (modelVersion ?? ModelsConfiguration.load(from: defaults).asrVersion) == .ultra
                ? languages : []
        )
        self.cleanupConfig = cleanupConfig
        self.dictionaryEngine = dictionaryEngine
        self.itnSpanLimit = Self.itnSpanTokens(from: defaults)
        self.isEnglishOnlyModel = isEnglishOnlyModel
        self.protectedTerms = dictionaryEngine.rules
            .filter(\.entry.isEnabled)
            // Place canonical replacement before trigger so CompoundVocabulary's first-write-wins
            // table preserves the user's preferred form (not the spoken trigger).
            .flatMap { [$0.entry.replacement, $0.entry.trigger] }
        self.protectedLeadingWords = SmartSpacing.protectedLeadingWords(from: dictionaryEngine)
        self.protectedLowercaseTerms = ProperNounRestorer.caseSensitiveTriggerWords(from: dictionaryEngine)
        let resolvedHexAsrMode = hexAsrMode ?? (cleanupConfig.punctuation ? .parakeet : .qwen3)
        if let hexCleaner {
            self.hexCleaner = hexCleaner
        } else if cleanupConfig.hexCleanupEnabled {
            self.hexCleaner = { text, terms in
                await HexCleanupService.shared.clean(text, asr: resolvedHexAsrMode, protectedTerms: terms, libraryURL: libraryURL)
            }
        } else {
            self.hexCleaner = nil
        }
    }

    func effectiveProtectedLeadingWords(screenVocabulary: ScreenVocabularySnapshot?) -> Set<String> {
        guard let screenVocabulary, !screenVocabulary.isEmpty else {
            return protectedLeadingWords
        }
        return protectedLeadingWords.union(screenVocabulary.protectedLeadingWords)
    }

    private func effectiveProtectedTerms(screenVocabulary: ScreenVocabularySnapshot?) -> [String] {
        guard let screenVocabulary, !screenVocabulary.isEmpty else {
            return protectedTerms
        }
        // Append screen terms AFTER dictionary terms so Custom Dictionary keeps
        // first-write-wins precedence inside HexCleanupService's CompoundVocabulary.
        return protectedTerms + screenVocabulary.terms.map(\.text)
    }

    nonisolated func processOffMain(
        _ text: String,
        timings: [TranscriptTiming] = [],
        screenVocabulary: ScreenVocabularySnapshot? = nil
    ) async -> Output {
        if hexCleaner != nil {
            return await processOffMain(
                TranscriptInput(text: text, timings: timings),
                screenVocabulary: screenVocabulary
            )
        }
        return process(text, timings: timings, screenVocabulary: screenVocabulary)
    }

    nonisolated func processOffMain(
        _ transcript: TranscriptInput,
        screenVocabulary: ScreenVocabularySnapshot? = nil
    ) async -> Output {
        let (transcript, rawInput) = permittedInput(transcript, raw: transcript.text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let hexCleaner else {
            return process(transcript, rawInput: rawInput, screenVocabulary: screenVocabulary)
        }
        let cleanupResult = await HexHybridCleanupPipeline.clean(
            transcript,
            configuration: cleanupConfig,
            isEnglishOnlyModel: isEnglishOnlyModel,
            protectedTerms: effectiveProtectedTerms(screenVocabulary: screenVocabulary),
            engine: cleanupEngine(screenVocabulary: screenVocabulary),
            runHex: hexCleaner
        )
        let output = finalize(cleanupResult: cleanupResult, rawInput: rawInput, screenVocabulary: screenVocabulary)
        // Joining a dictionary name can remove every shared trigram in a short
        // command. Retry from the original transcript through the ordinary
        // gated path, so ITN and dictionary rules still run in their usual order.
        if output.gateRawFallback, cleanupResult.stats.hexCleanupApplied,
           dictionaryEngine.matchesCompoundJoin(raw: rawInput, cleaned: cleanupResult.text) {
            return process(transcript, rawInput: rawInput, screenVocabulary: screenVocabulary)
        }
        return output
    }

    func process(
        _ input: String,
        timings: [TranscriptTiming] = [],
        screenVocabulary: ScreenVocabularySnapshot? = nil
    ) -> Output {
        let (transcript, rawInput) = permittedInput(TranscriptInput(text: input, timings: timings), raw: input)
        return process(transcript, rawInput: rawInput, screenVocabulary: screenVocabulary)
    }

    private func permittedInput(_ input: TranscriptInput, raw: String) -> (TranscriptInput, String) {
        let filtered = languageAllowlist.filter(raw)
        // Edits invalidate recognizer offsets. Keep chunk timing on untouched input.
        return (filtered == raw ? input : TranscriptInput(text: filtered), filtered)
    }

    private func process(
        _ input: TranscriptInput,
        rawInput: String,
        screenVocabulary: ScreenVocabularySnapshot?
    ) -> Output {
        let cleanupResult = cleanupEngine(screenVocabulary: screenVocabulary).clean(input, configuration: cleanupConfig)
        return finalize(cleanupResult: cleanupResult, rawInput: rawInput, screenVocabulary: screenVocabulary)
    }

    private func cleanupEngine(screenVocabulary: ScreenVocabularySnapshot?) -> TextCleanupEngine {
        .production(
            protectedLeadingWords: effectiveProtectedLeadingWords(screenVocabulary: screenVocabulary),
            protectedLowercaseTerms: protectedLowercaseTerms
        )
    }

    private func finalize(
        cleanupResult: TextCleanupResult,
        rawInput: String,
        screenVocabulary: ScreenVocabularySnapshot?
    ) -> Output {
        // K-55 ValidationGate: raw (ASR) vs *cleanup* output only.
        // ITN/dictionary are curated and legitimately change tokens (e.g. "fifty dollars" -> "$50.20",
        // "open ai" -> "OpenAI"), so they must not be counted as divergence.
        // The gate therefore validates TextCleanupEngine's deterministic transforms
        // in isolation; on reject we fall back to raw and skip ITN/dictionary entirely
        // (high-quality fallback, never empty).
        let gateMetrics = ValidationGate.metrics(raw: rawInput, cleaned: cleanupResult.text)
        // Backtrack exemption (2026-10-08): a fired self-correction cue IS the
        // user telling us the earlier words are unwanted, so heavy deletion is
        // the requested outcome — not divergence. Without this, the gate vetoes
        // exactly the rewrites the rule exists for ("Let's check that and with
        // the issue scratch that make that first" → kept 3 of 13 words,
        // containment 0.27 < 0.30 → raw restored, cue and all). The cue list
        // stays deliberately narrow (multi-word unambiguous markers), and the
        // gate still guards every non-backtrack rewrite.
        let gateVerdict: GateVerdict
        if cleanupResult.stats.backtrackEdits > 0 {
            gateVerdict = .accept
        } else {
            gateVerdict = ValidationGate.verdict(raw: rawInput, cleaned: cleanupResult.text, metrics: gateMetrics)
        }
        let gateRawFallback: Bool
        let finalText: String
        let itnResult: (text: String, changed: Bool, durationMs: Double, available: Bool, enabled: Bool, spansMasked: Int)
        let replacements: Int
        let screenVocabMatches: Int
        if case .reject = gateVerdict {
            gateRawFallback = true
            // Fallback to raw ASR, bypassing ITN/dictionary to preserve the user's words.
            // Dictionary is deliberately not applied on fallback. Rejects fall
            // back silently, every time (the K-55 auto-degrade trip store was
            // removed 2026-10-02 — there is no degraded mode anymore).
            itnResult = (text: rawInput, changed: false, durationMs: 0, available: NemoTextProcessing.isAvailable, enabled: false, spansMasked: 0)
            replacements = 0
            screenVocabMatches = 0
            finalText = rawInput
        } else {
            gateRawFallback = false
            // Normal path: ITN (gated by cleanup master) → screen vocabulary → dictionary
            let itn = applyITN(to: cleanupResult.text)
            itnResult = itn
            let afterScreenVocab: String
            if let screenVocabulary, !screenVocabulary.isEmpty {
                let effectiveVocab = Self.excludingDictionaryConflicts(screenVocabulary, rules: dictionaryEngine.rules)
                if !effectiveVocab.isEmpty {
                    let matched = ScreenVocabularyMatcher.apply(effectiveVocab, to: itn.text)
                    afterScreenVocab = matched.text
                    screenVocabMatches = matched.replacements
                } else {
                    afterScreenVocab = itn.text
                    screenVocabMatches = 0
                }
            } else {
                afterScreenVocab = itn.text
                screenVocabMatches = 0
            }
            let (postProcessed, replaceCount) = dictionaryEngine.apply(to: afterScreenVocab)
            replacements = replaceCount
            finalText = postProcessed
        }
        return Output(
            text: finalText,
            replacements: replacements,
            screenVocabMatches: screenVocabMatches,
            stats: cleanupResult.stats,
            itnEnabled: itnResult.enabled,
            itnAvailable: itnResult.available,
            itnChanged: itnResult.changed,
            itnSpansMasked: itnResult.spansMasked,
            itnMs: Int(itnResult.durationMs),
            gateVerdict: gateVerdict,
            gateMetrics: gateMetrics,
            gateRawFallback: gateRawFallback
        )
    }

    private static func excludingDictionaryConflicts(
        _ snapshot: ScreenVocabularySnapshot,
        rules: [CompiledRule]
    ) -> ScreenVocabularySnapshot {
        guard !rules.isEmpty, !snapshot.isEmpty else { return snapshot }
        var dictionaryKeys: Set<String> = []
        dictionaryKeys.reserveCapacity(rules.count * 2)
        for rule in rules {
            let trigger = rule.entry.trigger
                .lowercased()
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            if !trigger.isEmpty {
                dictionaryKeys.insert(trigger)
            }
            let replacement = rule.entry.replacement
                .lowercased()
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            if !replacement.isEmpty {
                dictionaryKeys.insert(replacement)
            }
        }
        let filtered = snapshot.terms.filter { term in
            let textKey = term.text.lowercased()
            let splitKey = term.splitWords.joined(separator: " ")
            return !dictionaryKeys.contains(textKey) && !dictionaryKeys.contains(splitKey)
        }
        guard filtered.count != snapshot.terms.count else { return snapshot }
        return ScreenVocabularySnapshot(generation: snapshot.generation, terms: filtered)
    }

    // MARK: - ITN (ported verbatim from AppDelegate.applyITNIfEnabled, ITN span protection)

    private static let itnSpanDefaultsKey = "internal.itn.maxSpanTokens"
    private static let itnDefaultSpanTokens = 16
    private static let itnMinSpanTokens = 4
    private static let itnMaxSpanTokens = 64

    private func applyITN(to text: String) -> (text: String, changed: Bool, durationMs: Double, available: Bool, enabled: Bool, spansMasked: Int) {
        let enabled = cleanupConfig.enabled
        let nemoAvailable = NemoTextProcessing.isAvailable
        guard enabled, nemoAvailable, !text.isEmpty else {
            return (text, false, 0, nemoAvailable, enabled, 0)
        }

        // currency cents stranding fix: Nemo's currency span stops consuming at sentence-final
        // punctuation and strands the word "cents" ("Five dollars and fifty
        // cents." -> "$5.50 cents."). Strip each line's single trailing
        // terminator up front and re-append it after normalization.
        let started = ContinuousClock.now
        let protector = ITNSpanProtector()
        let lines = text.components(separatedBy: "\n")
        var spansMasked = 0
        let normalizedLines = lines.map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return line }
            var terminator: String?
            var workingLine = trimmed
            if let last = workingLine.last, ".!?".contains(last) {
                terminator = String(last)
                workingLine = String(workingLine.dropLast())
            }
            // ITN span protection: mask spoken-number spans ITN mis-normalizes (ranges,
            // idioms, digit sequences), normalize, then restore.
            let masked = protector.protect(workingLine)
            spansMasked += masked.spans.count
            let normalized = NemoTextProcessing.normalizeSentence(masked.text, maxSpanTokens: itnSpanLimit)
            var restored = protector.restore(normalized, spans: masked.spans)
            // NeMo can turn a spoken "period" into a space followed by a dot.
            // Attach it once, even if cleanup already supplied a full stop.
            if restored.hasSuffix("."), masked.text.suffix(6).lowercased() == "period" {
                restored.removeLast()
                while restored.last?.isWhitespace == true { restored.removeLast() }
                restored.append(".")
                if terminator == "." { return restored }
            }
            if let terminator {
                restored += terminator
            }
            return restored
        }

        let normalized = normalizedLines.joined(separator: "\n")
        let durationMs = started.duration(to: .now).millisecondsDouble
        return (normalized, normalized != text, durationMs, nemoAvailable, enabled, spansMasked)
    }

    private static func itnSpanTokens(from defaults: UserDefaults) -> UInt32 {
        guard defaults.object(forKey: itnSpanDefaultsKey) != nil else {
            return UInt32(itnDefaultSpanTokens)
        }
        let value = defaults.integer(forKey: itnSpanDefaultsKey)
        return UInt32(min(itnMaxSpanTokens, max(itnMinSpanTokens, value)))
    }
}
