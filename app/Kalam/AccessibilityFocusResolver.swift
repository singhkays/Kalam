import AppKit
import ApplicationServices

struct AccessibilityAppSnapshot: Sendable, Equatable {
    let pid: pid_t
    let localizedName: String

    @MainActor
    init?(application: NSRunningApplication?) {
        guard let application else { return nil }
        self.pid = application.processIdentifier
        self.localizedName = application.localizedName ?? "UnknownApp"
    }

    init(pid: pid_t, localizedName: String) {
        self.pid = pid
        self.localizedName = localizedName
    }
}

/// Sendable opaque handle wrapping an `AXUIElement` so references resolved on
/// `AccessibilityWorker` can cross actor boundaries without running AX IPC on `@MainActor`.
struct AXElementToken: @unchecked Sendable, Equatable {
    let element: AXUIElement

    init(_ element: AXUIElement) {
        self.element = element
    }

    static func == (lhs: AXElementToken, rhs: AXElementToken) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }
}

struct AccessibilityFocusedElementResolution: @unchecked Sendable {
    let element: AXUIElement
    let appName: String
    let strategy: String
}

struct AccessibilityFocusResolutionError: Error, Sendable {
    let reason: String
}

enum AccessibilityFocusResolver {
    private static let descendantSearchDepth = 12
    private static let maxDescendantNodes = 64
    static let descendantSearchBudget: Duration = .milliseconds(50)
    private static let messagingTimeoutSeconds = AccessibilityWorker.defaultMessagingTimeout

    @MainActor
    static func focusedElement() -> AXUIElement? {
        focusedElement(appSnapshot: AccessibilityAppSnapshot(application: NSWorkspace.shared.frontmostApplication))
    }

    nonisolated static func focusedElement(appSnapshot: AccessibilityAppSnapshot?) -> AXUIElement? {
        switch resolveFocusedElement(appSnapshot: appSnapshot) {
        case .success(let resolution):
            return resolution.element
        case .failure:
            return nil
        }
    }

    @MainActor
    static func resolveFocusedElement(
        frontmostApp: NSRunningApplication? = NSWorkspace.shared.frontmostApplication,
        allowDescendantSearch: Bool = true,
        now: () -> ContinuousClock.Instant = { .now }
    ) -> Result<AccessibilityFocusedElementResolution, AccessibilityFocusResolutionError> {
        resolveFocusedElement(
            appSnapshot: AccessibilityAppSnapshot(application: frontmostApp),
            allowDescendantSearch: allowDescendantSearch,
            now: now
        )
    }

    nonisolated static func resolveFocusedElement(
        appSnapshot: AccessibilityAppSnapshot?,
        allowDescendantSearch: Bool = true,
        now: () -> ContinuousClock.Instant = { .now }
    ) -> Result<AccessibilityFocusedElementResolution, AccessibilityFocusResolutionError> {
        let appName = appSnapshot?.localizedName ?? "UnknownApp"
        let expectedPID = appSnapshot?.pid
        var diagnostics: [String] = []

        func resolved(_ element: AXUIElement, via strategy: String) -> Result<AccessibilityFocusedElementResolution, AccessibilityFocusResolutionError> {
            .success(
                AccessibilityFocusedElementResolution(
                    element: Self.boundMessagingTimeout(element),
                    appName: appName,
                    strategy: strategy
                )
            )
        }

        let systemWideElement = AXUIElementCreateSystemWide()
        // Bound the query like the per-app element below: without an explicit
        // timeout this inherits the AX default (seconds) and a wedged AX peer
        // can stall the press path.
        _ = AXBoundary.applyTimeout(to: systemWideElement, seconds: messagingTimeoutSeconds)
        if let focusedElement = copyElementAttribute(
            kAXFocusedUIElementAttribute as CFString,
            from: systemWideElement,
            label: "System-wide focused element",
            diagnostics: &diagnostics
        ) {
            if let expectedPID, let resolvedPID = pid(of: focusedElement), resolvedPID != expectedPID {
                diagnostics.append(
                    "System-wide focused element belonged to pid \(resolvedPID), expected pid \(expectedPID)"
                )
            } else {
                return resolved(focusedElement, via: "system-wide focused element")
            }
        }

        guard let appSnapshot else {
            let detail = diagnostics.isEmpty
                ? "No frontmost application found."
                : diagnostics.joined(separator: "; ")
            return .failure(AccessibilityFocusResolutionError(reason: detail))
        }

        let appElement = AXUIElementCreateApplication(appSnapshot.pid)
        _ = AXBoundary.applyTimeout(to: appElement, seconds: messagingTimeoutSeconds)

        if let focusedElement = copyElementAttribute(
            kAXFocusedUIElementAttribute as CFString,
            from: appElement,
            label: "Frontmost app focused element",
            diagnostics: &diagnostics
        ) {
            return resolved(focusedElement, via: "frontmost app focused element")
        }

        if let windowElement = copyElementAttribute(
            kAXFocusedWindowAttribute as CFString,
            from: appElement,
            label: "Frontmost app focused window",
            diagnostics: &diagnostics
        ) {
            _ = AXBoundary.applyTimeout(to: windowElement, seconds: messagingTimeoutSeconds)

            if let focusedElement = copyElementAttribute(
                kAXFocusedUIElementAttribute as CFString,
                from: windowElement,
                label: "Focused window focused element",
                diagnostics: &diagnostics
            ) {
                return resolved(focusedElement, via: "focused window focused element")
            }

            if allowDescendantSearch {
                var remainingNodes = maxDescendantNodes
                let deadline = now().advanced(by: descendantSearchBudget)
                if let focusedDescendant = findFocusedDescendant(
                    in: windowElement,
                    depth: 0,
                    maxDepth: descendantSearchDepth,
                    remainingNodes: &remainingNodes,
                    deadline: deadline,
                    now: now
                ) {
                    return resolved(focusedDescendant, via: "focused window descendant search")
                }
                diagnostics.append("Focused window descendant search found no focused child")
            } else {
                diagnostics.append("Focused window descendant search skipped")
            }
        }

        let detail = diagnostics.isEmpty
            ? "No Accessibility focus path succeeded."
            : diagnostics.joined(separator: "; ")
        return .failure(
            AccessibilityFocusResolutionError(
                reason: "Could not resolve focused element for \(appName). \(detail)"
            )
        )
    }

