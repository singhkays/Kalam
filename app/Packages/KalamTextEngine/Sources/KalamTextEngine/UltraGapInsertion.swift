import Foundation

/// Splice an independently timed Latin phrase at a verified token boundary.
public enum UltraGapInsertion {
    public typealias Segment = (text: String, timings: [TranscriptTiming])

    public static func insert(
        into base: Segment, at index: Int, phrase extra: Segment,
        offset: TimeInterval, duration: TimeInterval
    ) -> Segment? {
        guard (0...base.timings.count).contains(index), offset.isFinite, offset >= 0,
              duration.isFinite, duration > 0,
              UltraScriptEvidence.latinPhrase(extra.text), !extra.timings.isEmpty,
              extra.timings.allSatisfy({ 0 <= $0.start && $0.start <= $0.end &&
                                         $0.end.isFinite && $0.start <= duration }),
              zip(extra.timings, extra.timings.dropFirst()).allSatisfy({ $0.start <= $1.start })
        else { return nil }
        // The last decoder frame can extend past the end of the slice.
        let shifted = extra.timings.map {
            TranscriptTiming(piece: $0.piece, start: offset + $0.start,
                             end: offset + min(duration, $0.end), silenceBefore: $0.silenceBefore)
        }
        let before = base.timings.prefix(index)
        let after = base.timings.dropFirst(index)
        let left = before.map(\.piece).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let right = after.map(\.piece).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = [left, right].filter { !$0.isEmpty }
        guard parts.joined(separator: " ") == base.text,
              extra.timings.map(\.piece).joined().trimmingCharacters(in: .whitespacesAndNewlines) == extra.text
        else { return nil }
        var timings = Array(before)
        for var group in [shifted, Array(after)] {
            guard let first = group.first else { continue }
            if !timings.isEmpty && first.piece.first?.isWhitespace != true {
                group[0] = TranscriptTiming(piece: " " + first.piece, start: first.start,
                                            end: first.end, silenceBefore: first.silenceBefore)
            }
            timings += group
        }
        let text = [left, extra.text, right].filter { !$0.isEmpty }.joined(separator: " ")
        return (text, timings)
    }
}
