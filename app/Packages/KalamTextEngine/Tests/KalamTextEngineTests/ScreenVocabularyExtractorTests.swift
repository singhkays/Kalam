import Testing
import Foundation
@testable import KalamTextEngine

@Suite("ScreenVocabularyExtractorTests")
struct ScreenVocabularyExtractorTests {
    @Test("Extracts document filename and identifier stem from file URL and percent-encoded path")
    func extractsDocumentFilenameAndStem() {
        let context = ScreenVocabularyExtractor.RawWindowContext(
            documentPathOrURL: "file:///Users/dev/Kalam/app/Kalam/Services/DictationRuntime.swift",
            filename: nil,
            windowTitle: nil,
            visibleTextFragments: []
        )
        let snapshot = ScreenVocabularyExtractor.extract(from: context, generation: 7)
        #expect(snapshot.generation == 7)
        let filenameTerm = snapshot.terms.first { $0.text == "DictationRuntime.swift" }
        #expect(filenameTerm?.kind == .filename)
        let stemTerm = snapshot.terms.first { $0.text == "DictationRuntime" }
        #expect(stemTerm?.kind == .identifier)
        #expect(stemTerm?.splitWords == ["dictation", "runtime"])

        let encoded = ScreenVocabularyExtractor.RawWindowContext(
            documentPathOrURL: "file:///Users/dev/Docs/Kalam%20Spec.md",
            filename: nil,
            windowTitle: nil,
            visibleTextFragments: []
        )
        let encodedSnap = ScreenVocabularyExtractor.extract(from: encoded, generation: 8)
        let encodedFilenameTerm = encodedSnap.terms.first { $0.text == "Kalam Spec.md" }
        #expect(encodedFilenameTerm?.kind == .filename)
    }

    @Test("Ignores generic filenames")
    func ignoresGenericFilenames() {
        for generic in ["Untitled.txt", "index.ts", "README.md", "main.swift", "index.js"] {
            let context = ScreenVocabularyExtractor.RawWindowContext(
                documentPathOrURL: "file:///repo/\(generic)",
                filename: generic,
                windowTitle: nil,
                visibleTextFragments: []
            )
            let snapshot = ScreenVocabularyExtractor.extract(from: context, generation: 1)
            #expect(snapshot.terms.isEmpty, "Expected generic filename \(generic) to be ignored, got \(snapshot.terms)")
        }
    }

    @Test("Extracts filename from AXFilename and window title")
    func extractsFilenameFromAttributeAndTitle() {
        let context = ScreenVocabularyExtractor.RawWindowContext(
            documentPathOrURL: nil,
            filename: "AccessibilityWorker.swift",
            windowTitle: "ScreenVocabularyWorker.swift — Kalam",
            visibleTextFragments: []
        )
        let snapshot = ScreenVocabularyExtractor.extract(from: context, generation: 2)
        let workerFileTerm = snapshot.terms.first { $0.text == "AccessibilityWorker.swift" }
        #expect(workerFileTerm?.kind == .filename)
        let vocabFileTerm = snapshot.terms.first { $0.text == "ScreenVocabularyWorker.swift" }
        #expect(vocabFileTerm?.kind == .filename)
        let kalamTerm = snapshot.terms.first { $0.text == "Kalam" }
        #expect(kalamTerm?.kind == .properNoun)
    }

    @Test("Extracts camelCase, PascalCase, snake_case, and kebab-case identifiers with splitWords")
    func extractsCodeIdentifiers() {
        let context = ScreenVocabularyExtractor.RawWindowContext(
            documentPathOrURL: nil,
            filename: nil,
            windowTitle: nil,
            visibleTextFragments: [
                "Use setVoiceProcessingEnabled inside KalamTextEngine and ASRService with screen_vocabulary and test-engine and kebab-case."
            ]
        )
        let snapshot = ScreenVocabularyExtractor.extract(from: context, generation: 3)
        let byText = Dictionary(uniqueKeysWithValues: snapshot.terms.map { ($0.text, $0) })

        #expect(byText["setVoiceProcessingEnabled"]?.splitWords == ["set", "voice", "processing", "enabled"])
        #expect(byText["KalamTextEngine"]?.splitWords == ["kalam", "text", "engine"])
        #expect(byText["ASRService"]?.splitWords == ["asr", "service"])
        #expect(byText["screen_vocabulary"]?.splitWords == ["screen", "vocabulary"])
        #expect(byText["test-engine"]?.splitWords == ["test", "engine"])
        #expect(byText["kebab-case"]?.splitWords == ["kebab", "case"])
    }

    @Test("Accepts technical acronyms and rejects common stop acronyms")
    func filtersAcronyms() {
        let context = ScreenVocabularyExtractor.RawWindowContext(
            documentPathOrURL: nil,
            filename: nil,
            windowTitle: nil,
            visibleTextFragments: [
                "GRPC LLVM ITN HFP OK NO THE AND CMD ESC RUN SET GET NEW ALL"
            ]
        )
        let texts = Set(ScreenVocabularyExtractor.extract(from: context, generation: 4).terms.map(\.text))
        for expected in ["GRPC", "LLVM", "ITN", "HFP"] {
            #expect(texts.contains(expected), "Missing acronym \(expected) in \(texts)")
        }
        for rejected in ["OK", "NO", "THE", "AND", "CMD", "ESC", "RUN", "SET", "GET", "NEW", "ALL"] {
            #expect(!texts.contains(rejected), "Stop acronym \(rejected) should be rejected")
        }
    }

