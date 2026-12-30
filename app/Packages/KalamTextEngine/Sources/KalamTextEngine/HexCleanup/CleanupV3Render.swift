import Foundation

/// Schema-3 structural decoder and delta-only renderer (`src/dictation/cleanup/v2/v3.rs` + `v3/render.rs`).
///
/// Strict single-ITN posture: Kalam delegates all inverse text normalization to NeMo ITN
/// + `ITNSpanProtector`, so this renderer omits span ITN and clock formatting.
public struct CleanupV3FeatureMask: Sendable {
    public let removeFillers: Bool
    public let backtrack: Bool
    public let punctuation: Bool
    public let listFormatting: Bool

    public init(removeFillers: Bool = true, backtrack: Bool = true, punctuation: Bool = true, listFormatting: Bool = true) {
        self.removeFillers = removeFillers
        self.backtrack = backtrack
        self.punctuation = punctuation
        self.listFormatting = listFormatting
    }
}

public enum CleanupV3Decoder {
    private static let openingWrappers: Set<Unicode.Scalar> = [
        "\"", "'", "(", "[", "{", "\u{201c}", "\u{2018}", "\u{00ab}",
    ]
    private static let closingWrappers: Set<Unicode.Scalar> = [
        "\"", "'", "\u{201d}", "\u{2019}", ")", "]", "}",
    ]
    private static let sentenceEndClosingWrappers: Set<Unicode.Scalar> = [
        "\"", "'", "\u{201d}", "\u{2019}", ")", "]", "}", "\u{00bb}",
    ]
    private static let trailingClauseMarks: Set<Unicode.Scalar> = [
        ",", ".", "?", "!", ";", ":", "\u{2014}", "\u{2013}",
    ]
    private static let rawPunctMarks: Set<Unicode.Scalar> = [
        ",", ".", "?", "!", ";", ":",
    ]
    private static let terminalMarks: Set<Unicode.Scalar> = [
        ".", "?", "!",
    ]
    private static let proseEndMarks: Set<Unicode.Scalar> = [
        ".", "?", "!", "。", "？", "！",
    ]
    private static let whWords: Set<String> = [
        "what", "which", "who", "whom", "where", "whatever", "whichever",
    ]
    private static let danglingPrepositions: Set<String> = [
        "about", "against", "among", "at", "between", "by", "despite", "during",
        "for", "from", "in", "into", "of", "on", "onto", "through", "to",
        "toward", "towards", "under", "upon", "via", "with", "within", "without",
    ]
    private static let danglingAuxiliaries: Set<String> = [
        "am", "is", "are", "was", "were", "be",
        "isn't", "aren't", "wasn't", "weren't",
        "do", "does", "did", "don't", "doesn't", "didn't",
        "have", "has", "had", "haven't", "hasn't", "hadn't",
        "can", "can't", "cannot", "could", "couldn't",
        "should", "shouldn't", "would", "wouldn't",
        "will", "won't", "shall", "may", "might", "must",
    ]

    static func startsUppercaseLetter(_ word: String) -> Bool {
        word.unicodeScalars
            .drop(while: { openingWrappers.contains($0) })
            .first?
            .properties.isUppercase == true
    }

    static func preservesLowercaseSentenceStart(_ word: String) -> Bool {
        let stripped = word.unicodeScalars.drop(while: { openingWrappers.contains($0) })
        guard let first = stripped.first, first.properties.isLowercase else { return false }
        return stripped.dropFirst().contains(where: { $0.properties.isUppercase })
    }

    /// Upstream `v3/render.rs::dangling_nonseam_terminal`: blocks non-seam `.`/`?` insertion
    /// after articles or a preposition followed by an auxiliary verb in non-wh clauses.
    static func danglingNonseamTerminal(
        leftRaw: String,
        atSentenceStart: Bool,
        rightRaw: String,
        clauseHasWh: Bool
    ) -> Bool {
        let left = CleanupV3Safety.norm(leftRaw)
        if left == "the" || left == "an" || leftRaw == "a" || (atSentenceStart && leftRaw == "A") {
            return true
        }
        if clauseHasWh {
            return false
        }
        guard danglingPrepositions.contains(left) else { return false }
        let right = CleanupV3Safety.norm(rightRaw).replacingOccurrences(of: "\u{2019}", with: "'")
        return danglingAuxiliaries.contains(right)
    }

