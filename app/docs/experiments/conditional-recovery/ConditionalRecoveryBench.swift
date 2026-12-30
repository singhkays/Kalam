import CryptoKit
import Foundation
@preconcurrency import FluidAudio

private let expectedSileroSHA256 = "0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6"

private func tokens(_ s: String) -> [String] {
    s.lowercased()
        .replacingOccurrences(of: "’", with: "")
        .replacingOccurrences(of: "'", with: "")
        .split { !$0.isNumber && !$0.isLetter }
        .map(String.init)
}

private func edits(_ a: [String], _ b: [String]) -> Int {
    var v = Array(0...b.count)
    for (i, x) in a.enumerated() {
        var w = [i + 1]
        w.reserveCapacity(b.count + 1)
        for (j, y) in b.enumerated() {
            w.append(min(w[j] + 1, v[j + 1] + 1, v[j] + (x == y ? 0 : 1)))
        }
        v = w
    }
    return v.last!
}

private func cpuNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) }
private func wallNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

private func verifySHA256(path: String, expected: String) throws {
    let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    precondition(digest == expected, "SHA-256 mismatch for \(path): got \(digest), expected \(expected)")
}

private struct Options {
    var mode = "self-test"
    var suite = "main"
    var fiveDir = ""
    var sileroModel = ""
    var modelName = "ultra"
    var modelDir = ""
    var decodeScope = "all"

    static func parse(_ args: [String]) -> Options {
        var o = Options()
        var i = 1
        while i < args.count {
            let flag = args[i]
            precondition(i + 1 < args.count, "Missing value for \(flag)")
            let val = args[i + 1]
            switch flag {
            case "--mode": o.mode = val
            case "--suite": o.suite = val
            case "--five-dir": o.fiveDir = val
            case "--silero-model": o.sileroModel = val
            case "--model": o.modelName = val
            case "--model-dir": o.modelDir = val
            case "--decode-scope": o.decodeScope = val
            default: preconditionFailure("Unknown flag: \(flag)")
            }
            i += 2
        }
        if o.sileroModel.isEmpty && !o.fiveDir.isEmpty {
            o.sileroModel = (o.fiveDir as NSString).appendingPathComponent("../silero.gguf")
        }
        return o
    }
}

private struct ClipItem {
    let group: String
    let id: Int
    let isSpeech: Bool
    let ref: [String]
    let load: () throws -> [Float]
}

// MARK: - Suite builders (strictly mirroring five/Bench.swift, five/boundary.py, five/validation/)

