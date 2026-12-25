import Foundation

/// Joins non-empty chunk transcripts with CJK-aware boundary spacing and
/// mid-sentence chunk-start lowercasing while keeping aligned `TranscriptTiming`
/// pieces in lockstep UTF-16 correspondence.
public enum ChunkTranscriptJoiner {
    public struct JoinedSegment: Sendable {
        public let text: String
        public let timings: [TranscriptTiming]
        public let separatorBefore: String

        public init(text: String, timings: [TranscriptTiming], separatorBefore: String) {
            self.text = text
            self.timings = timings
            self.separatorBefore = separatorBefore
        }
    }

    public struct Result: Sendable {
        public let text: String
        public let segments: [JoinedSegment]

        public init(text: String, segments: [JoinedSegment]) {
            self.text = text
            self.segments = segments
        }
    }

    public static func join(
        _ chunks: [(text: String, timings: [TranscriptTiming])],
        protectedLeadingWords: Set<String> = []
    ) -> Result {
        var segments: [JoinedSegment] = []
        segments.reserveCapacity(chunks.count)
        var joined = ""

        for chunk in chunks {
            let trimmed = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let separator: String
            let segmentText: String
            let segmentTimings: [TranscriptTiming]

            if let previous = joined.last {
                let prefix = joined[...]
                separator = SmartSpacing.needsLeadingSpace(after: previous, before: trimmed, preceding: prefix)
                    ? " "
                    : ""
                let adjusted = SmartSpacing.adjustMidSentenceCase(
                    trimmed,
                    preceding: prefix,
                    protectedLeadingWords: protectedLeadingWords,
                    allowLeadingQuote: true,
                    allowNLTaggerFallback: false,
                    guardTitleCaseFollower: true
                )
                segmentText = adjusted.text
                if let utf16Offset = adjusted.lowercasedUTF16Offset {
                    segmentTimings = lowercasingTiming(
                        in: chunk.timings,
                        matching: trimmed,
                        atTrimmedUTF16Offset: utf16Offset
                    )
                } else {
                    segmentTimings = chunk.timings
                }
            } else {
                separator = ""
                segmentText = trimmed
                segmentTimings = chunk.timings
            }

            joined += separator
            joined += segmentText
            segments.append(JoinedSegment(
                text: segmentText,
                timings: segmentTimings,
                separatorBefore: separator
            ))
        }

        return Result(text: joined, segments: segments)
    }

    private static func lowercasingTiming(
        in timings: [TranscriptTiming],
        matching originalTrimmed: String,
        atTrimmedUTF16Offset utf16Offset: Int
    ) -> [TranscriptTiming] {
        guard !timings.isEmpty else { return timings }
        let reconstructed = timings.lazy.map(\.piece).joined(separator: "")
        let trimmedReconstructed = reconstructed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedReconstructed.utf16.elementsEqual(originalTrimmed.utf16) else {
            return timings
        }
        let firstContent = (reconstructed as NSString).rangeOfCharacter(
            from: CharacterSet.whitespacesAndNewlines.inverted
        )
        guard firstContent.location != NSNotFound else { return timings }

        let targetOffset = firstContent.location + utf16Offset
        var cursor = 0
        var updated = timings
        for index in updated.indices {
            let piece = updated[index].piece
            let pieceLen = piece.utf16.count
            if targetOffset >= cursor && targetOffset < cursor + pieceLen {
                let relOffset = targetOffset - cursor
                let utf16 = piece.utf16
                let startUTF16 = utf16.index(utf16.startIndex, offsetBy: relOffset)
                guard let charIndex = startUTF16.samePosition(in: piece) else {
                    return timings
                }
                let ch = piece[charIndex]
                let lower = String(ch).lowercased()
                guard lower.utf16.count == String(ch).utf16.count else {
                    return timings
                }
                let nextIndex = piece.index(after: charIndex)
                let newPiece = String(piece[..<charIndex]) + lower + piece[nextIndex...]
                updated[index] = TranscriptTiming(
                    piece: newPiece,
                    start: updated[index].start,
                    end: updated[index].end
                )
                return updated
            }
            cursor += pieceLen
        }
        return timings
    }
}
