import Testing
import Foundation
@testable import KalamTextEngine

@Test func smartCaseMimicry() {
    let entry = DictionaryEntry(
        trigger: "apple",
        replacement: "orange",
        caseInsensitive: true,
        preserveCase: true
    )

    let engine = ReplacementCompiler.compile(entries: [entry])

    let tests = [
        ("i want an apple", "i want an orange"),
        ("I want an Apple", "I want an Orange"),
        ("I WANT AN APPLE", "I WANT AN ORANGE")
    ]

    for (input, expected) in tests {
        let (out, _) = engine.apply(to: input)
        #expect(out == expected)
    }
}

@Test func literalMatch() {
    let entry = DictionaryEntry(
        trigger: "apple",
        replacement: "ORANGE",
        caseInsensitive: false,
        preserveCase: false
    )

    let engine = ReplacementCompiler.compile(entries: [entry])

    let (out1, _) = engine.apply(to: "i want an apple")
    #expect(out1 == "i want an ORANGE")

    let (out2, _) = engine.apply(to: "I want an Apple")
    #expect(out2 == "I want an Apple")
}

@Test func morphologicalSuffixes() {
    // Suffix matching is unconditional: plurals and possessives always map.
    let entry = DictionaryEntry(
        trigger: "apple",
        replacement: "orange"
    )

    let engine = ReplacementCompiler.compile(entries: [entry])

    #expect(engine.apply(to: "apples").0 == "oranges")
    #expect(engine.apply(to: "apple's").0 == "orange's")
}

@Test func phraseReplacement() {
    let entry = DictionaryEntry(
        trigger: "my addr",
        replacement: "123 Main St",
        caseInsensitive: true,
        preserveCase: true
    )

    let engine = ReplacementCompiler.compile(entries: [entry])

    #expect(engine.apply(to: "send to my addr").0 == "send to 123 Main St")
    #expect(engine.apply(to: "My Addr is here").0 == "123 Main St is here")
}

@Test func wholeWordEnforcement() {
    // Whole-word matching is unconditional: "car" must never match inside "carpet".
    let entry = DictionaryEntry(
        trigger: "car",
        replacement: "truck"
    )

    let engine = ReplacementCompiler.compile(entries: [entry])

    #expect(engine.apply(to: "the car is here").0 == "the truck is here")
    #expect(engine.apply(to: "the carpet is here").0 == "the carpet is here")
}

@Test func mixedCasePreservation() {
    let entry = DictionaryEntry(
        trigger: "ipad",
        replacement: "iPad",
        caseInsensitive: true,
        preserveCase: true
    )
    let engine = ReplacementCompiler.compile(entries: [entry])

    #expect(engine.apply(to: "my ipad").0 == "my iPad")
    #expect(engine.apply(to: "My Ipad").0 == "My iPad")
    #expect(engine.apply(to: "MY IPAD").0 == "MY IPAD")
}

@Test func titleCaseMimicry() {
    let entry = DictionaryEntry(
        trigger: "apple",
        replacement: "Orange",
        caseInsensitive: true,
        preserveCase: true
    )
    let engine = ReplacementCompiler.compile(entries: [entry])

    #expect(engine.apply(to: "my apple").0 == "my orange")
    #expect(engine.apply(to: "My Apple").0 == "My Orange")
}

@Test func liveExampleSuffixes() {
    let entry = DictionaryEntry(
        trigger: "apple",
        replacement: "orange"
    )

    let examples = entry.exampleMatches
    #expect(examples.contains("apple → orange"))
    #expect(examples.contains("apples → oranges"))
    #expect(examples.contains("apple's → orange's"))
    #expect(examples.contains("Apple → Orange"))
}

@Test func legacyDictionaryJSONWithDeadFlagsStillDecodes() throws {
    // Pre-dead dictionary flags removal user_dictionary.json files contain wholeWord/morphological keys.
    // Synthesized Codable ignores unknown keys; old files must keep decoding.
    let legacy = """
    [{"id": "11111111-1111-1111-1111-111111111111", "trigger": "car", "replacement": "truck", "isEnabled": true, "wholeWord": false, "morphological": false, "caseInsensitive": true, "preserveCase": true, "userAdded": true}]
    """
    let entries = try JSONDecoder().decode([DictionaryEntry].self, from: Data(legacy.utf8))
    #expect(entries.count == 1)
    #expect(entries[0].trigger == "car")
    #expect(entries[0].caseInsensitive)
}

@Test func dictionaryEntryIsSendable() {
    // off-main post-processing: TranscriptPostProcessor stores [DictionaryEntry] behind a
    // Sendable struct; pin the conformance so it can't regress silently.
    func assertSendable<T: Sendable>(_ value: T) {}
    assertSendable(DictionaryEntry(trigger: "x", replacement: "y"))
}