@MainActor
private func forEachClip(
    suite: String,
    fiveDir: String,
    visit: (String, [Float], Bool, [String]) async throws -> Void
) async throws {
    let fiveURL = URL(fileURLWithPath: fiveDir, isDirectory: true)
    let fixturesURL = fiveURL.appendingPathComponent("fixtures", isDirectory: true)
    let vocabURL = fiveURL.appendingPathComponent("../DD/SourcePackages/checkouts/FluidAudio/Tests/FluidAudioTests/ASR/Parakeet/SlidingWindow/Fixtures/Vocabulary", isDirectory: true)
    let c = Corpus(root: fixturesURL, vocabulary: vocabURL)

    var warm = SileroFixtures.keyboard(seed: 1)
    defer { warm.secureZero() }
    try await visit("warm", warm, false, [])

    switch suite {
    case "main":
        let resDir = fiveURL.appendingPathComponent("../build8/stage/Kalam Latency v8.app/Contents/Resources", isDirectory: true)
        let refs = try String(contentsOf: resDir.appendingPathComponent("selection.tsv"), encoding: .utf8)
            .split(separator: "\n")
            .map { tokens(String($0.split(separator: "\t")[1])) }
        try await c.replay { g, x, _ in
            try await visit(g.rawValue, x, g.speech, g.short ? [g == .okay ? "okay" : "yes"] : [])
        }
        for i in 1...20 {
            var v = try c.read(resDir.appendingPathComponent(String(format: "%03d.wav", i)))
            defer { v.secureZero() }
            try await visit("clean", v, true, refs[i - 1])
            var bed = SileroFixtures.fan(count: v.count + 32_000, level: 0.01, seed: i)
            defer { bed.secureZero() }
            c.adjust(&bed, rmsDB: -33)
            try await visit("steady", bed, false, [])
            for db: Float in [-3, 0, 4.5] {
                c.adjust(&v, rmsDB: -33 + db)
                var mix = bed.withUnsafeBufferPointer { Array($0) }
                defer { mix.secureZero() }
                for j in v.indices { mix[16_000 + j] += v[j] }
                try await visit("fan" + String(db), mix, true, refs[i - 1])
            }
            for j in bed.indices where j % 64_000 >= 32_000 { bed[j] *= 1.9 }
            try await visit("cycling", bed, false, [])
        }

    case "stress":
        let resDir = fiveURL.appendingPathComponent("../build8/stage/Kalam Latency v8.app/Contents/Resources", isDirectory: true)
        let refs = try String(contentsOf: resDir.appendingPathComponent("selection.tsv"), encoding: .utf8)
            .split(separator: "\n")
            .map { tokens(String($0.split(separator: "\t")[1])) }
        for i in 1...20 {
            var v = try c.read(resDir.appendingPathComponent(String(format: "%03d.wav", i)))
            defer { v.secureZero() }
            var bed = SileroFixtures.fan(count: v.count + 32_000, level: 0.01, seed: i)
            defer { bed.secureZero() }
            c.adjust(&bed, rmsDB: -33)
            c.adjust(&v, rmsDB: -28.5)
            var mix = bed.withUnsafeBufferPointer { Array($0) }
            defer { mix.secureZero() }
            for j in v.indices { mix[16_000 + j] += v[j] }
            for start in stride(from: 0, through: mix.count - 320, by: 320) {
                let p = mix[start..<(start + 320)].reduce(Float.zero) { $0 + $1 * $1 } / 320
                let gain = min(1, pow(Float(10), -28 / 20.0) / sqrt(p))
                for j in start..<(start + 320) { mix[j] *= gain }
            }
            try await visit("capped", mix, true, refs[i - 1])
            for j in bed.indices where j % 64_000 >= 32_000 { bed[j] *= pow(Float(10), 5 / 20.0) }
            try await visit("pulse", bed, false, [])
        }

    case "holdout":
        let valURL = fiveURL.appendingPathComponent("validation", isDirectory: true)
        let entries = try String(contentsOf: valURL.appendingPathComponent("ids.tsv"), encoding: .utf8)
            .split(separator: "\n")
        precondition(entries.count == 40)

        let primaryRooms = ["DWASHING", "OOFFICE", "STRAFFIC", "DKITCHEN"]
        let allRooms = ["DWASHING", "OOFFICE", "STRAFFIC", "DKITCHEN", "NRIVER", "TCAR"]

        // A. 160 low-SNR real-room speech mixtures + 40 primary noise controls + 40 river/car noise controls
        // Primary 4 rooms (-6 dB, -9 dB) + noise control
        for i in 0..<40 {
            let row = entries[i].split(separator: "\t")
            let parts = row[1].split(separator: "-")
            let file = "LibriSpeech/dev-clean/\(parts[0])/\(parts[1])/\(parts[0])-\(parts[1]).trans.txt"
            let lines = try String(contentsOf: valURL.appendingPathComponent(file), encoding: .utf8).split(separator: "\n")
            let ref = tokens(String(lines.first { $0.hasPrefix(String(row[1]) + " ") }!.dropFirst(row[1].count + 1)))
            var voice = try c.read(valURL.appendingPathComponent("input/\(i).wav"))
            defer { voice.secureZero() }
            precondition(!ref.isEmpty && voice.count == Int(row[2]))

            let room = primaryRooms[i % 4]
            var bed = try c.read(valURL.appendingPathComponent(room + ".wav"), start: 16_000 * (1 + 29 * (i / 4)), count: voice.count + 32_000)
            defer { bed.secureZero() }
            c.adjust(&bed, rmsDB: -33)
            try await visit("nfull-" + room, bed, false, [])

            let concurrent = bed[16_000..<(16_000 + voice.count)]
            let rms = sqrt(concurrent.reduce(Float.zero) { $0 + $1 * $1 } / Float(voice.count))
            for (snr, tag): (Float, String) in [(-6, "m6"), (-9, "m9")] {
                c.adjust(&voice, rmsDB: 20 * log10(rms) + snr)
                var mix = bed.withUnsafeBufferPointer { Array($0) }
                defer { mix.secureZero() }
                for h in voice.indices { mix[16_000 + h] += voice[h] }
                let peak = mix.reduce(Float.zero) { max($0, abs($1)) }
                if peak > 1 { for h in mix.indices { mix[h] *= 0.99 / peak } }
                try await visit("mix-\(room)-\(tag)", mix, true, ref)
            }
        }

        // Extra 2 rooms (NRIVER 0..<20, TCAR 20..<40) matching five/validation/extra/Main.swift
        var offset = 0
        for i in 0..<40 {
            let row = entries[i].split(separator: "\t")
            let parts = row[1].split(separator: "-")
            let file = "LibriSpeech/dev-clean/\(parts[0])/\(parts[1])/\(parts[0])-\(parts[1]).trans.txt"
            let lines = try String(contentsOf: valURL.appendingPathComponent(file), encoding: .utf8).split(separator: "\n")
            let ref = tokens(String(lines.first { $0.hasPrefix(String(row[1]) + " ") }!.dropFirst(row[1].count + 1)))
            var voice = try c.read(valURL.appendingPathComponent("input/\(i).wav"))
            defer { voice.secureZero() }
            precondition(!ref.isEmpty && voice.count == Int(row[2]))

            if i % 20 == 0 { offset = 0 }
            let room = i < 20 ? "NRIVER" : "TCAR"
            var bed = try c.read(valURL.appendingPathComponent(room + ".wav"), start: offset, count: voice.count + 32_000)
            offset += voice.count + 32_000
            defer { bed.secureZero() }
            c.adjust(&bed, rmsDB: -33)
            try await visit("nfull-" + room, bed, false, [])

            let concurrent = bed[16_000..<(16_000 + voice.count)]
            let rms = sqrt(concurrent.reduce(Float.zero) { $0 + $1 * $1 } / Float(voice.count))
            for (snr, tag): (Float, String) in [(-6, "m6"), (-9, "m9")] {
                c.adjust(&voice, rmsDB: 20 * log10(rms) + snr)
                var mix = bed.withUnsafeBufferPointer { Array($0) }
                defer { mix.secureZero() }
                for h in voice.indices { mix[16_000 + h] += voice[h] }
                let peak = mix.reduce(Float.zero) { max($0, abs($1)) }
                if peak > 1 { for h in mix.indices { mix[h] *= 0.99 / peak } }
                try await visit("mix-\(room)-\(tag)", mix, true, ref)
            }
        }

        // B. 120 strictly non-overlapping 5-second DEMAND background controls (20 per room)
        for room in allRooms {
            for k in 0..<20 {
                let start = 16_000 * (5 + 14 * k)
                var slice = try c.read(valURL.appendingPathComponent(room + ".wav"), start: start, count: 80_000)
                defer { slice.secureZero() }
                c.adjust(&slice, rmsDB: -33)
                try await visit("n5s-" + room, slice, false, [])
            }
        }

    default:
        preconditionFailure("Unknown suite: \(suite)")
    }
}

