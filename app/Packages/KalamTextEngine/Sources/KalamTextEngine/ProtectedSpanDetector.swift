import Foundation

public struct ProtectedSpan: Equatable, Sendable {
    public enum Kind: Hashable, Sendable {
        case link
        case date
        case phoneNumber
        case filename
    }

    public let range: NSRange
    public let kind: Kind

    public init(range: NSRange, kind: Kind) {
        self.range = range
        self.kind = kind
    }
}

/// Detects typed protected spans (links, dates/times, and phone numbers) using
/// an in-process `NSDataDetector` behind a fast UTF-8 trigger pre-filter so plain
/// prose pays zero detector cost.
public enum ProtectedSpanDetector {
    private static let allTypes: NSTextCheckingResult.CheckingType = [.link, .date, .phoneNumber]
    private static let allDetector = try! NSDataDetector(types: allTypes.rawValue)
    private static let linkAndPhoneDetector = try! NSDataDetector(
        types: NSTextCheckingResult.CheckingType([.link, .phoneNumber]).rawValue
    )

    private static let monthAbbreviations: Set<String> = [
        "jan", "feb", "mar", "apr", "aug", "sep", "sept", "oct", "nov", "dec"
    ]

    public static func detect(in text: String) -> [ProtectedSpan] {
        guard !text.isEmpty, mayContainProtectedSpan(text) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return allDetector.matches(in: text, range: range).compactMap(makeSpan)
    }

    public static func detect(in text: String, kinds: Set<ProtectedSpan.Kind>) -> [ProtectedSpan] {
        guard !kinds.isEmpty, !text.isEmpty, mayContainProtectedSpan(text) else { return [] }
        let detector: NSDataDetector = (kinds == [.link, .phoneNumber]) ? linkAndPhoneDetector : allDetector
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return detector.matches(in: text, range: range).compactMap { match in
            guard let span = makeSpan(from: match), kinds.contains(span.kind) else { return nil }
            return span
        }
    }

    public static func containsIntersection(
        _ spans: [ProtectedSpan],
        with range: NSRange,
        kinds: Set<ProtectedSpan.Kind>? = nil
    ) -> Bool {
        spans.contains { span in
            if let kinds, !kinds.contains(span.kind) {
                return false
            }
            return NSIntersectionRange(span.range, range).length > 0
        }
    }

    public static func shift(
        _ spans: inout [ProtectedSpan],
        after edit: NSRange,
        replacementLength: Int
    ) {
        let delta = replacementLength - edit.length
        guard delta != 0 else { return }
        let editEnd = NSMaxRange(edit)
        for index in spans.indices where spans[index].range.location >= editEnd {
            let existing = spans[index]
            spans[index] = ProtectedSpan(
                range: NSRange(location: existing.range.location + delta, length: existing.range.length),
                kind: existing.kind
            )
        }
    }

    private static func makeSpan(from match: NSTextCheckingResult) -> ProtectedSpan? {
        switch match.resultType {
        case .link:
            return ProtectedSpan(range: match.range, kind: .link)
        case .date:
            return ProtectedSpan(range: match.range, kind: .date)
        case .phoneNumber:
            return ProtectedSpan(range: match.range, kind: .phoneNumber)
        default:
            return nil
        }
    }

    /// Plain prose ending in `.` or containing `. ` skips `NSDataDetector` entirely.
    /// Periods only trigger when followed by ASCII alphanumerics (URLs, domains,
    /// dotted phones, `a.m.`, `Dec.24`) or preceded by a month abbreviation (`Dec.`).
    private static func mayContainProtectedSpan(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        let count = bytes.count
        var i = 0
        while i < count {
            let byte = bytes[i]
            if (0x30...0x39).contains(byte)
                || byte == 0x40 // '@'
                || byte == 0x2F // '/'
                || byte == 0x3A // ':'
                || byte == 0x2D // '-'
                || byte == 0x28 // '('
                || byte == 0x29 // ')'
            {
                return true
            }
            if byte == 0x2E { // '.'
                if i + 1 < count && isASCIIAlphanumeric(bytes[i + 1]) {
                    return true
                }
                if isPrecededByMonthAbbreviation(bytes, dotIndex: i) {
                    return true
                }
            }
            i += 1
        }
        return false
    }

    @inline(__always)
    private static func isASCIIAlphanumeric(_ b: UInt8) -> Bool {
        (0x30...0x39).contains(b) || (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b)
    }

    @inline(__always)
    private static func isASCIILetter(_ b: UInt8) -> Bool {
        (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b)
    }

    private static func isPrecededByMonthAbbreviation(_ bytes: [UInt8], dotIndex: Int) -> Bool {
        var start = dotIndex
        while start > 0 && isASCIILetter(bytes[start - 1]) {
            start -= 1
            if dotIndex - start > 4 {
                return false
            }
        }
        let len = dotIndex - start
        guard len == 3 || len == 4 else { return false }
        let lowered = String(decoding: bytes[start..<dotIndex].map { $0 | 0x20 }, as: UTF8.self)
        return monthAbbreviations.contains(lowered)
    }
}