@Test func literalTriggersKeepDistinctCaseAndDoNotMatchInflections() {
    let entries = [
        DictionaryEntry(trigger: "US", replacement: "United States", caseInsensitive: false, preserveCase: false),
        DictionaryEntry(trigger: "us", replacement: "our team", caseInsensitive: false, preserveCase: false),
        DictionaryEntry(trigger: "cat", replacement: "lynx", caseInsensitive: false, preserveCase: false)
    ]
    let engine = ReplacementCompiler.compile(entries: entries)
    let (text, count) = engine.apply(to: "US us Us cat cats cat's cat’s cat. 'cat' ‘cat’")
    #expect(text == "United States our team Us lynx cats cat's cat’s lynx. 'lynx' ‘lynx’")
    #expect(count == 6)
    #expect(entries[2].exampleMatches == ["cat → lynx"])
}

@Test(arguments: [false, true], [false, true])
func canonicalTriggerMatchesAcrossEncodings(literal: Bool, phrase: Bool) {
    let composed = "café" + (phrase ? " au lait" : "")
    let decomposed = "cafe\u{301}" + (phrase ? " au lait" : "")
    let prefix = "💡 Nai\u{308}ve:"
    let tail = " — A\u{30A}ngstro\u{308}m caféine."
    for (trigger, match) in [(composed, decomposed), (decomposed, composed)] {
        let entry = DictionaryEntry(
            trigger: trigger, replacement: "bistro",
            caseInsensitive: !literal, preserveCase: !literal
        )
        let engine = ReplacementCompiler.compile(entries: [entry])
        let (out, count) = engine.apply(to: "\(prefix) \(match)\(tail)")
        #expect(Array(out.utf8) == Array("\(prefix) bistro\(tail)".utf8))
        #expect(count == 1)
    }
}

@Test func canonicalLiteralStillRequiresExactCaseAndWholeWord() {
    let entry = DictionaryEntry(
        trigger: "café", replacement: "bistro",
        caseInsensitive: false, preserveCase: false
    )
    let engine = ReplacementCompiler.compile(entries: [entry])
    let input = "CAFE\u{301} cafe\u{301}s cafe\u{301}’s cafe\u{301}"
    let (out, count) = engine.apply(to: input)
    #expect(Array(out.utf8) == Array("CAFE\u{301} cafe\u{301}s cafe\u{301}’s bistro".utf8))
    #expect(count == 1)

    let unmatched = "💡 CAFE\u{301} cafe\u{301}s"
    let (unchanged, unmatchedCount) = engine.apply(to: unmatched)
    #expect(Array(unchanged.utf8) == Array(unmatched.utf8))
    #expect(unmatchedCount == 0)
}

@Test func canonicalSmartMatchesKeepSuffixCaseAndRuleOrdering() {
    let engine = ReplacementCompiler.compile(entries: [
        DictionaryEntry(trigger: "café", replacement: "bistro"),
        DictionaryEntry(trigger: "café au", replacement: "latte"),
        DictionaryEntry(trigger: "café au lait", replacement: "flat white"),
    ])
    let inputs = [
        "café au lait, CAFÉ’s, Cafés and déjà vu",
        "cafe\u{301} au lait, CAFE\u{301}’s, Cafe\u{301}s and déjà vu",
    ]
    for input in inputs {
        let (out, count) = engine.apply(to: input)
        #expect(Array(out.utf8) == Array("flat white, BISTRO’s, Bistros and déjà vu".utf8))
        #expect(count == 3)
    }
}

