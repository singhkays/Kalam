import Foundation
import KalamTextEngine

@main
struct Probe {
    @MainActor
    static func main() async {
        precondition(NemoTextProcessing.isAvailable)
        let processor = TranscriptPostProcessor(
            cleanupConfig: .defaults,
            dictionaryEngine: ReplacementCompiler.compile(entries: [
                DictionaryEntry(trigger: "open ai", replacement: "OpenAI", preserveCase: false)
            ])
        )
        let paragraph = "The release notes cover the latest project. Please send the team an update before the review."
        let iterations = CommandLine.arguments.dropFirst().first.flatMap(Int.init) ?? 40
        for count in [2, 8, 16] {
            let chunks = [paragraph + " Check with open", "ai tomorrow. " + paragraph]
                + Array(repeating: paragraph, count: count - 2)
            let timed = chunks.map { text in
                let timings = text.split(separator: " ").enumerated().map { index, piece in
                    let start = Double(index) * 0.2
                    return TranscriptTiming(piece: " " + piece, start: start, end: start + 0.15)
                }
                return (text: text, timings: timings)
            }
            let joined = chunks.joined(separator: " ")
            let reference = processor.process(joined).text
            precondition(reference.contains("OpenAI"))
            #if LEGACY
            let prefix = timed.dropLast().map { processor.process($0.text, timings: $0.timings) }
            let tail = timed[count - 1]
            let cached = prefix + [processor.process(tail.text, timings: tail.timings)]
            #endif

            for tailPending in [false, true] {
                var samples: [Double] = []
                for index in 0..<(iterations + 8) {
                    let start = ContinuousClock.now
                    #if LEGACY
                    let raw = chunks.joined(separator: " ")
                    let outputs: [TranscriptPostProcessor.Output]
                    if tailPending {
                        outputs = prefix + [await processor.processOffMain(tail.text, timings: tail.timings)]
                    } else {
                        outputs = cached
                    }
                    let output = TranscriptPostProcessor.Output.merged(outputs)!
                    #else
                    let input = TranscriptInput(chunks: timed)
                    let raw = input.text
                    let output = await processor.processOffMain(input)
                    #endif
                    let elapsed = start.duration(to: .now).components
                    precondition(raw == joined && !output.gateRawFallback)
                    #if LEGACY
                    precondition(output.text.contains("open ai") && output.replacements == 0)
                    #else
                    precondition(output.text == reference && output.replacements == 1)
                    #endif
                    if index >= 8 {
                        samples.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
                    }
                }
                let ordered = samples.sorted()
                let p50 = ordered[(ordered.count - 1) / 2]
                let p95 = ordered[Int(ceil(Double(ordered.count) * 0.95)) - 1]
                print("\(count),\(joined.count),\(tailPending),\(iterations),\(p50),\(p95)")
            }
        }
    }
}
