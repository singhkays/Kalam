import ApplicationServices
import Foundation

enum AXBoundary {
    static func applyTimeout(to element: AXUIElement, seconds: Float) -> Bool {
        AXUIElementSetMessagingTimeout(element, seconds) == .success
    }

    static func baseline(_ value: String?, _ selection: NSRange?) -> AccessibilityInsertBaseline {
        var before = value
        if selection != nil, var contiguous = value {
            PasteService.makeAXValueContiguous(&contiguous)
            before = contiguous
        }
        return AccessibilityInsertBaseline(value: before, selection: selection)
    }

    /// Only read the caret again when the replacement leaves identical text.
    static func verify(before: String, selection: NSRange?, text: String, after value: String?,
                       caret: () -> NSRange?) -> Bool {
        guard var after = value else {
            return false
        }
        if selection != nil {
            PasteService.makeAXValueContiguous(&after)
        }
        if after == before {
            guard let selection, let range = Range(selection, in: before),
                  !range.isEmpty, before[range] == text else { return false }
            return caret() == NSRange(location: NSMaxRange(selection), length: 0)
        }
        if let selection, let range = Range(selection, in: before) {
            if PasteService.matchesEditBytes(before: before, range: range, text: text, after: after) {
                return true
            }
            if after == before.replacingCharacters(in: range, with: text) {
                return true
            }
            return false
        }
        return after == text
    }
}
