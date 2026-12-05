import AVFoundation
import Darwin
import CoreML
@preconcurrency import FluidAudio
import XCTest
@testable import Kalam_test

@MainActor
final class WindowPreparationReplayTests: XCTestCase {
    private let rate = 16_000
    private let padMs = 300

    @MainActor
    private final class Input {
        let pcm: [Float]
        var capturedSamples = 0

        init(pcm: [Float]) { self.pcm = pcm }

        func snapshot(_ range: Range<Int>) -> [Float] {
            capturedSamples += range.count
            return Array(pcm[range])
        }
    }

    private struct PreparationMetrics {
        var normalizedSamples = 0
        var cacheBytes = 0
        var retainedCapacity = 0
        var footprintBytes: UInt64 = 0
    }

    private actor DecodeMeter {
        private(set) var wallMilliseconds = 0.0
        private(set) var cpuMilliseconds = 0.0
        private(set) var failures = 0

        func run(_ samples: [Float], manager: AsrManager, reuse: BatchWindowReuseContext) async {
            let start = ContinuousClock.now
            let cpuStart = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            do {
                _ = try await WindowPreparationReplayTests.recognize(samples, manager: manager, reuse: reuse)
            } catch {
                failures += 1
            }
            cpuMilliseconds += Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpuStart) / 1_000_000
            wallMilliseconds += Double(start.duration(to: .now) / .microseconds(1)) / 1_000
        }
    }

    func testReleaseReplay() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let model = ASRModelVersion.v2.directory(in: root.appendingPathComponent("Models").resolvingSymlinksInPath())
        XCTAssertTrue(ModelHub.offlineMode)
        let settings = MLModelConfiguration()
        settings.computeUnits = .cpuAndNeuralEngine
        let models = try await AsrModels.load(from: model, configuration: settings, version: .v2)
        let defaults = ASRConfig.default
        let config = ASRConfig(
            sampleRate: defaults.sampleRate, tdtConfig: defaults.tdtConfig, encoderHiddenSize: defaults.encoderHiddenSize,
            parallelChunkConcurrency: 4, streamingEnabled: defaults.streamingEnabled, streamingThreshold: defaults.streamingThreshold
        )
        let manager = AsrManager(config: config, models: models)
        let fixture = try Self.fixture(root.appendingPathComponent("fixtures/dictation_fixture.wav"))
        let prep = AudioPreparation()
        _ = try await Self.recognize(fixture, manager: manager, reuse: nil)

        let rounds = 3
        #if LEGACY_WINDOW_PREPARATION
        let strategies = ["locked"]
        #else
        let strategies = ["adaptive_full", "incremental"]
        #endif
        var rows = ["strategy,seconds,case,round,previews,captured_samples,materialized_samples,preview_wall_ms,preview_cpu_ms,preview_prep_wall_ms,preview_prep_cpu_ms,peak_preview_cache_bytes,peak_retained_capacity_bytes,footprint_delta_bytes,key_up_ms,fresh_ms,final_hits,pcm_parity,raw_parity,gate_parity"]
        for (seconds, hum) in [(30, Float(0)), (45, 0), (60, 0), (120, 0), (160, 0), (30, 0.09)] {
            let pcm = makePCM(fixture, count: seconds * rate, hum: hum)
            // Keep the reference outside the timed preview loops.
            for round in 0..<rounds {
                let reference = try await decodeFinal(pcm, prep: prep, manager: manager)
                let order = round.isMultiple(of: 2) ? strategies : Array(strategies.reversed())
                for strategy in order {
                    let row = try await run(
                        pcm, seconds: seconds, hum: hum, round: round, strategy: strategy,
                        manager: manager, prep: prep, reference: reference
                    )
                    rows.append(row)
                    print("WINDOW_PREVIEW,\(row)")
                }
            }
        }
        let report = XCTAttachment(string: rows.joined(separator: "\n") + "\n")
        report.name = "window-preparation-replay.csv"
        report.lifetime = .keepAlways
        add(report)
    }

    private func run(
        _ pcm: [Float], seconds: Int, hum: Float, round: Int, strategy: String,
        manager: AsrManager, prep: AudioPreparation, reference: Final
    ) async throws -> String {
        let input = Input(pcm: pcm)
        let context = BatchWindowReuseContext(maximumEntries: 16)
        #if LEGACY_WINDOW_PREPARATION
        var anchor: SilenceTrimmer.WindowReuseAnchor?
        #else
        let incremental = SilenceTrimmer.WindowReusePreparation(padMs: padMs)
        var previousCount = 0
        #endif
        let first = BatchWindowReusePolicy.firstPreviewMinUncommittedSamples
        let strideSamples = BatchWindowReusePolicy.nextPreviewStrideSamples
        let endpoints = Array(stride(from: first, to: pcm.count, by: strideSamples).prefix(BatchWindowReusePolicy.maxPreviewCount))
        let footprintStart = Self.footprint()
        var metrics = PreparationMetrics()
        let meter = DecodeMeter()
        var wallMs = 0.0
        var cpuMs = 0.0
        for count in endpoints {
            let start = ContinuousClock.now
            let cpuStart = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            #if LEGACY_WINDOW_PREPARATION
            let prefix = input.snapshot(0..<count)
            if anchor == nil {
                anchor = SilenceTrimmer.computeWindowReuseAnchor(
                    samples: prefix, sampleRate: rate, startSampleOffset: 0, padMs: padMs
                )
            }
            if let anchor, var prepared = await prep.prepare(samples: consume prefix, padMs: padMs, windowReuseAnchor: anchor) {
                defer { prepared.samples.secureZero() }
                metrics.normalizedSamples += prepared.trimmedSampleCount
                if prepared.usedLockedAnchor, prepared.samples.count > 240_000 {
                    await meter.run(prepared.samples, manager: manager, reuse: context)
                }
            }
            #else
            if strategy == "incremental" {
                let from = SilenceTrimmer.WindowReusePreparation.nextSnapshotStart(after: previousCount)
                let work = await incremental.preview(
                    samples: input.snapshot(from..<count), from: from,
                    snapshotEarlier: { input.snapshot($0) },
                    decode: { samples in
                        await meter.run(samples, manager: manager, reuse: context)
                    }
                )
                metrics.normalizedSamples += work?.normalizedSamples ?? 0
                metrics.retainedCapacity = max(metrics.retainedCapacity, work?.retainedCapacity ?? 0)
                previousCount = count
            } else if var prepared = await prep.prepare(samples: input.snapshot(0..<count), padMs: padMs) {
                defer { prepared.samples.secureZero() }
                metrics.normalizedSamples += prepared.trimmedSampleCount
                if prepared.samples.count > 240_000 {
                    await meter.run(prepared.samples, manager: manager, reuse: context)
                }
            }
            #endif
            cpuMs += Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpuStart) / 1_000_000
            wallMs += Self.ms(start.duration(to: .now))
            metrics.cacheBytes = max(metrics.cacheBytes, await context.statistics().pcmBytes)
            metrics.footprintBytes = max(metrics.footprintBytes, Self.footprint())
        }

        let failures = await meter.failures
        XCTAssertEqual(failures, 0, "A preview decode failed")
        let prepWall = wallMs - (await meter.wallMilliseconds)
        let prepCPU = cpuMs - (await meter.cpuMilliseconds)
        let prior = await context.statistics()
        #if LEGACY_WINDOW_PREPARATION
        let result = try await decodeFinal(pcm, prep: prep, manager: manager, reuse: context, anchor: anchor)
        #else
        // Production handoff drops the preparer and schedules its wipe without
        // joining the preview task. Here all previews have already returned.
        let dispose = strategy == "incremental" ? Task(priority: .utility) { await incremental.stop() } : nil
        let result = try await decodeFinal(pcm, prep: prep, manager: manager, reuse: context)
        await dispose?.value
        #endif
        let finalHits = await context.statistics().hits - prior.hits
        let parity = result.text == reference.text
        let pcmParity = result.pcm.withUnsafeBytes { resultBytes in
            reference.pcm.withUnsafeBytes { resultBytes.elementsEqual($0) }
        }
        let gateParity = result.accepted == reference.accepted
        #if !LEGACY_WINDOW_PREPARATION
        XCTAssertTrue(parity && pcmParity && gateParity, "Adaptive reference mismatch for \(seconds)s")
        #endif
        return [
            strategy, String(seconds), hum == 0 ? "fixture" : "hum", String(round), String(endpoints.count),
            String(input.capturedSamples), String(metrics.normalizedSamples), String(format: "%.3f", wallMs),
            String(format: "%.3f", cpuMs), String(format: "%.3f", prepWall), String(format: "%.3f", prepCPU),
            String(metrics.cacheBytes), String(metrics.retainedCapacity * 4),
            String(Int64(metrics.footprintBytes) - Int64(footprintStart)),
            String(format: "%.3f", result.latency), String(format: "%.3f", reference.latency),
            String(finalHits), String(pcmParity), String(parity), String(gateParity)
        ].joined(separator: ",")
    }

    private struct Final {
        let pcm: [Float]
        let accepted: Bool
        let text: String
        let latency: Double
    }

    #if LEGACY_WINDOW_PREPARATION
    private func decodeFinal(
        _ pcm: [Float], prep: AudioPreparation, manager: AsrManager, reuse: BatchWindowReuseContext? = nil,
        anchor: SilenceTrimmer.WindowReuseAnchor? = nil
    ) async throws -> Final {
        let start = ContinuousClock.now
        let result = await prep.prepare(samples: pcm.withUnsafeBufferPointer { Array($0) }, padMs: padMs, windowReuseAnchor: anchor)
        let prepared = try XCTUnwrap(result)
        let text = try await Self.recognize(prepared.samples, manager: manager, reuse: prepared.usedLockedAnchor ? reuse : nil)
        return Final(pcm: prepared.samples, accepted: prepared.quality?.verdict == true, text: text, latency: Self.ms(start.duration(to: .now)))
    }
    #else
    private func decodeFinal(
        _ pcm: [Float], prep: AudioPreparation, manager: AsrManager, reuse: BatchWindowReuseContext? = nil
    ) async throws -> Final {
        let start = ContinuousClock.now
        let result = await prep.prepare(samples: pcm.withUnsafeBufferPointer { Array($0) }, padMs: padMs)
        let prepared = try XCTUnwrap(result)
        let text = try await Self.recognize(prepared.samples, manager: manager, reuse: reuse)
        return Final(pcm: prepared.samples, accepted: prepared.quality?.verdict == true, text: text, latency: Self.ms(start.duration(to: .now)))
    }
    #endif

    private nonisolated static func recognize(
        _ pcm: [Float], manager: AsrManager, reuse: BatchWindowReuseContext?
    ) async throws -> String {
        guard !pcm.isEmpty else { return "" }
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        return try await manager.transcribe(pcm, decoderState: &state, reuse: reuse).text
    }

    private func makePCM(_ fixture: [Float], count: Int, hum: Float) -> [Float] {
        (0..<count).map { index in
            let speech = index < count - (hum == 0 ? 2_400 : 8_000) ? fixture[index % fixture.count] : 0
            let noise = hum * sin(Float(index % 800) * (2 * .pi * 3 / 800))
            return speech + noise
        }
    }

    private static func fixture(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)
        ))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData)[0]
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    private static func ms(_ duration: Duration) -> Double { Double(duration / .microseconds(1)) / 1_000 }

    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
