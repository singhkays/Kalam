import XCTest
@preconcurrency import FluidAudio
@testable import Kalam_test
import KalamTextEngine

/// off-main post-processing: the post-ASR text stages (cleanup -> ITN -> dictionary) extracted
/// from the MainActor-inherited transcription task into a Sendable
/// `TranscriptPostProcessor`. These pins cover behavior parity with the old
/// inline pipeline; the off-main hop itself is exercised by
/// `TranscriptPostProcessor.processOffMain` in production.
final class TranscriptPostProcessorTests: XCTestCase {
    func testSpokenPercentAndLiteralModuloCanShareALine() throws {
        try requireNemoTextProcessing()
        let processor = makeProcessor()
        XCTAssertEqual(processor.process("Use 10 % 3 and target 12.75 percent.").text,
                       "Use 10 % 3 and target 12.75%.")
        XCTAssertEqual(processor.process("The gain is 12.75 percent and 10 % 3 stays.").text,
                       "The gain is 12.75% and 10 % 3 stays.")
        XCTAssertEqual(processor.process("Did you say period!").text, "Did you say period!")
    }

    func testScreenNameSurvivesLaterSoundAlikeCorrection() {
        var config = TextCleanupConfiguration.defaults
        config.enabled = false
        let processor = makeProcessor(entries: [.init(trigger: "kieran", replacement: "Kieran")], config: config)
        let vocab = ScreenVocabularySnapshot(generation: 9, terms: [
            .init(text: "Keiran", kind: .properNoun, splitWords: ["keiran"], isUncommonSingleWord: true)
        ])
        let output = processor.process("call keiran", screenVocabulary: vocab)
        XCTAssertEqual(output.text, "call Keiran")
        let exact = processor.process("call Keiran", screenVocabulary: vocab)
        XCTAssertEqual(exact.text, "call Keiran")
        XCTAssertEqual(exact.screenVocabMatches, 0)
        XCTAssertEqual(exact.replacements, 0)
        XCTAssertEqual(output.screenVocabMatches, 1)
        XCTAssertEqual(output.replacements, 0)
    }

    func testSpeculativeOutputCarriesOnlyTheAppliedVocabularyGeneration() async {
        let out = await makeProcessor().processOffMain("open accessibility worker", screenVocabulary: makeScreenVocab(generation: 54))
        XCTAssertEqual(out.screenVocabularyGeneration, 54)
        XCTAssertTrue(out.text.contains("AccessibilityWorker"))
    }

    func testMultilingualFillerAndRawParity() async {
        var configuration = TextCleanupConfiguration.defaults
        configuration.hexCleanupEnabled = false
        let processor = TranscriptPostProcessor(cleanupConfig: configuration,
            dictionaryEngine: ReplacementCompiler.compile(entries: []), isEnglishOnlyModel: false)
        let german = "Wir treffen uns um drei."
        XCTAssertTrue(processor.process(german).text.contains("um drei"))
        let asyncResult = await processor.processOffMain(TranscriptInput(text: "  \(german)  "))
        XCTAssertEqual(asyncResult.text, processor.process("  \(german)  ").text)
    }

    func testSpokenAndAttachedFilenameTriggersWin() {
        var config = TextCleanupConfiguration.defaults
        config.enabled = false
        for trigger in ["dictation runtime dot swift", "dictation runtime.swift", "accessibility worker"] {
            let processor = makeProcessor(entries: [.init(trigger: trigger, replacement: "Custom.swift", preserveCase: false)], config: config)
            for vocab in [nil, makeScreenVocab()] {
                let out = processor.process("open \(trigger) with grpc", screenVocabulary: vocab)
                XCTAssertEqual(out.text, "open Custom.swift with " + (vocab == nil ? "grpc" : "GRPC"))
                XCTAssertEqual(out.replacements, 1)
            }
        }
    }

    func testLiteralPeriodAndNumericMultiplier() throws {
        try requireNemoTextProcessing()
        let processor = makeProcessor()
        XCTAssertEqual(processor.process("Did you say period?").text, "Did you say period?")
        let out = processor.process("5 million on january fifth twenty twenty five")
        XCTAssertTrue(out.text.contains("5 million"))
        XCTAssertTrue(out.text.contains("2025"))
    }

