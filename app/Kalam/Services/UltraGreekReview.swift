import Foundation
import KalamTextEngine

/// For a complete mixed decode, verify uncertain Greek outer spans independently.
/// This path shares the retry budget with gap recovery and never runs after it.
enum UltraGreekReview {
    static func review(
        _ base: ASRTranscript, samples: [Float],
        decode: @Sendable ([Float]) async throws -> ASRTranscript
    ) async throws -> ASRTranscript {
        let tokens = base.timings
        guard !base.confidences.isEmpty, tokens.count == base.confidences.count,
              let firstLatin = tokens.firstIndex(where: { $0.piece.range(of: #"\p{Latin}"#, options: .regularExpression) != nil }),
              let lastLatin = tokens.lastIndex(where: { $0.piece.range(of: #"\p{Latin}"#, options: .regularExpression) != nil }),
              tokens.map(\.piece).joined().trimmingCharacters(in: .whitespacesAndNewlines) == base.text
        else { return base }

        guard tokens.allSatisfy({ $0.start >= 0 && $0.start <= $0.end && $0.end.isFinite }),
              zip(tokens, tokens.dropFirst()).allSatisfy({ $0.start <= $1.start }),
              base.confidences.allSatisfy({ (0...1).contains($0) }) else { return base }
        var ranges = [0..<firstLatin]
        if let start = tokens.indices.dropFirst(lastLatin + 1).first(where: { tokens[$0].piece.contains(where: \.isLetter) }) {
            ranges.append(start..<tokens.count)
        }
        var remaining = 12 * 16_000
        var revised = tokens
        var changed = false
        for range in ranges where !range.isEmpty {
            let original = Array(tokens[range])
            let phrase = original.map(\.piece).joined()
            let score = base.confidences[range].reduce(0, +) / Float(range.count)
            guard score < 0.96,
                  phrase.range(of: #"\p{Greek}"#, options: .regularExpression) != nil,
                  phrase.split(whereSeparator: { !$0.isLetter }).count >= 3 else { continue }
            let start = tokens[range.lowerBound].start
            let end = range.upperBound == tokens.count
                ? Double(samples.count) / 16_000 : tokens[range.upperBound].start
            guard start >= 0, end <= Double(samples.count) / 16_000, end - start >= 1 else { continue }
            let span = Int((start * 16_000).rounded())..<Int((end * 16_000).rounded())
            guard span.count <= remaining else { continue }
            remaining -= span.count
            var slice = Array(samples[span])
            defer { slice.secureZero() }
            try Task.checkCancellation()
            let candidate: ASRTranscript
            do {
                candidate = try await decode(slice)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                continue
            }
            try Task.checkCancellation()
            let scores = candidate.confidences
            guard !scores.isEmpty, scores.count == candidate.timings.count,
                  scores.allSatisfy({ (0...1).contains($0) }),
                  scores.reduce(0, +) / Float(scores.count) >= max(0.97, score + 0.03),
                  let replacement = GreekSpelling.review(original, candidate: candidate.text)
            else { continue }
            revised.replaceSubrange(range, with: replacement)
            changed = true
        }
        guard changed else { return base }
        return ASRTranscript(text: revised.map(\.piece).joined().trimmingCharacters(in: .whitespacesAndNewlines),
                             timings: revised)
    }
}
