import AVFoundation
import Darwin
@preconcurrency import FluidAudio
import KalamTextEngine
import XCTest
@testable import Kalam_test

@MainActor
final class LongFormReplayTests: XCTestCase {
    private enum Policy: String, CaseIterable {
        case lifetimeCap, boundedFIFO

        func sealBudgetUsed(completed: Int, outstanding: Int) -> Int {
            switch self {
            case .lifetimeCap: completed + outstanding
            // Exercise production pause gates without the lifetime cap. The
            // replay controls admission with two outstanding FIFO slots.
            case .boundedFIFO: 0
            }
        }
    }

    private struct Job {
        let input: Range<Int>
        let finishFrame: Int
    }

    private struct Schedule {
        var sealed: [Range<Int>] = []
        var previews: [Int] = []
        var tail: Range<Int>
        var peakJobs = 0
        var peakQueuedFrames = 0
        var releaseBacklog = 0
        var releaseWaitFrames = 0
        var rejectedByQueue = 0
        var firstCapFrame: Int?

        init(frames: Int) { tail = 0..<frames }
    }

    private let sampleRate = 16_000
    private let padMs = 300
    private let cadences = [171, 320, 640, 1_280]
    private let clipRepeats = [7, 14, 20]
    private let constants = PostRollDecision.ExtensionConstants()

    func testSchedule() throws {
        var phrase = try loadPhrase()
        defer { phrase.secureZero() }
        let forceBaseline = ProcessInfo.processInfo.environment["KALAM_LONG_FORM_FORCE_BASELINE"] == "1"
        var csv = ["repeats,frames,callback_frames,service_frames,policy,sealed,first_cap_frame,tail_frames,tail_within_limit,previews,peak_outstanding,peak_outstanding_pcm_bytes,release_backlog,release_wait_frames,queue_rejected_callbacks"]
        for repeats in clipRepeats {
            var pcm = fixture(phrase: phrase, repeats: repeats)
            defer { pcm.secureZero() }
            XCTAssertTrue((60 * sampleRate...180 * sampleRate).contains(pcm.count))
            for callbackFrames in cadences {
                for serviceFrames in [8_000, 96_000, 480_000] {
                    for policy in Policy.allCases {
                        let plan = schedule(pcm, callbackFrames: callbackFrames,
                                            serviceFrames: serviceFrames, policy: policy)
                        requireExactCoverage(plan, frames: pcm.count)
                        if policy == .boundedFIFO {
                            XCTAssertLessThanOrEqual(plan.peakJobs, 2)
                            XCTAssertLessThanOrEqual(plan.peakQueuedFrames, 2 * ChunkedASRPolicy.maxChunkSamples)
                        }
                        if serviceFrames == 8_000 {
                            let control = policy == .lifetimeCap
                            if control {
                                XCTAssertEqual(plan.sealed.count, ChunkedASRPolicy.maxSealedChunks)
                            }
                            // The negative control applies this same assertion to the
                            // lifetime cap. Long clips must fail at every cadence.
                            if control == forceBaseline {
                                XCTAssertLessThanOrEqual(plan.tail.count, ChunkedASRPolicy.maxChunkSamples)
                            }
                        }
                        if serviceFrames == 480_000 && policy == .boundedFIFO {
                            XCTAssertGreaterThan(plan.rejectedByQueue, 0)
                            XCTAssertGreaterThan(plan.previews.count, 0)
                        }
                        let integers = [repeats, pcm.count, callbackFrames, serviceFrames].map(String.init)
                        let tail = [plan.previews.count, plan.peakJobs,
                                    plan.peakQueuedFrames * MemoryLayout<Float>.stride,
                                    plan.releaseBacklog, plan.releaseWaitFrames, plan.rejectedByQueue]
                        csv.append((integers + [policy.rawValue, String(plan.sealed.count),
                            plan.firstCapFrame.map(String.init) ?? "", String(plan.tail.count),
                            String(plan.tail.count <= ChunkedASRPolicy.maxChunkSamples)]
                            + tail.map(String.init)).joined(separator: ","))
                    }
                }
            }
        }
        attach(csv, name: "schedule.csv")
    }

