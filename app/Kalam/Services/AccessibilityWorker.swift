import ApplicationServices
import Dispatch
import Foundation

struct AccessibilityElementMetadata: Sendable, Equatable {
    let pid: pid_t?
    let role: String?
    let subrole: String?
}

struct AccessibilityInsertBaseline: Sendable, Equatable {
    let value: String?
    let selection: NSRange?
}

/// Dedicated off-main actor owning all cross-process Accessibility IPC calls.
///
/// Backed by a `DispatchSerialQueue` executor so slow or wedged target-app AX
/// endpoints execute strictly in FIFO order on a dedicated worker thread without
/// blocking `@MainActor` or Swift's cooperative thread pool.
actor AccessibilityWorker {
    static let shared = AccessibilityWorker()

    struct Backend: Sendable {
        var isProcessTrusted: @Sendable () -> Bool = {
            AXIsProcessTrusted()
        }
        var resolveFocusedElement: @Sendable (AccessibilityAppSnapshot?, Bool) -> Result<AccessibilityFocusedElementResolution, AccessibilityFocusResolutionError> = { snapshot, allowDescendantSearch in
            AccessibilityFocusResolver.resolveFocusedElement(
                appSnapshot: snapshot,
                allowDescendantSearch: allowDescendantSearch
            )
        }
        var prefetchFocus: @Sendable (pid_t) -> Void = { pid in
            AccessibilityWaker.prefetch(pid: pid)
        }
        var elementFrame: @Sendable (AXElementToken) -> CGRect? = { token in
            AccessibilityFocusResolver.frame(of: token.element)
        }
        var elementPid: @Sendable (AXElementToken) -> pid_t? = { token in
            AccessibilityWorker.axGetPid(token.element)
        }
        var elementRole: @Sendable (AXElementToken) -> String? = { token in
            AccessibilityWorker.stringAttribute(kAXRoleAttribute, of: token.element)
        }
        var elementSubrole: @Sendable (AXElementToken) throws -> String? = { token in
            try AccessibilityWorker.optionalSubrole(of: token.element)
        }
        var now: @Sendable () -> ContinuousClock.Instant = { .now }
        var attributeNames: @Sendable (AXElementToken) -> [String]? = { AccessibilityWorker.attributeNames(of: $0.element) }
        var parent: @Sendable (AXElementToken) -> AXElementToken? = {
            AccessibilityWorker.parentElement(of: $0.element).map(AXElementToken.init)
        }
        var elementIsFocused: @Sendable (AXElementToken) -> Bool = { token in
            AccessibilityWorker.boolAttribute(kAXFocusedAttribute, of: token.element) == true
        }
        var elementValue: @Sendable (AXElementToken) -> String? = { token in
            AccessibilityWorker.stringAttribute(kAXValueAttribute, of: token.element)
        }
        var elementSelection: @Sendable (AXElementToken) -> NSRange? = { token in
            AccessibilityWorker.selectedRange(token.element)
        }
        var stringForRange: @Sendable (AXElementToken, NSRange) -> String? = { token, range in
            var requested = CFRange(location: range.location, length: range.length)
            var result: CFTypeRef?
            guard let parameter = AXValueCreate(.cfRange, &requested),
                  AXUIElementCopyParameterizedAttributeValue(
                    token.element, kAXStringForRangeParameterizedAttribute as CFString, parameter, &result
                  ) == .success else { return nil }
            return result as? String
        }
        var setSelectedText: @Sendable (AXElementToken, String) -> AXError = { token, text in
            AXUIElementSetAttributeValue(token.element, kAXSelectedTextAttribute as CFString, text as CFTypeRef)
        }
        var setMessagingTimeout: @Sendable (AXElementToken, Float) -> Bool = { token, seconds in
            AXUIElementSetMessagingTimeout(token.element, seconds) == .success
        }

        init() {}
    }

    private let serialQueue: DispatchSerialQueue
    private let backend: Backend

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        serialQueue.asUnownedSerialExecutor()
    }

    init(
        backend: Backend = Backend(),
        queueLabel: String = "singhkays.Kalam.AccessibilityWorker"
    ) {
        self.serialQueue = DispatchSerialQueue(label: queueLabel, qos: .userInitiated)
        self.backend = backend
    }

    func resolveFocusedElement(
        appSnapshot: AccessibilityAppSnapshot?,
        allowDescendantSearch: Bool = true
    ) -> Result<AccessibilityFocusedElementResolution, AccessibilityFocusResolutionError> {
        backend.resolveFocusedElement(appSnapshot, allowDescendantSearch)
    }

    func resolveRecordingFocus(appSnapshot: AccessibilityAppSnapshot) -> AXElementToken? {
        let element = AccessibilityWaker.resolveRecordingFocus(
            pid: appSnapshot.pid,
            resolve: {
                try? backend.resolveFocusedElement(appSnapshot, true).get().element
            },
            wake: { pid in
                backend.prefetchFocus(pid)
            }
        )
        return element.map(AXElementToken.init)
    }

    func focusedElementFrame(appSnapshot: AccessibilityAppSnapshot?) -> CGRect? {
        guard backend.isProcessTrusted(),
              let element = try? backend.resolveFocusedElement(appSnapshot, true).get().element else {
            return nil
        }
        return backend.elementFrame(AXElementToken(element))
    }

    func elementFrame(_ token: AXElementToken) -> CGRect? {
        guard backend.isProcessTrusted() else { return nil }
        return backend.elementFrame(token)
    }

    func elementMetadata(_ token: AXElementToken) throws -> AccessibilityElementMetadata {
        AccessibilityElementMetadata(
            pid: backend.elementPid(token),
            role: backend.elementRole(token),
            subrole: try backend.elementSubrole(token)
        )
    }

    func elementPid(_ token: AXElementToken) -> pid_t? {
        backend.elementPid(token)
    }

    func elementRole(_ token: AXElementToken) -> String? {
        backend.elementRole(token)
    }

    func elementSubrole(_ token: AXElementToken) throws -> String? {
        try backend.elementSubrole(token)
    }

    func elementIsFocused(_ token: AXElementToken) -> Bool {
        backend.elementIsFocused(token)
    }

    func elementValue(_ token: AXElementToken) -> String? {
        backend.elementValue(token)
    }

    func elementSelection(_ token: AXElementToken) -> NSRange? {
        backend.elementSelection(token)
    }

    func setMessagingTimeout(_ token: AXElementToken, seconds: Float) {
        _ = backend.setMessagingTimeout(token, seconds)
    }

    func prepareInsert(
        token: AXElementToken,
        timeoutOverrideSeconds: Float?
    ) -> AccessibilityInsertBaseline {
        if let timeoutOverrideSeconds {
            _ = backend.setMessagingTimeout(token, timeoutOverrideSeconds)
        }
        guard var before = backend.elementValue(token) else {
            return AccessibilityInsertBaseline(value: nil, selection: backend.elementSelection(token))
        }
        let selection = backend.elementSelection(token)
        if selection != nil {
            PasteService.makeAXValueContiguous(&before)
        }
        return AccessibilityInsertBaseline(value: before, selection: selection)
    }

    /// AX offsets are UTF-16 units. A truncated reply may end before the caret.
    func caretPrefix(_ token: AXElementToken, selection: NSRange?) -> String? {
        guard let selection, selection.length == 0,
              selection.location > 0, selection.location != NSNotFound else { return nil }
        let length = min(selection.location, 80)
        let range = NSRange(location: selection.location - length, length: length)
        guard let prefix = backend.stringForRange(token, range),
              prefix.utf16.count == length else { return nil }
        return prefix
    }

    func setSelectedText(token: AXElementToken, text: String) -> AXError {
        backend.setSelectedText(token, text)
    }

    func readAndVerifyEdit(
        token: AXElementToken,
        before: String,
        selection: NSRange?,
        text: String
    ) -> Bool {
        guard var after = backend.elementValue(token) else {
            return false
        }
        if selection != nil {
            PasteService.makeAXValueContiguous(&after)
        }
        if after == before {
            guard let selection, let range = Range(selection, in: before),
                  !range.isEmpty, before[range] == text else { return false }
            return backend.elementSelection(token) == NSRange(location: NSMaxRange(selection), length: 0)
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

    /// Absence of an optional AX attribute is distinct from failed IPC.
    nonisolated static func optionalAttribute(_ attribute: String, of element: AXUIElement) throws -> CFTypeRef? {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, attribute as CFString, &value) {
        case .success: return value
        case .attributeUnsupported, .noValue: return nil
        default: throw CocoaError(.fileReadUnknown)
        }
    }

    nonisolated static func optionalSubrole(of element: AXUIElement) throws -> String? {
        guard let value = try optionalAttribute(kAXSubroleAttribute, of: element) else { return nil }
        guard let role = value as? String else { throw CocoaError(.coderInvalidValue) }
        return role
    }

    nonisolated static func stringAttribute(_ attribute: String, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    nonisolated static func boolAttribute(_ attribute: String, of element: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? Bool
    }

    nonisolated static func selectedRange(_ element: AXUIElement) -> NSRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0, range.location < Int.max - range.length else {
            return nil
        }
        return NSRange(location: range.location, length: range.length)
    }

    nonisolated static func axGetPid(_ element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return nil }
        return pid
    }

    private static let webContentAttributeNames: Set<String> = [
        "AXDOMClassList",
        "AXDOMIdentifier",
        "ChromeAXNodeId"
    ]

    private static let webAncestorStopRoles: Set<String> = [
        kAXWindowRole,
        kAXApplicationRole,
        kAXSheetRole,
        kAXDrawerRole,
        kAXPopoverRole
    ]

    enum ContentKind: Sendable { case native, web, uncertain }

    nonisolated static func classify(
        attributeNames: [String]?,
        roleAtDepth: (Int) -> String?,
        maxAncestorDepth: Int = 10
    ) -> ContentKind {
        if let attributeNames, !webContentAttributeNames.isDisjoint(with: attributeNames) { return .web }
        for depth in 0...maxAncestorDepth {
            guard let role = roleAtDepth(depth) else { return .uncertain }
            if role == "AXWebArea" { return .web }
            if depth > 0 && webAncestorStopRoles.contains(role) { return .native }
        }
        return .uncertain
    }

    func classify(_ token: AXElementToken, budget: Duration = .milliseconds(750)) -> ContentKind {
        let deadline = backend.now().advanced(by: budget)
        func prepare(_ node: AXElementToken) -> Bool {
            let remaining = backend.now().duration(to: deadline)
            guard remaining > .zero, !Task.isCancelled else { return false }
            return backend.setMessagingTimeout(node, Float(remaining.millisecondsDouble / 1000))
                && backend.now() < deadline && !Task.isCancelled
        }
        guard prepare(token), let names = backend.attributeNames(token),
              backend.now() < deadline else { return .uncertain }
        var current = token
        return Self.classify(attributeNames: names, roleAtDepth: { depth in
            if depth > 0 {
                guard prepare(current), let parent = backend.parent(current) else { return nil }
                current = parent
            }
            guard prepare(current) else { return nil }
            let role = backend.elementRole(current)
            return backend.now() < deadline ? role : nil
        })
    }

    nonisolated static func attributeNames(of element: AXUIElement) -> [String]? {
        var namesRef: CFArray?
        guard AXUIElementCopyAttributeNames(element, &namesRef) == .success,
              let names = namesRef as? [String] else {
            return nil
        }
        return names
    }

    nonisolated static func parentElement(of element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }
}
