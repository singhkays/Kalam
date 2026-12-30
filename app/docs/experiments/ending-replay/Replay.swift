import AVFoundation
import Darwin
import Foundation
@preconcurrency import FluidAudio

private struct Options {
    var modelDir: String = ""
    var modelVersion: AsrModelVersion = .ultra
    var originalDir: String = ""
    var normalizedDir: String = ""
    var referencesPath: String = ""
    var cutsMs: [Int] = [40, 80, 160, 320]
    var padMs: Int = 300
}

private func printUsage(to stream: UnsafeMutablePointer<FILE>) {
    let usage = """
    Usage: replay --model-dir <dir> --original-dir <dir> --normalized-dir <dir> --references <file> [options]

    Required:
      --model-dir <dir>         Local Parakeet model directory (offline only)
      --original-dir <dir>      Directory containing 001.wav..NNN.wav at original level
      --normalized-dir <dir>    Directory containing matching 001.wav..NNN.wav at normalized level
      --references <file>       TSV file with reference text in column 2 (1-indexed)

    Options:
      --model-version <v>       ultra (default) or v2
      --cuts <csv>              Comma-separated positive cut offsets in ms (default: 40,80,160,320)
      --pad-ms <int>            SilenceTrimmer padMs (default: 300)
      -h, --help                Show this help and exit
    """
    fputs(usage, stream)
}

private func failUsage(_ message: String) -> Never {
    fputs("error: \(message)\n\n", stderr)
    printUsage(to: stderr)
    exit(2)
}

private func failRuntime(_ message: String) -> Never {
    fputs("error: \(message)\n", stderr)
    exit(1)
}

private func parseArgs(_ args: [String]) -> Options {
    var opts = Options()
    var i = 1
    func requireValue(_ flag: String) -> String {
        guard i + 1 < args.count else { failUsage("missing value for \(flag)") }
        i += 1
        return args[i]
    }

    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            printUsage(to: stdout)
            exit(0)
        case "--model-dir":
            opts.modelDir = requireValue(arg)
        case "--model-version":
            let raw = requireValue(arg)
            switch raw {
            case "ultra":
                opts.modelVersion = .ultra
            case "v2":
                opts.modelVersion = .v2
            default:
                failUsage("invalid --model-version '\(raw)' (expected 'ultra' or 'v2')")
            }
        case "--original-dir":
            opts.originalDir = requireValue(arg)
        case "--normalized-dir":
            opts.normalizedDir = requireValue(arg)
        case "--references":
            opts.referencesPath = requireValue(arg)
        case "--cuts":
            let raw = requireValue(arg)
            if raw.trimmingCharacters(in: .whitespaces).isEmpty {
                opts.cutsMs = []
            } else {
                var parsed: [Int] = []
                var seen = Set<Int>()
                for piece in raw.split(separator: ",", omittingEmptySubsequences: false) {
                    let trimmed = piece.trimmingCharacters(in: .whitespaces)
                    guard let value = Int(trimmed), value > 0 else {
                        failUsage("invalid cut offset '\(trimmed)' in --cuts (expected positive integer ms)")
                    }
                    guard seen.insert(value).inserted else {
                        failUsage("duplicate cut offset '\(value)' in --cuts")
                    }
                    parsed.append(value)
                }
                opts.cutsMs = parsed
            }
        case "--pad-ms":
            let raw = requireValue(arg)
            guard let value = Int(raw), value >= 0 else {
                failUsage("invalid --pad-ms '\(raw)' (expected non-negative integer)")
            }
            opts.padMs = value
        default:
            failUsage("unknown argument '\(arg)'")
        }
        i += 1
    }

    if opts.modelDir.isEmpty { failUsage("--model-dir is required") }
    if opts.originalDir.isEmpty { failUsage("--original-dir is required") }
    if opts.normalizedDir.isEmpty { failUsage("--normalized-dir is required") }
    if opts.referencesPath.isEmpty { failUsage("--references is required") }
    return opts
}

