import Foundation
import KalamTextEngine

@main
@MainActor
struct Probe {
    private static let key = JoinedCandidate.Key(generation: 1, tailRevision: 1)

    static func main() async {
        precondition(NemoTextProcessing.isAvailable, "The probe requires the real NeMo library")
        let suite = "KalamJoinedFormattingProbe-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let argument = CommandLine.arguments.dropFirst().first
        if argument == "--check-ready" {
            await checkReady(defaults: defaults)
            return
        }
        await checkReady(defaults: defaults)
        await checkGuards(defaults: defaults)
        await checkPipeline(defaults: defaults)
        if argument != "--checks" {
            await measure(iterations: max(1, Int(argument ?? "") ?? 20), defaults: defaults)
        }
    }

    private static func snapshot(
        _ defaults: UserDefaults,
        grammar: TextCleanupGrammarMode = .off,
        cleanupEnabled: Bool = true
    ) -> FormattingSnapshot {
        var cleanup = TextCleanupConfiguration.defaults
        cleanup.enabled = cleanupEnabled
        cleanup.grammarMode = grammar
        return FormattingSnapshot(cleanup: cleanup, dictionary: ReplacementCompiler.compile(entries: [
            DictionaryEntry(trigger: "open ai", replacement: "OpenAI", preserveCase: false),
            DictionaryEntry(trigger: "café 東京", replacement: "Café Tokyo", preserveCase: false),
            DictionaryEntry(trigger: "sam", replacement: "Sam Rivera", preserveCase: false)
        ]), defaults: defaults)
    }

    private static func timed(_ text: String, pauseBefore: Int? = nil) -> JoinedInput.Part {
        let timings = text.split(separator: " ").enumerated().map { index, word in
            let pause = pauseBefore.map { index >= $0 } ?? false
            let start = Double(index) * 0.2 + (pause ? 0.9 : 0)
            return TranscriptTiming(piece: " " + word, start: start, end: start + 0.15)
        }
        return (text, timings)
    }

    private static func checkedReady(
        _ input: JoinedInput, snapshot: FormattingSnapshot
    ) async -> JoinedCandidate {
        let candidate = JoinedCandidate(key: key, snapshot: snapshot)
        precondition(candidate.begin(input), "candidate rejected")
        let duration = await candidate.workerMilliseconds()
        precondition(duration != nil, "worker did not run")
        return candidate
    }

    private static func checkReady(defaults: UserDefaults) async {
        let frozen = snapshot(defaults)
        let input = JoinedInput(parts: [timed("check with open"), timed("ai at ten thirty")])
        let candidate = await checkedReady(input, snapshot: frozen)
        guard let output = candidate.take(input, key: key, snapshot: frozen, didValidateSameTail: true) else {
            FileHandle.standardError.write(Data("FAIL: completed validated candidate was unavailable at release\n".utf8))
            exit(1)
        }
        precondition(output.text == "check with OpenAI at 10:30")
        precondition(candidate.take(input, key: key, snapshot: frozen, didValidateSameTail: true) == nil)
    }

