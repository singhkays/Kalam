import Accelerate
import Foundation

// MARK: - Policies

enum RecoveryPolicy: Int, CaseIterable, Sendable {
    case stock = 0
    case csAll = 1
    case csSust = 2
    case csSustDef = 3
    case eHex = 4
    case eHPF = 5
    case eSpeechMod = 6

    var shortName: String {
        switch self {
        case .stock: return "S0"
        case .csAll: return "CS-All"
        case .csSust: return "CS-Sust"
        case .csSustDef: return "CS-SustDef"
        case .eHex: return "E-Hex"
        case .eHPF: return "E-HPF"
        case .eSpeechMod: return "E-SpeechMod"
        }
    }

    var displayName: String {
        switch self {
        case .stock: return "Stock (SpeechQualityGuard)"
        case .csAll: return "Conditional Silero 0.4/160 (all rejects)"
        case .csSust: return "Conditional Silero 0.4/160 (sustained)"
        case .csSustDef: return "Conditional Silero 0.5/250 (sustained)"
        case .eHex: return "Hex adaptive energy (sustained)"
        case .eHPF: return "220 Hz HPF side-chain guard (sustained)"
        case .eSpeechMod: return "250-3400 Hz + 3-8 Hz mod (sustained)"
        }
    }
}

// MARK: - Pre-gate for sustained speech recovery

enum SustainedPreGate {
    /// 1.5 s at 16 kHz.
    static let minSamples = 24_000
    /// ~ -50.5 dBFS peak amplitude.
    static let minPeakAmplitude: Float = 0.003

    static func isEligible(_ samples: [Float]) -> Bool {
        guard samples.count >= minSamples else { return false }
        var maxAbs: Float = 0
        vDSP_maxmgv(samples, 1, &maxAbs, vDSP_Length(samples.count))
        guard maxAbs.isFinite, maxAbs >= minPeakAmplitude else { return false }
        return samples.allSatisfy(\.isFinite)
    }
}

// MARK: - Biquad Cascade (vDSP_biquad, Audio EQ Cookbook Butterworth sections)

final class BiquadCascade: @unchecked Sendable {
    private let setup: vDSP_biquad_Setup
    private let sectionCount: Int

    init(sections: [[Double]]) {
        precondition(!sections.isEmpty)
        let coeffs = sections.flatMap { section -> [Double] in
            precondition(section.count == 5)
            return section
        }
        guard let created = vDSP_biquad_CreateSetup(coeffs, vDSP_Length(sections.count)) else {
            preconditionFailure("Failed to create vDSP_biquad_Setup")
        }
        self.setup = created
        self.sectionCount = sections.count
    }

    deinit {
        vDSP_biquad_DestroySetup(setup)
    }

