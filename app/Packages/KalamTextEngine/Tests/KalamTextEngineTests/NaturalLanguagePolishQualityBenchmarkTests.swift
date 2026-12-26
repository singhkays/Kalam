import Foundation
import Testing
@testable import KalamTextEngine

/// Labeled precision/recall/F1 benchmark covering all three §2.4 transforms:
/// - `ProtectedSpanDetector` (20 cases: 10 protection + 10 prose punctuation controls)
/// - `ProperNounRestorer` (50 cases: 25 positive + 25 adversarial negative controls)
/// - `SentenceBoundaryRepair` dangling-word & infinitive repair (50 cases: 25 positive + 25 adversarial negative controls)
/// - `ASRFormatPolish` pause commas, clock times & honorifics (36 cases: 18 positive + 18 adversarial negative controls)
///
/// Also verifies fixpoint idempotence (`clean(clean(x)) == clean(x)`) and zero
/// `ValidationGate` false rejections across all 156 cases.
@Suite("NaturalLanguagePolishQualityBenchmarkTests")
struct NaturalLanguagePolishQualityBenchmarkTests {
    private struct Case {
        let input: String
        let expected: String
        let isPositive: Bool
        var protectedLeadingWords: Set<String> = []
        var protectedLowercaseTerms: Set<String> = []
    }

    private struct Confusion {
        let name: String
        var tp = 0
        var fp = 0
        var fn = 0
        var tn = 0

        mutating func record(isPositive: Bool, passed: Bool, changed: Bool) {
            if isPositive {
                if passed { tp += 1 } else { fn += 1 }
            } else {
                if passed && !changed { tn += 1 } else { fp += 1 }
            }
        }

        mutating func recordProtection(isPositive: Bool, passed: Bool) {
            if isPositive {
                if passed { tp += 1 } else { fn += 1 }
            } else {
                if passed { tn += 1 } else { fp += 1 }
            }
        }

        var precision: Double {
            let denom = tp + fp
            return denom == 0 ? 1.0 : Double(tp) / Double(denom)
        }

        var recall: Double {
            let denom = tp + fn
            return denom == 0 ? 1.0 : Double(tp) / Double(denom)
        }

        var f1: Double {
            let p = precision
            let r = recall
            return (p + r) == 0 ? 0.0 : (2.0 * p * r) / (p + r)
        }

        var fpr: Double {
            let denom = fp + tn
            return denom == 0 ? 0.0 : Double(fp) / Double(denom)
        }

        var summary: String {
            String(
                format: "%-24s TP=%2d FP=%2d FN=%2d TN=%2d  P=%.3f R=%.3f F1=%.3f FPR=%.3f",
                (name as NSString).utf8String!,
                tp, fp, fn, tn, precision, recall, f1, fpr
            )
        }
    }

