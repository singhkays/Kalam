import AVFoundation
import Darwin
import KalamTextEngine
import os
import XCTest
@testable import Kalam_test

@MainActor
final class SpeculativePauseReplayTests: XCTestCase {
    private final class Trace: Sendable {
        struct Event {
            let name: String
            let time = ContinuousClock.now
        }

        let events = OSAllocatedUnfairLock(initialState: [[Event]]())

        func newDecode() -> @Sendable (String) -> Void {
            let index = events.withLock { all in
                all.append([])
                return all.count - 1
            }
            return { name in
                self.events.withLock { $0[index].append(Event(name: name)) }
            }
        }
    }

    private struct Transcript: Equatable {
        let raw: String
        let clean: String
    }

    private let preparation = AudioPreparation()
    private let service = ASRService(warmUpHook: { _ in })
    private let processor = TranscriptPostProcessor(cleanupConfig: .defaults, dictionaryEngine: .empty)
    private let constants = PostRollDecision.ExtensionConstants()

    func testReplay() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let modelPath = environment["KALAM_MODEL_LIBRARY"],
              let pcmPath = environment["KALAM_PCM_FIXTURE"] else {
            throw XCTSkip("Provide the local model library and speech fixture.")
        }
        var config = ModelsConfiguration.defaults
        config.asrVersion = .v2
        try config.setModelLibraryURL(URL(fileURLWithPath: modelPath))
        let defaults = UserDefaults.standard
        let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var replayArguments = arguments
        replayArguments["models.asrVersion"] = config.asrVersion.rawValue
        replayArguments["models.modelLibraryBookmark"] = config.modelLibraryBookmarkData
        defaults.setVolatileDomain(replayArguments, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
        try await service.initialize(using: config)

        let file = try AVAudioFile(forReading: URL(fileURLWithPath: pcmPath))
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let audio = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)
        ))
        try file.read(into: audio)
        let channel = try XCTUnwrap(audio.floatChannelData?[0])
        defer { channel.update(repeating: 0, count: Int(audio.frameLength)) }
        var fixture = Array(UnsafeBufferPointer(start: channel, count: Int(audio.frameLength)))
        defer { fixture.secureZero() }
        _ = try await transcribe(Array(fixture[..<48_000]))

        let columns = "scenario,repeat,policy,scheduled,prediction_started,reused,discarded,invalidated,cancelled,cancelled_before_prediction,prediction_after_cancel,post_cancel_prediction_wall_ms,cancel_to_return_wall_ms,keyup_ms,post_drain_ms,reference_ms,host_cpu_ms,exact_parity,baseline_parity,frames"
        var rows = [columns]
        let repeats = Int(environment["KALAM_PAUSE_REPEATS"] ?? "") ?? 6
        let scenarios = ["natural_pauses", "pause_heavy", "immediate", "held_reuse",
                         "short_release_after_resume", "clustered_resume", "rapid_rerecord", "rapid_cancel_early"]
        for scenario in scenarios {
            for repeatIndex in 0..<repeats {
                let policies = ["baseline", "fixed", "adaptive"]
                let ordered = (0..<3).map { policies[($0 + repeatIndex) % 3] }
                var comparisons: [(String, Transcript, String)] = []
                for policy in ordered {
                    let trace = Trace()
                    let result = try await KalamPauseReplayProbe.$policy.withValue(policy) {
                        try await KalamPauseReplayProbe.$makeMeasurement.withValue({ trace.newDecode() }) {
                            try await replay(scenario, fixture: fixture, trace: trace)
                        }
                    }
                    comparisons.append((policy, result.text, result.metrics))
                }
                let baseline = try XCTUnwrap(comparisons.first { $0.0 == "baseline" }?.1)
                for (policy, text, metrics) in comparisons {
                    let columns = metrics.split(separator: ",")
                    let measurements = columns.dropLast().joined(separator: ",")
                    rows.append("\(scenario),\(repeatIndex),\(policy),\(measurements),\(text == baseline),\(columns.last ?? "")")
                }
            }
        }
        let report = XCTAttachment(string: rows.joined(separator: "\n") + "\n")
        report.name = "speculation-pauses.csv"
        report.lifetime = .keepAlways
        add(report)
    }

    private func replay(
        _ scenario: String, fixture: [Float], trace: Trace
    ) async throws -> (text: Transcript, metrics: String) {
        let cpuStart = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let recorder = AudioRecorder()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
        ))
        func feed(_ samples: ArraySlice<Float>, requireAccepted: Bool = true) throws {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
            buffer.frameLength = AVAudioFrameCount(samples.count)
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
            defer { channel.update(repeating: 0, count: samples.count) }
            let accepted = recorder.process(buffer: buffer)
            if requireAccepted { XCTAssertTrue(accepted) }
        }
        func speech(_ startMs: Int, _ endMs: Int) -> ArraySlice<Float> {
            fixture[(startMs * 16)..<(endMs * 16)]
        }
        let quiet = Array(repeating: Float(0), count: 16 * 200)
        func stream(_ samples: ArraySlice<Float>) async throws {
            for offset in stride(from: samples.startIndex, to: samples.endIndex, by: 320) {
                try feed(samples[offset..<min(offset + 320, samples.endIndex)])
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        func begin() throws -> (Int, SpeculativeASRSession) {
            recorder.beginCollectingForTesting()
            let generation = recorder.captureGeneration
            // Loud prefix supplies context without spending replay time on it.
            try feed(speech(0, 1_400))
            let session = SpeculativeASRSession(
                generation: generation, capture: recorder, preparation: preparation, asr: service
            )
            session.watchRecording(
                enabled: true, isBluetooth: false, padMs: 300, snrConstants: constants,
                isCurrent: { recorder.captureGeneration == generation },
                makePostProcessor: { self.processor }
            )
            return (generation, session)
        }

        var (generation, session) = try begin()
        defer { session.cancel() }
        // Let the recording watcher register before emitting the first timed callback.
        try await Task.sleep(for: .milliseconds(5))
        switch scenario {
        case "natural_pauses":
            try await stream(speech(1_400, 3_600))
        case "pause_heavy", "short_release_after_resume":
            try await stream(quiet.prefix(1_600))
            try await stream(speech(2_240, 2_440))
            try await stream(quiet.prefix(1_600))
            if scenario == "pause_heavy" {
                try await stream(speech(780, 1_020))
                try await stream(quiet.prefix(1_600))
                try await stream(speech(2_760, 3_020))
            }
        case "clustered_resume":
            try feed(quiet.prefix(1_600))
            try await Task.sleep(for: .milliseconds(25))
            // Two earlier frames of real speech and four quiet frames arrive
            // as one delayed/coalesced callback.
            var packet = Array(speech(2_280, 2_320))
            defer { packet.secureZero() }
            packet.append(contentsOf: quiet.prefix(1_280))
            try feed(packet[...])
            try await Task.sleep(for: .milliseconds(65))
        case "held_reuse":
            try await stream(quiet[...])
        case "rapid_rerecord", "rapid_cancel_early":
            try feed(quiet.prefix(1_600))
            let marker = scenario == "rapid_rerecord" ? "predictionStart" : "scheduled"
            let deadline = ContinuousClock.now + .seconds(2)
            while !trace.events.withLock({ $0.first?.contains { $0.name == marker } == true }) {
                guard ContinuousClock.now < deadline else {
                    throw XCTSkip("Old session did not reach the replay checkpoint.")
                }
                try await Task.sleep(for: .microseconds(150))
            }
            session.cancel()
            (generation, session) = try begin()
            try feed(speech(2_240, 2_680))
        default:
            try feed(speech(1_400, 1_440))
        }

        let up = ContinuousClock.now
        session.handoff(expectedGeneration: generation)
        let pinned = generation
        let stop = Task { @MainActor in
            CapturedPCM(await recorder.stopWithEarlyExit(
                pinnedGeneration: pinned,
                config: .init(minMs: 60, maxMs: 150, extensionPolicy: .snrAware(constants)),
                segmentEstimateMs: recorder.capturedSampleCount(expectedGeneration: pinned) / 16
            ))
        }
        let feeder = Task { @MainActor in
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(20))
                try feed(quiet.prefix(320), requireAccepted: false)
            }
        }
        session.watchPostRoll(
            enabled: true, isBluetooth: false, padMs: 300, snrConstants: constants,
            keyUpStartedAt: CFAbsoluteTimeGetCurrent(), postProcessor: processor,
            isCurrent: { recorder.captureGeneration == pinned }
        )
        var final = await session.finishCapture(after: stop).take()
        let drained = ContinuousClock.now
        feeder.cancel()
        _ = await feeder.result
        defer { final.secureZero() }
        XCTAssertEqual(session.committedSampleOffset, 0)
        let result = await session.tailResult(finalSamples: final, padMs: 300, floorMarginDb: constants.floorMarginDb)
        let transcript: Transcript
        if case .transcribed(let outcome) = result {
            let raw = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let clean: String
            if let preProcessed = outcome.postProcessed {
                clean = preProcessed.text
            } else {
                clean = await processor.processOffMain(raw, timings: outcome.timings).text
            }
            transcript = Transcript(raw: raw, clean: clean)
        } else {
            transcript = try await transcribe(final)
        }
        let textReady = ContinuousClock.now
        let hostCPU = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpuStart
        session.cancel()
        let waitEnd = textReady + .seconds(2)
        while !trace.events.withLock({ $0.allSatisfy { events in events.contains { $0.name == "finished" } } }) {
            XCTAssertLessThan(ContinuousClock.now, waitEnd)
            if ContinuousClock.now >= waitEnd { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let referenceStart = ContinuousClock.now
        let reference = try await transcribe(final)
        let referenceElapsed = ContinuousClock.now - referenceStart
        XCTAssertFalse(reference.raw.isEmpty)
        let events = trace.events.withLock { $0 }
        var starts = 0, reused = 0, invalidated = 0, cancelled = 0, beforePrediction = 0, afterCancel = 0
        var predictionAfterCancelMs = 0.0, cancellationToReturnMs = 0.0
        for decode in events {
            let began = decode.filter { $0.name == "predictionStart" }
            let ended = decode.filter { $0.name == "predictionEnd" }
            XCTAssertEqual(began.count, ended.count)
            if !began.isEmpty { starts += 1 }
            if decode.contains(where: { $0.name == "reused" }) { reused += 1 }
            if decode.contains(where: { $0.name == "invalidated" }) { invalidated += 1 }
            if let cancel = decode.first(where: { $0.name == "cancelled" })?.time {
                cancelled += 1
                if began.isEmpty { beforePrediction += 1 }
                let predictionMs = zip(began, ended).reduce(0.0) { total, call in
                    total + max(0, (call.1.time - max(call.0.time, cancel)) / .milliseconds(1))
                }
                if predictionMs > 0 {
                    afterCancel += 1
                    predictionAfterCancelMs += predictionMs
                }
                if let finish = decode.first(where: { $0.name == "finished" })?.time {
                    cancellationToReturnMs += max(0, (finish - cancel) / .milliseconds(1))
                }
            }
        }
        let fields = [events.count, starts, reused, events.count - reused, invalidated,
                      cancelled, beforePrediction, afterCancel].map(String.init)
            + [predictionAfterCancelMs, cancellationToReturnMs, (textReady - up) / .milliseconds(1),
               (textReady - drained) / .milliseconds(1), referenceElapsed / .milliseconds(1),
               Double(hostCPU) / 1_000_000].map { String(format: "%.3f", $0) }
            + [String(transcript == reference), String(final.count)]
        return (transcript, fields.joined(separator: ","))
    }

    private func transcribe(_ pcm: [Float]) async throws -> Transcript {
        let input = pcm.withUnsafeBufferPointer { Array($0) }
        let preparationResult = await preparation.prepare(samples: consume input, padMs: 300)
        var prepared = try XCTUnwrap(preparationResult)
        defer { prepared.samples.secureZero() }
        guard prepared.quality?.verdict == true else { return Transcript(raw: "", clean: "") }
        var normalized: [Float] = []
        swap(&normalized, &prepared.samples)
        let result = try await service.transcribe(samples: consume normalized)
        let raw = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return Transcript(raw: raw, clean: await processor.processOffMain(raw, timings: result.timings).text)
    }
}
