import Foundation
import Testing
@testable import KalamTextEngine

/// Adversarial tough-case recall (30 cases) and false-positive trap (25 cases)
/// benchmark for §2.2 sound-alike & split-compound dictionary matching.
@Suite("SoundAlikeBenchmarkTests")
struct SoundAlikeBenchmarkTests {
    private static func smart(_ trigger: String, _ replacement: String) -> DictionaryEntry {
        DictionaryEntry(trigger: trigger, replacement: replacement, caseInsensitive: true, preserveCase: true)
    }

    private struct RecallCase {
        let category: String
        let name: String
        let input: String
        let expected: String
        let entries: [DictionaryEntry]
    }

    private struct TrapCase {
        let category: String
        let name: String
        let input: String
        let entries: [DictionaryEntry]
    }

    private static let recallCases: [RecallCase] = [
        // 1. Combining & Stroked Diacritics + Sentence-Start Tier 1 (7 cases)
        // Non-matching alias triggers ensure Phase 2 SoundAlikeMatcher is exercised (not Phase 1 exact regex).
        RecallCase(
            category: "diacritics", name: "zofie-mid",
            input: "I spoke with Zofie today.",
            expected: "I spoke with Žofie today.",
            entries: [smart("zofiee", "Žofie")]
        ),
        RecallCase(
            category: "diacritics", name: "zofie-sentence-start",
            input: "Zofie called earlier.",
            expected: "Žofie called earlier.",
            entries: [smart("zofiee", "Žofie")]
        ),
        RecallCase(
            category: "diacritics", name: "lukasz-mid",
            input: "Ask Lukasz to review.",
            expected: "Ask Łukasz to review.",
            entries: [smart("lukaszx", "Łukasz")]
        ),
        RecallCase(
            category: "diacritics", name: "lukasz-sentence-start",
            input: "Lukasz pushed the fix.",
            expected: "Łukasz pushed the fix.",
            entries: [smart("lukaszx", "Łukasz")]
        ),
        RecallCase(
            category: "diacritics", name: "soren-dvorak",
            input: "Tell Soren about Dvorak.",
            expected: "Tell Søren about Dvořák.",
            entries: [smart("sorenx", "Søren"), smart("dvorakx", "Dvořák")]
        ),
        RecallCase(
            category: "diacritics", name: "gundogan-chloe",
            input: "Ping Gundogan and Chloe.",
            expected: "Ping Gündoğan and Chloé.",
            entries: [smart("gundoganx", "Gündoğan"), smart("chloex", "Chloé")]
        ),
        RecallCase(
            category: "diacritics", name: "francois-strasse",
            input: "Meet Francois at Strasse.",
            expected: "Meet François at Straße.",
            entries: [smart("francoisx", "François"), smart("strassex", "Straße")]
        ),

        // 2. Tricky Phonetic Proper Nouns (10 cases)
        RecallCase(
            category: "phonetic", name: "stacy-jeff",
            input: "I met Stacy and Jeff.",
            expected: "I met Stacey and Geoff.",
            entries: [smart("stacey", "Stacey"), smart("geoff", "Geoff")]
        ),
        RecallCase(
            category: "phonetic", name: "megan-ragav-gh",
            input: "Ask Megan and Ragav.",
            expected: "Ask Meghan and Raghav.",
            entries: [smart("meghan", "Meghan"), smart("raghav", "Raghav")]
        ),
        RecallCase(
            category: "phonetic", name: "callum-kalam-double",
            input: "We tested Callum on macOS.",
            expected: "We tested Kalam on macOS.",
            entries: [smart("kalam", "Kalam")]
        ),
        RecallCase(
            category: "phonetic", name: "catherine-stephen",
            input: "Tell Catherine and Stephen.",
            expected: "Tell Katherine and Steven.",
            entries: [smart("katherine", "Katherine"), smart("steven", "Steven")]
        ),
        RecallCase(
            category: "phonetic", name: "zachary-derrick-rachel",
            input: "Ping Zachary, Derrick, and Rachel.",
            expected: "Ping Zackary, Derek, and Rachael.",
            entries: [smart("zackary", "Zackary"), smart("derek", "Derek"), smart("rachael", "Rachael")]
        ),
        RecallCase(
            category: "phonetic", name: "caitlin-nikel",
            input: "Invite Caitlin and Nikel.",
            expected: "Invite Kaitlyn and Nikhil.",
            entries: [smart("kaitlyn", "Kaitlyn"), smart("nikhil", "Nikhil")]
        ),
        RecallCase(
            category: "phonetic", name: "kris-shaun",
            input: "Ask Kris and Shaun.",
            expected: "Ask Chris and Shawn.",
            entries: [smart("chris", "Chris"), smart("shawn", "Shawn")]
        ),
        RecallCase(
            category: "phonetic", name: "dr-jeff-jons",
            input: "Call Dr. Jeff about Jon’s PR.",
            expected: "Call Dr. Geoff about John’s PR.",
            entries: [smart("geoff", "Geoff"), smart("john", "John")]
        ),
        RecallCase(
            category: "phonetic", name: "bryan-jocelyn",
            input: "Meet Bryan and Jocelyn.",
            expected: "Meet Brian and Joselyn.",
            entries: [smart("brian", "Brian"), smart("joselyn", "Joselyn")]
        ),
        RecallCase(
            category: "phonetic", name: "filip-genifer",
            input: "Ask Filip about Genifer.",
            expected: "Ask Phillip about Jennifer.",
            entries: [smart("phillip", "Phillip"), smart("jennifer", "Jennifer")]
        ),

        // 3. 2-3 Word Split Compounds (9 cases)
        RecallCase(
            category: "split-compound", name: "hive-mind",
            input: "Deploy hive mind now.",
            expected: "Deploy HiveMind now.",
            entries: [smart("hivemind", "HiveMind")]
        ),
        RecallCase(
            category: "split-compound", name: "cube-cuttle",
            input: "Run cube cuttle get pods.",
            expected: "Run kubectl get pods.",
            entries: [smart("kubectl", "kubectl")]
        ),
        RecallCase(
            category: "split-compound", name: "cube-cuddle",
            input: "Try cube cuddle logs.",
            expected: "Try kubectl logs.",
            entries: [smart("kubectl", "kubectl")]
        ),
        RecallCase(
            category: "split-compound", name: "pie-torch",
            input: "Train with pie torch.",
            expected: "Train with PyTorch.",
            entries: [smart("pytorch", "PyTorch")]
        ),
        RecallCase(
            category: "split-compound", name: "verse-cell",
            input: "Ship to verse cell.",
            expected: "Ship to Vercel.",
            entries: [smart("vercel", "Vercel")]
        ),
        RecallCase(
            category: "split-compound", name: "ex-code",
            input: "Open ex code first.",
            expected: "Open Xcode first.",
            entries: [smart("xcode", "Xcode")]
        ),
        RecallCase(
            category: "split-compound", name: "graphql-openai",
            input: "Query graph q l and open a i.",
            expected: "Query GraphQL and OpenAI.",
            entries: [smart("graphql", "GraphQL"), smart("openai", "OpenAI")]
        ),
        RecallCase(
            category: "split-compound", name: "macos-tailwind-raycast",
            input: "Build on mac o s with tail wind and ray cast.",
            expected: "Build on macOS with Tailwind and Raycast.",
            entries: [smart("macos", "macOS"), smart("tailwind", "Tailwind"), smart("raycast", "Raycast")]
        ),
        RecallCase(
            category: "split-compound", name: "cloudflare-typescript-antigravity",
            input: "Use cloud flare, type script, and anti gravity.",
            expected: "Use Cloudflare, TypeScript, and Antigravity.",
            entries: [smart("cloudflare", "Cloudflare"), smart("typescript", "TypeScript"), smart("antigravity", "Antigravity")]
        ),

        // 4. 4-Word Spoken Acronyms (Tier 1 exact join, 4 cases)
        RecallCase(
            category: "split-4", name: "fast-api",
            input: "Call fast a p i endpoint.",
            expected: "Call FastAPI endpoint.",
            entries: [smart("fastapi", "FastAPI")]
        ),
        RecallCase(
            category: "split-4", name: "postgresql",
            input: "Connect to post gres q l.",
            expected: "Connect to PostgreSQL.",
            entries: [smart("postgresql", "PostgreSQL")]
        ),
        RecallCase(
            category: "split-4", name: "mysql",
            input: "Migrate from my s q l.",
            expected: "Migrate from MySQL.",
            entries: [smart("mysql", "MySQL")]
        ),
        RecallCase(
            category: "split-4", name: "grpc",
            input: "Stream over g r p c.",
            expected: "Stream over gRPC.",
            entries: [smart("grpc", "gRPC")]
        ),
    ]