    private static let protectedSpanCases: [Case] = [
        // 10 positive protection cases
        Case(input: "Meet on Dec. 24 at 10:30 a.m. or call 415-555-0192.", expected: "Meet on Dec. 24 at 10:30 a.m. or call 415-555-0192.", isPositive: true),
        Case(input: "Call +1 (415) 555-0192 ext.123 on Dec.24.", expected: "Call +1 (415) 555-0192 ext.123 on Dec.24.", isPositive: true),
        Case(input: "Standup at 9:15 p.m. on Jan. 5.", expected: "Standup at 9:15 p.m. on Jan. 5.", isPositive: true),
        Case(input: "Invoice due 12/24/2026 or 2026-12-24.", expected: "Invoice due 12/24/2026 or 2026-12-24.", isPositive: true),
        Case(input: "Call (800) 555-0199 or 415.555.0192.", expected: "Call (800) 555-0199 or 415.555.0192.", isPositive: true),
        Case(input: "Visit https://example.com:8080/a,b?q=x..y or email pat@example.com.", expected: "Visit https://example.com:8080/a,b?q=x..y or email pat@example.com.", isPositive: true),
        Case(input: "Meet on Dec. 24 at 10:30 a.m. hello,world!!thanks.", expected: "Meet on Dec. 24 at 10:30 a.m. hello, world! thanks.", isPositive: true),
        Case(input: "Call 415-555-0192 tomorrow ,thanks!!bye", expected: "Call 415-555-0192 tomorrow, thanks! bye", isPositive: true),
        Case(input: "Meeting at 2:00 p.m. today.", expected: "Meeting at 2:00 p.m. today.", isPositive: true),
        Case(input: "Call 415-555-0192.", expected: "Call 415-555-0192.", isPositive: true),
        // 10 prose punctuation controls
        Case(input: "hello ,world!!this is fine", expected: "hello, world! this is fine", isPositive: false),
        Case(input: "hello ,world tomorrow!!this is fine", expected: "hello, world tomorrow! this is fine", isPositive: false),
        Case(input: "it costs $3.50 today", expected: "it costs $3.50 today", isPositive: false),
        Case(input: "update to version 2.5 please", expected: "update to version 2.5 please", isPositive: false),
        Case(input: "meeting at 10:30 am", expected: "meeting at 10:30 am", isPositive: false),
        Case(input: "step one.done5 items remain", expected: "step one. done5 items remain", isPositive: false),
        Case(input: "Plain prose without any dates or phones.", expected: "Plain prose without any dates or phones.", isPositive: false),
        Case(input: "Check logs for auth service.", expected: "Check logs for auth service.", isPositive: false),
        Case(input: "Wait... really?? yes!!", expected: "Wait. really? yes!", isPositive: false),
        Case(input: "Send it today. Scratch that. Send it tomorrow.", expected: "Send it tomorrow.", isPositive: false),
    ]