@Test func indexedEngineMatchesReferenceSemanticsAcrossTwoHundredMixedRules() {
    var entries: [DictionaryEntry] = []
    for i in 0..<190 {
        if i % 3 == 0 {
            entries.append(DictionaryEntry(
                trigger: "termphrase\(i) alpha",
                replacement: "ResolvedPhrase\(i)",
                caseInsensitive: true,
                preserveCase: true
            ))
        } else {
            entries.append(DictionaryEntry(
                trigger: "customword\(i)",
                replacement: "MappedWord\(i)",
                caseInsensitive: i % 2 == 0,
                preserveCase: i % 2 == 0
            ))
        }
    }
    // Add edge-case triggers: punctuation/symbol-leading, contractions, dotted names, accented, chained rules
    entries.append(contentsOf: [
        DictionaryEntry(trigger: "@team", replacement: "Engineering", caseInsensitive: true, preserveCase: false),
        DictionaryEntry(trigger: "#1", replacement: "number one", caseInsensitive: false, preserveCase: false),
        DictionaryEntry(trigger: "don't", replacement: "do not", caseInsensitive: true, preserveCase: true),
        DictionaryEntry(trigger: "Node.js", replacement: "Deno", caseInsensitive: true, preserveCase: false),
        DictionaryEntry(trigger: "café", replacement: "bistro", caseInsensitive: true, preserveCase: true),
        DictionaryEntry(trigger: "chainstarter1", replacement: "chainmid", caseInsensitive: true, preserveCase: false),
        DictionaryEntry(trigger: "chainmid", replacement: "chainfinal", caseInsensitive: true, preserveCase: false),
    ])

    let engine = ReplacementCompiler.compile(entries: entries)
    // Verify indexed multi-hit, inflection, non-word-leading, NFD accent, and chained rules all resolve accurately
    let hitInput = "Ping @team for #1 priority: don't deploy Node.js without cafe\u{301}s, customword4s, customword10's, and Termphrase6 Alpha; also chainstarter1!"
    let (out, count) = engine.apply(to: hitInput)
    #expect(out == "Ping Engineering for number one priority: do not deploy Deno without bistros, MappedWord4s, MappedWord10's, and ResolvedPhrase6; also chainfinal!")
    #expect(count == 10)

    // Verify exact parity with brute-force unindexed linear evaluation (reordered rule chain too)
    let linearOnly = CompiledReplacementEngine(rules: engine.rules)
    let parity = linearOnly.apply(to: hitInput)
    #expect(out == parity.0)
    #expect(count == parity.1)

    // Verify miss-heavy transcript preserves text untouched with 0 replacements
    let missInput = "basically we need to ship two hundred thirty two units cleanly across every workspace"
    let (missOut, missCount) = engine.apply(to: missInput)
    #expect(missOut == missInput)
    #expect(missCount == 0)
}

@Test func lockedScreenRangeShiftsAfterLiteralEdit() {
    let engine = ReplacementCompiler.compile(entries: [
        DictionaryEntry(trigger: "hi", replacement: "hello there", preserveCase: false),
        DictionaryEntry(trigger: "kieran", replacement: "Kieran", caseInsensitive: true, preserveCase: true)
    ])
    let output = engine.apply(to: "hi Keiran", initialLockedRanges: [NSRange(location: 3, length: 6)])
    #expect(output.0 == "hello there Keiran")
    #expect(output.1 == 1)
}

@Test func punctuationAtTriggerEdges() {
    for token in ["c++", "c#", ".net", "use c++"] {
        let engine = ReplacementCompiler.compile(entries: [
            DictionaryEntry(trigger: token, replacement: "custom", caseInsensitive: false, preserveCase: false)
        ])
        let output = engine.apply(to: "try \(token), not x\(token)y")
        #expect(output.0 == "try custom, not x\(token)y")
        #expect(output.1 == 1)
    }
}

@Test func keepQuestionAndAnswerSeparate() {
    let input = "Where did you go? To the store."
    #expect(EnglishSentencePolish.afterHex(input, input: TranscriptInput(text: input)) == input)
}

@Test func symbolTriggersRespectEitherEdgeWithoutSplittingWords() {
    for (token, negative) in [
        ("c++", ["c++20", "c+++", "xc++", "c++_tool"]),
        ("foo-bar-", ["foo-bar--"]), ("$foo", ["$$foo"]), ("a&", ["a&&"]),
        ("c#", ["c#9", "xc#", "c##"]),
        (".net", ["v2.net", "/Users/k/.net", "host.net", ".network"]),
        ("@team", ["foo@team", "@teammate", "@@team"]),
        ("use c++", ["use c++20", "use c+++", "abuse c++"]),
        ("can", ["can't", "can’t"]), ("foo", ["foo.bar"])
    ] {
        for smart in [false, true] {
            let engine = ReplacementCompiler.compile(entries: [
                .init(trigger: token, replacement: "custom", caseInsensitive: smart, preserveCase: smart)
            ])
            for input in negative { #expect(engine.apply(to: input).0 == input) }
            #expect(engine.apply(to: "(\(token)),").0 == "(custom),")
        }
    }
    let smart = ReplacementCompiler.compile(entries: [.init(trigger: "c++", replacement: "custom")])
    #expect(smart.apply(to: "C++!").0 == "CUSTOM!")
}

@Test func calendarAndLanguageWordsInsideIdentifiersStayLiteral() {
    let input = "monday2 english2 2french january2"
    #expect(ProperNounRestorer.restore(in: input).text == input)
    #expect(ProperNounRestorer.restore(in: "on monday").text == "on Monday")
}
