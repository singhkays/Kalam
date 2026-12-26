import Foundation
import KalamTextEngine

/// Recover one untimed interval or a pair of uncovered outer edges.
enum UltraGapRecovery {
    private static let rate = 16_000
    private struct Gap {
        let samples: Range<Int>
        let insertion: Int
    }

    private static func plan(_ base: ASRTranscript, sampleCount: Int) -> [Gap] {
        guard !base.timings.isEmpty else { return [] }
        let duration = Double(sampleCount) / Double(rate)
        var covered = 0.0
        var previousStart = 0.0
        var gaps: [Gap] = []
        func recordGap(until start: Double, at index: Int) {
            guard start - covered >= 1.5 else { return }
            let lower = Int((covered * Double(rate)).rounded())
            let upper = Int((start * Double(rate)).rounded())
            gaps.append(Gap(samples: lower..<upper, insertion: index))
        }
        for (index, token) in base.timings.enumerated() {
            guard token.start >= previousStart, token.start <= duration,
                  token.end >= token.start, token.end.isFinite else { return [] }
            recordGap(until: token.start, at: index)
            if gaps.count > 1 { return [] }
            previousStart = token.start
            covered = max(covered, token.end)
        }
        recordGap(until: duration, at: base.timings.count)
        // Bound total re-decoding even when both ends are missing.
        guard !gaps.isEmpty, gaps.count == 1 || gaps[0].insertion == 0,
              gaps.reduce(0, { $0 + $1.samples.count }) <= 12 * rate,
              base.text.contains(where: { $0.isLetter }) else { return [] }
        return gaps
    }

    private static func hasSpeech(_ edge: [Float], gap: Gap) -> Bool {
        let levels = SilenceTrimmer.windowedEnergiesDb(samples: edge, sampleRate: rate)
        guard SpeechQualityGuard.diagnose(energiesDb: levels).verdict,
              levels.lazy.filter({ $0 > -38 }).prefix(25).count == 25 else { return false }
        // A pause at the join is strong evidence. Without one require repeated
        // changes in speech energy, so steady background sound cannot trigger a retry.
        let seam = gap.insertion == 0 ? levels.suffix(25) : levels.prefix(25)
        var quiet = 0
        for db in seam {
            quiet = db < -48 ? quiet + 1 : 0
            if quiet >= 8 { return true }
        }
        var peaks = 0
        var active = false
        for db in levels {
            if db < -32 { active = false }
            if db > -22 && !active { active = true; peaks += 1 }
        }
        return peaks >= 4
    }

    static func recover(
        _ base: ASRTranscript, samples: [Float], version: ASRModelVersion?,
        decode: @Sendable ([Float]) async throws -> ASRTranscript
    ) async throws -> ASRTranscript {
        guard version == .ultra else { return base }
        let gaps = plan(base, sampleCount: samples.count)
        if gaps.isEmpty {
            return try await UltraGreekReview.review(base, samples: samples, decode: decode)
        }
        var result = base
        // Insert right-to-left so the original token indices remain valid.
        for gap in gaps.reversed() {
            var slice = Array(samples[gap.samples])
            defer { slice.secureZero() }
            guard hasSpeech(slice, gap: gap) else { return base }
            try Task.checkCancellation()
            let extra: ASRTranscript
            do {
                extra = try await decode(slice)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                return base
            }
            try Task.checkCancellation()
            guard let merged = UltraGapInsertion.insert(
                into: (result.text, result.timings), at: gap.insertion,
                phrase: (extra.text, extra.timings),
                offset: Double(gap.samples.lowerBound) / Double(rate),
                duration: Double(gap.samples.count) / Double(rate)
            ) else { return base }
            result = ASRTranscript(text: merged.text, timings: merged.timings)
        }
        return result
    }
}
