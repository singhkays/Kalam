import Foundation
import Testing
@testable import KalamTextEngine

private func makeMinimalRuntimeConfig(useItn: Bool = true) -> CleanupV3Config {
    let pair = CleanupV3PairReadout(
        weight: Array(repeating: Array(repeating: Float(0), count: 131), count: 9),
        bias: Array(repeating: Float(0), count: 9)
    )
    let decode = CleanupV3Decode(
        keepBias: 0.0,
        minSpanProb: 0.5,
        minPunctEditProb: 0.5,
        minNonseamPunctEditProb: 0.85,
        minCaseEditProb: 0.5,
        deleteOpeners: false,
        useItn: useItn
    )
    return CleanupV3Config(
        schemaVersion: 3,
        maxSeqLen: 64,
        expectedFoldedMatmuls: 0,
        actionCRF: .zeros(size: 15),
        punctPair: pair,
        prefixTokens: false,
        decode: decode,
        decodeByAsr: [:]
    )
}

@Test func wave3HexRespectsFeatures() throws {
    var config = makeMinimalRuntimeConfig()
    config.punctPair.bias[3] = 20
    let atoms = CleanupV3Atoms("um send it")
    for state in [3, 7] {
        var logits = Array(repeating: CleanupV3Logits(), count: 3)
        logits[0].action[state] = 30
        logits[1].action[0] = 30
        logits[2].action[0] = 30
        let result = try CleanupV3Decoder.decode(atoms: atoms, logits: logits, config: config, asr: .parakeet,
            protectedTerms: .init(), features: .init(removeFillers: state != 3, backtrack: state != 7, punctuation: false))
        #expect(result.rendered == "um send it")
        #expect(result.states == [0,0,0])
    }
}

@Test func atomsKeepOpaqueURLsAndEmailsWhole() {
    let atoms = CleanupV3Atoms("  Visit https://example.com/a or mail jane@example.com --flag")
    #expect(atoms.leading == "  ")
    #expect(atoms.items.map(\.core) == ["Visit", "https://example.com/a", "or", "mail", "jane@example.com", "--flag"])
}

@Test func atomsSplitCJKAndDashes() {
    let atoms = CleanupV3Atoms("hello—world 你好")
    #expect(atoms.items.map(\.core) == ["hello", "world", "你", "好"])
    #expect(atoms.items[0].trailingSep == "—")
}

@Test func decoderKeepsAnOpeningSubjectWithAdverbialRather() throws {
    // Force the tagger's observed repair decision. The last word of the
    // proposed deletion was labelled as the correction cue.
    let config = makeMinimalRuntimeConfig()
    for (input, labels, expected) in [
        ("Once, I rather enjoyed painting", [11, 12, 13], "Once, I rather enjoyed painting"),
        ("We rather liked it", [11, 13], "We rather liked it"),
        ("Still, I’d rather stay home", [11, 12, 13], "Still, I’d rather stay home"),
        ("Blue, or rather green", [11, 13, 14], "Green"),
        ("Tuesday, I mean Wednesday", [11, 13, 14], "Wednesday"),
        ("Once, I rather once, I rather enjoyed painting", [11, 12, 13], "Once, I rather enjoyed painting"),
    ] {
        let atoms = CleanupV3Atoms(input)
        var logits = Array(repeating: CleanupV3Logits(), count: atoms.items.count)
        for i in logits.indices {
            logits[i].action[i < labels.count ? labels[i] : 0] = 30
        }
        let decoded = try CleanupV3Decoder.decode(
            atoms: atoms, logits: logits, config: config, asr: .parakeet,
            protectedTerms: .init(), features: .init(punctuation: false)
        )
        #expect(decoded.rendered == expected)
    }
}

@Test func safetyPreservesOpeningBeforeDirectAddress() {
    for (phrase, expected) in [
        ("Listen, Dr. Patel, we can help", CleanupV3Action.keep),
        ("Please, Maria, come home", .keep),
        ("Um, Dr. Patel, we can help", .deleteFiller),
        ("Well, we can help", .deleteFiller),
        ("Wait, Wait, what happened?", .deleteFiller),
    ] {
        let words = CleanupV3Atoms(phrase).items.map(\.core)
        var actions = Array(repeating: CleanupV3Action.keep, count: words.count)
        actions[0] = .deleteFiller
        let paired = Array(repeating: false, count: words.count)
        _ = CleanupV3Safety.enforce(words: words, actions: &actions, paired: paired, terms: .init([]))
        #expect(actions[0] == expected)
    }
}

