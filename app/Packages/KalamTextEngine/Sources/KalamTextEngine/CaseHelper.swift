import Foundation

public enum CaseHelper {
    public static func adjustCase(of replacement: String, toMatch source: String) -> String {
        adjust(replacement, toMatch: source) {
            isTitleWord(source) ? titleWord(replacement) : replacement
        }
    }

    public static func adjustCaseForPhrase(of replacement: String, toMatch source: String) -> String {
        adjust(replacement, toMatch: source) {
            guard isTitlePhrase(source) else { return replacement }
            return replacement
                .split(whereSeparator: { $0.isWhitespace })
                .map { titleWord(String($0)) }
                .joined(separator: " ")
        }
    }

    private static func adjust(
        _ replacement: String,
        toMatch source: String,
        titleTransform: () -> String
    ) -> String {
        guard !source.isEmpty, !replacement.isEmpty else { return replacement }
        if isAllUpper(source) && source.count > 1 {
            return replacement.uppercased()
        }
        if isMixedCase(replacement) {
            return replacement
        }
        if isAllLower(source) {
            return replacement.lowercased()
        }
        return titleTransform()
    }

    private static func letters(in s: String) -> [Character] {
        s.filter(\.isLetter)
    }

    private static func isAllUpper(_ s: String) -> Bool {
        let chars = letters(in: s)
        return !chars.isEmpty && chars.allSatisfy(\.isUppercase)
    }

    private static func isAllLower(_ s: String) -> Bool {
        let chars = letters(in: s)
        return !chars.isEmpty && chars.allSatisfy(\.isLowercase)
    }

    private static func isTitleWord(_ s: String) -> Bool {
        let chars = letters(in: s)
        guard let first = chars.first, first.isUppercase else { return false }
        return chars.dropFirst().allSatisfy(\.isLowercase)
    }

    private static func titleWord(_ s: String) -> String {
        guard let first = s.first else { return s }
        let firstUpper = String(first).uppercased()
        let rest = String(s.dropFirst()).lowercased()
        return firstUpper + rest
    }

    private static func isTitlePhrase(_ s: String) -> Bool {
        let tokens = s.split(whereSeparator: { $0.isWhitespace })
        guard !tokens.isEmpty else { return false }
        return tokens.allSatisfy { isTitleWord(String($0)) }
    }

    private static func isMixedCase(_ s: String) -> Bool {
        guard s.count > 1 else { return false }
        let suffix = s.dropFirst()
        return suffix.unicodeScalars.contains { CharacterSet.uppercaseLetters.contains($0) }
    }
}
