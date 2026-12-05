"""Add counts-and-timings instrumentation to a disposable replay checkout."""
from pathlib import Path
import sys

root, fluid = map(Path, sys.argv[1:])


def edit(path, before, after, count=1):
    source = path.read_text()
    if source.count(before) != count:
        raise SystemExit(f"Unexpected source in {path}: {before}")
    path.write_text(source.replace(before, after))


prediction = fluid / "Shared/MLModel+Prediction.swift"
edit(prediction, 'extension MLModel {', '''
public enum KalamPredictionProbe {
    @TaskLocal public static var event: (@Sendable (Bool) -> Void)?
}

extension MLModel {''')
edit(prediction, '        try await prediction(from: input, options: options)', '''
        let event = KalamPredictionProbe.event
        event?(true)
        defer { event?(false) }
        return try await prediction(from: input, options: options)''')
decoder = fluid / "ASR/Parakeet/SlidingWindow/TDT/Decoder/TdtModelInference.swift"
for input_name in ["input", "inputProvider"]:
    edit(decoder, f"""        let output = try model.prediction(
            from: {input_name},
            options: predictionOptions
        )""", f"""        let output = try {{
            let event = KalamPredictionProbe.event
            event?(true)
            defer {{ event?(false) }}
            return try model.prediction(from: {input_name}, options: predictionOptions)
        }}()""")

session = root / "Kalam/Services/SpeculativeASR.swift"
edit(session, "    private struct PendingTail {", """    private struct PendingTail {
        let measurement: (@Sendable (String) -> Void)?""")
edit(session, "        let captured = CapturedPCM(consume samples)\n        let task = Task(priority: .userInitiated) { [decode] in", """        let captured = CapturedPCM(consume samples)
        let measurement = KalamPauseReplayProbe.makeMeasurement?()
        measurement?("scheduled")
        let task = Task(priority: .userInitiated) { [decode] in
            defer { measurement?("finished") }
            return await withTaskCancellationHandler {
                await KalamPredictionProbe.$event.withValue({ start in
                    measurement?(start ? "predictionStart" : "predictionEnd")
                }) {""")
edit(session, """            return await decode(consume decodeInput, snapshotSampleCount, padMs, postProcessor)
        }
        return PendingTail(
""", """                    return await decode(consume decodeInput, snapshotSampleCount, padMs, postProcessor)
                }
            } onCancel: {
                measurement?("cancelled")
            }
        }
        return PendingTail(
            measurement: measurement,
""")
edit(session, "        return await awaitResult(tail.task)", """        let result = await awaitResult(tail.task)
        if case .transcribed = result { tail.measurement?("reused") }
        return result""")
edit(session, "            var lastSpeculatedCount: Int?", """            var lastSpeculatedCount: Int?
            var sawInvalidation = false""")
edit(session, """                if let existing = self.pendingTail,
                   analysis.trailingQuietMs == 0 || SpeculativeASRPolicy.suffixExceedsQuietPeak(
                       sampleCount: snapshot.capturedSampleCount - existing.snapshotSampleCount,
                       in: snapshot.samples
                   ) {""", """                if let existing = self.pendingTail,
                   analysis.trailingQuietMs == 0 || (
                       KalamPauseReplayProbe.policy != "baseline" && SpeculativeASRPolicy.suffixExceedsQuietPeak(
                           sampleCount: snapshot.capturedSampleCount - existing.snapshotSampleCount,
                           in: snapshot.samples
                       )
                   ) {
                    sawInvalidation = true
                    existing.measurement?("invalidated")""")
edit(session, """                guard self.pendingTail == nil else { continue }""", """                guard self.pendingTail == nil else { continue }
                if KalamPauseReplayProbe.policy == "adaptive", sawInvalidation,
                   uncommittedCount < ChunkedASRPolicy.minChunkSamples, analysis.trailingQuietMs < 160 {
                    continue
                }""")

probe = root / "Kalam/Services/KalamPauseReplayProbe.swift"
probe.write_text("""enum KalamPauseReplayProbe {
    @TaskLocal static var policy: String = "fixed"
    @TaskLocal static var makeMeasurement: (@Sendable () -> (@Sendable (String) -> Void))?
}
""")