@Test func safetyKernelProtectsNegationsQuotativeAndCustomTerms() {
    let words = ["I", "do", "not", "like", "Kalam", "was", "like", "wow"]
    var actions: [CleanupV3Action] = [
        .keep, .keep, .deleteFiller, .keep, .deleteFiller, .keep, .deleteFiller, .keep,
    ]
    let paired = Array(repeating: false, count: words.count)
    let terms = CleanupV3ProtectedTerms(["Kalam"])
    let restored = CleanupV3Safety.enforce(words: words, actions: &actions, paired: paired, terms: terms)
    #expect(restored == 3)
    #expect(actions[2] == .keep)
    #expect(actions[4] == .keep)
    #expect(actions[6] == .keep)
}

@Test func safetyKernelVetoesAllDeleteUtterance() {
    let words = ["hello", "there"]
    var actions: [CleanupV3Action] = [.deleteFiller, .deleteFiller]
    let restored = CleanupV3Safety.enforce(
        words: words,
        actions: &actions,
        paired: [false, false],
        terms: CleanupV3ProtectedTerms()
    )
    #expect(restored == 2)
    #expect(actions.allSatisfy { $0 == .keep })
}

@Test func decoderIgnoresUseItnForStrictSingleITN() throws {
    let config = makeMinimalRuntimeConfig(useItn: true)
    let atoms = CleanupV3Atoms("That costs five dollars and fifty cents.")
    // Strongly tag all words as B_NUMBER/I_NUMBER on the span head while keeping actions as KEEP.
    var logits: [CleanupV3Logits] = []
    for index in atoms.items.indices {
        var entry = CleanupV3Logits()
        entry.action[0] = 10
        entry.span[index == 2 ? 1 : 2] = 10
        logits.append(entry)
    }

    let decoded = try CleanupV3Decoder.decode(
        atoms: atoms,
        logits: logits,
        config: config,
        asr: .parakeet,
        protectedTerms: CleanupV3ProtectedTerms()
    )
    #expect(decoded.rendered == "That costs five dollars and fifty cents.")
}

@Test func cleanTextPreservesBlankLinesAndDefersCompoundVocabulary() throws {
    let config = makeMinimalRuntimeConfig(useItn: false)
    let out = try CleanupV3Pipeline.cleanText(
        "We use swift ui.\n\nSecond line.",
        asr: .parakeet,
        casual: false,
        protectedTerms: ["SwiftUI"],
        deadline: ContinuousClock.now.advanced(by: .seconds(5))
    ) { words, _, _, _ in
        let logits = words.map { _ in
            var entry = CleanupV3Logits()
            entry.action[0] = 10
            return entry
        }
        return (logits, config)
    }
    #expect(out == "We use swift ui.\n\nSecond line.")
}

@Test func englishSentencePolishRepairsDetachedQuestionTail() {
    let input = "Was there anything else from Hex we could learn? with the cleanup or polishing experience."
    let repaired = EnglishSentencePolish.afterHex(input, input: TranscriptInput(text: input))
    #expect(repaired == "Was there anything else from Hex we could learn with the cleanup or polishing experience?")
    // Idempotent
    #expect(EnglishSentencePolish.afterHex(repaired, input: TranscriptInput(text: repaired)) == repaired)

    // Capitalized prepositional tail heals when it has no independent clause.
    let capitalizedTail = "Can we ship? With the new screens."
    #expect(EnglishSentencePolish.afterHex(capitalizedTail, input: TranscriptInput(text: capitalizedTail)) == "Can we ship with the new screens?")

    // Independent follow-up clauses remain separate.
    let independent = "Can we ship? With the new screens we can."
    #expect(EnglishSentencePolish.afterHex(independent, input: TranscriptInput(text: independent)) == independent)
}