private func tokens(_ s: String) -> [String] {
    s.lowercased()
        .replacingOccurrences(of: "’", with: "")
        .replacingOccurrences(of: "'", with: "")
        .split { !$0.isNumber && !$0.isLetter }
        .map(String.init)
}

private func edits(_ a: [String], _ b: [String]) -> Int {
    var prev = Array(0...b.count)
    for (i, x) in a.enumerated() {
        var curr = [i + 1]
        curr.reserveCapacity(b.count + 1)
        for (j, y) in b.enumerated() {
            curr.append(min(curr[j] + 1, prev[j + 1] + 1, prev[j] + (x == y ? 0 : 1)))
        }
        prev = curr
    }
    return prev.last ?? 0
}

private func loadMono16kAudio(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    guard format.sampleRate == 16_000, format.channelCount == 1 else {
        throw NSError(
            domain: "Kalam.EndingReplay",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Expected 16 kHz mono WAV at \(url.lastPathComponent), got \(format.sampleRate) Hz / \(format.channelCount) ch"
            ]
        )
    }
    let frameCap = AVAudioFrameCount(file.length)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCap) else {
        throw NSError(
            domain: "Kalam.EndingReplay",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Failed to allocate PCM buffer for \(url.lastPathComponent)"]
        )
    }
    try file.read(into: buffer)
    guard let channel = buffer.floatChannelData?[0] else {
        throw NSError(
            domain: "Kalam.EndingReplay",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "Missing float channel data in \(url.lastPathComponent)"]
        )
    }
    let count = Int(buffer.frameLength)
    defer { _ = memset_s(channel, count * MemoryLayout<Float>.size, 0, count * MemoryLayout<Float>.size) }
    return Array(UnsafeBufferPointer(start: channel, count: count))
}

private struct ProcessSample {
    let cpu = clock()
    var footprint: UInt64 = 0
    var energy: UInt64 = 0

    init() {
        var usage = rusage_info_v6()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
            }
        }
        if status == 0 {
            footprint = usage.ri_phys_footprint
            energy = usage.ri_energy_nj
        }
    }
}