    private static func checkGuards(defaults: UserDefaults) async {
        let frozen = snapshot(defaults)
        let input = JoinedInput(parts: [timed("report"), timed("café Tokyo")])
        let changed = JoinedInput(parts: [timed("report"), timed("cafe\u{301} Tokyo")])
        precondition(input.transcript.text == changed.transcript.text)
        let differentlyTimed = JoinedInput(parts: [timed("report"), timed("café Tokyo", pauseBefore: 1)])
        let resegmented = JoinedInput(parts: [timed("report café"), timed("Tokyo")])
        precondition(input.transcript.text == differentlyTimed.transcript.text)
        precondition(input.transcript.text == resegmented.transcript.text)
        let mismatches = [
            (changed, key, frozen, true),
            (differentlyTimed, key, frozen, true),
            (resegmented, key, frozen, true),
            (input, JoinedCandidate.Key(generation: 2, tailRevision: 1), frozen, true),
            (input, JoinedCandidate.Key(generation: 1, tailRevision: 2), frozen, true),
            (input, key, snapshot(defaults), true),
            (input, key, frozen, false)
        ]
        for (final, finalKey, finalSnapshot, validTail) in mismatches {
            let candidate = await checkedReady(input, snapshot: frozen)
            precondition(candidate.take(final, key: finalKey, snapshot: finalSnapshot, didValidateSameTail: validTail) == nil)
        }

        let invalidated = await checkedReady(input, snapshot: frozen)
        invalidated.invalidate()
        precondition(!invalidated.begin(input))
        precondition(invalidated.take(input, key: key, snapshot: frozen, didValidateSameTail: true) == nil)

        // No main actor suspension between scheduling and release: the worker
        // cannot publish before take. A second start must also be refused.
        let early = JoinedCandidate(key: key, snapshot: frozen)
        precondition(early.begin(input))
        precondition(!early.begin(input))
        precondition(early.take(input, key: key, snapshot: frozen, didValidateSameTail: true) == nil)
        let earlyWork = await early.workerMilliseconds()
        precondition(earlyWork == nil)

        // A cancelled release task cannot consume a result that is already ready.
        let ready = await checkedReady(input, snapshot: frozen)
        let cancelledRelease = Task {
            ready.take(input, key: key, snapshot: frozen, didValidateSameTail: true)
        }
        cancelledRelease.cancel()
        let cancelledOutput = await cancelledRelease.value
        precondition(cancelledOutput == nil)

        for mode in [TextCleanupGrammarMode.light, .full] {
            let grammar = JoinedCandidate(key: key, snapshot: snapshot(defaults, grammar: mode))
            precondition(!grammar.begin(input))
        }

        let oversizedInputs = [
            JoinedInput(parts: Array(repeating: input.parts[0], count: 14)),
            JoinedInput(parts: [input.parts[0], (String(repeating: "a", count: 16_385), [])]),
            JoinedInput(parts: [input.parts[0], ("x", Array(repeating: input.parts[0].timings[0], count: 2_049))])
        ]
        for oversized in oversizedInputs {
            let bounded = JoinedCandidate(key: key, snapshot: frozen)
            precondition(!bounded.begin(oversized))
        }

        var cleanup = TextCleanupConfiguration.defaults
        cleanup.enabled = false
        let expanded = FormattingSnapshot(cleanup: cleanup, dictionary: ReplacementCompiler.compile(entries: [
            DictionaryEntry(trigger: "report", replacement: String(repeating: "r", count: 33_000), preserveCase: false)
        ]), defaults: defaults)
        let expected = await expanded.processor.processOffMain(input.transcript)
        precondition(expected.text.utf8.count > 32_768)
        let bounded = await checkedReady(input, snapshot: expanded)
        precondition(bounded.take(input, key: key, snapshot: expanded, didValidateSameTail: true) == nil)
    }

    private static func checkPipeline(defaults: UserDefaults) async {
        defaults.set(16, forKey: "internal.itn.maxSpanTokens")
        let frozen = snapshot(defaults)
        defaults.set(4, forKey: "internal.itn.maxSpanTokens")
        let changed = snapshot(defaults)
        defer { defaults.removeObject(forKey: "internal.itn.maxSpanTokens") }
        let fixtures: [(JoinedInput, String, Bool)] = [
            (JoinedInput(parts: [timed("the total is five dollars"), timed("and fifty cents.")]),
             "the total is $5.50.", false),
            (JoinedInput(parts: [timed("on se voit au café"), timed("東京 mañana, gracias")]),
             "on se voit au Café Tokyo mañana, gracias", false),
            (JoinedInput(parts: [timed("send the notes."),
                                 timed("save the report book Friday scratch that call sam at five dollars", pauseBefore: 3)]),
             "send the notes. save the report call Sam Rivera at $5", false),
            (JoinedInput(parts: [timed("save the report. book Friday scratch"), timed("that book Monday")]),
             "save the report. book Monday", false)
        ]
        let changedITN = await changed.processor.processOffMain(fixtures[0].0.transcript)
        precondition(changedITN.text != fixtures[0].1, "ITN limit fixture did not distinguish snapshots")
        for (input, expected, fallback) in fixtures {
            await checkOutput(input, with: frozen, expected: expected, fallback: fallback)
        }
        let filler = String(repeating: "um ", count: 100)
        let rejected = JoinedInput(parts: [timed(filler), timed("call sam at five dollars")])
        await checkOutput(rejected, with: frozen, expected: rejected.transcript.text, fallback: true)
        let disabled = snapshot(defaults, grammar: .light, cleanupEnabled: false)
        let scripted = JoinedInput(parts: [timed("um open"), timed("ai costs five dollars")])
        await checkOutput(scripted, with: disabled, expected: "um OpenAI costs five dollars", fallback: false)
    }

    private static func checkOutput(
        _ input: JoinedInput, with snapshot: FormattingSnapshot, expected: String, fallback: Bool
    ) async {
        let candidate = await checkedReady(input, snapshot: snapshot)
        let output = candidate.take(input, key: key, snapshot: snapshot, didValidateSameTail: true)!
        let fresh = await snapshot.processor.processOffMain(input.transcript)
        precondition(equivalent(output, fresh), "candidate changed pipeline output")
        precondition(output.text == expected && output.gateRawFallback == fallback, "unexpected fixture result")
        if fallback {
            precondition(!output.itnEnabled && output.replacements == 0)
        }
    }

