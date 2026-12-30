import Foundation
import Testing
@testable import KalamTextEngine

@Suite("SoundAlikeMatcherTests")
struct SoundAlikeMatcherTests {
    @Test func wave3SplitProse() {
        let index = SoundAlikeIndex.compile(entries: [smart("fastapi", "FastAPI"), smart("kalman", "Kalman")])
        for text in ["fast tap", "vast tip", "call men"] {
            #expect(SoundAlikeMatcher.apply(index: index, to: text).text == text)
        }
    }

    // MARK: - PhoneticEncoder

    private func codesOverlap(_ a: String, _ b: String) -> Bool {
        let ka = Set(PhoneticEncoder.encode(a).allCodes)
        let kb = Set(PhoneticEncoder.encode(b).allCodes)
        return !ka.isDisjoint(with: kb)
    }

    @Test("foldDiacritics normalizes composed and decomposed accents to lowercase ASCII base")
    func foldDiacritics() {
        #expect(PhoneticEncoder.foldDiacritics("Žofie") == "zofie")
        #expect(PhoneticEncoder.foldDiacritics("André") == "andre")
        #expect(PhoneticEncoder.foldDiacritics("Cafe\u{301}") == "cafe")
        #expect(PhoneticEncoder.foldDiacritics("Zoë") == "zoe")
        #expect(PhoneticEncoder.foldDiacritics("Naïve") == "naive")
    }

    @Test("PhoneticEncoder matches expected proper-noun and compound sound-alike pairs")
    func phoneticPositivePairs() {
        #expect(codesOverlap("Stacy", "Stacey"))
        #expect(codesOverlap("Jeff", "Geoff"))
        #expect(codesOverlap("Catherine", "Katherine"))
        #expect(codesOverlap("Stephen", "Steven"))
        #expect(codesOverlap("Philip", "Phillip"))
        #expect(codesOverlap("Sara", "Sarah"))
        #expect(codesOverlap("Bryan", "Brian"))
        #expect(codesOverlap("Jon", "John"))
        #expect(codesOverlap("Shawn", "Shaun"))
        #expect(codesOverlap("Chris", "Kris"))
        #expect(PhoneticEncoder.encode("cubecuttle").primary == "KBKTL")
        #expect(PhoneticEncoder.encode("kubectl").primary == "KBKTL")
        #expect(codesOverlap("cubecuttle", "kubectl"))
        #expect(codesOverlap("cubecuddle", "kubectl"))
    }

    @Test("PhoneticEncoder keeps distinct initial plosives and sibilants separate")
    func phoneticNegativePairs() {
        #expect(!codesOverlap("Beth", "Pete"))
        #expect(!codesOverlap("Mark", "Park"))
        #expect(!codesOverlap("Dan", "Tan"))
        #expect(!codesOverlap("Gary", "Kerry"))
        #expect(!codesOverlap("Sara", "Zara"))
        #expect(!codesOverlap("Hannah", "Anna"))
    }

    @Test("damerauLevenshtein counts substitutions, insertions, and transpositions with early exit")
    func damerauLevenshteinDistances() {
        #expect(PhoneticEncoder.damerauLevenshtein("jeff", "geoff") == 2)
        #expect(PhoneticEncoder.damerauLevenshtein("stacy", "stacey") == 1)
        #expect(PhoneticEncoder.damerauLevenshtein("ab", "ba") == 1)
        #expect(PhoneticEncoder.damerauLevenshtein("abc", "abcdef") == 3)
        #expect(PhoneticEncoder.damerauLevenshtein("abc", "abcdef", maxDistance: 2) > 2)
        #expect(PhoneticEncoder.damerauLevenshtein("same", "same", maxDistance: 0) == 0)
    }

    // MARK: - Helpers

    private func smart(_ trigger: String, _ replacement: String) -> DictionaryEntry {
        DictionaryEntry(trigger: trigger, replacement: replacement, caseInsensitive: true, preserveCase: true)
    }

    private func literal(_ trigger: String, _ replacement: String) -> DictionaryEntry {
        DictionaryEntry(trigger: trigger, replacement: replacement, caseInsensitive: false, preserveCase: false)
    }

    // MARK: - Single-word sound-alike & diacritics

