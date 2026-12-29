import Foundation
#if canImport(CNemoTextProcessing)
import CNemoTextProcessing
#endif

/// Swift wrapper for NeMo Text Processing (Inverse Text Normalization).
///
/// Converts spoken-form ASR output to written form:
/// - "two hundred thirty two" → "232"
/// - "five dollars and fifty cents" → "$5.50"
/// - "january fifth twenty twenty five" → "January 5, 2025"
/// - "period" → "."
public enum NemoTextProcessing {
    private static let numericMultiplierPattern = try! NSRegularExpression(
        pattern: #"(?i)\b\d+\s+(hundred|thousand|million|billion|trillion)\b"#,
        options: []
    )

    public static var isAvailable: Bool {
        #if canImport(CNemoTextProcessing)
        return true
        #else
        return false
        #endif
    }

    // MARK: - Normalization

    /// Normalize a full sentence, replacing spoken-form spans with written form.
    ///
    /// - Parameters:
    ///   - input: Sentence containing spoken-form spans
    ///   - maxSpanTokens: Maximum consecutive tokens per normalizable span (default 16)
    /// - Returns: Sentence with spoken-form spans replaced
    public static func normalizeSentence(_ input: String, maxSpanTokens: UInt32 = 16) -> String {
        guard !shouldBypassSentenceNormalization(input) else {
            return input
        }
        #if canImport(CNemoTextProcessing)
        guard let cString = input.cString(using: .utf8) else {
            return input
        }

        guard let resultPtr = nemo_normalize_sentence_with_options(cString, 0, maxSpanTokens, 0) else {
            return input
        }

        defer { nemo_free_string(resultPtr) }

        let normalized = String(cString: resultPtr)
        // NeMo may leave a gap before a spoken percent sign. Do not collapse
        // literal modulo operators in code or arithmetic.
        guard normalized.contains(" %"), !input.contains("%"), input.range(of: "percent", options: .caseInsensitive) != nil else {
            return normalized
        }
        return normalized.replacingOccurrences(
            of: #"(?<=\d)\h+%(?!\h*\d)"#, with: "%", options: .regularExpression
        )
        #else
        return input
        #endif
    }

    private static func shouldBypassSentenceNormalization(_ input: String) -> Bool {
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return numericMultiplierPattern.firstMatch(in: input, options: [], range: range) != nil
    }

    // MARK: - Info

    /// Get the library version.
    public static var version: String? {
        #if canImport(CNemoTextProcessing)
        guard let versionPtr = nemo_version() else {
            return nil
        }
        return String(cString: versionPtr)
        #else
        return nil
        #endif
    }
}