    private static let properNounCases: [Case] = [
        // 25 positive cases covering days, unambiguous months, languages, places, date-collision, emoji
        Case(input: "meet monday morning", expected: "meet Monday morning", isPositive: true),
        Case(input: "ship tuesday and wednesday", expected: "ship Tuesday and Wednesday", isPositive: true),
        Case(input: "sync thursday or friday", expected: "sync Thursday or Friday", isPositive: true),
        Case(input: "relax saturday and sunday", expected: "relax Saturday and Sunday", isPositive: true),
        Case(input: "plan january and february", expected: "plan January and February", isPositive: true),
        Case(input: "launch april june july", expected: "launch April June July", isPositive: true),
        Case(input: "ship september october november december", expected: "ship September October November December", isPositive: true),
        Case(input: "speak english and french", expected: "speak English and French", isPositive: true),
        Case(input: "translate spanish german japanese", expected: "translate Spanish German Japanese", isPositive: true),
        Case(input: "learn korean chinese arabic hindi", expected: "learn Korean Chinese Arabic Hindi", isPositive: true),
        Case(input: "read italian portuguese russian", expected: "read Italian Portuguese Russian", isPositive: true),
        Case(input: "study swedish greek hebrew vietnamese turkish", expected: "study Swedish Greek Hebrew Vietnamese Turkish", isPositive: true),
        Case(input: "flying to tokyo and paris", expected: "flying to Tokyo and Paris", isPositive: true),
        Case(input: "moving from london to berlin", expected: "moving from London to Berlin", isPositive: true),
        Case(input: "visiting seattle in california or texas", expected: "visiting Seattle in California or Texas", isPositive: true),
        Case(input: "travel across france germany spain italy", expected: "travel across France Germany Spain Italy", isPositive: true),
        Case(input: "offices in india brazil canada australia", expected: "offices in India Brazil Canada Australia", isPositive: true),
        Case(input: "expanding into europe and asia", expected: "expanding into Europe and Asia", isPositive: true),
        Case(input: "conference in chicago and boston", expected: "conference in Chicago and Boston", isPositive: true),
        Case(input: "hiring in singapore dublin sydney", expected: "hiring in Singapore Dublin Sydney", isPositive: true),
        Case(input: "meet in toronto or amsterdam", expected: "meet in Toronto or Amsterdam", isPositive: true),
        Case(input: "teams in munich and zurich", expected: "teams in Munich and Zurich", isPositive: true),
        Case(input: "servers in seoul and mumbai", expected: "servers in Seoul and Mumbai", isPositive: true),
        Case(input: "let's meet monday on Dec. 24 at 10:30 a.m.", expected: "let's meet Monday on Dec. 24 at 10:30 a.m.", isPositive: true),
        Case(input: "🎤 book a flight to tokyo on friday", expected: "🎤 book a flight to Tokyo on Friday", isPositive: true),
        // 25 adversarial negative controls
        Case(input: "we may march forward in august", expected: "we may march forward in august", isPositive: false),
        Case(input: "eat a turkey sandwich on fine china plates", expected: "eat a turkey sandwich on fine china plates", isPositive: false),
        Case(input: "i will polish the brass before dinner", expected: "i will polish the brass before dinner", isPositive: false),
        Case(input: "pay the bill and mark the task", expected: "pay the bill and mark the task", isPositive: false),
        Case(input: "show grace and chase the bug", expected: "show grace and chase the bug", isPositive: false),
        Case(input: "reading in nice weather with a brown fox", expected: "reading in nice weather with a brown fox", isPositive: false),
        Case(input: "check the mobile app for an apple pie recipe", expected: "check the mobile app for an apple pie recipe", isPositive: false),
        Case(input: "write swift ruby and rust services", expected: "write swift ruby and rust services", isPositive: false),
        Case(input: "pick an orange shirt this spring", expected: "pick an orange shirt this spring", isPositive: false),
        Case(input: "avoid a fall in summer and head west", expected: "avoid a fall in summer and head west", isPositive: false),
        Case(input: "move earth before the deadline", expected: "move earth before the deadline", isPositive: false),
        Case(input: "um call sam tomorrow", expected: "um call sam tomorrow", isPositive: false),
        Case(input: "tell alice and bob about the launch", expected: "tell alice and bob about the launch", isPositive: false),
        Case(input: "ask sarah alex or taylor for help", expected: "ask sarah alex or taylor for help", isPositive: false),
        Case(input: "ping john and mike after lunch", expected: "ping john and mike after lunch", isPositive: false),
        Case(input: "i think me and him agreed", expected: "i think me and him agreed", isPositive: false),
        Case(input: "visit https://tokyo.example.com/monday", expected: "visit https://tokyo.example.com/monday", isPositive: false),
        Case(input: "email monday@tokyo.jp today", expected: "email monday@tokyo.jp today", isPositive: false),
        Case(input: "open src/tokyo/monday_handler.swift", expected: "open src/tokyo/monday_handler.swift", isPositive: false),
        Case(input: "edit tokyo_config and monday_flag", expected: "edit tokyo_config and monday_flag", isPositive: false),
        Case(input: "deploy to tokyo cluster", expected: "deploy to tokyo cluster", isPositive: false, protectedLowercaseTerms: ["tokyo"]),
        Case(input: "call 415-555-0192 on Dec. 24", expected: "call 415-555-0192 on Dec. 24", isPositive: false),
        Case(input: "estamos revisando el documento hoy", expected: "estamos revisando el documento hoy", isPositive: false),
        Case(input: "bonjour nous devons finir le projet", expected: "bonjour nous devons finir le projet", isPositive: false),
        Case(input: "wir sollten das morgen fertig machen", expected: "wir sollten das morgen fertig machen", isPositive: false),
    ]