    private static func copyElementAttribute(
        _ attribute: CFString,
        from element: AXUIElement,
        label: String,
        diagnostics: inout [String]
    ) -> AXUIElement? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard error == .success else {
            diagnostics.append("\(label) failed with \(error.debugName)")
            return nil
        }

        guard let value else {
            diagnostics.append("\(label) returned no value")
            return nil
        }

        guard CFGetTypeID(value) == AXUIElementGetTypeID() else {
            diagnostics.append("\(label) returned a non-element value")
            return nil
        }

        return unsafeBitCast(value, to: AXUIElement.self)
    }

    /// AX messaging timeouts are PER-REFERENCE and do not propagate to returned
    /// elements. Every element this resolver hands out gets the bounded timeout
    /// so downstream attribute reads (overlay placement, paste-time focus use)
    /// can never inherit the framework default (6 s/message) from a wedged app.
    private static func boundMessagingTimeout(_ element: AXUIElement) -> AXUIElement {
        _ = AXBoundary.applyTimeout(to: element, seconds: messagingTimeoutSeconds)
        return element
    }

    static func hasRemainingDescendantBudget(
        remainingNodes: Int,
        now: ContinuousClock.Instant,
        deadline: ContinuousClock.Instant
    ) -> Bool {
        remainingNodes > 0 && now < deadline
    }

    private static func findFocusedDescendant(
        in element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        remainingNodes: inout Int,
        deadline: ContinuousClock.Instant,
        now: () -> ContinuousClock.Instant
    ) -> AXUIElement? {
        guard hasRemainingDescendantBudget(remainingNodes: remainingNodes, now: now(), deadline: deadline) else { return nil }
        remainingNodes -= 1
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXFocusedAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef as? Bool,
           focused {
            return element
        }

        guard depth < maxDepth else { return nil }

        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for child in children {
                if !hasRemainingDescendantBudget(remainingNodes: remainingNodes, now: now(), deadline: deadline) { break }
                _ = AXBoundary.applyTimeout(to: child, seconds: messagingTimeoutSeconds)
                if let focusedElement = findFocusedDescendant(
                    in: child,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    remainingNodes: &remainingNodes,
                    deadline: deadline,
                    now: now
                ) {
                    return focusedElement
                }
            }
        }

        return nil
    }

    nonisolated private static func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return nil }
        return pid
    }

    nonisolated static func frame(of element: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        var position = CGPoint.zero
        var size = CGSize.zero

        if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef) == .success,
           let p = positionRef,
           CFGetTypeID(p) == AXValueGetTypeID(),
           AXValueGetValue((p as! AXValue), .cgPoint, &position),
           AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
           let s = sizeRef,
           CFGetTypeID(s) == AXValueGetTypeID(),
           AXValueGetValue((s as! AXValue), .cgSize, &size) {
            return CGRect(origin: position, size: size)
        }
        return nil
    }
}

extension AXError {
    var debugName: String {
        switch self {
        case .success:
            return "success (0)"
        case .failure:
            return "failure (-25200)"
        case .illegalArgument:
            return "illegalArgument (-25201)"
        case .invalidUIElement:
            return "invalidUIElement (-25202)"
        case .invalidUIElementObserver:
            return "invalidUIElementObserver (-25203)"
        case .cannotComplete:
            return "cannotComplete (-25204)"
        case .attributeUnsupported:
            return "attributeUnsupported (-25205)"
        case .actionUnsupported:
            return "actionUnsupported (-25206)"
        case .notificationUnsupported:
            return "notificationUnsupported (-25207)"
        case .notImplemented:
            return "notImplemented (-25208)"
        case .notificationAlreadyRegistered:
            return "notificationAlreadyRegistered (-25209)"
        case .notificationNotRegistered:
            return "notificationNotRegistered (-25210)"
        case .apiDisabled:
            return "apiDisabled (-25211)"
        case .noValue:
            return "noValue (-25212)"
        case .parameterizedAttributeUnsupported:
            return "parameterizedAttributeUnsupported (-25213)"
        case .notEnoughPrecision:
            return "notEnoughPrecision (-25214)"
        @unknown default:
            return "unknown (\(rawValue))"
        }
    }
}
