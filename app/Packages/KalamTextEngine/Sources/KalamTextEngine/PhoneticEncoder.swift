import CoreFoundation
import Foundation

/// Pure, zero-network phonetic & spelling normalization helpers for
/// `SoundAlikeMatcher`. All functions are deterministic and `Sendable`.
enum PhoneticEncoder {
    struct Key: Equatable, Hashable, Sendable {
        let primary: String
        let secondary: String

        var allCodes: [String] {
            primary == secondary ? [primary] : [primary, secondary]
        }
    }

    /// Pre-maps non-combining stroked/ligature Latin letters, NFC-normalizes,
    /// strips combining diacritics via CoreFoundation, and lowercases.
    static func foldDiacritics(_ text: String) -> String {
        var prefolded = ""
        prefolded.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "ł", "Ł": prefolded.append("l")
            case "ø", "Ø": prefolded.append("o")
            case "đ", "Đ", "ð", "Ð": prefolded.append("d")
            case "þ", "Þ": prefolded.append("th")
            case "ß": prefolded.append("ss")
            case "æ", "Æ": prefolded.append("ae")
            case "œ", "Œ": prefolded.append("oe")
            default: prefolded.append(ch)
            }
        }
        let nfc = prefolded.precomposedStringWithCanonicalMapping
        let mutable = NSMutableString(string: nfc)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        return (mutable as String).lowercased()
    }

    /// Computes full-length primary/secondary phonetic keys over ASCII letters.
    /// Keeps voiced/voiceless initial plosives (`B/P`, `D/T`, hard `G/K`) and
    /// sibilants (`S/Z`) distinct while matching common spelling variants
    /// (`G/J`, `C/K`, `PH/F/V`, `TH`, medial `D/T`, silent initial digraphs).
    static func encode(_ text: String) -> Key {
        let letters = foldDiacritics(text).utf8.filter { $0 >= 97 && $0 <= 122 }
        guard !letters.isEmpty else { return Key(primary: "", secondary: "") }

        let chars = Array(letters)
        let n = chars.count
        var primary = ""
        var secondary = ""
        primary.reserveCapacity(n)
        secondary.reserveCapacity(n)

        @inline(__always)
        func isVowel(_ byte: UInt8) -> Bool {
            switch byte {
            case UInt8(ascii: "a"), UInt8(ascii: "e"), UInt8(ascii: "i"),
                 UInt8(ascii: "o"), UInt8(ascii: "u"), UInt8(ascii: "y"):
                return true
            default:
                return false
            }
        }

        @inline(__always)
        func isFrontVowel(_ byte: UInt8) -> Bool {
            byte == UInt8(ascii: "e") || byte == UInt8(ascii: "i") || byte == UInt8(ascii: "y")
        }

        @inline(__always)
        func emit(_ p: String, _ s: String? = nil) {
            for ch in p where primary.last != ch {
                primary.append(ch)
            }
            for ch in (s ?? p) where secondary.last != ch {
                secondary.append(ch)
            }
        }

        @inline(__always)
        func charAt(_ index: Int) -> UInt8? {
            (index >= 0 && index < n) ? chars[index] : nil
        }

        var i = 0

        // Silent initial digraphs: kn, gn, pn, wr, ps -> skip first letter.
        if n >= 2 {
            let pair = (chars[0], chars[1])
            switch pair {
            case (UInt8(ascii: "k"), UInt8(ascii: "n")),
                 (UInt8(ascii: "g"), UInt8(ascii: "n")),
                 (UInt8(ascii: "p"), UInt8(ascii: "n")),
                 (UInt8(ascii: "w"), UInt8(ascii: "r")),
                 (UInt8(ascii: "p"), UInt8(ascii: "s")):
                i = 1
            default:
                break
            }
        }

        // Initial vowel maps to "A" in both keys; non-initial vowels are skipped.
        if i == 0 && isVowel(chars[0]) {
            emit("A")
            i = 1
        }

        while i < n {
            let ch = chars[i]
            let next = charAt(i + 1)
            let next2 = charAt(i + 2)
            let prev = charAt(i - 1)

            switch ch {
            case UInt8(ascii: "a"), UInt8(ascii: "e"), UInt8(ascii: "i"),
                 UInt8(ascii: "o"), UInt8(ascii: "u"), UInt8(ascii: "y"):
                i += 1

            case UInt8(ascii: "b"):
                if i == n - 1 && prev == UInt8(ascii: "m") {
                    i += 1
                } else {
                    emit("B")
                    i += (next == UInt8(ascii: "b")) ? 2 : 1
                }

            case UInt8(ascii: "c"):
                if next == UInt8(ascii: "h") {
                    emit("X", "K")
                    i += 2
                } else if next == UInt8(ascii: "k") {
                    emit("K")
                    i += 2
                } else if let next, isFrontVowel(next) {
                    emit("S")
                    i += 1
                } else {
                    emit("K")
                    if next == UInt8(ascii: "c"), !(next2.map(isFrontVowel) ?? false) {
                        i += 2
                    } else {
                        i += 1
                    }
                }

            case UInt8(ascii: "d"):
                if next == UInt8(ascii: "g"), let next2, isFrontVowel(next2) {
                    emit("J")
                    i += 2
                } else if i == 0 {
                    emit("D")
                    i += (next == UInt8(ascii: "d")) ? 2 : 1
                } else {
                    emit("D", "T")
                    i += (next == UInt8(ascii: "d")) ? 2 : 1
                }

            case UInt8(ascii: "f"):
                emit("F")
                i += (next == UInt8(ascii: "f")) ? 2 : 1

            case UInt8(ascii: "g"):
                if next == UInt8(ascii: "h") {
                    if i == 0 {
                        emit("G")
                    } else if let prev, isVowel(prev), !(next2.map(isVowel) ?? false) {
                        // Silent gh after vowel not followed by a vowel (e.g. "Hugh", "Leigh", "Vaughn").
                    } else {
                        emit("G")
                    }
                    i += 2
                } else if let next, isFrontVowel(next) {
                    emit("J", "G")
                    i += 1
                } else {
                    emit("G")
                    i += (next == UInt8(ascii: "g")) ? 2 : 1
                }

            case UInt8(ascii: "h"):
                if i == 0, let next, isVowel(next) {
                    emit("H")
                }
                i += 1

            case UInt8(ascii: "j"):
                emit("J")
                i += (next == UInt8(ascii: "j")) ? 2 : 1

            case UInt8(ascii: "k"):
                emit("K")
                i += (next == UInt8(ascii: "k")) ? 2 : 1

            case UInt8(ascii: "l"):
                emit("L")
                i += (next == UInt8(ascii: "l")) ? 2 : 1

            case UInt8(ascii: "m"):
                emit("M")
                i += (next == UInt8(ascii: "m")) ? 2 : 1

            case UInt8(ascii: "n"):
                emit("N")
                i += (next == UInt8(ascii: "n")) ? 2 : 1

            case UInt8(ascii: "p"):
                if next == UInt8(ascii: "h") {
                    emit("F")
                    i += 2
                } else {
                    emit("P")
                    i += (next == UInt8(ascii: "p")) ? 2 : 1
                }

            case UInt8(ascii: "q"):
                emit("K")
                i += (next == UInt8(ascii: "q")) ? 2 : 1

            case UInt8(ascii: "r"):
                emit("R")
                i += (next == UInt8(ascii: "r")) ? 2 : 1

            case UInt8(ascii: "s"):
                if next == UInt8(ascii: "c"), next2 == UInt8(ascii: "h") {
                    emit("SK")
                    i += 3
                } else if next == UInt8(ascii: "h") {
                    emit("X")
                    i += 2
                } else {
                    emit("S")
                    i += (next == UInt8(ascii: "s")) ? 2 : 1
                }

            case UInt8(ascii: "t"):
                if next == UInt8(ascii: "c"), next2 == UInt8(ascii: "h") {
                    emit("X")
                    i += 3
                } else if next == UInt8(ascii: "h") {
                    emit("0", "T")
                    i += 2
                } else {
                    emit("T")
                    i += (next == UInt8(ascii: "t")) ? 2 : 1
                }

            case UInt8(ascii: "v"):
                emit("V", "F")
                i += (next == UInt8(ascii: "v")) ? 2 : 1

            case UInt8(ascii: "w"):
                if i == 0 && next == UInt8(ascii: "h") {
                    emit("W")
                    i += 2
                } else if let next, isVowel(next) {
                    emit("W")
                    i += 1
                } else {
                    i += 1
                }

            case UInt8(ascii: "x"):
                if i == 0 {
                    if let next, !isVowel(next) {
                        emit("AKS")
                    } else {
                        emit("Z", "S")
                    }
                } else {
                    emit("KS")
                }
                i += 1

            case UInt8(ascii: "z"):
                emit("Z")
                i += (next == UInt8(ascii: "z")) ? 2 : 1

            default:
                i += 1
            }
        }

        return Key(primary: primary, secondary: secondary)
    }

    /// Optimal String Alignment (Damerau-Levenshtein) distance with early exit
    /// returning `maxDistance + 1` whenever the exact distance exceeds `maxDistance`.
    static func damerauLevenshtein(_ a: String, _ b: String, maxDistance: Int = Int.max) -> Int {
        if a == b { return 0 }
        let s = Array(a)
        let t = Array(b)
        let m = s.count
        let n = t.count
        if m == 0 { return n }
        if n == 0 { return m }

        let limit = maxDistance
        if limit < Int.max && abs(m - n) > limit {
            return limit + 1
        }

        var prevPrev = Array(repeating: 0, count: n + 1)
        var prev = Array(0...n)
        var curr = Array(repeating: 0, count: n + 1)

        for i in 1...m {
            curr[0] = i
            var rowMin = curr[0]
            for j in 1...n {
                let cost = s[i - 1] == t[j - 1] ? 0 : 1
                var value = min(
                    prev[j] + 1,
                    curr[j - 1] + 1,
                    prev[j - 1] + cost
                )
                if i > 1 && j > 1 && s[i - 1] == t[j - 2] && s[i - 2] == t[j - 1] {
                    value = min(value, prevPrev[j - 2] + 1)
                }
                curr[j] = value
                if value < rowMin { rowMin = value }
            }
            if limit < Int.max && rowMin > limit {
                return limit + 1
            }
            swap(&prevPrev, &prev)
            swap(&prev, &curr)
        }

        return prev[n]
    }

    private static let compatibleVowelGroups: [Set<String>] = [
        ["e", "eo", "ea", "ee", "ie", "ei"],
        ["a", "ae", "ai", "ay"],
        ["a", "au", "aw"],
        ["i", "y", "ey", "ie", "ee"],
        ["o", "oo"],
        ["oa", "oe", "ow"],
        ["u", "oo", "ou", "ue", "ew"],
    ]

    /// True when the first vowel cluster of two folded lowercase words matches
    /// or shares a spelling-equivalent group (keeps `Joan`/`John` and `June`/`Jane` separate).
    static func firstVowelCompatible(_ a: String, _ b: String) -> Bool {
        let v1 = firstVowelCluster(a)
        let v2 = firstVowelCluster(b)
        if v1.isEmpty || v2.isEmpty {
            return v1 == v2
        }
        if v1 == v2 {
            return true
        }
        if v1.replacingOccurrences(of: "y", with: "i") == v2.replacingOccurrences(of: "y", with: "i") {
            return true
        }
        return compatibleVowelGroups.contains { $0.contains(v1) && $0.contains(v2) }
    }

    private static func firstVowelCluster(_ s: String) -> String {
        var cluster = ""
        for ch in s {
            let isV = ch == "a" || ch == "e" || ch == "i" || ch == "o" || ch == "u" || ch == "y"
            if isV {
                cluster.append(ch)
            } else if !cluster.isEmpty {
                break
            }
        }
        return cluster
    }

    /// Collapses adjacent identical characters (`"callum"` -> `"calum"`, `"phillip"` -> `"philip"`).
    static func collapseDoubleLetters(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s where out.last != ch {
            out.append(ch)
        }
        return out
    }
}
