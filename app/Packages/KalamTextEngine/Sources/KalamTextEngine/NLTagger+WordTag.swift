import Foundation
import NaturalLanguage

extension NLTagger {
    /// The Swift overlay converts the returned token range to String.Index even
    /// when the caller discards it. After some Unicode line breaks the framework
    /// can return {-1, 0}, which traps during conversion. Keep offsets in UTF-16
    /// through the public Objective-C tagAtIndex:unit:scheme:tokenRange: API.
    func wordTag(atUTF16Offset offset: Int, scheme: NLTagScheme, matching expected: NSRange? = nil) -> NLTag? {
        var token = NSRange()
        guard let tag = __tag(at: offset, unit: .word, scheme: scheme, tokenRange: &token),
              token.location >= 0, token.location != NSNotFound, token.length > 0 else { return nil }
        if let expected, token != expected { return nil }
        return tag
    }
}