    func testRecognition() async throws {
        guard let modelPath = ProcessInfo.processInfo.environment["KALAM_LONG_FORM_MODELS"] else {
            throw XCTSkip("Supply a local v2 and Ultra model library to measure recognition.")
        }
        var phrase = try loadPhrase()
        defer { phrase.secureZero() }
        // The isolated host does not run AppDelegate's logging setup.
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
        ASRService.enforceOfflineMode()
        var rows = ["model,repeats,frames,policy,sealed,tail_frames,preview_submissions,preview_misses,final_cache_hits,final_cache_misses,preview_only_misses_lower_bound,preview_ms,zero_hit_preview_ms,peak_preview_pcm_bytes,peak_cache_pcm_bytes,sealed_decode_ms,release_tail_ms,raw_matches_full,formatted_matches_full,raw_matches_cap,formatted_matches_cap,raw_word_edits_vs_full,raw_word_edits_vs_cap,host_peak_rss_bytes"]
        for version in [ASRModelVersion.v2, .ultra] {
            var configuration = ModelsConfiguration.defaults
            configuration.asrVersion = version
            try configuration.setModelLibraryURL(URL(fileURLWithPath: modelPath, isDirectory: true))
            let service = ASRService(warmUpHook: { _ in })
            try await service.initialize(using: configuration)
            let preparation = AudioPreparation()
            let processor = TranscriptPostProcessor(cleanupConfig: .defaults, dictionaryEngine: .empty)
            let decode: ([Float], BatchWindowReuseContext?) async throws -> ASRTranscript? = { pcm, reuse in
                guard var prepared = await preparation.prepare(samples: pcm, padMs: self.padMs) else { return nil }
                defer { prepared.samples.secureZero() }
                guard prepared.quality?.verdict == true else { return nil }
                var normalized: [Float] = []
                swap(&normalized, &prepared.samples)
                return try await service.transcribe(samples: consume normalized, using: configuration, reuse: reuse)
            }
            do {
                var warmup = Array(phrase.prefix(48_000))
                defer { warmup.secureZero() }
                _ = try await decode(warmup, nil)
            }
            for repeats in clipRepeats {
                var pcm = fixture(phrase: phrase, repeats: repeats)
                defer { pcm.secureZero() }
                let whole = try await decode(pcm, nil)
                let reference = try XCTUnwrap(whole)
                let referenceInput = TranscriptInput(text: reference.text, timings: reference.timings)
                let formattedReference = await processor.processOffMain(referenceInput).text
                let ordered: [Policy] = repeats == 14 ? [.boundedFIFO, .lifetimeCap] : Policy.allCases
                var runs: [Recognition] = []
                for policy in ordered {
                    let plan = schedule(pcm, callbackFrames: 320, serviceFrames: 8_000, policy: policy)
                    let result = try await recognize(pcm, plan: plan, policy: policy,
                                                     service: service, processor: processor, decode: decode)
                    runs.append(result)
                }
                let cap = try XCTUnwrap(runs.first { $0.policy == .lifetimeCap })
                for run in runs {
                    let parity = [run.raw == referenceInput.text, run.formatted == formattedReference,
                                  run.raw == cap.raw, run.formatted == cap.formatted].map(String.init)
                    let edits = [wordEdits(run.raw, referenceInput.text), wordEdits(run.raw, cap.raw)]
                    let fields = [version.rawValue, String(repeats), String(pcm.count), run.policy.rawValue]
                    rows.append((fields + run.metrics + parity + (edits + [peakResidentBytes()]).map(String.init))
                        .joined(separator: ","))
                }
            }
        }
        attach(rows, name: "recognition.csv")
    }

    private struct Recognition {
        let policy: Policy
        let raw: String
        let formatted: String
        let metrics: [String]
    }