    private static let crowdedDictionary: [DictionaryEntry] = [
        smart("julie", "Julie"), smart("jane", "Jane"), smart("mandy", "Mandy"),
        smart("freddy", "Freddy"), smart("landon", "Landon"), smart("john", "John"),
        smart("geoff", "Geoff"), smart("stacey", "Stacey"), smart("kalam", "Kalam"),
        smart("pete", "Pete"), smart("park", "Park"), smart("tan", "Tan"),
        smart("kerry", "Kerry"), smart("zara", "Zara"), smart("anna", "Anna"),
        smart("tom", "Tom"), smart("don", "Don"), smart("phil", "Phil"),
        smart("hivemind", "HiveMind"), smart("kubectl", "kubectl"),
        smart("vercel", "Vercel"), smart("xcode", "Xcode"),
        smart("fastapi", "FastAPI"), smart("postgresql", "PostgreSQL"),
        smart("mysql", "MySQL"), smart("grpc", "gRPC"),
        smart("zofiee", "Žofie"), smart("lukaszx", "Łukasz"), smart("sorenx", "Søren"),
        smart("parris", "Parris"), smart("chyna", "Chyna"),
    ]

    private static let trapCases: [TrapCase] = [
        // Calendar traps (6)
        TrapCase(category: "calendar", name: "july-vs-julie", input: "Let's ship in July.", entries: crowdedDictionary),
        TrapCase(category: "calendar", name: "june-vs-jane", input: "Meet us in June.", entries: crowdedDictionary),
        TrapCase(category: "calendar", name: "monday-vs-mandy", input: "See you on Monday.", entries: crowdedDictionary),
        TrapCase(category: "calendar", name: "friday-vs-freddy", input: "Deploy on Friday.", entries: crowdedDictionary),
        TrapCase(category: "calendar", name: "jan-vs-john", input: "Deadline is Jan third.", entries: crowdedDictionary),
        TrapCase(category: "calendar", name: "march-april", input: "We met in March and April.", entries: crowdedDictionary),

        // Place & org traps (5)
        TrapCase(category: "entity", name: "london-vs-landon", input: "I flew to London yesterday.", entries: crowdedDictionary),
        TrapCase(category: "entity", name: "paris-tokyo", input: "Office in Paris and Tokyo.", entries: crowdedDictionary),
        TrapCase(category: "entity", name: "apple-google", input: "Shipped with Apple and Google.", entries: crowdedDictionary),
        TrapCase(category: "entity", name: "austin-boston", input: "Conference in Austin and Boston.", entries: crowdedDictionary),
        TrapCase(category: "entity", name: "china-france", input: "Team in China and France.", entries: crowdedDictionary),

        // Distinct-vowel / distinct-consonant proper-noun traps (7)
        TrapCase(category: "proper-noun", name: "joan-vs-john", input: "I met Joan at the cafe.", entries: crowdedDictionary),
        TrapCase(category: "proper-noun", name: "jean-vs-john", input: "I spoke with Jean earlier.", entries: crowdedDictionary),
        TrapCase(category: "proper-noun", name: "beth-mark", input: "I emailed Beth and Mark.", entries: crowdedDictionary),
        TrapCase(category: "proper-noun", name: "dan-gary-sara", input: "Ask Dan, Gary, and Sara.", entries: crowdedDictionary),
        TrapCase(category: "proper-noun", name: "tim-paul-hannah", input: "Tell Tim, Paul, and Hannah.", entries: crowdedDictionary),
        TrapCase(category: "proper-noun", name: "geoffrey-vs-geoff", input: "I met Geoffrey yesterday.", entries: crowdedDictionary),
        TrapCase(category: "proper-noun", name: "sentence-start-ascii", input: "Jeff went home. Stacy called.", entries: crowdedDictionary),

        // Lowercase prose, URL, path, identifier, boundary, and ambiguity traps (7)
        TrapCase(category: "protection", name: "lowercase-prose", input: "jeff, stacy, and callum went to the park on monday in july.", entries: crowdedDictionary),
        TrapCase(category: "protection", name: "url-email", input: "Visit https://example.com/Jeff/hive mind or mail Jeff@example.com", entries: crowdedDictionary),
        TrapCase(category: "protection", name: "path-dot-kebab", input: "Edit /Users/Jeff/kubectl and open Jeff.swift or hive-mind", entries: crowdedDictionary),
        TrapCase(category: "protection", name: "snake-camel-allcaps", input: "Refactor jeff_smith and HiveMindConfig with API v2", entries: crowdedDictionary),
        TrapCase(category: "protection", name: "punctuation-newline-breaks", input: "Check hive, mind and cube\ncuttle and fast, a p i", entries: crowdedDictionary),
        TrapCase(category: "ambiguity", name: "ambiguous-single", input: "I met Stacy", entries: [smart("stacey", "Stacey"), smart("stacie", "Stacie")]),
        TrapCase(category: "ambiguity", name: "ambiguous-split3", input: "Run foo bar baz", entries: [smart("foobar", "FooBar"), smart("foobarbaz", "FooBarBaz"), smart("foobarbáz", "FooBarBáz")]),
    ]