    private static func equivalent(_ lhs: TranscriptPostProcessor.Output, _ rhs: TranscriptPostProcessor.Output) -> Bool {
        var lhsStats = lhs.stats
        var rhsStats = rhs.stats
        lhsStats.durationMs = 0
        rhsStats.durationMs = 0
        return lhs.text.utf8.elementsEqual(rhs.text.utf8)
            && lhsStats == rhsStats && lhs.replacements == rhs.replacements
            && lhs.itnEnabled == rhs.itnEnabled && lhs.itnAvailable == rhs.itnAvailable
            && lhs.itnChanged == rhs.itnChanged && lhs.itnSpansMasked == rhs.itnSpansMasked
            && lhs.gateVerdict == rhs.gateVerdict && lhs.gateMetrics == rhs.gateMetrics
            && lhs.gateRawFallback == rhs.gateRawFallback
    }

    private enum Scenario: String, CaseIterable {
        case immediate, quiet10, quiet30, resumed, rejected, grammarDefault

        var lead: Duration {
            switch self {
            case .immediate: .zero
            case .quiet10: .milliseconds(10)
            default: .milliseconds(30)
            }
        }
    }

    private struct Sample {
        let releaseMs: Double
        let leadMs: Double
        let reused: Bool
        let workMs: Double?
    }

    private static func trial(
        _ scenario: Scenario, speculate: Bool, input: JoinedInput, final: JoinedInput,
        snapshot: FormattingSnapshot, reference: TranscriptPostProcessor.Output
    ) async -> Sample {
        let candidate = speculate ? JoinedCandidate(key: key, snapshot: snapshot) : nil
        let submitted = ContinuousClock.now
        candidate?.begin(input)
        if scenario.lead > .zero {
            try! await ContinuousClock().sleep(until: submitted.advanced(by: scenario.lead), tolerance: .zero)
        }
        if scenario == .resumed {
            candidate?.invalidate()
        }
        let released = ContinuousClock.now
        let leadMs = submitted.duration(to: released).millisecondsDouble
        let cached = candidate?.take(final, key: key, snapshot: snapshot, didValidateSameTail: scenario != .rejected)
        let output: TranscriptPostProcessor.Output
        if let cached {
            output = cached
        } else {
            output = await snapshot.processor.processOffMain(final.transcript)
        }
        let releaseMs = released.duration(to: .now).millisecondsDouble
        precondition(equivalent(output, reference), "measured trial changed pipeline output")
        return Sample(releaseMs: releaseMs, leadMs: leadMs, reused: cached != nil, workMs: await candidate?.workerMilliseconds())
    }

    private static func measure(iterations: Int, defaults: UserDefaults) async {
        let paragraph = "The release notes cover the latest project. Please send the team an update before the review."
        print("scenario,chunks,utf8_bytes,arm,iterations,reused,worked,discarded,discarded_work_ms,p50_release_ms,p95_release_ms,p50_lead_ms,p95_lead_ms")
        for count in [2, 8, 13] {
            let chunks = [paragraph + " Check with open", "ai tomorrow. " + paragraph]
                + Array(repeating: paragraph, count: count - 2)
            let input = JoinedInput(parts: chunks.map { timed($0) })
            for scenario in Scenario.allCases {
                let frozen = snapshot(defaults, grammar: scenario == .grammarDefault ? .light : .off)
                let final = scenario == .resumed || scenario == .rejected
                    ? JoinedInput(parts: Array(input.parts.dropLast()) + [timed(chunks.last! + " Send it today.")])
                    : input
                let reference = await frozen.processor.processOffMain(final.transcript)
                precondition(reference.replacements == 1 && !reference.gateRawFallback)
                var baseline: [Sample] = []
                var candidate: [Sample] = []
                for iteration in 0..<(iterations + 3) {
                    let order = iteration.isMultiple(of: 2) ? [false, true] : [true, false]
                    for speculate in order {
                        let sample = await trial(scenario, speculate: speculate, input: input, final: final,
                                                 snapshot: frozen, reference: reference)
                        if iteration >= 3 {
                            if speculate { candidate.append(sample) } else { baseline.append(sample) }
                        }
                    }
                }
                for (arm, samples) in [("release", baseline), ("candidate", candidate)] {
                    let release = samples.map(\.releaseMs).sorted()
                    let lead = samples.map(\.leadMs).sorted()
                    let reused = samples.filter(\.reused).count
                    let worked = samples.compactMap(\.workMs).count
                    let discarded = samples.filter { !$0.reused }.compactMap(\.workMs)
                    let prefix = "\(scenario.rawValue),\(count),\(final.transcript.text.utf8.count),\(arm),\(iterations)"
                    let counts = "\(reused),\(worked),\(discarded.count)"
                    let medianIndex = (samples.count - 1) / 2
                    let p95Index = Int(ceil(Double(samples.count) * 0.95)) - 1
                    let times = [discarded.reduce(0, +), release[medianIndex], release[p95Index], lead[medianIndex], lead[p95Index]]
                        .map { String(format: "%.3f", $0) }.joined(separator: ",")
                    print("\(prefix),\(counts),\(times)")
                }
            }
        }
    }
}