    public static func decode(
        atoms: CleanupV3Atoms,
        logits: [CleanupV3Logits],
        config: CleanupV3Config,
        asr: CleanupV3Asr,
        protectedTerms: CleanupV3ProtectedTerms,
        features: CleanupV3FeatureMask = .init()
    ) throws -> (rendered: String, states: [Int], restored: Int) {
        guard atoms.items.count == logits.count else {
            throw CleanupV3Config.ConfigError.invalid("cleanup v3 atom count mismatch")
        }
        let settings = config.decode(for: asr)
        var emissions = logits.map(\.action)
        for i in emissions.indices {
            if !features.removeFillers {
                for state in 1...6 { emissions[i][state] = -.infinity }
            }
            if !features.backtrack {
                for state in 7...14 { emissions[i][state] = -.infinity }
            }
        }
        if !settings.deleteOpeners {
            for index in emissions.indices {
                emissions[index][1] = -.infinity
                emissions[index][2] = -.infinity
            }
        }
        var states = CleanupV3CRF.actionCRF(config.actionCRF, keepBias: settings.keepBias)
            .gated(emissions, floor: settings.minSpanProb)
        var actions = states.map(CleanupV3Action.fromState)
        let paired = states.map { $0 >= 11 }
        let words = atoms.items.map(\.core)
        let restored = CleanupV3Safety.enforce(
            words: words,
            actions: &actions,
            paired: paired,
            terms: protectedTerms
        )
        for index in states.indices where !actions[index].isDelete {
            states[index] = 0
        }
        let rendered = render(
            atoms: atoms,
            logits: logits,
            actions: actions,
            pair: config.punctPair,
            decode: settings,
            asr: asr, punctuationEnabled: features.punctuation, listFormatting: features.listFormatting
        )
        return (rendered, states, restored)
    }

    private static func winner(_ logits: [Float], floor: Double) -> Int {
        var peak: Float = -.infinity
        for value in logits where value > peak {
            peak = value
        }
        guard peak.isFinite else { return 0 }
        let best = logits.firstIndex(of: peak) ?? 0
        var total = 0.0
        for value in logits {
            total += exp(Double(value - peak))
        }
        return (1.0 / total) >= floor ? best : 0
    }

    static func casing(_ raw: String, edit: Int) -> String {
        let scalars = Array(raw.unicodeScalars)
        guard let first = scalars.first else { return "" }
        switch edit {
        case 1:
            var out = String(first).uppercased()
            var tail = String.UnicodeScalarView()
            tail.append(contentsOf: scalars.dropFirst())
            out.append(String(tail))
            return out
        case 2:
            var out = String(first).lowercased()
            var tail = String.UnicodeScalarView()
            tail.append(contentsOf: scalars.dropFirst())
            out.append(String(tail))
            return out
        case 3:
            return raw.uppercased()
        default:
            return raw
        }
    }

    static func punctuation(core: String, sep: String, edit: Int, next: String?) -> (String, String) {
        if edit == 0 || (next == nil && (edit == 7 || edit == 8)) {
            return (core, sep)
        }
        let scalars = Array(core.unicodeScalars)
        var end = scalars.count
        while end > 0 && closingWrappers.contains(scalars[end - 1]) {
            end -= 1
        }
        var bareEnd = end
        while bareEnd > 0 && trailingClauseMarks.contains(scalars[bareEnd - 1]) {
            bareEnd -= 1
        }
        let bare = string(scalars[0..<bareEnd])
        let suffix = string(scalars[end..<scalars.count])
        let mark: String = switch edit {
        case 2: ","
        case 3: "."
        case 4: "?"
        case 5: "!"
        case 6: ":"
        default: ""
        }
        let out = "\(bare)\(mark)\(suffix)"

        var gapScalars = String.UnicodeScalarView()
        for ch in sep.unicodeScalars where ch != "\u{2014}" && ch != "\u{2013}" && ch != "-" {
            gapScalars.append(ch)
        }
        var gap = String(gapScalars)
        switch edit {
        case 7:
            gap = "\n"
        case 8:
            gap = "\n- "
        default:
            if gap.isEmpty,
               !sep.isEmpty,
               let right = next {
                let rightFirstCJK = right.unicodeScalars.first.map(CleanupV3Atoms.cjk) ?? false
                let bareLastCJK = bare.unicodeScalars.last.map(CleanupV3Atoms.cjk) ?? false
                if !rightFirstCJK && !bareLastCJK {
                    gap.append(" ")
                }
            }
        }
        return (out, gap)
    }