@main struct ConditionalRecoveryBench {
    @MainActor static func main() async throws {
        ModelHub.offlineMode = true
        AppLogger.minimumLevel = .warning
        transcribe_log_set({ _, _, _ in }, nil)

        let opts = Options.parse(CommandLine.arguments)
        RecoveryRulesSelfTest.run()
        if opts.mode == "self-test" {
            if !opts.sileroModel.isEmpty {
                try verifySHA256(path: opts.sileroModel, expected: expectedSileroSHA256)
                print("silero-sha256 OK")
            }
            return
        }

        precondition(!opts.fiveDir.isEmpty, "--five-dir is required")
        try verifySHA256(path: opts.sileroModel, expected: expectedSileroSHA256)

        switch opts.mode {
        case "inspect-dev":
            precondition(opts.suite == "main" || opts.suite == "stress", "inspect-dev is strictly for dev suites (main/stress)")
            var id = 0
            print("group,id,isSpeech,durMs,stockAccept,preGate,hpfAccept,hpfMaxRun,hpfFloor,hpfPeak,modAccept,modSustFrames,modMaxRun,modP95,modDb,sylRatio,hexMs")
            try await forEachClip(suite: opts.suite, fiveDir: opts.fiveDir) { name, x, isSpeech, _ in
                id += 1
                if name == "warm" { return }
                var p = SilenceTrimmer.trimAndNormalizeWithEnergies(samples: x, sampleRate: 16_000, padMs: 300)
                let stock = SpeechQualityGuard.diagnose(energiesDb: p.energiesDb).verdict
                p.samples.secureZero()
                if stock { return }
                let pre = SustainedPreGate.isEligible(x)
                let hpf = HPFSideChainRecovery.diagnose(x)
                let mod = SpeechBandModulationRecovery.analyze(x)
                let hex = HexAdaptiveRecovery.speechMs(x)
                print(String(
                    format: "%@,%d,%d,%d,0,%d,%d,%d,%.2f,%.2f,%d,%d,%d,%.2f,%.3f,%.3f,%d",
                    name, id, isSpeech ? 1 : 0, (x.count * 1000) / 16_000,
                    pre ? 1 : 0,
                    hpf.verdict ? 1 : 0, hpf.maxRunWindows, hpf.noiseFloorDb, hpf.peakDb,
                    mod.verdict ? 1 : 0, mod.sustainedFrames, mod.maxRunFrames, mod.p95Db, mod.mod3to8Db, mod.sylRatio,
                    hex
                ))
            }

        case "gate":
            let detector = Detector(path: opts.sileroModel)
            let numPolicies = RecoveryPolicy.allCases.count
            var id = 0
            try await forEachClip(suite: opts.suite, fiveDir: opts.fiveDir) { name, x, isSpeech, _ in
                id += 1
                precondition(x.allSatisfy { $0.isFinite && abs($0) <= 1 })
                var baselineVerdicts = [Int]()
                var baselineInvoked = [Int]()
                for rep in 0..<5 {
                    var verdicts = [Int](repeating: 0, count: numPolicies)
                    var invoked = [Int](repeating: 0, count: numPolicies)
                    var elapsed = [Int](repeating: 0, count: numPolicies)
                    var cost = [Int](repeating: 0, count: numPolicies)
                    for j in 0..<numPolicies {
                        let k = (j + id + rep) % numPolicies
                        let policy = RecoveryPolicy(rawValue: k)!
                        let u0 = cpuNs()
                        let t0 = wallNs()
                        var p = SilenceTrimmer.trimAndNormalizeWithEnergies(samples: x, sampleRate: 16_000, padMs: 300)
                        let stock = SpeechQualityGuard.diagnose(energiesDb: p.energiesDb).verdict
                        var ok = stock
                        var didInvoke = false
                        if !stock {
                            switch policy {
                            case .stock:
                                break
                            case .csAll:
                                didInvoke = true
                                ok = detector.hears(x, tuned: true)
                            case .csSust:
                                if SustainedPreGate.isEligible(x) {
                                    didInvoke = true
                                    ok = detector.hears(x, tuned: true)
                                }
                            case .csSustDef:
                                if SustainedPreGate.isEligible(x) {
                                    didInvoke = true
                                    ok = detector.hears(x, tuned: false)
                                }
                            case .eHex:
                                if SustainedPreGate.isEligible(x) {
                                    didInvoke = true
                                    ok = HexAdaptiveRecovery.speechMs(x) >= 1000
                                }
                            case .eHPF:
                                if SustainedPreGate.isEligible(x) {
                                    didInvoke = true
                                    ok = HPFSideChainRecovery.recovers(x)
                                }
                            case .eSpeechMod:
                                if SustainedPreGate.isEligible(x) {
                                    didInvoke = true
                                    ok = SpeechBandModulationRecovery.recovers(x)
                                }
                            }
                        }
                        p.samples.secureZero()
                        elapsed[k] = Int(wallNs() - t0)
                        cost[k] = Int(cpuNs() - u0)
                        verdicts[k] = ok ? 1 : 0
                        invoked[k] = didInvoke ? 1 : 0

                        // Acceptance-preservation invariant
                        if stock {
                            precondition(ok && !didInvoke, "Stock acceptance lost or recovery invoked on accepted clip \(name)#\(id)")
                        }
                    }
                    if rep == 0 {
                        baselineVerdicts = verdicts
                        baselineInvoked = invoked
                    } else {
                        precondition(verdicts == baselineVerdicts, "Non-deterministic verdict on \(name)#\(id)")
                        precondition(invoked == baselineInvoked, "Non-deterministic invocation on \(name)#\(id)")
                    }
                    let cols = [id, isSpeech ? 1 : 0, x.count, rep] + verdicts + invoked + elapsed + cost
                    print(name + "," + cols.map(String.init).joined(separator: ","))
                }
            }

        case "decode":
            precondition(!opts.modelDir.isEmpty, "--model-dir is required for decode")
            let version: AsrModelVersion = opts.modelName == "v2" ? .v2 : .ultra
            let models = try await AsrModels.load(from: URL(fileURLWithPath: opts.modelDir), version: version)
            let manager = AsrManager(config: .default, models: models)
            var id = 0
            try await forEachClip(suite: opts.suite, fiveDir: opts.fiveDir) { name, x, isSpeech, ref in
                id += 1
                precondition(x.allSatisfy { $0.isFinite && abs($0) <= 1 })
                var prep = SilenceTrimmer.trimAndNormalizeWithEnergies(samples: x, sampleRate: 16_000, padMs: 300)
                let stock = SpeechQualityGuard.diagnose(energiesDb: prep.energiesDb).verdict
                if opts.decodeScope == "rejected-only" && name != "warm" && stock {
                    prep.samples.secureZero()
                    let row = [id, isSpeech ? 1 : 0, 1, ref.count, 0, 0, 0, 0, 0, 0]
                    print(name + "," + row.map(String.init).joined(separator: ","))
                    return
                }
                var input = prep.samples
                prep.samples.removeAll()
                defer { input.secureZero() }
                if input.count < 4800 {
                    input.append(contentsOf: repeatElement(0, count: 4800 - input.count))
                }
                var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
                let t0 = wallNs()
                let u0 = cpuNs()
                let result = try await manager.transcribe(input, decoderState: &state, reuse: nil)
                let cost = cpuNs() - u0
                let elapsed = wallNs() - t0
                var hyp = tokens(result.text)
                if ref == ["okay"] && hyp == ["ok"] { hyp = ref }
                let row = [
                    id,
                    isSpeech ? 1 : 0,
                    stock ? 1 : 0,
                    ref.count,
                    edits(ref, hyp),
                    hyp.count,
                    Int(elapsed),
                    Int(cost),
                    (!ref.isEmpty && hyp.last == ref.last) ? 1 : 0,
                    (!ref.isEmpty && hyp.first == ref.first) ? 1 : 0,
                ]
                print(name + "," + row.map(String.init).joined(separator: ","))
            }

        default:
            preconditionFailure("Unknown mode: \(opts.mode)")
        }
    }
}