    private func makeProcessor(
        entries: [DictionaryEntry] = [],
        config: TextCleanupConfiguration = .defaults
    ) -> TranscriptPostProcessor {
        // Test-only compile is fine; tests are not the perf path. Production
        // snapshots the manager's already-current engine instead.
        TranscriptPostProcessor(
            cleanupConfig: config,
            dictionaryEngine: ReplacementCompiler.compile(entries: entries)
        )
    }

    func testRunsCleanupFillerRemovalAndPunctuation() {
        let out = makeProcessor().process("um hello ,world!!this is fine")
        XCTAssertTrue(out.text.contains("hello, world! this is fine"), "got: \(out.text)")
        XCTAssertGreaterThan(out.stats.punctuationEdits, 0)
    }

    func testShortDictationReachesDictionaryAfterFillerRemoval() {
        let entry = DictionaryEntry(trigger: "sam", replacement: "Sam Rivera", caseInsensitive: false, preserveCase: false)
        XCTAssertEqual(makeProcessor().process("um call sam").text, "call sam")
        let out = makeProcessor(entries: [entry]).process("um call sam")
        XCTAssertEqual(out.text, "call Sam Rivera")
        XCTAssertEqual(out.replacements, 1)
        XCTAssertFalse(out.gateRawFallback)
    }

    func testBatchTimingLimitsCorrectionBeforeITNAndDictionary() {
        let pieces = ["▁save", "▁the", "▁report", "▁book", "▁Friday", "▁scratch", "▁that",
                      "▁call", "▁sam", "▁at", "▁five", "▁dollars"]
        let tokens = pieces.enumerated().map { index, piece in
            let start = Double(index) * 0.2 + (index >= 3 ? 0.9 : 0)
            return TokenTiming(token: piece, tokenId: index, startTime: start, endTime: start + 0.15, confidence: 1)
        }
        let transcript = ASRTranscript(
            text: "save the report book Friday scratch that call sam at five dollars",
            duration: 4, tokenTimings: tokens
        )
        let entry = DictionaryEntry(trigger: "sam", replacement: "Sam Rivera", caseInsensitive: false, preserveCase: false)
        let out = makeProcessor(entries: [entry]).process(transcript.text, timings: transcript.timings)
        XCTAssertEqual(out.text, "save the report call Sam Rivera at $5")
        XCTAssertFalse(out.gateRawFallback)
        XCTAssertEqual(out.stats.backtrackEdits, 1)
        XCTAssertEqual(out.replacements, 1)
    }

    func testAppliesDictionaryReplacementsFromSnapshot() {
        let entry = DictionaryEntry(trigger: "open ai", replacement: "OpenAI")
        let out = makeProcessor(entries: [entry]).process("i use open ai daily")
        XCTAssertEqual(out.text, "i use OpenAI daily")
        XCTAssertEqual(out.replacements, 1)
    }

    func testDecimalSurvivesEndToEnd() {
        // decimal and time punctuation corruption companion: the post-processing path must behave identically to
        // the engine — no decimal splitting may leak through.
        let out = makeProcessor().process("it costs $3.50 today")
        XCTAssertFalse(out.text.contains(". "), "decimal split leaked through: \(out.text)")
    }

    func testEmptyInputPassesThroughWithoutReplacements() {
        let out = makeProcessor().process("")
        XCTAssertEqual(out.replacements, 0)
    }

    // cleanup master toggle gating ITN: the Cleanup master must stop ITN too — "types exactly what it
    // heard" means no hidden number normalization.
    func testCleanupMasterOffSkipsITN() {
        var config = TextCleanupConfiguration.defaults
        config.enabled = false
        let out = makeProcessor(config: config).process("twenty one of us")
        XCTAssertFalse(out.itnEnabled, "ITN ran although the Cleanup master is off")
        XCTAssertFalse(out.itnChanged)
        XCTAssertEqual(out.text, "twenty one of us")
    }