    @Test("Diacritic normalization rewrites mid-sentence capitalized proper nouns and preserves possessives")
    func diacriticNormalization() {
        let index = SoundAlikeIndex.compile(entries: [
            smart("zofie", "Žofie"),
            smart("andre", "André"),
        ])

        let r1 = SoundAlikeMatcher.apply(index: index, to: "I spoke with Zofie today.")
        #expect(r1.text == "I spoke with Žofie today.")
        #expect(r1.replacements == 1)

        let r2 = SoundAlikeMatcher.apply(index: index, to: "We met Andre yesterday.")
        #expect(r2.text == "We met André yesterday.")
        #expect(r2.replacements == 1)

        let r3 = SoundAlikeMatcher.apply(index: index, to: "I spoke with Zofie's manager.")
        #expect(r3.text == "I spoke with Žofie's manager.")
        #expect(r3.replacements == 1)

        let r4 = SoundAlikeMatcher.apply(index: index, to: "I spoke with Zofie’s manager.")
        #expect(r4.text == "I spoke with Žofie’s manager.")
        #expect(r4.replacements == 1)
    }

    @Test("Phonetic single-word matching rewrites mid-sentence proper nouns within edit budget")
    func phoneticSingleWordMatching() {
        let index = SoundAlikeIndex.compile(entries: [
            smart("stacey", "Stacey"),
            smart("geoff", "Geoff"),
            smart("katherine", "Katherine"),
            smart("steven", "Steven"),
            smart("john", "John"),
            smart("phillip", "Phillip"),
            smart("pete", "Pete"),
            smart("park", "Park"),
        ])

        let r1 = SoundAlikeMatcher.apply(index: index, to: "I met Stacy and Jeff at lunch.")
        #expect(r1.text == "I met Stacey and Geoff at lunch.")
        #expect(r1.replacements == 2)

        let r2 = SoundAlikeMatcher.apply(index: index, to: "I emailed Dr. Jeff about Stacy’s draft.")
        #expect(r2.text == "I emailed Dr. Geoff about Stacey’s draft.")
        #expect(r2.replacements == 2)

        let r3 = SoundAlikeMatcher.apply(index: index, to: "We asked Catherine and Stephen to review.")
        #expect(r3.text == "We asked Katherine and Steven to review.")
        #expect(r3.replacements == 2)

        let r4 = SoundAlikeMatcher.apply(index: index, to: "Tell Jon about Philip.")
        #expect(r4.text == "Tell John about Phillip.")
        #expect(r4.replacements == 2)

        // >2 edits rejected
        let r5 = SoundAlikeMatcher.apply(index: index, to: "I met Geoffrey yesterday.")
        #expect(r5.text == "I met Geoffrey yesterday.")
        #expect(r5.replacements == 0)

        // Distinct initial plosives rejected
        let r6 = SoundAlikeMatcher.apply(index: index, to: "I met Beth and Mark today.")
        #expect(r6.text == "I met Beth and Mark today.")
        #expect(r6.replacements == 0)
    }

    @Test("Ordinary lowercase prose, sentence starts, ALL-CAPS acronyms, and Literal entries are untouched")
    func lowercaseSentenceStartAllCapsAndLiteralImmunity() {
        let index = SoundAlikeIndex.compile(entries: [
            smart("stacey", "Stacey"),
            smart("geoff", "Geoff"),
            smart("apy", "Apy"),
            literal("zofie", "Žofie"),
        ])

        #expect(index.isEmpty == false)
        let r1 = SoundAlikeMatcher.apply(index: index, to: "jeff and stacy went home")
        #expect(r1.text == "jeff and stacy went home")
        #expect(r1.replacements == 0)

        let r2 = SoundAlikeMatcher.apply(index: index, to: "Jeff went home. Stacy left too.")
        #expect(r2.text == "Jeff went home. Stacy left too.")
        #expect(r2.replacements == 0)

        let r3 = SoundAlikeMatcher.apply(index: index, to: "We call API and SQL.")
        #expect(r3.text == "We call API and SQL.")
        #expect(r3.replacements == 0)

        // Literal-only rule is excluded from SoundAlikeIndex
        let r4 = SoundAlikeMatcher.apply(index: index, to: "I met Zofie today.")
        #expect(r4.text == "I met Zofie today.")
        #expect(r4.replacements == 0)

        let literalOnlyIndex = SoundAlikeIndex.compile(entries: [literal("geoff", "Geoff")])
        #expect(literalOnlyIndex.isEmpty)
    }