    @Test("Adversarial 55-case benchmark: 30/30 tough recall, 0/25 false positives, <1 ms median latency")
    func adversarialToughCaseBenchmark() {
        let clock = ContinuousClock()
        var recallHits = 0
        var recallMisses: [String] = []
        var falsePositives = 0
        var firedTraps: [String] = []
        var durationsMs: [Double] = []
        durationsMs.reserveCapacity(Self.recallCases.count + Self.trapCases.count)

        let crowdedIndex = SoundAlikeIndex.compile(entries: Self.crowdedDictionary)

        for c in Self.recallCases {
            let index = SoundAlikeIndex.compile(entries: c.entries)
            let start = clock.now
            let result = SoundAlikeMatcher.apply(index: index, to: c.input)
            let elapsed = start.duration(to: clock.now)
            let ms = Double(elapsed.components.seconds) * 1_000.0 + Double(elapsed.components.attoseconds) / 1e15
            durationsMs.append(ms)

            if result.text == c.expected {
                recallHits += 1
            } else {
                recallMisses.append("[\(c.category)] \(c.name): got '\(result.text)' expected '\(c.expected)'")
            }
        }

        for t in Self.trapCases {
            let index = (t.category == "ambiguity") ? SoundAlikeIndex.compile(entries: t.entries) : crowdedIndex
            let start = clock.now
            let result = SoundAlikeMatcher.apply(index: index, to: t.input)
            let elapsed = start.duration(to: clock.now)
            let ms = Double(elapsed.components.seconds) * 1_000.0 + Double(elapsed.components.attoseconds) / 1e15
            durationsMs.append(ms)

            if result.text == t.input && result.replacements == 0 {
                // Clean pass
            } else {
                falsePositives += 1
                firedTraps.append("[\(t.category)] \(t.name): '\(t.input)' -> '\(result.text)'")
            }
        }

        let sortedMs = durationsMs.sorted()
        let medianMs = sortedMs[sortedMs.count / 2]
        let meanMs = sortedMs.reduce(0, +) / Double(sortedMs.count)

        print("BENCHMARK_SCORECARD recall=\(recallHits)/\(Self.recallCases.count) fp=\(falsePositives)/\(Self.trapCases.count) medianMs=\(String(format: "%.3f", medianMs)) meanMs=\(String(format: "%.3f", meanMs))")
        if !recallMisses.isEmpty {
            print("RECALL_MISSES (\(recallMisses.count)):")
            for m in recallMisses { print("  - \(m)") }
        }
        if !firedTraps.isEmpty {
            print("FALSE_POSITIVES (\(firedTraps.count)):")
            for f in firedTraps { print("  - \(f)") }
        }

        #expect(recallHits == Self.recallCases.count, "Recall misses:\n\(recallMisses.joined(separator: "\n"))")
        #expect(falsePositives == 0, "False positives:\n\(firedTraps.joined(separator: "\n"))")
        #expect(medianMs < 1.0, "Median latency \(medianMs) ms exceeded 1.0 ms")
    }