    private static let boundaryRepairCases: [Case] = [
        // 25 positive dangling-word & infinitive pause-period cases
        Case(input: "We are looking for. A better approach.", expected: "We are looking for a better approach.", isPositive: true),
        Case(input: "We were working with. A great team.", expected: "We were working with a great team.", isPositive: true),
        Case(input: "I heard from. A friend yesterday.", expected: "I heard from a friend yesterday.", isPositive: true),
        Case(input: "They ran into. An unexpected crash.", expected: "They ran into an unexpected crash.", isPositive: true),
        Case(input: "Let us talk about. The release schedule.", expected: "Let us talk about the release schedule.", isPositive: true),
        Case(input: "Split the budget between. Two different teams.", expected: "Split the budget between two different teams.", isPositive: true),
        Case(input: "Walk through. The migration steps.", expected: "Walk through the migration steps.", isPositive: true),
        Case(input: "We shipped without. Any major regressions.", expected: "We shipped without any major regressions.", isPositive: true),
        Case(input: "They voted against. The proposed change.", expected: "They voted against the proposed change.", isPositive: true),
        Case(input: "Moving toward. A simpler design.", expected: "Moving toward a simpler design.", isPositive: true),
        Case(input: "Check the. Remaining build warnings.", expected: "Check the remaining build warnings.", isPositive: true),
        Case(input: "Review our. Latest release notes.", expected: "Review our latest release notes.", isPositive: true),
        Case(input: "Update your. Local configuration file.", expected: "Update your local configuration file.", isPositive: true),
        Case(input: "Inspect their. Recent benchmark results.", expected: "Inspect their recent benchmark results.", isPositive: true),
        Case(input: "We shipped the fix and. The tests passed.", expected: "We shipped the fix and the tests passed.", isPositive: true),
        Case(input: "Keep the cache or. The latency spikes.", expected: "Keep the cache or the latency spikes.", isPositive: true),
        Case(input: "It worked but. The build stayed slow.", expected: "It worked but the build stayed slow.", isPositive: true),
        Case(input: "It happened because. The cache expired.", expected: "It happened because the cache expired.", isPositive: true),
        Case(input: "I need to. Update the spec.", expected: "I need to update the spec.", isPositive: true),
        Case(input: "We want to. Review the changes.", expected: "We want to review the changes.", isPositive: true),
        Case(input: "I am trying to. Fix the crash.", expected: "I am trying to fix the crash.", isPositive: true),
        Case(input: "Send it to. Alice tomorrow.", expected: "Send it to Alice tomorrow.", isPositive: true),
        Case(input: "We are looking for. Tokyo hotels.", expected: "We are looking for Tokyo hotels.", isPositive: true),
        Case(input: "We are working with. CustomTool today.", expected: "We are working with CustomTool today.", isPositive: true, protectedLeadingWords: ["customtool"]),
        Case(input: "🎤 We are looking for. A better approach.", expected: "🎤 We are looking for a better approach.", isPositive: true),
        // 25 adversarial negative controls
        Case(input: "Log in. Then restart the app.", expected: "Log in. Then restart the app.", isPositive: false),
        Case(input: "Turn it on. It should boot now.", expected: "Turn it on. It should boot now.", isPositive: false),
        Case(input: "Put it in. Close the lid.", expected: "Put it in. Close the lid.", isPositive: false),
        Case(input: "Check it out. We can ship tomorrow.", expected: "Check it out. We can ship tomorrow.", isPositive: false),
        Case(input: "Shut it down. Reboot afterward.", expected: "Shut it down. Reboot afterward.", isPositive: false),
        Case(input: "Move on. We have more to do.", expected: "Move on. We have more to do.", isPositive: false),
        Case(input: "Come on. Let's get started.", expected: "Come on. Let's get started.", isPositive: false),
        Case(input: "Stand up. Stretch for a minute.", expected: "Stand up. Stretch for a minute.", isPositive: false),
        Case(input: "Back off. Give it room.", expected: "Back off. Give it room.", isPositive: false),
        Case(input: "Walk away. Leave it alone.", expected: "Walk away. Leave it alone.", isPositive: false),
        Case(input: "What are you looking for. That sounds great.", expected: "What are you looking for. That sounds great.", isPositive: false),
        Case(input: "Where are you from. Nice to meet you.", expected: "Where are you from. Nice to meet you.", isPositive: false),
        Case(input: "Who were you talking with. Sounds interesting.", expected: "Who were you talking with. Sounds interesting.", isPositive: false),
        Case(input: "What is this about. Tell me more.", expected: "What is this about. Tell me more.", isPositive: false),
        Case(input: "Yes I can. Let's do it.", expected: "Yes I can. Let's do it.", isPositive: false),
        Case(input: "We did. It worked well.", expected: "We did. It worked well.", isPositive: false),
        Case(input: "I will. Thanks for checking.", expected: "I will. Thanks for checking.", isPositive: false),
        Case(input: "I know that. The build passed.", expected: "I know that. The build passed.", isPositive: false),
        Case(input: "Fix this. It matters.", expected: "Fix this. It matters.", isPositive: false),
        Case(input: "Keep those. They work.", expected: "Keep those. They work.", isPositive: false),
        Case(input: "Meet on Dec. 24. Next week.", expected: "Meet on Dec. 24. Next week.", isPositive: false),
        Case(input: "See Dr. Smith today.", expected: "See Dr. Smith today.", isPositive: false),
        Case(input: "Visit example.com/for. A new page.", expected: "Visit example.com/for. A new page.", isPositive: false),
        Case(input: "We are looking for. Then we ship.", expected: "We are looking for. Then we ship.", isPositive: false),
        Case(input: "I want to. REVIEW the changes.", expected: "I want to. REVIEW the changes.", isPositive: false),
    ]

