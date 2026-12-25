import Foundation

/// Describes one non-empty transcribed sealed chunk and its sample span in the full clip.
public struct SealedChunkDescriptor: Sendable, Equatable {
    public let sampleRange: Range<Int>
    public let text: String

    public init(sampleRange: Range<Int>, text: String) {
        self.sampleRange = sampleRange
        self.text = text
    }
}

/// One contiguous audio window scheduled for re-decoding across a `?` seam.
public struct SeamWindow: Sendable, Equatable {
    /// Half-open index range into the `pieces` array passed to `PauseSeamPlanner.plan`.
    public let pieceIndices: Range<Int>
    /// Half-open sample range in the full capture clip.
    public let sampleRange: Range<Int>
    /// True when this window absorbs the spoken tail after `committedSampleOffset`.
    public let absorbsTail: Bool

    public init(pieceIndices: Range<Int>, sampleRange: Range<Int>, absorbsTail: Bool) {
        self.pieceIndices = pieceIndices
        self.sampleRange = sampleRange
        self.absorbsTail = absorbsTail
    }
}

/// Disjoint, ordered seam re-decode plan matching `PauseChunkSeamRedecode.tla`.
public struct SeamPlan: Sendable, Equatable {
    public let interiorWindows: [SeamWindow]
    public let tailWindow: SeamWindow?
    public let tailStartSample: Int
    public let prefixPieceCount: Int

    public var hasSeams: Bool {
        !interiorWindows.isEmpty || tailWindow != nil
    }

    public init(
        interiorWindows: [SeamWindow],
        tailWindow: SeamWindow?,
        tailStartSample: Int,
        prefixPieceCount: Int
    ) {
        self.interiorWindows = interiorWindows
        self.tailWindow = tailWindow
        self.tailStartSample = tailStartSample
        self.prefixPieceCount = prefixPieceCount
    }
}

/// Pure planner that finds contiguous `?` seams across sealed chunks (and the
/// trailing spoken tail) while enforcing strict disjointness and a bounded
/// maximum seam duration.
public enum PauseSeamPlanner {
    /// Maximum audio duration (30 s at 16 kHz) for one re-decoded seam window.
    public static let defaultMaxSeamSamples = 480_000

    private static let closingQuotesAndBrackets: Set<Character> = [
        "\"", "'", "”", "’", ")", "]", "}", "»", "」", "』", "】", "）"
    ]

    /// Returns true when `text` ends in `?` or `？` (allowing trailing whitespace
    /// and closing quotes/brackets), excluding URLs containing `://`.
    public static func endsInQuestion(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        var end = trimmed.endIndex
        while end > trimmed.startIndex {
            let prev = trimmed.index(before: end)
            if closingQuotesAndBrackets.contains(trimmed[prev]) {
                end = prev
            } else {
                break
            }
        }
        guard end > trimmed.startIndex else { return false }
        let lastChar = trimmed[trimmed.index(before: end)]
        guard lastChar == "?" || lastChar == "？" else { return false }

        let lastToken = trimmed.split(whereSeparator: \.isWhitespace).last ?? ""
        if lastToken.contains("://") {
            return false
        }
        return true
    }

    /// True only when the last spoken chunk ends in `?`, touches
    /// `committedSampleOffset`, and there is remaining audio past that offset.
    public static func needsTailSpeechProbe(
        pieces: [SealedChunkDescriptor],
        committedSampleOffset: Int,
        clipSampleCount: Int
    ) -> Bool {
        guard let last = pieces.last,
              clipSampleCount > committedSampleOffset,
              committedSampleOffset >= 0,
              last.sampleRange.lowerBound >= 0,
              last.sampleRange.upperBound == committedSampleOffset,
              last.sampleRange.lowerBound < last.sampleRange.upperBound else {
            return false
        }
        return endsInQuestion(last.text)
    }

    /// Plans disjoint, ordered seam re-decode windows for contiguous `?` boundaries.
    /// Returns an empty no-op plan for invalid, overlapping, or out-of-bounds spans.
    public static func plan(
        pieces: [SealedChunkDescriptor],
        committedSampleOffset: Int,
        clipSampleCount: Int,
        hasSpokenTail: Bool,
        maxSeamSamples: Int = defaultMaxSeamSamples
    ) -> SeamPlan {
        let empty = SeamPlan(
            interiorWindows: [],
            tailWindow: nil,
            tailStartSample: committedSampleOffset,
            prefixPieceCount: pieces.count
        )

        guard maxSeamSamples > 0,
              committedSampleOffset >= 0,
              clipSampleCount >= committedSampleOffset,
              !pieces.isEmpty else {
            return empty
        }

        // Validate strictly non-empty, sorted, non-overlapping spans within committedSampleOffset.
        var prevUpper = 0
        for piece in pieces {
            guard piece.sampleRange.lowerBound >= prevUpper,
                  piece.sampleRange.lowerBound < piece.sampleRange.upperBound,
                  piece.sampleRange.upperBound <= committedSampleOffset else {
                return empty
            }
            prevUpper = piece.sampleRange.upperBound
        }

        var candidates: [SeamWindow] = []
        if pieces.count >= 2 {
            for k in 0..<(pieces.count - 1) {
                let a = pieces[k]
                let b = pieces[k + 1]
                guard endsInQuestion(a.text),
                      a.sampleRange.upperBound == b.sampleRange.lowerBound else {
                    continue
                }
                let span = a.sampleRange.lowerBound..<b.sampleRange.upperBound
                if span.count <= maxSeamSamples {
                    candidates.append(SeamWindow(
                        pieceIndices: k..<(k + 2),
                        sampleRange: span,
                        absorbsTail: false
                    ))
                }
            }
        }

        if hasSpokenTail,
           let last = pieces.last,
           clipSampleCount > committedSampleOffset,
           endsInQuestion(last.text),
           last.sampleRange.upperBound == committedSampleOffset {
            let span = last.sampleRange.lowerBound..<clipSampleCount
            if span.count <= maxSeamSamples {
                candidates.append(SeamWindow(
                    pieceIndices: (pieces.count - 1)..<pieces.count,
                    sampleRange: span,
                    absorbsTail: true
                ))
            }
        }

        guard !candidates.isEmpty else {
            return empty
        }

        var merged: [SeamWindow] = []
        for cur in candidates {
            if let prev = merged.last, cur.pieceIndices.lowerBound < prev.pieceIndices.upperBound {
                let combinedSpan = prev.sampleRange.lowerBound..<cur.sampleRange.upperBound
                if combinedSpan.count <= maxSeamSamples {
                    merged[merged.count - 1] = SeamWindow(
                        pieceIndices: prev.pieceIndices.lowerBound..<cur.pieceIndices.upperBound,
                        sampleRange: combinedSpan,
                        absorbsTail: prev.absorbsTail || cur.absorbsTail
                    )
                }
                // Otherwise keep `prev` closed to preserve strict disjointness.
            } else {
                merged.append(cur)
            }
        }

        if let last = merged.last, last.absorbsTail {
            let interior = Array(merged.dropLast())
            return SeamPlan(
                interiorWindows: interior,
                tailWindow: last,
                tailStartSample: last.sampleRange.lowerBound,
                prefixPieceCount: last.pieceIndices.lowerBound
            )
        }

        return SeamPlan(
            interiorWindows: merged,
            tailWindow: nil,
            tailStartSample: committedSampleOffset,
            prefixPieceCount: pieces.count
        )
    }
}
