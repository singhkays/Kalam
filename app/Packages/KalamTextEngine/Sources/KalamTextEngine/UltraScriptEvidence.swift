import Foundation

/// Evidence for a cross-script switch, independent of the user's output filter.
public enum UltraScriptEvidence {
    public static func nonLatinOnly(_ text: String) -> Bool {
        text.range(of: #"[\p{Greek}\p{Cyrillic}]"#, options: .regularExpression) != nil &&
        text.range(of: #"\p{Latin}"#, options: .regularExpression) == nil
    }

    public static func latinPhrase(_ text: String) -> Bool {
        guard text.range(of: #"[\p{L}&&[^\p{Latin}]]"#, options: .regularExpression) == nil else {
            return false
        }
        // A single noise token is insufficient evidence to add speech.
        return text.split(whereSeparator: { !$0.isLetter }).count >= 2
    }
}