    private func recognize(
        _ pcm: [Float], plan: Schedule, policy: Policy, service: ASRService,
        processor: TranscriptPostProcessor,
        decode: ([Float], BatchWindowReuseContext?) async throws -> ASRTranscript?
    ) async throws -> Recognition {
        var parts: [(text: String, timings: [TranscriptTiming])] = []
        let sealedStart = ContinuousClock.now
        for range in plan.sealed {
            var piece = Array(pcm[range])
            defer { piece.secureZero() }
            if let match = try await decode(piece, nil) { parts.append((match.text, match.timings)) }
        }
        let sealedMs = (ContinuousClock.now - sealedStart) / .milliseconds(1)
        let context = BatchWindowReuseContext(maximumEntries: 16)
        let preparer = SilenceTrimmer.WindowReusePreparation(padMs: padMs)
        var previous = 0
        var submitted = 0
        var previewBytes = 0
        var cacheBytes = 0
        let previewStart = ContinuousClock.now
        for end in plan.previews {
            let start = SilenceTrimmer.WindowReusePreparation.nextSnapshotStart(after: previous)
            let offset = plan.tail.lowerBound
            let work = await preparer.preview(
                samples: Array(pcm[(offset + start)..<end]), from: start,
                snapshotEarlier: { Array(pcm[(offset + $0.lowerBound)..<(offset + $0.upperBound)]) },
                decode: { await service.primeWindowReuse(samples: $0, context: context) }
            )
            if let work {
                if work.submitted { submitted += 1 }
                previewBytes = max(previewBytes, work.retainedCapacity * MemoryLayout<Float>.stride)
            }
            cacheBytes = max(cacheBytes, await context.statistics().pcmBytes)
            previous = end - offset
        }
        let previewMs = plan.previews.isEmpty ? 0 : (ContinuousClock.now - previewStart) / .milliseconds(1)
        await preparer.stop()
        let before = await context.statistics()
        let tailStart = ContinuousClock.now
        var tailPCM = pcm[plan.tail].withUnsafeBufferPointer { Array($0) }
        defer { tailPCM.secureZero() }
        if let tail = try await decode(tailPCM, submitted > 0 ? context : nil) {
            parts.append((tail.text, tail.timings))
        }
        let tailMs = (ContinuousClock.now - tailStart) / .milliseconds(1)
        let final = await context.statistics()
        cacheBytes = max(cacheBytes, final.pcmBytes)
        let finalHits = final.hits - before.hits
        let finalMisses = final.misses - before.misses
        let unclaimed = max(0, before.misses - finalHits)
        let input = TranscriptInput(chunks: parts)
        XCTAssertFalse(input.text.isEmpty)
        let formatted = await processor.processOffMain(input).text
        let integers = [plan.sealed.count, plan.tail.count, submitted, before.misses, finalHits, finalMisses, unclaimed]
        let metrics = integers.map(String.init)
            + [ms(previewMs), ms(finalHits == 0 ? previewMs : 0), String(previewBytes), String(cacheBytes),
               ms(sealedMs), ms(tailMs)]
        return Recognition(policy: policy, raw: input.text, formatted: formatted, metrics: metrics)
    }