    /// Second-order high-pass filter section `[b0/a0, b1/a0, b2/a0, a1/a0, a2/a0]`.
    static func hpfSection(cutoffHz: Double, sampleRate: Double = 16_000, q: Double) -> [Double] {
        let w0 = 2.0 * Double.pi * cutoffHz / sampleRate
        let cosW = cos(w0)
        let sinW = sin(w0)
        let alpha = sinW / (2.0 * q)
        let b0 = (1.0 + cosW) * 0.5
        let b1 = -(1.0 + cosW)
        let b2 = (1.0 + cosW) * 0.5
        let a0 = 1.0 + alpha
        let a1 = -2.0 * cosW
        let a2 = 1.0 - alpha
        return [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
    }

    /// Second-order low-pass filter section `[b0/a0, b1/a0, b2/a0, a1/a0, a2/a0]`.
    static func lpfSection(cutoffHz: Double, sampleRate: Double = 16_000, q: Double) -> [Double] {
        let w0 = 2.0 * Double.pi * cutoffHz / sampleRate
        let cosW = cos(w0)
        let sinW = sin(w0)
        let alpha = sinW / (2.0 * q)
        let b0 = (1.0 - cosW) * 0.5
        let b1 = 1.0 - cosW
        let b2 = (1.0 - cosW) * 0.5
        let a0 = 1.0 + alpha
        let a1 = -2.0 * cosW
        let a2 = 1.0 - alpha
        return [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
    }

    /// Filters `input` into a fresh array using a fresh per-call delay buffer.
    /// Callers must `secureZero()` the returned array when done.
    func filter(_ input: [Float]) -> [Float] {
        guard !input.isEmpty else { return [] }
        var output = [Float](repeating: 0, count: input.count)
        var delay = [Float](repeating: 0, count: 2 * sectionCount + 2)
        input.withUnsafeBufferPointer { inBuf in
            output.withUnsafeMutableBufferPointer { outBuf in
                vDSP_biquad(
                    setup,
                    &delay,
                    inBuf.baseAddress!,
                    1,
                    outBuf.baseAddress!,
                    1,
                    vDSP_Length(input.count)
                )
            }
        }
        return output
    }
}

// MARK: - E-Hex (exact port of five/Rules.swift adaptive(_:))

enum HexAdaptiveRecovery {
    static func speechMs(_ x: [Float]) -> Int {
        guard x.count >= 320 else { return 0 }
        var a = [Float]()
        a.reserveCapacity(x.count / 320)
        for i in stride(from: 0, through: x.count - 320, by: 320) {
            let f = x[i..<(i + 320)]
            let m = f.reduce(0, +) / 320
            let p = f.reduce(Float.zero) { $0 + ($1 - m) * ($1 - m) } / 320
            a.append(10 * log10(max(p, 1e-18)))
        }
        guard a.count >= 20 else { return 0 }
        var w = [Float]()
        w.reserveCapacity(a.count - 4)
        for i in 0...(a.count - 5) {
            let p = a[i..<(i + 5)].reduce(Float.zero) { $0 + pow(10, $1 / 10) }
            w.append(10 * log10(p / 5))
        }
        let floor = w.sorted()[(w.count - 1) / 10]
        if floor < -45 { return 0 }
        let t = floor + 4
        var start = 0
        var total = 0
        for i in 0...w.count where i == w.count || w[i] < t {
            if i - start >= 15 {
                let f = a[start..<(i + 4)]
                if f.filter({ $0 >= t }).count * 4 >= 3 * f.count {
                    total += i - start
                }
            }
            start = i + 1
        }
        return total * 20
    }
}

// MARK: - E-HPF (4th-order Butterworth 220 Hz HPF side-chain + production guard)

enum HPFSideChainRecovery {
    static let sampleRate = 16_000
    static let settleDropSamples = 320 // 20 ms
    static let q1 = 0.541196100146197
    static let q2 = 1.3065629648763766

    static let cascade = BiquadCascade(sections: [
        BiquadCascade.hpfSection(cutoffHz: 220.0, sampleRate: Double(sampleRate), q: q1),
        BiquadCascade.hpfSection(cutoffHz: 220.0, sampleRate: Double(sampleRate), q: q2),
    ])

    static func diagnose(_ raw: [Float]) -> SpeechQualityGuard.Diagnostics {
        var filtered = cascade.filter(raw)
        defer { filtered.secureZero() }
        guard filtered.count > settleDropSamples else {
            return SpeechQualityGuard.diagnose(energiesDb: [])
        }
        let energies = SilenceTrimmer.windowedEnergiesDb(
            samples: filtered,
            sampleRate: sampleRate,
            windowMs: 20,
            droppingLeadingSamples: settleDropSamples
        )
        return SpeechQualityGuard.diagnose(energiesDb: energies)
    }

    static func recovers(_ raw: [Float]) -> Bool {
        diagnose(raw).verdict
    }
}

// MARK: - E-SpeechMod (250-3400 Hz band + sustained excess + 3-8 Hz syllabic modulation)

enum SpeechBandModulationRecovery {
    struct Features: Sendable {
        let energyCount: Int
        let floor5Db: Float
        let p95Db: Float
        let sustainedFrames: Int
        let maxRunFrames: Int
        let mod3to8Db: Double
        let sylRatio: Double
        let verdict: Bool
    }

    static let sampleRate = 16_000
    static let settleDropSamples = 320 // 20 ms
    static let envelopeRateHz = 50.0     // 20 ms windows
    static let q1 = 0.541196100146197
    static let q2 = 1.3065629648763766
    static let qButter = 0.7071067811865476

    static let minEnergies = 50
    static let minP95Db: Float = -52.0
    static let marginDb: Float = 4.0
    static let minRunFrames = 6          // 120 ms
    static let minSustainedFrames = 18   // 360 ms total inside >=120 ms runs
    static let minMod3to8Db: Double = 1.2
    static let minSylRatio: Double = 0.10

    static let cascade = BiquadCascade(sections: [
        BiquadCascade.hpfSection(cutoffHz: 250.0, sampleRate: Double(sampleRate), q: q1),
        BiquadCascade.hpfSection(cutoffHz: 250.0, sampleRate: Double(sampleRate), q: q2),
        BiquadCascade.lpfSection(cutoffHz: 3400.0, sampleRate: Double(sampleRate), q: qButter),
    ])

    /// Computes exact real DFT variance in `[lowHz, highHz]` and total AC variance
    /// of a uniformly sampled real envelope `env` sampled at `fs`.
    static func modulationStats(_ env: [Float], fs: Double = envelopeRateHz, lowHz: Double = 3.0, highHz: Double = 8.0) -> (modDb: Double, ratio: Double) {
        let n = env.count
        guard n >= 8 else { return (0, 0) }
        var mean = 0.0
        for v in env { mean += Double(v) }
        mean /= Double(n)
        var centered = [Double](repeating: 0, count: n)
        var sumSq = 0.0
        for i in 0..<n {
            let d = Double(env[i]) - mean
            centered[i] = d
            sumSq += d * d
        }
        let varTotal = sumSq / Double(n)
        guard varTotal > 1e-12 else { return (0, 0) }

        // Parseval for real DFT: sum_{k=1}^{N/2-1} 2*|X[k]|^2/N^2 (+ Nyquist term if even) = varTotal.
        let half = n / 2
        var varSyl = 0.0
        for k in 1...half {
            let freq = Double(k) * fs / Double(n)
            guard freq >= lowHz && freq <= highHz else { continue }
            var re = 0.0
            var im = 0.0
            let step = -2.0 * Double.pi * Double(k) / Double(n)
            for t in 0..<n {
                let angle = step * Double(t)
                let x = centered[t]
                re += x * cos(angle)
                im += x * sin(angle)
            }
            let mag2 = re * re + im * im
            let weight = (n % 2 == 0 && k == half) ? 1.0 : 2.0
            varSyl += weight * mag2 / Double(n * n)
        }
        let ratio = min(1.0, max(0.0, varSyl / max(varTotal, 1e-6)))
        return (sqrt(max(0.0, varSyl)), ratio)
    }

    static func analyze(_ raw: [Float]) -> Features {
        var filtered = cascade.filter(raw)
        defer { filtered.secureZero() }
        guard filtered.count > settleDropSamples else {
            return Features(energyCount: 0, floor5Db: -120, p95Db: -120, sustainedFrames: 0, maxRunFrames: 0, mod3to8Db: 0, sylRatio: 0, verdict: false)
        }
        let energies = SilenceTrimmer.windowedEnergiesDb(
            samples: filtered,
            sampleRate: sampleRate,
            windowMs: 20,
            droppingLeadingSamples: settleDropSamples
        )
        guard energies.count >= minEnergies else {
            return Features(energyCount: energies.count, floor5Db: -120, p95Db: -120, sustainedFrames: 0, maxRunFrames: 0, mod3to8Db: 0, sylRatio: 0, verdict: false)
        }
        let sorted = energies.sorted()
        let floor5 = SilenceTrimmer.percentile(inSorted: sorted, p: 0.05)
        let p95 = SilenceTrimmer.percentile(inSorted: sorted, p: 0.95)
        let threshold = floor5 + marginDb
        var run = 0
        var maxRun = 0
        var sustained = 0
        for db in energies {
            if db >= threshold {
                run += 1
                maxRun = max(maxRun, run)
            } else {
                if run >= minRunFrames { sustained += run }
                run = 0
            }
        }
        if run >= minRunFrames { sustained += run }
        let mod = modulationStats(energies)
        let verdict = p95 >= minP95Db
            && sustained >= minSustainedFrames
            && mod.modDb >= minMod3to8Db
            && mod.ratio >= minSylRatio
        return Features(
            energyCount: energies.count,
            floor5Db: floor5,
            p95Db: p95,
            sustainedFrames: sustained,
            maxRunFrames: maxRun,
            mod3to8Db: mod.modDb,
            sylRatio: mod.ratio,
            verdict: verdict
        )
    }

    static func recovers(_ raw: [Float]) -> Bool {
        analyze(raw).verdict
    }
}

// MARK: - Self-Test

enum RecoveryRulesSelfTest {
    private static func sineGainDb(cascade: BiquadCascade, freqHz: Double, sampleRate: Double = 16_000) -> Double {
        let count = Int(sampleRate)
        let settle = count / 4
        let input = (0..<count).map { Float(0.5 * sin(2.0 * Double.pi * freqHz * Double($0) / sampleRate)) }
        var output = cascade.filter(input)
        defer { output.secureZero() }
        var inPow = 0.0
        var outPow = 0.0
        for i in settle..<count {
            let x = Double(input[i])
            let y = Double(output[i])
            inPow += x * x
            outPow += y * y
        }
        return 10.0 * log10(max(outPow, 1e-18) / max(inPow, 1e-18))
    }

    static func run() {
        // 1. 4th-order 220 Hz HPF gains
        let hpf74 = sineGainDb(cascade: HPFSideChainRecovery.cascade, freqHz: 74)
        let hpf150 = sineGainDb(cascade: HPFSideChainRecovery.cascade, freqHz: 150)
        let hpf1000 = sineGainDb(cascade: HPFSideChainRecovery.cascade, freqHz: 1000)
        let hpf6000 = sineGainDb(cascade: HPFSideChainRecovery.cascade, freqHz: 6000)
        precondition(hpf74 <= -35.0, "HPF 74 Hz expected <= -35 dB, got \(hpf74)")
        precondition(hpf150 >= -16.0 && hpf150 <= -10.0, "HPF 150 Hz expected [-16, -10] dB, got \(hpf150)")
        precondition(abs(hpf1000) <= 0.2, "HPF 1 kHz expected within +-0.2 dB, got \(hpf1000)")
        precondition(abs(hpf6000) <= 0.2, "HPF 6 kHz expected within +-0.2 dB, got \(hpf6000)")

        // 2. 250-3400 Hz speech-band filter gains
        let bp74 = sineGainDb(cascade: SpeechBandModulationRecovery.cascade, freqHz: 74)
        let bp1000 = sineGainDb(cascade: SpeechBandModulationRecovery.cascade, freqHz: 1000)
        let bp6000 = sineGainDb(cascade: SpeechBandModulationRecovery.cascade, freqHz: 6000)
        precondition(bp74 <= -40.0, "BP 74 Hz expected <= -40 dB, got \(bp74)")
        precondition(abs(bp1000) <= 0.5, "BP 1 kHz expected within +-0.5 dB, got \(bp1000)")
        precondition(bp6000 <= -8.0, "BP 6 kHz expected <= -8 dB, got \(bp6000)")

        // 3. Syllabic 3-8 Hz modulation DFT
        let env5Hz = (0..<200).map { Float(4.0 * sin(2.0 * Double.pi * 5.0 * Double($0) / 50.0)) }
        let mod5 = SpeechBandModulationRecovery.modulationStats(env5Hz)
        precondition(mod5.ratio > 0.90, "5 Hz sine expected sylRatio > 0.90, got \(mod5.ratio)")
        precondition(mod5.modDb > 2.5, "5 Hz sine expected modDb > 2.5, got \(mod5.modDb)")

        // 0.25 Hz square wave (2 s on / 2 s off, mimicking pulsing fan control)
        let envPulse = (0..<400).map { ($0 % 200) < 100 ? Float(5.0) : Float(0.0) }
        let modPulse = SpeechBandModulationRecovery.modulationStats(envPulse)
        precondition(modPulse.ratio < 0.10, "0.25 Hz square expected sylRatio < 0.10, got \(modPulse.ratio)")

        let envFlat = [Float](repeating: -35.0, count: 200)
        let modFlat = SpeechBandModulationRecovery.modulationStats(envFlat)
        precondition(modFlat.modDb < 0.01, "Flat signal expected modDb < 0.01, got \(modFlat.modDb)")

        // 4. SustainedPreGate checks
        let short1s = [Float](repeating: 0.05, count: 16_000)
        let silent2s = [Float](repeating: 0.0, count: 32_000)
        let valid2s = [Float](repeating: 0.01, count: 32_000)
        let nan2s = [Float](repeating: .nan, count: 32_000)
        precondition(!SustainedPreGate.isEligible(short1s), "1s clip must fail pre-gate")
        precondition(!SustainedPreGate.isEligible(silent2s), "silent 2s clip must fail pre-gate")
        precondition(!SustainedPreGate.isEligible(nan2s), "NaN clip must fail pre-gate")
        precondition(SustainedPreGate.isEligible(valid2s), "2s clip at 0.01 peak must pass pre-gate")

        print(String(
            format: "self-test OK hpf=[%.2f, %.2f, %.2f, %.2f]dB bp=[%.2f, %.2f, %.2f]dB mod5=(%.2fdB, %.3f) modPulse=(%.2fdB, %.3f)",
            hpf74, hpf150, hpf1000, hpf6000, bp74, bp1000, bp6000, mod5.modDb, mod5.ratio, modPulse.modDb, modPulse.ratio
        ))
    }
}