    // Scoped decision (2026-08-24): the dictionary stays independent of the
    // Cleanup master — curated substitutions are wanted even with rules off.
    func testDictionaryStillAppliesWhenCleanupOff() {
        var config = TextCleanupConfiguration.defaults
        config.enabled = false
        let entry = DictionaryEntry(trigger: "open ai", replacement: "OpenAI")
        let out = makeProcessor(entries: [entry], config: config).process("i use open ai daily")
        XCTAssertEqual(out.text, "i use OpenAI daily")
        XCTAssertEqual(out.replacements, 1)
    }

    func testLiteralPeriodAndSpokenTerminator() throws {
        try requireNemoTextProcessing()
        let processor = makeProcessor()
        for input in ["We extended the trial period.", "The court approved a grace period.",
                      "The warranty lasts for a fixed period.", "It was an unusually quiet period.",
                      "The trial period has ended."] {
            XCTAssertEqual(processor.process(input).text, input)
        }
        XCTAssertEqual(processor.process("Please send the report period.").text, "Please send the report.")
        XCTAssertEqual(processor.process("Please close the door period").text, "Please close the door.")
        XCTAssertEqual(processor.process("We extended the trial period period.").text, "We extended the trial period.")
    }

    func testDecimalPercentageSpacing() throws {
        try requireNemoTextProcessing()
        let processor = makeProcessor()
        XCTAssertEqual(processor.process("The target is 12.75 percent.").text, "The target is 12.75%.")
        XCTAssertEqual(processor.process("The target is 0.05%.").text, "The target is 0.05%.")
        XCTAssertEqual(processor.process("Use 10 % 3.").text, "Use 10 % 3.")
    }

    // currency cents stranding fix: Nemo strands "cents" when the utterance carries sentence-final
    // punctuation ("Five dollars and fifty cents." -> "$5.50 cents.");
    // the pipeline must render the conversion plus the terminator.
    func testTerminalPeriodDoesNotStrandCents() {
        let out = makeProcessor().process("Five dollars and fifty cents.")
        XCTAssertEqual(out.text, "$5.50.", "got: \\(out.text)")
    }

    func testITNSpanLimitIsCapturedWhenProcessorIsCreated() throws {
        try requireNemoTextProcessing()
        let suite = "KalamITNSpan-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "internal.itn.maxSpanTokens"

        defaults.set(16, forKey: key)
        let first = TranscriptPostProcessor(cleanupConfig: .defaults, dictionaryEngine: .empty, defaults: defaults)
        defaults.set(4, forKey: key)
        let second = TranscriptPostProcessor(cleanupConfig: .defaults, dictionaryEngine: .empty, defaults: defaults)

        let phrase = "five dollars and fifty cents"
        XCTAssertEqual(first.process(phrase).text, "$5.50")
        XCTAssertNotEqual(second.process(phrase).text, "$5.50")
    }

    func testTerminalBangAndQuestionAlsoRestored() {
        XCTAssertEqual(makeProcessor().process("Five dollars and fifty cents!").text, "$5.50!")
        XCTAssertEqual(makeProcessor().process("Five dollars and fifty cents?").text, "$5.50?")
    }

    func testCurrencyWithoutTerminalPunctuationUnchanged() {
        XCTAssertEqual(makeProcessor().process("five dollars and fifty cents").text, "$5.50")
    }

    // 2026-10-02: "Call me at five." pasted live as "Call me at 5". A headless
    // probe of the full pipeline proved the period survives here ("Call me at
    // 5."): the live loss was ASR-level (Parakeet emitted no period), and
    // cleanup never adds terminal periods — it only spaces existing ones. These
    // pins lock the pipeline half so a future period-eater fails loudly.
    func testTerminalPeriodSurvivesSingleWordNumberConversion() {
        XCTAssertEqual(makeProcessor().process("Call me at five.").text, "Call me at 5.")
    }

    func testTerminalPeriodSurvivesTimeAndDecimalConversion() {
        XCTAssertEqual(makeProcessor().process("Meeting at ten thirty.").text, "Meeting at 10:30.")
        XCTAssertEqual(makeProcessor().process("The version is two point five.").text, "The version is 2.5.")
    }

