import Foundation

/// Ultra's installed vocabulary can omit final ς. A vowel ending alone cannot
/// distinguish e.g. καλό from καλός. Require independent audio evidence.
public enum GreekFinalSigma {
    public static func restore(
        text: String, timings: [TranscriptTiming],
        hasSibilant: (Range<TimeInterval>) -> Bool
    ) -> (text: String, timings: [TranscriptTiming])? {
        guard !timings.isEmpty, !text.utf8.allSatisfy({ $0 < 128 }),
              text.range(of: #"\p{Greek}"#, options: .regularExpression) != nil else { return nil }
        let joined = timings.map(\.piece).joined()
        guard joined.trimmingCharacters(in: .whitespacesAndNewlines) == text else { return nil }

        var result = timings
        var changed = false
        var consumedUntil = 0.0
        var word = ""
        for (i, token) in timings.enumerated() {
            let next = timings.dropFirst(i + 1).first
            var piece = ""
            for j in token.piece.indices {
                let ch = token.piece[j]
                piece.append(ch)
                guard ch.isLetter else { word = ""; continue }
                word.append(ch)
                let tail = token.piece[token.piece.index(after: j)...]
                let following = tail.first ?? next?.piece.first
                guard following?.isLetter != true, tail.allSatisfy({ $0.isPunctuation || $0.isWhitespace }),
                      token.start.isFinite, token.end.isFinite, token.start >= 0,
                      token.end >= token.start, next?.start.isFinite != false else { continue }
                // Allow up to two 80 ms decoder frames of emission uncertainty.
                // Never count the same acoustic interval for two adjacent words.
                let start = max(consumedUntil, token.end - 0.04)
                let nextStart = next?.start ?? token.end
                let stop = min(token.end + 0.24, max(token.end, nextStart) + 0.16)
                if ch == "ς" {
                    consumedUntil = max(consumedUntil, stop)
                    continue
                }
                guard start < stop, eligible(word) else { continue }
                // Do not attribute the next word's onset to this one.
                let context = tail + (next?.piece ?? "")
                if let onset = context.first(where: { !$0.isWhitespace }),
                   "σΣζΖξΞψΨsSzZ".contains(onset), nextStart - token.end < 0.24 { continue }
                guard hasSibilant(start..<stop) else { continue }
                consumedUntil = stop
                piece.append("ς")
                changed = true
            }
            if piece != token.piece {
                result[i] = TranscriptTiming(piece: piece, start: token.start, end: token.end,
                                             silenceBefore: token.silenceBefore)
            }
        }
        guard changed else { return nil }
        return (result.map(\.piece).joined().trimmingCharacters(in: .whitespacesAndNewlines), result)
    }

    private static func eligible(_ word: String) -> Bool {
        guard word.count >= 2, !word.hasSuffix("αι"), word.last?.isLowercase == true,
              word.range(of: #"^\p{Greek}+$"#, options: .regularExpression) != nil else { return false }
        return word.range(of: #"(?:[αάοόηήεέιί]|ο[υύ])$"#, options: .regularExpression) != nil
    }
}