    // MARK: - Split compounds

    @Test("Split-compound matching rejoins 2-3 word compounds via normalized join and phonetic key")
    func splitCompoundMatching() {
        let index = SoundAlikeIndex.compile(entries: [
            smart("hivemind", "HiveMind"),
            smart("kubectl", "kubectl"),
            smart("graphql", "GraphQL"),
            smart("openai", "OpenAI"),
            smart("foobar", "FooBar"),
            smart("foobarbaz", "FooBarBaz"),
            smart("apple", "orange"),
            smart("foo", "today"),
            smart("bar", "without"),
        ])

        let r1 = SoundAlikeMatcher.apply(index: index, to: "We built a hive mind engine.")
        #expect(r1.text == "We built a HiveMind engine.")
        #expect(r1.replacements == 1)

        // Sentence start is allowed for split compounds
        let r2 = SoundAlikeMatcher.apply(index: index, to: "Hive mind is ready.")
        #expect(r2.text == "HiveMind is ready.")
        #expect(r2.replacements == 1)

        // Phonetic split compound
        let r3 = SoundAlikeMatcher.apply(index: index, to: "Run cube cuttle get pods.")
        #expect(r3.text == "Run kubectl get pods.")
        #expect(r3.replacements == 1)

        let r4 = SoundAlikeMatcher.apply(index: index, to: "Use cube cuddle for clusters.")
        #expect(r4.text == "Use kubectl for clusters.")
        #expect(r4.replacements == 1)

        // 3-word normalized join
        let r5 = SoundAlikeMatcher.apply(index: index, to: "Query graph q l and open a i.")
        #expect(r5.text == "Query GraphQL and OpenAI.")
        #expect(r5.replacements == 2)

        // Trailing possessive preserved
        let r6 = SoundAlikeMatcher.apply(index: index, to: "The hive mind's cache.")
        #expect(r6.text == "The HiveMind's cache.")
        #expect(r6.replacements == 1)

        // Longest-first: 3-word beats 2-word
        let r7 = SoundAlikeMatcher.apply(index: index, to: "Use foo bar baz now.")
        #expect(r7.text == "Use FooBarBaz now.")
        #expect(r7.replacements == 1)

        // Ordinary lowercase alias targets never split-join
        let r8 = SoundAlikeMatcher.apply(index: index, to: "Go with out me to day.")
        #expect(r8.text == "Go with out me to day.")
        #expect(r8.replacements == 0)
    }

    @Test("Non-space boundaries and kebab-case block split-compound joining")
    func nonSpaceBoundariesBlockJoining() {
        let index = SoundAlikeIndex.compile(entries: [
            smart("hivemind", "HiveMind"),
        ])

        for input in ["hive, mind", "hive\nmind", "hive. mind", "hive-mind"] {
            let res = SoundAlikeMatcher.apply(index: index, to: input)
            #expect(res.text == input)
            #expect(res.replacements == 0)
        }
    }

    // MARK: - Protection mask

    @Test("Protection mask ignores URLs, emails, paths, identifiers, digits, and locked ranges")
    func protectionMaskImmunity() {
        let index = SoundAlikeIndex.compile(entries: [
            smart("geoff", "Geoff"),
            smart("hivemind", "HiveMind"),
            smart("kubectl", "kubectl"),
            smart("zofie", "Žofie"),
        ])

        let protectedInputs = [
            "Visit https://example.com/Jeff/hive mind",
            "Mail Jeff@example.com today",
            "Edit /Users/Jeff/kubectl now",
            "call jeff_smith later",
            "use hive-mind config",
            "open Jeff.swift now",
            "use Jeff2 build",
            "check HiveMindConfig class",
        ]
        for input in protectedInputs {
            let res = SoundAlikeMatcher.apply(index: index, to: input)
            #expect(res.text == input, "Protected input mutated: \(input) -> \(res.text)")
            #expect(res.replacements == 0)
        }

        // Explicit locked range from Phase 1 protects "Jeff" while still allowing "Zofie" later.
        let text = "I met Jeff and Zofie."
        let jeffRange = (text as NSString).range(of: "Jeff")
        let locked = SoundAlikeMatcher.apply(index: index, to: text, lockedRanges: [jeffRange])
        #expect(locked.text == "I met Jeff and Žofie.")
        #expect(locked.replacements == 1)
    }