    func testSpokenTimeAndSpanCollisionsThroughFullPipeline() throws {
        try requireNemoTextProcessing()
        let config = TextCleanupConfiguration.defaults
        let processor = makeProcessor(config: config)
        let cases = [
            ("At ten thirty", "At 10:30", 1),
            ("at ten sixty", "at 10 60", 0),
            ("at ten thirtysomething", "at ten thirtysomething", 1),
            ("XXKALAMSPAN0XX and one of us", "XXKALAMSPAN0XX and one of us", 1),
            ("At ten thirty we agreed one of us should check with five to ten people.",
             "At 10:30 we agreed one of us should check with five to ten people.", 3),
        ]
        for (input, expected, maskedSpans) in cases {
            let result = processor.process(input)
            XCTAssertTrue(result.itnEnabled, input)
            XCTAssertFalse(result.gateRawFallback, input)
            XCTAssertEqual(result.text, expected, input)
            XCTAssertEqual(result.itnSpansMasked, maskedSpans, input)
        }
    }

    // 2026-10-08: cleanup's list rule ate the decimal ("one point two" became
    // "1. Point / 2. …") before ITN could render "1.2". With the decimal guard
    // in place, the full pipeline delivers the decimal.
    func testSpokenDecimalRendersThroughFullPipeline() {
        XCTAssertEqual(
            makeProcessor().process("How's the one point two release CI doing").text,
            "How's the 1.2 release CI doing"
        )
    }

    // 2026-10-08: "Let's check that and with the issue scratch that make that
    // first" pasted verbatim — backtrack correctly cut to "make that first"
    // but the gate vetoed it (kept 3 of 13 words, containment 0.27 < 0.30)
    // and restored the raw text, cue and all. A fired cue is explicit user
    // intent to discard, so backtrack-driven rewrites bypass the gate.
    // ("first" → "1st" is ITN's ordinary ordinal rendering with master on.)
    func testBacktrackRewriteIsExemptFromGateVeto() {
        let out = makeProcessor().process("Let's check that and with the issue scratch that make that first")
        XCTAssertEqual(out.text, "make that 1st")
        XCTAssertFalse(out.gateRawFallback)
    }

    // Snapshot-engine parity: a once-compiled engine applied by the processor
    // must match per-call compile output across phrase rules, single-word
    // case mimicry, disabled entries, and empty input. (All pre-existing tests
    // above already pin this — their bodies are unchanged and now run on a
    // snapshot — this one covers the disabled/empty corners explicitly.)
    func testSnapshotEngineMatchesFreshCompileOutput() {
        let processor = makeProcessor(entries: [
            DictionaryEntry(trigger: "open ai", replacement: "OpenAI"),
            DictionaryEntry(trigger: "apple", replacement: "orange"),
            DictionaryEntry(trigger: "kalam", replacement: "KALAM", isEnabled: false),
        ])
        XCTAssertEqual(processor.process("i use open ai daily").text, "i use OpenAI daily")
        XCTAssertEqual(processor.process("I want an Apple").text, "I want an Orange")
        XCTAssertEqual(processor.process("kalam rules").text, "kalam rules")
        let empty = processor.process("")
        XCTAssertEqual(empty.replacements, 0)
    }

    func testProductionPipelineRestoresProperNounsWithoutForcingSentenceStart() {
        let out = makeProcessor().process("let's meet monday in tokyo and speak english")
        XCTAssertEqual(out.text, "let's meet Monday in Tokyo and speak English")
        XCTAssertEqual(out.stats.properNounEdits, 3)
        XCTAssertFalse(out.gateRawFallback)
    }

    func testProductionPipelineRespectsCaseSensitiveDictionaryTriggerOverProperNounRestore() {
        let entry = DictionaryEntry(
            trigger: "tokyo",
            replacement: "Tokyo-HQ",
            caseInsensitive: false,
            preserveCase: false
        )
        let out = makeProcessor(entries: [entry]).process("meet in tokyo on monday")
        XCTAssertEqual(out.text, "meet in Tokyo-HQ on Monday")
        XCTAssertEqual(out.replacements, 1)
        XCTAssertEqual(out.stats.properNounEdits, 1)
    }