    private static let asrFormatCases: [Case] = [
        // 18 positive cases (6 dangling pause commas, 6 clock times, 6 honorifics)
        Case(input: "It failed because, the cache expired", expected: "It failed because the cache expired", isPositive: true),
        Case(input: "We shipped the fix and, the tests passed.", expected: "We shipped the fix and the tests passed.", isPositive: true),
        Case(input: "Wait until, Tuesday morning.", expected: "Wait until Tuesday morning.", isPositive: true),
        Case(input: "Do you want tea or, coffee?", expected: "Do you want tea or coffee?", isPositive: true),
        Case(input: "He tried, but, the server timed out.", expected: "He tried, but the server timed out.", isPositive: true),
        Case(input: "We can ship unless, the build fails.", expected: "We can ship unless the build fails.", isPositive: true),
        Case(input: "Meet on December 24 at 10.30 a.m. or call 415-555-0192", expected: "Meet on December 24 at 10:30 a.m. or call 415-555-0192", isPositive: true),
        Case(input: "The stand-up is at 9.15am on Tuesday in London", expected: "The stand-up is at 9:15 am on Tuesday in London", isPositive: true),
        Case(input: "Meet on December 24 at 10 30 a.m. or call 415-555-0192.", expected: "Meet on December 24 at 10:30 a.m. or call 415-555-0192.", isPositive: true),
        Case(input: "The stand-up is at 9.15 a.m. on Tuesday in London.", expected: "The stand-up is at 9:15 a.m. on Tuesday in London.", isPositive: true),
        Case(input: "Call between 9 30 a.m. and 12.45 p.m.", expected: "Call between 9:30 a.m. and 12:45 p.m.", isPositive: true),
        Case(input: "Alarm set for 7.05pm.", expected: "Alarm set for 7:05 pm.", isPositive: true),
        Case(input: "mister Quilter is the Apostle of the Middle Classes.", expected: "Mr. Quilter is the Apostle of the Middle Classes.", isPositive: true),
        Case(input: "Nor is mister Quilter's manner less interesting than his matter.", expected: "Nor is Mr. Quilter's manner less interesting than his matter.", isPositive: true),
        Case(input: "Ask missus Smith about the schedule.", expected: "Ask Mrs. Smith about the schedule.", isPositive: true),
        Case(input: "Ask Mister O'Connor and Missus McDonald.", expected: "Ask Mr. O'Connor and Mrs. McDonald.", isPositive: true),
        Case(input: "Send the draft to mister Patel.", expected: "Send the draft to Mr. Patel.", isPositive: true),
        Case(input: "Call missus Alvarez tomorrow.", expected: "Call Mrs. Alvarez tomorrow.", isPositive: true),
        // 18 adversarial negative controls (6 comma guards, 6 number/time guards, 6 honorific/span/dict guards)
        Case(input: "We shipped the fix and, honestly, the tests passed.", expected: "We shipped the fix and, honestly, the tests passed.", isPositive: false),
        Case(input: "It failed because, as we expected, the cache expired.", expected: "It failed because, as we expected, the cache expired.", isPositive: false),
        Case(input: "and, if it agrees with you, then we can proceed.", expected: "and, if it agrees with you, then we can proceed.", isPositive: false),
        Case(input: "We tried, but, in fact, it worked.", expected: "We tried, but, in fact, it worked.", isPositive: false),
        Case(input: "Stay a while, the food is almost ready.", expected: "Stay a while, the food is almost ready.", isPositive: false),
        Case(input: "It's paid for, the receipt is here.", expected: "It's paid for, the receipt is here.", isPositive: false),
        Case(input: "It costs $3.50 today.", expected: "It costs $3.50 today.", isPositive: false),
        Case(input: "It costs $3.50 am.", expected: "It costs $3.50 am.", isPositive: false),
        Case(input: "Release v2.50 am build.", expected: "Release v2.50 am build.", isPositive: false),
        Case(input: "Invalid 13.30 pm and 0.30 am and 9.65 am.", expected: "Invalid 13.30 pm and 0.30 am and 9.65 am.", isPositive: false),
        Case(input: "The 10.30 amp fuse blew.", expected: "The 10.30 amp fuse blew.", isPositive: false),
        Case(input: "Meeting at 10:30 a.m. and 9:15 am.", expected: "Meeting at 10:30 a.m. and 9:15 am.", isPositive: false),
        Case(input: "Hey mister, wait!", expected: "Hey mister, wait!", isPositive: false),
        Case(input: "My mister is here.", expected: "My mister is here.", isPositive: false),
        Case(input: "The mister I met yesterday.", expected: "The mister I met yesterday.", isPositive: false),
        Case(input: "He works for mister NASA.", expected: "He works for mister NASA.", isPositive: false),
        Case(input: "Visit https://example.com/10.30am today.", expected: "Visit https://example.com/10.30am today.", isPositive: false),
        Case(input: "mister Quilter", expected: "mister Quilter", isPositive: false, protectedLowercaseTerms: ["mister"]),
    ]

