import Foundation

/// Reconcile a Greek-only decode with existing tokens. Never infer orthography
/// from a sound alone: the second decode must supply the entire matching phrase.
public enum GreekSpelling {
    public static func review(_ tokens: [TranscriptTiming], candidate: String) -> [TranscriptTiming]? {
        let original = tokens.map(\.piece).joined()
        let letters = original.split(whereSeparator: { !$0.isLetter })
        let alternate = candidate.split(whereSeparator: { !$0.isLetter })
        guard letters.count >= 3, letters.count == alternate.count else { return nil }
        var replacements: [Int: String] = [:]
        for (old, new) in zip(letters, alternate) {
            guard old.range(of: #"^[\p{Greek}]+$"#, options: .regularExpression) != nil else { return nil }
            if old.lowercased() == new.lowercased() { continue }
            // Admit just one unstressed vowel substitution in a content word.
            let prefix = zip(old, new).prefix(while: ==).count
            let a = old.dropFirst(prefix)
            let b = new.dropFirst(prefix)
            let suffix = zip(a.reversed(), b.reversed()).prefix(while: ==).count
            let from = String(a.dropLast(suffix))
            let to = String(b.dropLast(suffix))
            guard min(old.count, new.count) >= 4,
                  (["η", "υ"].contains(from) && ["η", "υ"].contains(to)) ||
                  (["αι", "ε"].contains(from) && ["αι", "ε"].contains(to)) else { return nil }
            let index = original.distance(from: original.startIndex, to: old.startIndex) + prefix
            replacements[index] = to
            if from.count == 2 { replacements[index + 1] = "" }
        }
        guard !replacements.isEmpty else { return nil }
        var offset = 0
        return tokens.map { token in
            var piece = ""
            for character in token.piece {
                piece += replacements[offset] ?? String(character)
                offset += 1
            }
            return TranscriptTiming(piece: piece, start: token.start, end: token.end, silenceBefore: token.silenceBefore)
        }
    }
}
