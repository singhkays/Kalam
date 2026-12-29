import XCTest
import AVFoundation
@preconcurrency import FluidAudio
@testable import Kalam_test

@MainActor
final class OfflineFailoverTests: XCTestCase {
    func testNoisePowerAndNoClipping() {
        let signal: [Float] = [1, -1, 1, -1]
        let background: [Float] = [1, 1, -1, -1]
        for db in [0.0, 5, 10, 20] {
            var pcm = mix(signal, background, db)
            defer { pcm.secureZero() }
            let speech = Double(pcm[0] - pcm[1])
            let noise = Double(pcm[0] + pcm[1])
            XCTAssertEqual(20 * log10(speech / noise), db, accuracy: 0.001)
            XCTAssertTrue(pcm.allSatisfy { abs($0) <= 1 })
        }
    }

    func testFaultsSelectCompleteBackup() {
        for fault in ["healthy", "silence", "stall"] {
            var frames = Array(repeating: Float(0.2), count: 64000)
            inject(&frames, fault)
            let primary = CapturedPCM(frames)
            let backup = CapturedPCM(Array(repeating: 0.5, count: 64000))
            let selected = BackupMicrophone.select(primary: primary, stats: stats(frames),
                backup: backup, backupStats: stats(Array(repeating: 0.5, count: 64000)), holdMs: 4000)
            XCTAssertEqual(selected === backup, fault != "healthy", fault)
            XCTAssertEqual(selected.count, 64000)
            XCTAssertEqual((selected === primary ? backup : primary).count, 0)
            selected.discard()
            frames.secureZero()
        }
    }

    private func stats(_ frames: [Float]) -> CaptureStats {
        CaptureStats(sampleCount: frames.count, durationMs: frames.count / 16,
                     callbacks: frames.count / 160, dropped: 0,
                     nonZeroCount: frames.lazy.filter { abs($0) > 0.0001 }.count)
    }

    private func inject(_ frames: inout [Float], _ fault: String) {
        switch fault {
        case "healthy": break
        case "silence": frames.secureZero()
        case "stall":
            let half = frames.count / 2
            frames.withUnsafeMutableBufferPointer { buffer in
                buffer.baseAddress!.advanced(by: half).update(repeating: 0, count: buffer.count - half)
            }
            frames.removeLast(frames.count - half)
        default: XCTFail("Unknown fault")
        }
    }

    private func mix(_ signal: [Float], _ background: [Float], _ db: Double) -> [Float] {
        func energy(_ x: [Float]) -> Double {
            x.reduce(0.0) { $0 + Double($1) * Double($1) }
        }
        precondition(signal.count == background.count && energy(background) > 0)
        let gain = Float(sqrt(energy(signal) / energy(background)) * pow(10, -db / 20))
        var output = zip(signal, background).map { $0 + gain * $1 }
        let peak = output.reduce(Float(1)) { max($0, abs($1)) }
        for i in output.indices { output[i] /= peak }
        return output
    }