    // MARK: - Ambiguity fail-closed

    @Test("Ambiguous distinct targets fail closed; duplicate entries for same canonical target match")
    func ambiguityFailClosedAndDeduplication() {
        // Two distinct canonical targets competing for "Stacy" -> fail closed.
        let ambigSingle = SoundAlikeIndex.compile(entries: [
            smart("stacey", "Stacey"),
            smart("stacie", "Stacie"),
        ])
        let r1 = SoundAlikeMatcher.apply(index: ambigSingle, to: "I met Stacy today.")
        #expect(r1.text == "I met Stacy today.")
        #expect(r1.replacements == 0)

        // Two entries targeting the SAME canonical replacement "Geoff" -> not ambiguous!
        let dedupedSingle = SoundAlikeIndex.compile(entries: [
            smart("geoff", "Geoff"),
            smart("jeph", "Geoff"),
        ])
        let r2 = SoundAlikeMatcher.apply(index: dedupedSingle, to: "I met Jeff today.")
        #expect(r2.text == "I met Geoff today.")
        #expect(r2.replacements == 1)

        // Ambiguous 3-word split compound must NOT fall through to a 2-word prefix rewrite.
        let ambigSplit3 = SoundAlikeIndex.compile(entries: [
            smart("foobar", "FooBar"),
            smart("foobarbaz", "FooBarBaz"),
            smart("foobarbáz", "FooBarBáz"),
        ])
        let r3 = SoundAlikeMatcher.apply(index: ambigSplit3, to: "Use foo bar baz now.")
        #expect(r3.text == "Use foo bar baz now.")
        #expect(r3.replacements == 0)

        // Ambiguous 3-word phonetic split compound also fails closed without falling through to FooBar.
        let ambigSplit3Phonetic = SoundAlikeIndex.compile(entries: [
            smart("foobar", "FooBar"),
            smart("foobarbazz", "FooBarBazz"),
            smart("foobarbaez", "FooBarBaez"),
        ])
        let r4 = SoundAlikeMatcher.apply(index: ambigSplit3Phonetic, to: "Use foo bar baz now.")
        #expect(r4.text == "Use foo bar baz now.")
        #expect(r4.replacements == 0)
    }

    // MARK: - UTF-16 Surrogates & NFD

    @Test("Handles emoji UTF-16 surrogate pairs and preserves untouched NFD combining marks")
    func utf16SurrogatesAndNFD() {
        let index = SoundAlikeIndex.compile(entries: [
            smart("zofie", "Žofie"),
            smart("geoff", "Geoff"),
            smart("kubectl", "kubectl"),
            smart("andre", "André"),
            smart("hivemind", "HiveMind"),
        ])

        let emoji = SoundAlikeMatcher.apply(index: index, to: "🎉 I met Zofie and ran cube cuttle! 🚀")
        #expect(emoji.text == "🎉 I met Žofie and ran kubectl! 🚀")
        #expect(emoji.replacements == 2)

        let nfdInput = "Cafe\u{301} with Zofie and Jeff."
        let nfdExpected = "Cafe\u{301} with Žofie and Geoff."
        let nfdResult = SoundAlikeMatcher.apply(index: index, to: nfdInput)
        #expect(Array(nfdResult.text.utf8) == Array(nfdExpected.utf8))
        #expect(nfdResult.replacements == 2)

        // Already-correct decomposed NFD input is treated as a no-op (not rewritten NFD -> NFC).
        let alreadyAccented = "I met Andre\u{301} today."
        let alreadyResult = SoundAlikeMatcher.apply(index: index, to: alreadyAccented)
        #expect(Array(alreadyResult.text.utf8) == Array(alreadyAccented.utf8))
        #expect(alreadyResult.replacements == 0)

        // Split compound immediately after an NFD word still joins accurately.
        let nfdSplit = SoundAlikeMatcher.apply(index: index, to: "Cafe\u{301} hive mind")
        #expect(Array(nfdSplit.text.utf8) == Array("Cafe\u{301} HiveMind".utf8))
        #expect(nfdSplit.replacements == 1)
    }

    // MARK: - Two-phase CompiledReplacementEngine integration