    @Test("Fixpoint idempotence: pass 2 produces 0 edits and identical UTF-8 across all 55 benchmark cases")
    func benchmarkFixpointIdempotence() {
        let crowdedIndex = SoundAlikeIndex.compile(entries: Self.crowdedDictionary)
        let crowdedEngine = ReplacementCompiler.compile(entries: Self.crowdedDictionary)

        for c in Self.recallCases {
            let index = SoundAlikeIndex.compile(entries: c.entries)
            let pass1 = SoundAlikeMatcher.apply(index: index, to: c.input)
            let pass2 = SoundAlikeMatcher.apply(index: index, to: pass1.text)
            #expect(Array(pass2.text.utf8) == Array(pass1.text.utf8), "Matcher not idempotent for \(c.name)")
            #expect(pass2.replacements == 0, "Matcher pass 2 edited \(c.name): \(pass2.replacements)")

            let engine = ReplacementCompiler.compile(entries: c.entries)
            let e1 = engine.apply(to: c.input)
            let e2 = engine.apply(to: e1.0)
            #expect(Array(e2.0.utf8) == Array(e1.0.utf8), "Engine not idempotent for \(c.name)")
        }

        for t in Self.trapCases {
            let isAmbig = (t.category == "ambiguity")
            let index = isAmbig ? SoundAlikeIndex.compile(entries: t.entries) : crowdedIndex
            let pass1 = SoundAlikeMatcher.apply(index: index, to: t.input)
            let pass2 = SoundAlikeMatcher.apply(index: index, to: pass1.text)
            #expect(Array(pass2.text.utf8) == Array(pass1.text.utf8), "Matcher not idempotent for trap \(t.name)")
            #expect(pass2.replacements == 0, "Matcher pass 2 edited trap \(t.name): \(pass2.replacements)")

            let engine = isAmbig ? ReplacementCompiler.compile(entries: t.entries) : crowdedEngine
            let e1 = engine.apply(to: t.input)
            let e2 = engine.apply(to: e1.0)
            #expect(Array(e2.0.utf8) == Array(e1.0.utf8), "Engine not idempotent for trap \(t.name)")
        }
    }
}