    private func schedule(
        _ pcm: [Float], callbackFrames: Int, serviceFrames: Int, policy: Policy
    ) -> Schedule {
        var plan = Schedule(frames: pcm.count)
        var tracker = ChunkedASRPolicy.PauseTracker()
        var pending: [Job] = []
        var committed = 0
        var peakDb: Float = -120
        for start in stride(from: 0, to: pcm.count, by: callbackFrames) {
            let end = min(pcm.count, start + callbackFrames)
            pending.removeAll { $0.finishFrame <= end }
            // Match AudioCaptureExchange's session peak over 20 ms windows
            // within each published packet, including partial windows >= 64 frames.
            for lower in stride(from: start, to: end, by: 320) {
                let window = pcm[lower..<min(lower + 320, end)]
                guard window.count >= 64 else { continue }
                let power = window.reduce(Float(0)) { $0 + $1 * $1 } / Float(window.count)
                if power > 1e-12 { peakDb = max(peakDb, 10 * log10f(power)) }
            }
            var ring = Array(pcm[max(0, end - 4_096)..<end])
            let analysis = PostRollDecision.analyzeRingAtKeyUp(
                samples: ring, sampleRate: sampleRate, floorMarginDb: constants.floorMarginDb,
                sessionPeakDb: peakDb > -120 ? peakDb : nil
            )
            ring.secureZero()
            let quiet = tracker.observe(capturedSamples: end, committedOffset: committed,
                                        trailingQuietMs: analysis.trailingQuietMs)
            let budget = policy.sealBudgetUsed(completed: plan.sealed.count - pending.count,
                                               outstanding: pending.count)
            if let split = ChunkedASRPolicy.shouldSealChunk(
                committedOffset: committed, capturedSamples: end, sustainedQuietMs: quiet,
                ringAnalysis: analysis, trustSnrDb: constants.trustSnrDb,
                isBluetooth: false, sealedChunkCount: budget
            ) {
                if policy == .boundedFIFO && pending.count >= 2 {
                    plan.rejectedByQueue += 1
                    continue
                }
                let range = committed..<split
                let finish = max(end, pending.last?.finishFrame ?? end) + serviceFrames
                pending.append(Job(input: range, finishFrame: finish))
                plan.sealed.append(range)
                if policy == .lifetimeCap && plan.sealed.count == ChunkedASRPolicy.maxSealedChunks {
                    plan.firstCapFrame = end
                }
                // The 15 s seal ceiling prevents a seal after a 16 s preview.
                committed = split
                tracker.reset()
                plan.peakJobs = max(plan.peakJobs, pending.count)
                plan.peakQueuedFrames = max(plan.peakQueuedFrames, pending.reduce(0) { $0 + $1.input.count })
            } else if BatchWindowReusePolicy.shouldSchedulePreview(
                uncommittedSamples: end - committed,
                lastPreviewSampleCount: plan.previews.last.map { $0 - committed },
                previewCount: plan.previews.count
            ) {
                plan.previews.append(end)
            }
        }
        plan.tail = committed..<pcm.count
        plan.releaseBacklog = pending.count
        plan.releaseWaitFrames = max(0, (pending.last?.finishFrame ?? pcm.count) - pcm.count)
        return plan
    }

    private func requireExactCoverage(_ plan: Schedule, frames: Int) {
        var next = 0
        for range in plan.sealed + [plan.tail] {
            XCTAssertEqual(range.lowerBound, next)
            XCTAssertGreaterThan(range.count, 0)
            next = range.upperBound
        }
        XCTAssertEqual(next, frames)
    }

    private func loadPhrase() throws -> [Float] {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["KALAM_LONG_FORM_FIXTURE"])
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        XCTAssertEqual(file.processingFormat.sampleRate, Double(sampleRate))
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 134_400))
        try file.read(into: audio)
        let channel = try XCTUnwrap(audio.floatChannelData?[0])
        defer { channel.update(repeating: 0, count: Int(audio.frameLength)) }
        let samples = UnsafeBufferPointer(start: channel, count: Int(audio.frameLength))
        let lastActive = try XCTUnwrap(samples.lastIndex { abs($0) > 0.02 })
        return Array(samples.prefix(min(samples.count, lastActive + 160)))
    }

    private func fixture(phrase: [Float], repeats: Int) -> [Float] {
        let quiet: Float = 0.0005
        var pcm = Array(repeating: quiet, count: 1_600)
        for index in 0..<repeats {
            if index > 0 { pcm.append(contentsOf: repeatElement(quiet, count: 7_200)) }
            pcm.append(contentsOf: phrase)
        }
        pcm.append(contentsOf: repeatElement(quiet, count: 1_881))
        return pcm
    }

    private func wordEdits(_ a: String, _ b: String) -> Int {
        let source = a.split(whereSeparator: \.isWhitespace)
        let target = b.split(whereSeparator: \.isWhitespace)
        var row = Array(0...target.count)
        for (i, word) in source.enumerated() {
            var diagonal = row[0]
            row[0] = i + 1
            for (j, other) in target.enumerated() {
                let old = row[j + 1]
                row[j + 1] = min(old + 1, row[j] + 1, diagonal + (word == other ? 0 : 1))
                diagonal = old
            }
        }
        return row[target.count]
    }

    private func ms(_ value: Double) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private func peakResidentBytes() -> Int {
        var info = rusage()
        return getrusage(RUSAGE_SELF, &info) == 0 ? Int(info.ru_maxrss) : 0
    }

    private func attach(_ lines: [String], name: String) {
        let attachment = XCTAttachment(string: lines.joined(separator: "\n") + "\n")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