    private func read(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let fmt = file.processingFormat
        let n = AVAudioFrameCount(file.length)
        guard fmt.sampleRate == 16000, fmt.channelCount == 1, n > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n),
              let data = buf.floatChannelData?[0] else { throw CocoaError(.fileReadCorruptFile) }
        defer { data.update(repeating: 0, count: Int(n)) }
        try file.read(into: buf)
        guard buf.frameLength == n else { throw CocoaError(.fileReadCorruptFile) }
        return Array(UnsafeBufferPointer(start: data, count: Int(n)))
    }

    private func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private func edits(_ ref: [String], _ got: [String]) -> Int {
        var row = Array(0...got.count)
        for (i, x) in ref.enumerated() {
            var next = [i + 1]
            for (j, y) in got.enumerated() {
                next.append(min(row[j] + (x == y ? 0 : 1), row[j+1] + 1, next[j] + 1))
            }
            row = next
        }
        return row[got.count]
    }

    // Opt-in. Only aggregate counts leave the test process.
    func testSpeechGateWithCompetingVoices() async throws {
        try await runMixtures(decode: false)
    }

    func testOfflineSpeech() async throws {
        try await runMixtures(decode: true)
    }

    private func runMixtures(decode: Bool) async throws {
        guard let path = ProcessInfo.processInfo.environment["KALAM_OFFLINE_READ"] else {
            throw XCTSkip("Set KALAM_OFFLINE_READ to the prepared fixture directory")
        }
        let root = URL(fileURLWithPath: path)
        let lines = try String(contentsOf: root.appendingPathComponent("refs.tsv"), encoding: .utf8)
            .split(separator: "\n")
        let refs = try lines.map { line in
            words(String(try XCTUnwrap(line.split(separator: "\t").dropFirst().first)))
        }
        guard refs.count == 5 else { return XCTFail("Expected five clips") }
        var clips: [[Float]] = []
        defer { for i in clips.indices { clips[i].secureZero() } }
        for i in 1...5 { clips.append(try read(root.appendingPathComponent("\(i).wav"))) }
        guard ModelHub.offlineMode else { return XCTFail("Offline mode required") }
        let manager: AsrManager?
        if decode {
            let models = try await AsrModels.load(from: root.appendingPathComponent("parakeet-ultra"), version: .ultra)
            manager = AsrManager(config: .default, models: models)
        } else {
            manager = nil
        }
        let levels: [Int?] = [nil, 20, 10, 5, 0]
        let faults = ["healthy", "silence", "stall"]
        var checked = 0
        for trial in 0..<5 {
            for i in clips.indices {
                var bed = Array(repeating: Float.zero, count: clips[i].count)
                defer { bed.secureZero() }
                for j in clips.indices where i != j {
                    let offset = (trial + 1) * (7919 + 1327 * j)
                    for k in bed.indices { bed[k] += clips[j][(k + offset) % clips[j].count] }
                }
                for step in levels.indices {
                    let level = levels[(step + trial) % levels.count]
                    var target = level.map { mix(clips[i], bed, Double($0)) } ?? clips[i].map { $0 }
                    defer { target.secureZero() }
                    var firstResult: [String]?
                    for turn in faults.indices {
                        let fault = faults[(turn + trial + i) % faults.count]
                        var input = target.map { $0 }
                        inject(&input, fault)
                        let primaryStats = stats(input)
                        let primary = CapturedPCM(consume input)
                        // A clean alternate must not displace a functioning noisy primary.
                        let alternate = fault == "healthy" ? clips[(i + 1) % clips.count] : target
                        let backup = CapturedPCM(alternate.map { $0 })
                        let winner = BackupMicrophone.selectForDelivery(primary: primary, stats: primaryStats,
                            backup: backup, backupStats: stats(alternate), holdMs: target.count / 16)
                        var pcm = winner.take()
                        defer { pcm.secureZero() }
                        XCTAssertEqual(winner === backup, fault != "healthy")
                        XCTAssertTrue(pcm.elementsEqual(target))
                        XCTAssertEqual(primary.count + backup.count, 0)
                        checked += 1
                        guard let manager else { continue }
                        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
                        let result = try await manager.transcribe(pcm, decoderState: &state)
                        let got = words(result.text)
                        if let firstResult { XCTAssertTrue(firstResult == got, "Source-dependent decode") }
                        else { firstResult = got }
                        let ref = refs[i]
                        let counts = [ref.count, edits(ref, got), got.first == ref.first ? 1 : 0,
                                      got.last == ref.last ? 1 : 0, pcm.count, got.count]
                        let label = level.map(String.init) ?? "clean"
                        print("OFFLINE,\(trial+1),\(i+1),\(label),\(fault)," + counts.map(String.init).joined(separator: ","))
                    }
                }
            }
        }
        XCTAssertEqual(checked, 375)
    }

    func testDelayedBackupSpeech() async throws {
        guard let path = ProcessInfo.processInfo.environment["KALAM_OFFLINE_READ"] else {
            throw XCTSkip("Set KALAM_OFFLINE_READ to the prepared fixture directory")
        }
        let root = URL(fileURLWithPath: path)
        let lines = try String(contentsOf: root.appendingPathComponent("refs.tsv"), encoding: .utf8)
            .split(separator: "\n")
        guard lines.count == 5, ModelHub.offlineMode else { return XCTFail("Offline preflight") }
        let models = try await AsrModels.load(from: root.appendingPathComponent("parakeet-ultra"), version: .ultra)
        let manager = AsrManager(config: .default, models: models)
        for (index, line) in lines.enumerated() {
            var samples = try read(root.appendingPathComponent("\(index+1).wav"))
            defer { samples.secureZero() }
            let ref = words(String(try XCTUnwrap(line.split(separator: "\t").dropFirst().first)))
            for lag in [0, 160, 184, 220, 221] {
                var clipped = Array(samples.dropFirst(lag * 16))
                defer { clipped.secureZero() }
                let backupStats = stats(clipped)
                let accept = lag <= 220
                for fault in ["silence", "stall"] {
                    var input = samples.map { $0 }
                    inject(&input, fault)
                    let primaryStats = stats(input)
                    let primary = CapturedPCM(consume input)
                    let backup = CapturedPCM(clipped.map { $0 })
                    let start = ContinuousClock.now
                    let winner = BackupMicrophone.selectForDelivery(primary: primary, stats: primaryStats,
                        backup: backup, backupStats: backupStats, holdMs: samples.count / 16, openingLagMs: lag)
                    let micros = Int(start.duration(to: .now).millisecondsDouble * 1000)
                    XCTAssertEqual(winner === backup, accept)
                    XCTAssertEqual((accept ? primary : backup).count, 0)
                    var pcm = winner.take()
                    defer { pcm.secureZero() }
                    if accept { XCTAssertTrue(pcm.elementsEqual(clipped)) }
                    // Both faults yield the same selected backup. Decode it once.
                    if fault == "stall" && accept { continue }
                    let decode = accept || fault == "stall"
                    var got: [String] = []
                    if decode {
                        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
                        got = words(try await manager.transcribe(pcm, decoderState: &state).text)
                    }
                    let counts = [index+1, lag, winner === backup ? 1 : 0, pcm.count, ref.count,
                                  decode ? edits(ref, got) : -1, got.first == ref.first ? 1 : 0,
                                  got.last == ref.last ? 1 : 0, micros]
                    print("ONSET,\(fault)," + counts.map(String.init).joined(separator: ","))
                }
            }
        }
    }
}