@Test func danglingNonseamTerminalAndSentenceStartCasingGuards() throws {
    #expect(CleanupV3Decoder.danglingNonseamTerminal(leftRaw: "the", atSentenceStart: false, rightRaw: "model", clauseHasWh: false))
    #expect(CleanupV3Decoder.danglingNonseamTerminal(leftRaw: "a", atSentenceStart: false, rightRaw: "cat", clauseHasWh: false))
    #expect(CleanupV3Decoder.danglingNonseamTerminal(leftRaw: "A", atSentenceStart: true, rightRaw: "cat", clauseHasWh: false))
    #expect(!CleanupV3Decoder.danglingNonseamTerminal(leftRaw: "A", atSentenceStart: false, rightRaw: "cat", clauseHasWh: false))
    #expect(CleanupV3Decoder.danglingNonseamTerminal(leftRaw: "for", atSentenceStart: false, rightRaw: "is", clauseHasWh: false))
    #expect(!CleanupV3Decoder.danglingNonseamTerminal(leftRaw: "for", atSentenceStart: false, rightRaw: "is", clauseHasWh: true))

    let config = makeMinimalRuntimeConfig(useItn: false)

    // Mid-sentence CAP_FIRST after a comma is suppressed ("So, Let" -> "So, let").
    let midAtoms = CleanupV3Atoms("So, let me check.")
    let midLogits = midAtoms.items.indices.map { index -> CleanupV3Logits in
        var entry = CleanupV3Logits()
        entry.action[0] = 10
        if index == 1 {
            entry.casing[1] = 10 // CAP_FIRST
        }
        return entry
    }
    let midDecoded = try CleanupV3Decoder.decode(
        atoms: midAtoms,
        logits: midLogits,
        config: config,
        asr: .qwen3,
        protectedTerms: CleanupV3ProtectedTerms()
    )
    #expect(midDecoded.rendered == "So, let me check.")

    // Deleting a capitalized opener/filler at sentence start promotes surviving "hello" -> "Hello".
    let startAtoms = CleanupV3Atoms("Um, hello there.")
    let startLogits = startAtoms.items.indices.map { index -> CleanupV3Logits in
        var entry = CleanupV3Logits()
        if index == 0 {
            entry.action[3] = 10 // S_FILLER
        } else {
            entry.action[0] = 10 // KEEP
        }
        return entry
    }
    let startDecoded = try CleanupV3Decoder.decode(
        atoms: startAtoms,
        logits: startLogits,
        config: config,
        asr: .qwen3,
        protectedTerms: CleanupV3ProtectedTerms()
    )
    #expect(startDecoded.rendered == "Hello there.")
}

@Test func budgetMatchesWindowScaling() {
    #expect(CleanupV3Budget.forText("hello world", loaded: false) == .loading)
    #expect(CleanupV3Budget.forText("hello world", loaded: true) == .warm(0.350))
    let longLine = Array(repeating: "word", count: 350).joined(separator: " ")
    #expect(CleanupV3Budget.forText(longLine, loaded: true) == .warm(0.600))
}

@Test func bpeTokenizerRejectsUnsupportedPreTokenizerAndEncodesAddedTokens() throws {
    let json = #"""
    {
      "added_tokens": [
        {"id": 0, "content": "[CLS]"},
        {"id": 1, "content": "[SEP]"},
        {"id": 2, "content": "<asr:parakeet>"}
      ],
      "normalizer": {"type": "NFC"},
      "pre_tokenizer": {"type": "ByteLevel", "add_prefix_space": false, "use_regex": true},
      "model": {
        "type": "BPE",
        "vocab": {"a": 10, "b": 11},
        "merges": []
      }
    }
    """#
    do {
        _ = try BpeTokenizer.fromJSON(json)
        Issue.record("Expected missingByte error for incomplete vocab")
    } catch let error as BpeTokenizer.TokenizerError {
        #expect(error == .missingByte)
    }
}

@Test func listPreferenceControlsBulletEditsIndependentlyOfPunctuation() throws {
    let atoms = CleanupV3Atoms("milk um eggs")
    var config = makeMinimalRuntimeConfig()
    var logits = Array(repeating: CleanupV3Logits(), count: 3)
    for i in logits.indices { logits[i].action[i == 1 ? 3 : 0] = 30 }
    func render(_ edit: Int, lists: Bool) throws -> String {
        config.punctPair.bias = Array(repeating: 0, count: 9)
        config.punctPair.bias[edit] = 30
        return try CleanupV3Decoder.decode(atoms: atoms, logits: logits, config: config, asr: .parakeet,
            protectedTerms: .init(), features: .init(listFormatting: lists)).rendered
    }
    #expect(try render(8, lists: true) == "milk\n- eggs")
    #expect(try render(8, lists: false) == "milk eggs")
    #expect(try render(7, lists: false) == "milk\neggs")
}