@main
struct EndingReplayProbe {
    static func main() async throws {
        let opts = parseArgs(CommandLine.arguments)

        // Hard invariants: strictly offline, quiet FluidAudio logger.
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
        ModelHub.offlineMode = true

        let modelURL = URL(fileURLWithPath: opts.modelDir, isDirectory: true)
        let originalURL = URL(fileURLWithPath: opts.originalDir, isDirectory: true)
        let normalizedURL = URL(fileURLWithPath: opts.normalizedDir, isDirectory: true)
        let referencesURL = URL(fileURLWithPath: opts.referencesPath, isDirectory: false)

        let fm = FileManager.default
        guard fm.fileExists(atPath: referencesURL.path) else {
            failRuntime("references file not found: \(referencesURL.path)")
        }

        let rawLines = try String(contentsOf: referencesURL, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
        guard !rawLines.isEmpty else {
            failRuntime("references file is empty: \(referencesURL.path)")
        }

        let benchmark = ProcessInfo.processInfo.environment["KALAM_REPLAY_BENCHMARK"] == "1"
        var written: [[String]] = []
        var refs: [[String]] = []
        refs.reserveCapacity(rawLines.count)
        for (idx, line) in rawLines.enumerated() {
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard cols.count >= 2 else {
                failRuntime("references line \(idx + 1) does not have at least 2 tab-separated columns")
            }
            refs.append(tokens(String(cols[1])))
            if benchmark {
                guard cols.count == 3, Int(cols[0]) == idx + 1,
                      !refs[idx].isEmpty, !tokens(String(cols[2])).isEmpty else {
                    failRuntime("invalid benchmark reference at row \(idx + 1)")
                }
                written.append(tokens(String(cols[2])))
            }
        }

        // Validate every %03d.wav exists in both fixture sets before loading models.
        for i in 1...refs.count {
            let name = String(format: "%03d.wav", i)
            let origPath = originalURL.appendingPathComponent(name).path
            let normPath = normalizedURL.appendingPathComponent(name).path
            guard fm.fileExists(atPath: origPath) else {
                failRuntime("missing original fixture: \(origPath)")
            }
            guard fm.fileExists(atPath: normPath) else {
                failRuntime("missing normalized fixture: \(normPath)")
            }
        }

        guard AsrModels.modelsExist(at: modelURL, version: opts.modelVersion) else {
            failRuntime("required model files missing at \(modelURL.path) for version \(opts.modelVersion)")
        }

        let models = try await AsrModels.load(from: modelURL, version: opts.modelVersion)
        let defaults = ASRConfig.default
        let config = ASRConfig(
            sampleRate: defaults.sampleRate,
            tdtConfig: defaults.tdtConfig,
            encoderHiddenSize: defaults.encoderHiddenSize,
            parallelChunkConcurrency: 4,
            streamingEnabled: defaults.streamingEnabled,
            streamingThreshold: defaults.streamingThreshold,
            dualDecodeArbitration: false
        )
        let manager = AsrManager(config: config, models: models)
        let decoderLayers = await manager.decoderLayerCount

        let extra = ",first,normalizedWords,normalizedErrors,cpuUs,footprintBytes,energyNj"
        print("clip,normalized,cutMs,refWords,errors,last,last3,decodeMs,preparedSamples,identical" + (benchmark ? extra : ""))

        let offsets = opts.cutsMs
        for i in 1...refs.count {
            let expected = refs[i - 1]
            let name = String(format: "%03d.wav", i)
            for k in 0...1 {
                let level = (i + k) % 2
                let fixtureRoot = level == 0 ? originalURL : normalizedURL
                var source = try loadMono16kAudio(fixtureRoot.appendingPathComponent(name))
                defer { source.secureZero() }

                var fullTokens: [String] = []
                let shift = offsets.isEmpty ? 0 : i % offsets.count
                let rotatedOffsets = Array(offsets.dropFirst(shift)) + Array(offsets.prefix(shift))
                let prefix = (i == 1 && k == 0) ? [-1, 0] : [0]

                for cut in prefix + rotatedOffsets {
                    let dropSamples = max(0, cut) * 16
                    var raw: [Float]
                    if dropSamples >= source.count {
                        raw = []
                    } else {
                        raw = source.dropLast(dropSamples).withUnsafeBufferPointer { Array($0) }
                    }
                    defer { raw.secureZero() }

                    var input = SilenceTrimmer.trimAndNormalize(
                        samples: raw,
                        sampleRate: 16_000,
                        padMs: opts.padMs
                    )
                    defer { input.secureZero() }

                    var state = TdtDecoderState.make(decoderLayers: decoderLayers)
                    let before = benchmark ? ProcessSample() : nil
                    let start = DispatchTime.now().uptimeNanoseconds
                    let result = try await manager.transcribe(input, decoderState: &state, reuse: nil)
                    let decodeMs = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                    let after = benchmark ? ProcessSample() : nil

                    if cut < 0 { continue }

                    let observed = tokens(result.text)
                    if cut == 0 { fullTokens = observed }

                    let lastMatch = (!expected.isEmpty && expected.last == observed.last) ? 1 : 0
                    let last3Match = expected.suffix(3).elementsEqual(observed.suffix(3)) ? 1 : 0
                    let identicalMatch = (observed == fullTokens) ? 1 : 0
                    var counts = [
                        i,
                        level,
                        cut,
                        expected.count,
                        edits(expected, observed),
                        lastMatch,
                        last3Match,
                        decodeMs,
                        input.count,
                        identicalMatch
                    ]
                    if let before, let after {
                        let target = written[i - 1]
                        let cpuUs = (after.cpu - before.cpu) * 1_000_000 / CLOCKS_PER_SEC
                        let energy = after.energy >= before.energy && before.energy > 0
                            ? after.energy - before.energy : 0
                        counts += [
                            expected.first == observed.first ? 1 : 0,
                            target.count, edits(target, observed),
                            Int(cpuUs), Int(after.footprint), Int(energy)
                        ]
                    }
                    print(counts.map(String.init).joined(separator: ","))
                }
            }
        }
    }
}