    func testProductionPipelineRepairsDanglingPausePeriods() {
        let processor = makeProcessor()
        XCTAssertEqual(processor.process("We are looking for. A better approach.").text, "We are looking for a better approach.")
        XCTAssertEqual(processor.process("I need to. Update the spec.").text, "I need to update the spec.")
        XCTAssertEqual(processor.process("Send it to. Alice tomorrow.").text, "Send it to Alice tomorrow.")
    }

    func testProductionPipelineProtectsDatesTimesAndPhoneNumbers() {
        let input = "Meet on Dec. 24 at 10:30 a.m. or call 415-555-0192."
        XCTAssertEqual(makeProcessor().process(input).text, input)
    }

    func testProductionPipelineLeavesCleanupDisabledInert() {
        var config = TextCleanupConfiguration.defaults
        config.enabled = false
        let input = "let's meet monday in tokyo. We are looking for. A better approach."
        XCTAssertEqual(makeProcessor(config: config).process(input).text, input)
    }

    func testProductionPipelineAppliesASRFormatFixesWithITNIntact() {
        let processor = makeProcessor()

        let dottedTime = processor.process("Meet on December 24 at 10.30 a.m. or call 415-555-0192")
        XCTAssertEqual(dottedTime.text, "Meet on December 24 at 10:30 a.m. or call 415-555-0192")
        XCTAssertFalse(dottedTime.gateRawFallback)

        let compactTime = processor.process("The stand-up is at 9.15am on Tuesday in London")
        XCTAssertEqual(compactTime.text, "The stand-up is at 9:15 am on Tuesday in London")
        XCTAssertFalse(compactTime.gateRawFallback)

        let honorific = processor.process("Nor is mister Quilter's manner less interesting than his matter.")
        XCTAssertEqual(honorific.text, "Nor is Mr. Quilter's manner less interesting than his matter.")
        XCTAssertFalse(honorific.gateRawFallback)

        let pauseComma = processor.process("It failed because, the cache expired")
        XCTAssertEqual(pauseComma.text, "It failed because the cache expired")
        XCTAssertFalse(pauseComma.gateRawFallback)
    }

    // MARK: - Sound-Alike & Split-Compound (§2.2)

    func testSoundAlikeAndSplitCompoundRunThroughPostProcessor() {
        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = false
        let processor = makeProcessor(
            entries: [
                DictionaryEntry(trigger: "stacey", replacement: "Stacey"),
                DictionaryEntry(trigger: "geoff", replacement: "Geoff"),
                DictionaryEntry(trigger: "hivemind", replacement: "HiveMind"),
                DictionaryEntry(trigger: "kubectl", replacement: "kubectl"),
                DictionaryEntry(trigger: "mandy", replacement: "Mandy"),
            ],
            config: config
        )
        let out = processor.process("um I met Stacy and Jeff on Monday to deploy hive mind with cube cuttle")
        XCTAssertEqual(out.text, "I met Stacey and Geoff on Monday to deploy HiveMind with kubectl")
        XCTAssertEqual(out.replacements, 4)
        XCTAssertFalse(out.gateRawFallback)
    }

    func testProperNounRestorerAndSoundAlikeCoexistCleanly() {
        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = false
        let processor = makeProcessor(
            entries: [
                DictionaryEntry(trigger: "mandy", replacement: "Mandy"),
                DictionaryEntry(trigger: "landon", replacement: "Landon"),
                DictionaryEntry(trigger: "geoff", replacement: "Geoff"),
            ],
            config: config
        )
        let out = processor.process("let's meet monday in london with Jeff")
        XCTAssertEqual(out.text, "let's meet Monday in London with Geoff")
        XCTAssertEqual(out.stats.properNounEdits, 2)
        XCTAssertEqual(out.replacements, 1)
    }