    @Test("CompiledReplacementEngine applies exact, sound-alike, and split-compound rules end-to-end")
    func compiledEngineEndToEnd() {
        let engine = ReplacementCompiler.compile(entries: [
            smart("zofiee", "Žofie"),
            smart("stacey", "Stacey"),
            smart("geoff", "Geoff"),
            smart("hivemind", "HiveMind"),
            smart("kubectl", "kubectl"),
            smart("open ai", "OpenAI"),
        ])

        let input = "I told Zofie, Stacy, and Jeff to deploy hive mind with cube cuttle and open ai."
        let (out, count) = engine.apply(to: input)
        #expect(out == "I told Žofie, Stacey, and Geoff to deploy HiveMind with kubectl and OpenAI.")
        #expect(count == 6)
    }

    @Test("Phase 1 exact-span locking prevents Phase 2 double-rewrites across chained edits")
    func phase1ExactSpanLockingAndChaining() {
        let engine = ReplacementCompiler.compile(entries: [
            smart("foo", "Jeff"),
            smart("geoff", "Geoff"),
        ])

        let (out, count) = engine.apply(to: "I met Foo yesterday.")
        #expect(out == "I met Jeff yesterday.")
        #expect(count == 1)

        // Length-changing chained exact rule earlier in text must shift lockedRanges accurately.
        let chained = ReplacementCompiler.compile(entries: [
            smart("chainstarter1", "chainmid"),
            smart("chainmid", "chainfinal"),
            smart("zofiee", "Žofie"),
        ])
        let (chainedOut, chainedCount) = chained.apply(to: "Say chainstarter1 to Zofie.")
        #expect(chainedOut == "Say chainfinal to Žofie.")
        #expect(chainedCount == 3)
    }

    @Test("Empty and Literal-only engines skip Phase 2 in O(1); 50 KB prose stays clean")
    func fastPathAndLargeProseDocument() {
        #expect(CompiledReplacementEngine.empty.soundAlikeIndex.isEmpty)
        let literalEngine = ReplacementCompiler.compile(entries: [
            literal("geoff", "Geoff"),
            literal("hivemind", "HiveMind"),
        ])
        #expect(literalEngine.soundAlikeIndex.isEmpty)

        var entries: [DictionaryEntry] = []
        for i in 0..<190 {
            entries.append(smart("customterm\(i)", "CustomTerm\(i)"))
        }
        entries.append(contentsOf: [
            smart("zofie", "Žofie"),
            smart("stacey", "Stacey"),
            smart("geoff", "Geoff"),
            smart("hivemind", "HiveMind"),
            smart("kubectl", "kubectl"),
            smart("graphql", "GraphQL"),
        ])
        let engine = ReplacementCompiler.compile(entries: entries)
        let sentence = "basically we need to ship clean prose across every workspace without touching ordinary words today. "
        let largeDoc = String(repeating: sentence, count: 520) // ~51 KB
        let (out, count) = engine.apply(to: largeDoc)
        #expect(out == largeDoc)
        #expect(count == 0)
    }

    // MARK: - Tricky punctuation, mixed-case splits, CJK & cross-feature pipeline

    @Test("Handles quotes, parentheses, em-dashes, mixed-case splits, and CJK neighbors")
    func trickyPunctuationMixedCaseAndCJK() {
        let index = SoundAlikeIndex.compile(entries: [
            smart("geoff", "Geoff"),
            smart("stacey", "Stacey"),
            smart("hivemind", "HiveMind"),
        ])

        let cases: [(String, String)] = [
            ("I met \"Jeff\" today.", "I met \"Geoff\" today."),
            ("Please (ask Stacy) first.", "Please (ask Stacey) first."),
            ("Ping Jeff—not Bob.", "Ping Geoff—not Bob."),
            ("Ping Bob—Jeff today.", "Ping Bob—Geoff today."),
            ("Deploy Hive Mind now.", "Deploy HiveMind now."),
            ("看 Jeff 的 PR", "看 Geoff 的 PR"),
        ]
        for (input, expected) in cases {
            let result = SoundAlikeMatcher.apply(index: index, to: input)
            #expect(result.text == expected, "Input '\(input)' expected '\(expected)' got '\(result.text)'")
        }
    }