    static func render(
        atoms: CleanupV3Atoms,
        logits: [CleanupV3Logits],
        actions: [CleanupV3Action],
        pair: CleanupV3PairReadout,
        decode: CleanupV3Decode,
        asr: CleanupV3Asr,
        punctuationEnabled: Bool = true,
        listFormatting: Bool = true
    ) -> String {
        let kept = actions.enumerated().compactMap { index, action in
            action.isDelete ? nil : index
        }
        var out = atoms.leading
        var prevEndedSentence = true
        var prevEndedProseSentence = true
        var clauseHasWh = false
        var prevSurvivorEnd: Int? = nil

        var m = 0
        while m < kept.count {
            let i = kept[m]
            let core = atoms.items[i].core
            let atom = atoms.items[i]
            if whWords.contains(CleanupV3Safety.norm(core)) {
                clauseHasWh = true
            }
            let next = (m + 1 < kept.count) ? kept[m + 1] : nil
            let nextCore = next.map { atoms.items[$0].core }
            let right = next ?? actions.count
            let seam = right > i + 1

            var features = [Float](repeating: 0, count: 131)
            for k in 0..<64 {
                features[k] = logits[i].left[k]
            }
            if let j = next {
                for k in 0..<64 {
                    features[64 + k] = logits[j].right[k]
                }
            }
            features[128] = seam ? 1 : 0
            let hasCommaOrDash = atom.core.hasSuffix(",")
                || atom.trailingSep.contains("\u{2014}")
                || atom.trailingSep.contains("\u{2013}")
                || atom.trailingSep.contains("--")
            features[129] = hasCommaOrDash ? 1 : 0
            let hadDeletedTerminal = ((i + 1) < right) && atoms.items[(i + 1)..<right].contains { deleted in
                endsWithScalar(in: terminalMarks, strippingClosingWrappersFrom: deleted.core)
            }
            features[130] = hadDeletedTerminal ? 1 : 0

            var scores = [Float](repeating: 0, count: 9)
            for row in 0..<9 {
                var sum = pair.bias[row]
                let weights = pair.weight[row]
                for col in 0..<131 {
                    sum += weights[col] * features[col]
                }
                scores[row] = sum
            }

            let rawPunct = endsWithScalar(in: rawPunctMarks, strippingClosingWrappersFrom: atom.core)
                || atom.trailingSep.contains("\u{2014}")
                || atom.trailingSep.contains("\u{2013}")
                || atom.trailingSep.contains("--")

            for edit in 1..<9 {
                let allowed: Bool
                if asr.punctuated {
                    allowed = (seam || rawPunct) && (1...4).contains(edit)
                } else {
                    allowed = seam || (!rawPunct && (2...4).contains(edit))
                }
                if !allowed || (edit == 8 && !listFormatting) || (next == nil && (edit == 7 || edit == 8)) {
                    scores[edit] = -.infinity
                }
            }

            let surfaceLocked = CleanupV3Safety.surfaceLocked(core)
            let punctFloor = (asr.punctuated && !seam)
                ? Double(decode.minNonseamPunctEditProb)
                : decode.minPunctEditProb
            var punctEdit = !punctuationEnabled || surfaceLocked ? 0 : winner(scores, floor: punctFloor)
            if !seam,
               !rawPunct,
               punctEdit == 3 || punctEdit == 4,
               let rightCore = nextCore,
               danglingNonseamTerminal(
                   leftRaw: atom.core,
                   atSentenceStart: prevEndedSentence,
                   rightRaw: rightCore,
                   clauseHasWh: clauseHasWh
               ) {
                punctEdit = 0
            }

            let caseLocked = CleanupV3Safety.caseLocked(core)
            let caseEdit: Int
            if caseLocked {
                caseEdit = 0
            } else {
                var edit = winner(logits[i].casing, floor: decode.minCaseEditProb)
                let preservesLower = preservesLowercaseSentenceStart(core)
                if (!prevEndedSentence || preservesLower) && edit == 1 {
                    edit = 0
                }
                let deletedFrom = prevSurvivorEnd.map { $0 + 1 } ?? 0
                if prevEndedProseSentence,
                   deletedFrom < i,
                   edit != 3,
                   !preservesLower,
                   atoms.items[deletedFrom..<i].contains(where: { startsUppercaseLetter($0.core) }) {
                    edit = 1
                }
                caseEdit = edit
            }

            let casedCore = casing(core, edit: caseEdit)
            let trailing = (next == nil && seam)
                ? (atoms.items.last?.trailingSep ?? atom.trailingSep)
                : atom.trailingSep
            let (finalCore, sep) = punctuation(
                core: casedCore,
                sep: trailing,
                edit: punctEdit,
                next: nextCore
            )
            let endedNewline = sep.contains("\n")
            let stem = finalCore.unicodeScalars.reversed().drop(while: { sentenceEndClosingWrappers.contains($0) })
            prevEndedProseSentence = endedNewline || (stem.first.map { proseEndMarks.contains($0) } ?? false)
            prevEndedSentence = prevEndedProseSentence || (stem.first.map { $0 == ":" || $0 == "：" } ?? false)
            if prevEndedSentence {
                clauseHasWh = false
            }
            prevSurvivorEnd = i
            out.append(finalCore)
            out.append(sep)
            m += 1
        }

        return out
    }

    private static func endsWithScalar(
        in set: Set<Unicode.Scalar>,
        strippingClosingWrappersFrom text: String
    ) -> Bool {
        let scalars = Array(text.unicodeScalars)
        var end = scalars.count
        while end > 0 && closingWrappers.contains(scalars[end - 1]) {
            end -= 1
        }
        guard end > 0 else { return false }
        return set.contains(scalars[end - 1])
    }

    private static func string(_ slice: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: slice)
        return String(view)
    }
}