    func testSoundAlikeOutputsStayProtectedInSmartSpacing() {
        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = false
        let processor = makeProcessor(
            entries: [
                DictionaryEntry(trigger: "zofiee", replacement: "Žofie"),
                DictionaryEntry(trigger: "hivemind", replacement: "HiveMind"),
            ],
            config: config
        )
        XCTAssertTrue(processor.protectedLeadingWords.contains("žofie"))
        XCTAssertTrue(processor.protectedLeadingWords.contains("hivemind"))

        let zofieOut = processor.process("Zofie about it").text
        XCTAssertEqual(zofieOut, "Žofie about it")
        XCTAssertEqual(
            SmartSpacing.adjust(
                zofieOut,
                in: "ask",
                selection: NSRange(location: 3, length: 0),
                protectedLeadingWords: processor.protectedLeadingWords
            ),
            " Žofie about it"
        )

        let hiveOut = processor.process("hive mind cache").text
        XCTAssertEqual(hiveOut, "HiveMind cache")
        XCTAssertEqual(
            SmartSpacing.adjust(
                hiveOut,
                in: "check",
                selection: NSRange(location: 5, length: 0),
                protectedLeadingWords: processor.protectedLeadingWords
            ),
            " HiveMind cache"
        )
    }

    // MARK: - Screen Vocabulary (§2.1)

    private func makeScreenVocab(generation: UInt64 = 1) -> ScreenVocabularySnapshot {
        ScreenVocabularyExtractor.extract(
            from: .init(
                documentPathOrURL: "file:///repo/DictationRuntime.swift",
                filename: nil,
                windowTitle: "AccessibilityWorker.swift",
                visibleTextFragments: ["Use AccessibilityWorker with GRPC and Supabase"]
            ),
            generation: generation
        )
    }

    func testScreenVocabularyRestoresSplitIdentifiersAndAcronyms() {
        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = false
        let vocab = makeScreenVocab()
        let out = makeProcessor(config: config).process(
            "open accessibility worker with grpc",
            screenVocabulary: vocab
        )
        XCTAssertEqual(out.text, "open AccessibilityWorker with GRPC")
        XCTAssertEqual(out.screenVocabMatches, 2)
    }

    func testVocabularyAndSoundAlikeCanCorrectDifferentWordsTogether() {
        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = false
        let processor = makeProcessor(entries: [
            DictionaryEntry(trigger: "mandy", replacement: "Mandy"),
            DictionaryEntry(trigger: "geoff", replacement: "Geoff"),
            DictionaryEntry(trigger: "hivemind", replacement: "HiveMind")
        ], config: config)
        let output = processor.process(
            "open accessibility worker with grpc on Monday for Jeff and hive mind",
            screenVocabulary: makeScreenVocab()
        )
        XCTAssertEqual(output.text, "open AccessibilityWorker with GRPC on Monday for Geoff and HiveMind")
        XCTAssertEqual(output.screenVocabMatches, 2)
        XCTAssertEqual(output.replacements, 2)
    }

    func testCustomDictionaryTakesPrecedenceOverScreenVocabulary() {
        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = false
        let vocab = makeScreenVocab()
        let entry = DictionaryEntry(
            trigger: "accessibility worker",
            replacement: "AXWorker",
            caseInsensitive: true,
            preserveCase: false
        )
        let out = makeProcessor(entries: [entry], config: config).process(
            "open accessibility worker",
            screenVocabulary: vocab
        )
        XCTAssertEqual(out.text, "open AXWorker")
        XCTAssertEqual(out.replacements, 1)
    }

    func testScreenVocabularyNilParityAndEffectiveLeadingWords() {
        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = false
        let vocab = makeScreenVocab()
        let processor = makeProcessor(
            entries: [DictionaryEntry(trigger: "acme", replacement: "AcmeCorp")],
            config: config
        )
        let withoutVocab = processor.process("open accessibility worker")
        let nilVocab = processor.process("open accessibility worker", screenVocabulary: nil)
        XCTAssertEqual(nilVocab.text, withoutVocab.text)
        XCTAssertEqual(nilVocab.screenVocabMatches, 0)

        let merged = processor.effectiveProtectedLeadingWords(screenVocabulary: vocab)
        XCTAssertTrue(merged.contains("acmecorp"))
        XCTAssertTrue(merged.contains("supabase"))
        XCTAssertTrue(merged.contains("dictation"))
    }