    @Test("Cross-feature pipeline: TextCleanup + SoundAlike + SmartSpacing")
    func crossFeaturePipelineIntegration() {
        let cleanupConfig = TextCleanupConfiguration.defaults
        let engine = ReplacementCompiler.compile(entries: [
            smart("mandy", "Mandy"),
            smart("geoff", "Geoff"),
            smart("hivemind", "HiveMind"),
            smart("zofiee", "Žofie"),
        ])

        let cleaned = TextCleanupEngine().clean(
            "um ship on Monday for Jeff and hive mind",
            configuration: cleanupConfig
        )
        let (finalText, _) = engine.apply(to: cleaned.text)
        #expect(finalText == "ship on Monday for Geoff and HiveMind")

        // SmartSpacing preserves capitalized §2.2 outputs on mid-sentence continuations.
        let protected = SmartSpacing.protectedLeadingWords(from: engine)
        let (rewrittenZofie, _) = engine.apply(to: "Zofie about it")
        #expect(rewrittenZofie == "Žofie about it")
        let spacedZofie = SmartSpacing.adjust(
            rewrittenZofie,
            in: "ask",
            selection: NSRange(location: 3, length: 0),
            protectedLeadingWords: protected
        )
        #expect(spacedZofie == " Žofie about it")

        let (rewrittenHive, _) = engine.apply(to: "hive mind cache")
        #expect(rewrittenHive == "HiveMind cache")
        let spacedHive = SmartSpacing.adjust(
            rewrittenHive,
            in: "check",
            selection: NSRange(location: 5, length: 0),
            protectedLeadingWords: protected
        )
        #expect(spacedHive == " HiveMind cache")
    }

    @Test("Tier 1 exact split compounds join ALL-CAPS acronym pieces without exposing standalone ALL-CAPS to Tier 2")
    func allCapsAcronymPiecesInTier1SplitCompounds() {
        let index = SoundAlikeIndex.compile(entries: [
            smart("fastapi", "FastAPI"),
            smart("openai", "OpenAI"),
            smart("graphql", "GraphQL"),
            smart("macos", "macOS"),
            smart("mysql", "MySQL"),
            smart("apy", "Apy"),
            smart("kubectl", "kubectl"),
        ])

        let r1 = SoundAlikeMatcher.apply(index: index, to: "Call fast API and open AI.")
        #expect(r1.text == "Call FastAPI and OpenAI.")
        #expect(r1.replacements == 2)

        let r2 = SoundAlikeMatcher.apply(index: index, to: "Query graph QL on mac OS with my SQL.")
        #expect(r2.text == "Query GraphQL on macOS with MySQL.")
        #expect(r2.replacements == 3)

        // Standalone ALL-CAPS stays untouched.
        let r3 = SoundAlikeMatcher.apply(index: index, to: "We call API and SQL.")
        #expect(r3.text == "We call API and SQL.")
        #expect(r3.replacements == 0)

        // Tier 2 phonetic split still rejects ALL-CAPS pieces.
        let r4 = SoundAlikeMatcher.apply(index: index, to: "Run CUBE CUTTLE now.")
        #expect(r4.text == "Run CUBE CUTTLE now.")
        #expect(r4.replacements == 0)
    }
}

@Test func sentenceCapitalizationIsNotEvidenceForABrand() {
    let index = SoundAlikeIndex.compile(entries: [
        .init(trigger: "fastapi", replacement: "FastAPI"), .init(trigger: "kalman", replacement: "Kalman")
    ])
    for input in ["Fast tap water.", "Try it. Fast tap water.", "Call men today.", "Vast tip."] {
        #expect(SoundAlikeMatcher.apply(index: index, to: input).text == input)
    }
    #expect(SoundAlikeMatcher.apply(index: index, to: "Use fast a p i").text == "Use FastAPI")
}

@Test func splitPronunciationsGeneralizeBeyondOriginalDictionary() {
    let targets = ["PyCharm", "PyTest", "XTools", "Vercel", "FastAPI", "MeetBall", "RiseCream"]
    let index = SoundAlikeIndex.compile(entries: targets.map { .init(trigger: $0.lowercased(), replacement: $0) })
    for (input, expected) in [("pie charm", "PyCharm"), ("pie test", "PyTest"), ("ex tools", "XTools"),
                              ("ver cell", "Vercel"), ("meat ball", "meat ball"), ("rice cream", "rice cream"),
                              ("fast tap", "fast tap"), ("Fast tap", "Fast tap")] {
        let result = SoundAlikeMatcher.apply(index: index, to: input)
        #expect(result.text == expected)
    }
}