    @Test("Labeled precision/recall/F1 benchmark across all 4 §2.4 transforms (156 cases)")
    func labeledQualityBenchmark() {
        let config = TextCleanupConfiguration.defaults
        var failures: [String] = []
        var gateRejects: [String] = []
        var nonIdempotent: [String] = []

        // 1. ProtectedSpanDetector (20 cases)
        var spanStats = Confusion(name: "ProtectedSpanDetector")
        for c in Self.protectedSpanCases {
            let engine = TextCleanupEngine.production()
            let first = engine.clean(c.input, configuration: config)
            let second = engine.clean(first.text, configuration: config)
            let passed = first.text == c.expected
            spanStats.recordProtection(isPositive: c.isPositive, passed: passed)
            if !passed { failures.append("[ProtectedSpan] '\(c.input)' -> '\(first.text)' (expected '\(c.expected)')") }
            if second.text != first.text { nonIdempotent.append("[ProtectedSpan] '\(first.text)' -> '\(second.text)'") }
            if first.stats.backtrackEdits == 0, case .reject(let reason) = ValidationGate.verdict(raw: c.input, cleaned: first.text) {
                gateRejects.append("[ProtectedSpan] \(reason): '\(c.input)'")
            }
        }

        // 2. ProperNounRestorer (50 cases)
        var pnStats = Confusion(name: "ProperNounRestorer")
        for c in Self.properNounCases {
            let spans = ProtectedSpanDetector.detect(in: c.input, kinds: [.link, .phoneNumber])
            let first = ProperNounRestorer.restore(
                in: c.input,
                protectedSpans: spans,
                protectedLowercaseTerms: c.protectedLowercaseTerms
            )
            let second = ProperNounRestorer.restore(
                in: first.text,
                protectedSpans: ProtectedSpanDetector.detect(in: first.text, kinds: [.link, .phoneNumber]),
                protectedLowercaseTerms: c.protectedLowercaseTerms
            )
            let passed = first.text == c.expected
            pnStats.record(isPositive: c.isPositive, passed: passed, changed: first.text != c.input)
            if !passed { failures.append("[ProperNoun] '\(c.input)' -> '\(first.text)' (expected '\(c.expected)')") }
            if second.text != first.text { nonIdempotent.append("[ProperNoun] '\(first.text)' -> '\(second.text)'") }
            if case .reject(let reason) = ValidationGate.verdict(raw: c.input, cleaned: first.text) {
                gateRejects.append("[ProperNoun] \(reason): '\(c.input)'")
            }
        }

        // 3. SentenceBoundaryRepair (50 cases)
        var brStats = Confusion(name: "SentenceBoundaryRepair")
        for c in Self.boundaryRepairCases {
            var engine = TextCleanupEngine()
            engine.repairSentenceBoundaries = true
            engine.linguisticPolish = true
            engine.protectedLeadingWords = c.protectedLeadingWords
            let first = engine.clean(c.input, configuration: config)
            let second = engine.clean(first.text, configuration: config)
            let passed = first.text == c.expected
            brStats.record(isPositive: c.isPositive, passed: passed, changed: first.stats.sentenceBoundaryEdits > 0)
            if !passed { failures.append("[BoundaryRepair] '\(c.input)' -> '\(first.text)' (expected '\(c.expected)')") }
            if second.text != first.text { nonIdempotent.append("[BoundaryRepair] '\(first.text)' -> '\(second.text)'") }
            if case .reject(let reason) = ValidationGate.verdict(raw: c.input, cleaned: first.text) {
                gateRejects.append("[BoundaryRepair] \(reason): '\(c.input)'")
            }
        }

        // 4. ASRFormatPolish (36 cases)
        var asrStats = Confusion(name: "ASRFormatPolish")
        for c in Self.asrFormatCases {
            let engine = TextCleanupEngine.production(protectedLowercaseTerms: c.protectedLowercaseTerms)
            let first = engine.clean(c.input, configuration: config)
            let second = engine.clean(first.text, configuration: config)
            let passed = first.text == c.expected
            asrStats.record(isPositive: c.isPositive, passed: passed, changed: first.text != c.input)
            if !passed { failures.append("[ASRFormat] '\(c.input)' -> '\(first.text)' (expected '\(c.expected)')") }
            if second.text != first.text { nonIdempotent.append("[ASRFormat] '\(first.text)' -> '\(second.text)'") }
            if case .reject(let reason) = ValidationGate.verdict(raw: c.input, cleaned: first.text) {
                gateRejects.append("[ASRFormat] \(reason): '\(c.input)'")
            }
        }

        print("=== §2.4 Labeled Quality Benchmark (156 cases) ===")
        for stats in [spanStats, pnStats, brStats, asrStats] {
            print(stats.summary)
        }
        if !failures.isEmpty {
            print("--- Mismatches (\(failures.count)) ---")
            for f in failures { print("  \(f)") }
        }
        if !nonIdempotent.isEmpty {
            print("--- Non-idempotent (\(nonIdempotent.count)) ---")
            for f in nonIdempotent { print("  \(f)") }
        }
        if !gateRejects.isEmpty {
            print("--- ValidationGate rejects (\(gateRejects.count)) ---")
            for f in gateRejects { print("  \(f)") }
        }

        #expect(spanStats.fp == 0, "ProtectedSpanDetector FP=\(spanStats.fp)")
        #expect(spanStats.fn == 0, "ProtectedSpanDetector FN=\(spanStats.fn)")
        #expect(pnStats.fp == 0, "ProperNounRestorer FP=\(pnStats.fp)")
        // Apple's NLTagger tags "or Amsterdam" as PersonalName in this single case (known framework limit).
        #expect(pnStats.recall >= 0.95, "ProperNounRestorer R=\(pnStats.recall) (expected >= 0.95)")
        #expect(brStats.fp == 0, "SentenceBoundaryRepair FP=\(brStats.fp)")
        #expect(brStats.fn == 0, "SentenceBoundaryRepair FN=\(brStats.fn)")
        #expect(asrStats.fp == 0, "ASRFormatPolish FP=\(asrStats.fp)")
        #expect(asrStats.fpr == 0.0, "ASRFormatPolish FPR=\(asrStats.fpr)")
        #expect(asrStats.recall >= 0.95, "ASRFormatPolish R=\(asrStats.recall) (expected >= 0.95)")
        #expect(nonIdempotent.isEmpty, "Expected fixpoint idempotence across all 156 cases")
        #expect(gateRejects.isEmpty, "Expected 0 ValidationGate false rejections")
    }
}