    func testPostGateCompoundPreservesLiteralAndSpokenPeriod() async throws {
        try requireNemoTextProcessing()
        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = true
        let processor = TranscriptPostProcessor(
            cleanupConfig: config,
            dictionaryEngine: ReplacementCompiler.compile(entries: [
                DictionaryEntry(trigger: "amber gate", replacement: "AmberGate", preserveCase: false)
            ]),
            hexCleaner: { text, _ in
                text.lowercased().contains("trial")
                    ? "Extend amber gate trial period."
                    : "Launch amber gate period."
            }
        )
        for (raw, expected) in [
            ("Extend amber gate trial period.", "Extend AmberGate trial period."),
            ("Launch amber gate period.", "Launch AmberGate.")
        ] {
            let result = await processor.processOffMain(raw)
            XCTAssertEqual(result.text, expected)
            XCTAssertFalse(result.gateRawFallback)
            XCTAssertTrue(result.itnEnabled)
            XCTAssertEqual(result.replacements, 1)
        }
    }

    func testUnjoinedHexUsesValidatedDictionaryPath() async {
        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = true
        let dictionary = ReplacementCompiler.compile(entries: [
            DictionaryEntry(trigger: "amber gate", replacement: "AmberGate", preserveCase: false)
        ])
        let raw = "Please launch amber gate now."
        let expected = "Please launch AmberGate now."
        let processor = TranscriptPostProcessor(
            cleanupConfig: config, dictionaryEngine: dictionary,
            hexCleaner: { _, _ in raw }
        )
        let split = TranscriptInput(chunks: [("Please launch amber", []), ("gate now.", [])])
        for input in [TranscriptInput(text: raw), split] {
            let result = await processor.processOffMain(input)
            XCTAssertEqual(result.text, expected)
            XCTAssertFalse(result.gateRawFallback)
            XCTAssertEqual(result.replacements, 1)
        }
    }

    func testRejectedHexRewriteStillFallsBackToRaw() async {
        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = true
        let processor = TranscriptPostProcessor(
            cleanupConfig: config,
            dictionaryEngine: ReplacementCompiler.compile(entries: [
                DictionaryEntry(trigger: "amber gate", replacement: "AmberGate", preserveCase: false)
            ]),
            hexCleaner: { _, _ in "Launch AmberGate now." }
        )
        let raw = "Do not launch amber gate."
        let result = await processor.processOffMain(raw)
        XCTAssertEqual(result.text, raw)
        XCTAssertTrue(result.gateRawFallback)
        XCTAssertEqual(result.replacements, 0)

        let command = "Do not launch accessibility worker or amber gate."
        let withContext = await processor.processOffMain(command, screenVocabulary: makeScreenVocab())
        XCTAssertEqual(withContext.text, command)
        XCTAssertTrue(withContext.gateRawFallback)
        XCTAssertEqual(withContext.screenVocabMatches, 0)
        XCTAssertEqual(withContext.replacements, 0)
    }

    func testHexCleanerReceivesScreenVocabularyAfterDictionaryProtectedTerms() async {
        final class CaptureBox: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [String] = []

            func set(_ terms: [String]) {
                lock.lock()
                defer { lock.unlock() }
                storage = terms
            }

            func get() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }
        let box = CaptureBox()
        var config = TextCleanupConfiguration.defaults
        config.hexCleanupEnabled = true
        let vocab = makeScreenVocab()
        let processor = TranscriptPostProcessor(
            cleanupConfig: config,
            dictionaryEngine: ReplacementCompiler.compile(entries: [
                DictionaryEntry(trigger: "acme", replacement: "AcmeCorp")
            ]),
            hexCleaner: { text, terms in
                box.set(terms)
                return text
            }
        )
        _ = await processor.processOffMain("open accessibility worker with acme", screenVocabulary: vocab)
        let terms = box.get()
        guard let dictIdx = terms.firstIndex(of: "AcmeCorp"),
              let screenIdx = terms.firstIndex(of: "AccessibilityWorker") else {
            return XCTFail("Expected both dictionary and screen vocab terms in \(terms)")
        }
        XCTAssertLessThan(dictIdx, screenIdx, "Dictionary terms must precede screen vocab terms for first-write-wins precedence")
    }
}