    @Test("Accepts uncommon proper nouns and rejects ordinary words and UI chrome")
    func filtersProperNounsAndUIChrome() {
        let context = ScreenVocabularyExtractor.RawWindowContext(
            documentPathOrURL: nil,
            filename: nil,
            windowTitle: nil,
            visibleTextFragments: [
                "Kalam Parakeet Supabase Anthropic Zofie Raycast. File Edit View Window Help Settings Cancel Save Open Close Search Inbox Drafts Messages Threads Channels."
            ]
        )
        let texts = Set(ScreenVocabularyExtractor.extract(from: context, generation: 5).terms.map(\.text))
        for expected in ["Kalam", "Supabase", "Anthropic", "Zofie", "Raycast"] {
            #expect(texts.contains(expected), "Missing proper noun \(expected) in \(texts)")
        }
        // Parakeet is a real lowercase dictionary noun ("parakeet"); when it appears only
        // mid-sentence as a bare capitalized word without entity tag it is intentionally
        // kept conservative unless matched as a named entity/identifier/filename.
        for rejected in ["File", "Edit", "View", "Window", "Help", "Settings", "Cancel", "Save", "Open", "Close", "Search", "Inbox", "Drafts", "Messages", "Threads", "Channels"] {
            #expect(!texts.contains(rejected), "UI chrome word \(rejected) should be rejected")
        }
    }

    @Test("Rejects URLs, emails, hex hashes, API keys, JWTs, and long digit runs")
    func rejectsSecretsAndNoise() {
        let context = ScreenVocabularyExtractor.RawWindowContext(
            documentPathOrURL: nil,
            filename: nil,
            windowTitle: nil,
            visibleTextFragments: [
                "https://api.example.com/v1/fooBar alice@acme.io deadbeef0123456789abcdef sk-proj-AbCdEf1234567890 ghp_AbCdEf1234567890 eyJhbGciOiJIUzI1NiJ9 4155550192 KalamCore"
            ]
        )
        let texts = Set(ScreenVocabularyExtractor.extract(from: context, generation: 6).terms.map(\.text))
        #expect(texts.contains("KalamCore"))
        for bad in texts {
            #expect(!bad.contains("example.com"), "URL leaked: \(bad)")
            #expect(!bad.contains("acme.io"), "Email leaked: \(bad)")
            #expect(!bad.contains("deadbeef"), "Hex hash leaked: \(bad)")
            #expect(!bad.hasPrefix("sk-"), "API key leaked: \(bad)")
            #expect(!bad.hasPrefix("ghp_"), "GitHub token leaked: \(bad)")
            #expect(!bad.hasPrefix("eyJ"), "JWT leaked: \(bad)")
            #expect(!bad.contains("4155550192"), "Phone/digits leaked: \(bad)")
        }
    }

    @Test("Ranks filename and identifiers first, deduplicates case-insensitively, and caps at 24 terms")
    func ranksDedupsAndCapsAt24() {
        let manyIdentifiers = (1...35).map { "CustomWidget\($0)Module" }.joined(separator: " ")
        let context = ScreenVocabularyExtractor.RawWindowContext(
            documentPathOrURL: "file:///repo/DictationRuntime.swift",
            filename: nil,
            windowTitle: nil,
            visibleTextFragments: ["dictationruntime \(manyIdentifiers) GRPC Kalam"]
        )
        let snapshot = ScreenVocabularyExtractor.extract(from: context, generation: 9)
        #expect(snapshot.terms.count == ScreenVocabularyExtractor.maxTerms)
        #expect(snapshot.terms.count == 24)
        #expect(snapshot.terms.first?.text == "DictationRuntime.swift")
        #expect(snapshot.terms.contains(where: { $0.text == "DictationRuntime" }))
        let lowercased = snapshot.terms.map { $0.text.lowercased() }
        #expect(Set(lowercased).count == lowercased.count)
    }

    @Test("Handles >16 KB visible text cleanly and derives protectedTerms and protectedLeadingWords")
    func boundedInputAndProtectedSets() {
        let filler = String(repeating: "ordinary prose sentence about writing notes today. ", count: 400)
        let context = ScreenVocabularyExtractor.RawWindowContext(
            documentPathOrURL: "file:///repo/AccessibilityWorker.swift",
            filename: nil,
            windowTitle: nil,
            visibleTextFragments: ["KalamTextEngine GRPC Supabase \(filler) TailSecretIdentifierShouldBeTruncated"]
        )
        let snapshot = ScreenVocabularyExtractor.extract(from: context, generation: 10)
        #expect(!snapshot.isEmpty)
        #expect(snapshot.protectedTerms.contains("kalamtextengine"))
        #expect(snapshot.protectedTerms.contains("grpc"))
        #expect(snapshot.protectedTerms.contains("accessibilityworker"))
        #expect(snapshot.protectedLeadingWords.contains("supabase"))
        #expect(!snapshot.terms.contains(where: { $0.text == "TailSecretIdentifierShouldBeTruncated" }))
    }
}
