import Foundation

/// A recognizer text piece, including any leading word separator, on the audio timeline.
public struct TranscriptTiming: Sendable {
    public let piece: String
    public let start: TimeInterval
    public let end: TimeInterval

    public init(piece: String, start: TimeInterval, end: TimeInterval) {
        self.piece = piece
        self.start = start
        self.end = end
    }
}

/// Raw text and the separately timed recognizer inputs that produced it.
public struct TranscriptInput: Sendable {
    public let text: String
    fileprivate let segments: [(text: String, timings: [TranscriptTiming], trailingSeparator: String)]

    public init(text: String, timings: [TranscriptTiming] = []) {
        self.text = text
        segments = [(text.trimmingCharacters(in: .whitespacesAndNewlines), timings, "")]
    }

    public init(chunks: [(text: String, timings: [TranscriptTiming])]) {
        let nonEmpty: [(text: String, timings: [TranscriptTiming])] = chunks.compactMap { chunk in
            let text = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : (text, chunk.timings)
        }
        var built: [(text: String, timings: [TranscriptTiming], trailingSeparator: String)] = []
        built.reserveCapacity(nonEmpty.count)
        for index in nonEmpty.indices {
            let separator: String
            if index + 1 < nonEmpty.count {
                separator = Self.shouldJoinWithoutSpace(
                    previous: nonEmpty[index].text,
                    next: nonEmpty[index + 1].text
                ) ? "" : " "
            } else {
                separator = ""
            }
            built.append((nonEmpty[index].text, nonEmpty[index].timings, separator))
        }
        segments = built
        text = built.map { $0.text + $0.trailingSeparator }.joined()
    }

    private static func shouldJoinWithoutSpace(previous: String, next: String) -> Bool {
        guard let last = previous.unicodeScalars.last,
              let first = next.unicodeScalars.first else {
            return false
        }
        return isSpacelessCJKScalar(last) && isSpacelessCJKScalar(first)
    }

    private static func isSpacelessCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF, // CJK Unified Ideographs
             0x3400...0x4DBF, // CJK Unified Ideographs Extension A
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x3001...0x303F, // CJK Symbols & Punctuation (excludes 0x3000 ideographic space)
             0xFF01...0xFFEF: // Halfwidth and Fullwidth Forms
            return true
        default:
            return false
        }
    }
}

/// UTF-16 offsets in the current cleanup text, updated only by known edits.
struct TranscriptPauses {
    private static let minimumPause: TimeInterval = 0.7
    private static let maximumJoinGap: TimeInterval = 0.35

    private var offsets: [Int] = []

    init(alignedTo input: TranscriptInput, enabled: Bool) {
        guard enabled else { return }
        var baseOffset = 0
        // Each ASR decode uses its own trimmed audio timeline. Only within-chunk
        // pauses have timestamps on a shared clock.
        for segment in input.segments {
            let alignment = Self.alignedOffsets(in: segment.text, timings: segment.timings)
            offsets.append(contentsOf: alignment.pauses.lazy.map { baseOffset + $0 })
            baseOffset += segment.text.utf16.count + segment.trailingSeparator.utf16.count
        }
    }

    /// Nil permits untimed, single-segment joins. Never reuse offsets after
    /// untracked edits or across separate recognizer timelines.
    static func allowedJoins(in text: String, input: TranscriptInput) -> Set<Int>? {
        if input.segments.count == 1, input.segments[0].timings.isEmpty { return nil }
        guard text.utf16.elementsEqual(input.text.trimmingCharacters(in: .whitespacesAndNewlines).utf16)
        else { return [] }
        var joins = Set<Int>()
        var base = 0
        for segment in input.segments {
            if segment.timings.isEmpty {
                for (index, unit) in segment.text.utf16.enumerated() where unit == 32 {
                    joins.insert(base + index + 1)
                }
            } else {
                let aligned = alignedOffsets(in: segment.text, timings: segment.timings)
                joins.formUnion(aligned.shortGaps.map { base + $0 })
            }
            base += segment.text.utf16.count + segment.trailingSeparator.utf16.count
        }
        return joins
    }

    private struct Alignment {
        var pauses: [Int] = []
        var shortGaps: Set<Int> = []
    }

    private static func alignedOffsets(in text: String, timings: [TranscriptTiming]) -> Alignment {
        guard timings.count > 1 else { return Alignment() }

        let reconstructed = timings.lazy.map(\.piece).joined(separator: "")
        let trimmed = reconstructed.trimmingCharacters(in: .whitespacesAndNewlines)
        // Swift equality allows canonical equivalents, but offsets require the same UTF-16.
        guard trimmed.utf16.elementsEqual(text.utf16) else { return Alignment() }
        let firstContent = (reconstructed as NSString).rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted)
        guard firstContent.location != NSNotFound else { return Alignment() }

        let textLength = text.utf16.count
        var offset = -firstContent.location
        var previousStart: TimeInterval = 0
        var latestEnd: TimeInterval = 0
        var result = Alignment()
        for timing in timings {
            guard !timing.piece.isEmpty, timing.start.isFinite, timing.end.isFinite,
                  timing.start >= previousStart, timing.end > timing.start else { return Alignment() }

            // Only use a gap at a word separator. A long gap inside a split word
            // or at an untimed/standalone separator has no safe deletion boundary.
            let separator = timing.piece.prefix(while: \.isWhitespace)
            let wordStart = offset + separator.utf16.count
            if offset > 0, wordStart < textLength, !separator.isEmpty,
               let first = timing.piece.dropFirst(separator.count).first, first.isLetter || first.isNumber {
                let gap = timing.start - latestEnd
                if gap >= Self.minimumPause {
                    result.pauses.append(wordStart)
                }
                if gap < Self.maximumJoinGap {
                    result.shortGaps.insert(wordStart)
                }
            }
            offset += timing.piece.utf16.count
            previousStart = timing.start
            // Tokens can overlap or share a start frame. Measure silence from
            // the furthest end so an overlapping emission cannot invent a gap.
            latestEnd = max(latestEnd, timing.end)
        }

        return result
    }

    mutating func replace(_ range: NSRange, withLength length: Int) {
        let end = NSMaxRange(range)
        offsets = offsets.compactMap { offset in
            if offset <= range.location { return offset }
            if offset >= end { return offset + length - range.length }
            return nil
        }
    }

    mutating func removeCorrection(_ range: NSRange) {
        // Discard gaps swallowed by the edit, including those at the new join.
        offsets.removeAll { $0 >= range.location && $0 <= NSMaxRange(range) }
        replace(range, withLength: 0)
    }

    func lastBoundary(in text: String, after clauseStart: String.Index, before cue: String.Index) -> String.Index? {
        let clauseOffset = clauseStart.utf16Offset(in: text)
        let cueOffset = cue.utf16Offset(in: text)
        for offset in offsets.reversed() where offset > clauseOffset && offset < cueOffset {
            guard let index = Range(NSRange(location: offset, length: 0), in: text)?.lowerBound,
                  text[index..<cue].contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            return index
        }
        return nil
    }
}
