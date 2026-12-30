import ApplicationServices
import Dispatch
import Foundation
import KalamTextEngine
import os
import OSLog

/// Dedicated off-main actor owning bounded, fail-closed Accessibility reads for
/// per-dictation focused-window screen vocabulary (§2.1).
///
/// Runs on its own `.utility` serial queue so a slow window walk can never
/// head-of-line block `AccessibilityWorker` (focus capture / `PasteService`) or
/// stall `@MainActor`. Never logs or persists extracted text.
actor ScreenVocabularyWorker {
    static let shared = ScreenVocabularyWorker()

    static let defaultBudget: Duration = .milliseconds(400)
    static let perMessageTimeoutSeconds: Float = 0.25
    static let maxDepth = 6
    static let maxVisitedNodes = 48
    static let maxCollectedCharacters = 12_000
    static let maxFragmentCharacters = 2_048
    static let maxFocusedAncestorLevels = 2

    enum CaptureStatus: String, Sendable, Equatable {
        case ok
        case cancelled
        case untrusted
        case secureInput
        case secureFocused
        case noWindow
        case empty
    }

    enum WindowSource: String, Sendable, Equatable {
        case none
        case focusedWindow
        case mainWindow
        case focusedAncestorWindow
        case firstAppWindow
    }

    struct CaptureDiagnostics: Sendable, Equatable {
        let status: CaptureStatus
        let windowSource: WindowSource
        let termsCount: Int
        let elapsedMs: Int
        let focusedCount: Int
        let windowCount: Int
        let titleLen: Int
        let docLen: Int
        let fragmentsCount: Int
        let visitedCount: Int
    }

    private let logger = Logger(subsystem: "singhkays.Kalam", category: "ScreenVocabulary")
    private let diagnosticsStorage = OSAllocatedUnfairLock<CaptureDiagnostics?>(initialState: nil)

    nonisolated var lastCaptureDiagnosticsForTesting: CaptureDiagnostics? {
        diagnosticsStorage.withLock { $0 }
    }

    struct Backend: Sendable {
        var isProcessTrusted: @Sendable () -> Bool = {
            AXIsProcessTrusted()
        }
        var isSecureEventInputEnabled: @Sendable () -> Bool = {
            SecureInput.isSecureEventInputEnabled()
        }
        var secureInputOwnerPID: @Sendable () -> pid_t? = {
            SecureInput.secureInputOwnerPID()
        }
        var now: @Sendable () -> ContinuousClock.Instant = {
            .now
        }
        var makeAppElement: @Sendable (pid_t) -> AXElementToken = { pid in
            AXElementToken(AXUIElementCreateApplication(pid))
        }
        var focusedElement: @Sendable (AXElementToken) -> AXElementToken? = { appToken in
            ScreenVocabularyWorker.elementAttribute(kAXFocusedUIElementAttribute, of: appToken.element)
                .map(AXElementToken.init)
        }
        var systemFocusedElement: @Sendable (pid_t) -> AXElementToken? = { expectedPID in
            let systemWide = AXUIElementCreateSystemWide()
            _ = AXBoundary.applyTimeout(to: systemWide, seconds: ScreenVocabularyWorker.perMessageTimeoutSeconds)
            guard let element = ScreenVocabularyWorker.elementAttribute(kAXFocusedUIElementAttribute, of: systemWide) else {
                return nil
            }
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success, pid == expectedPID else {
                return nil
            }
            return AXElementToken(element)
        }
        var focusedWindow: @Sendable (AXElementToken) -> AXElementToken? = { appToken in
            ScreenVocabularyWorker.elementAttribute(kAXFocusedWindowAttribute, of: appToken.element)
                .map(AXElementToken.init)
        }
        var mainWindow: @Sendable (AXElementToken) -> AXElementToken? = { appToken in
            ScreenVocabularyWorker.elementAttribute(kAXMainWindowAttribute, of: appToken.element)
                .map(AXElementToken.init)
        }
        var elementWindow: @Sendable (AXElementToken) -> AXElementToken? = { token in
            ScreenVocabularyWorker.elementAttribute(kAXWindowAttribute, of: token.element)
                .map(AXElementToken.init)
        }
        var appWindows: @Sendable (AXElementToken) -> [AXElementToken] = { appToken in
            ScreenVocabularyWorker.elementsAttribute(kAXWindowsAttribute, of: appToken.element)
                .map(AXElementToken.init)
        }
        var elementParent: @Sendable (AXElementToken) throws -> AXElementToken? = { token in
            guard let value = try AccessibilityWorker.optionalAttribute(kAXParentAttribute, of: token.element)
            else { return nil }
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { throw CocoaError(.coderInvalidValue) }
            return AXElementToken(value as! AXUIElement)
        }
        var elementRole: @Sendable (AXElementToken) -> String? = { token in
            AccessibilityWorker.stringAttribute(kAXRoleAttribute, of: token.element)
        }
        var elementSubrole: @Sendable (AXElementToken) throws -> String? = { token in
            try AccessibilityWorker.optionalSubrole(of: token.element)
        }
        var elementStringAttribute: @Sendable (AXElementToken, String) -> String? = { token, attribute in
            ScreenVocabularyWorker.stringOrURLAttribute(attribute, of: token.element)
        }
        var elementChildren: @Sendable (AXElementToken) -> [AXElementToken] = { token in
            ScreenVocabularyWorker.childrenAttribute(of: token.element).map(AXElementToken.init)
        }
        var setMessagingTimeout: @Sendable (AXElementToken, Float) -> Void = { token, seconds in
            _ = AXBoundary.applyTimeout(to: token.element, seconds: seconds)
        }

        init() {}

        #if DEBUG
        static func testingStub() -> Backend {
            var backend = Backend()
            backend.isProcessTrusted = { true }
            backend.isSecureEventInputEnabled = { false }
            backend.secureInputOwnerPID = { nil }
            backend.now = { .now }
            backend.makeAppElement = { pid in AXElementToken(AXUIElementCreateApplication(pid)) }
            backend.focusedElement = { _ in nil }
            backend.systemFocusedElement = { _ in nil }
            backend.focusedWindow = { _ in nil }
            backend.mainWindow = { _ in nil }
            backend.elementWindow = { _ in nil }
            backend.appWindows = { _ in [] }
            backend.elementParent = { _ in nil }
            backend.elementRole = { _ in nil }
            backend.elementSubrole = { _ in nil }
            backend.elementStringAttribute = { _, _ in nil }
            backend.elementChildren = { _ in [] }
            backend.setMessagingTimeout = { _, _ in }
            return backend
        }
        #endif
    }

    private let serialQueue: DispatchSerialQueue
    private let backend: Backend

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        serialQueue.asUnownedSerialExecutor()
    }

    init(
        backend: Backend = Backend(),
        queueLabel: String = "singhkays.Kalam.ScreenVocabularyWorker"
    ) {
        self.serialQueue = DispatchSerialQueue(label: queueLabel, qos: .utility)
        self.backend = backend
    }

    private func recordDiagnostics(_ diag: CaptureDiagnostics) {
        diagnosticsStorage.withLock { $0 = diag }
        logger.info("ScreenVocabulary capture status=\(diag.status.rawValue, privacy: .public) termsCount=\(diag.termsCount, privacy: .public) elapsedMs=\(diag.elapsedMs, privacy: .public) focusedCount=\(diag.focusedCount, privacy: .public) windowCount=\(diag.windowCount, privacy: .public) titleLen=\(diag.titleLen, privacy: .public) docLen=\(diag.docLen, privacy: .public) fragmentsCount=\(diag.fragmentsCount, privacy: .public) visitedCount=\(diag.visitedCount, privacy: .public) windowSource=\(diag.windowSource.rawValue, privacy: .public)")
    }

    func capture(
        appSnapshot: AccessibilityAppSnapshot,
        generation: UInt64,
        budget: Duration = ScreenVocabularyWorker.defaultBudget
    ) -> ScreenVocabularySnapshot? {
        let start = backend.now()
        func elapsedMs() -> Int {
            let dur = start.duration(to: backend.now())
            let ms = Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15
            return max(0, Int(ms.rounded()))
        }

        func finish(
            _ snapshot: ScreenVocabularySnapshot?,
            status: CaptureStatus,
            windowSource: WindowSource = .none,
            focusedCount: Int = 0,
            windowCount: Int = 0,
            titleLen: Int = 0,
            docLen: Int = 0,
            fragmentsCount: Int = 0,
            visitedCount: Int = 0
        ) -> ScreenVocabularySnapshot? {
            recordDiagnostics(CaptureDiagnostics(
                status: status,
                windowSource: windowSource,
                termsCount: snapshot?.terms.count ?? 0,
                elapsedMs: elapsedMs(),
                focusedCount: focusedCount,
                windowCount: windowCount,
                titleLen: titleLen,
                docLen: docLen,
                fragmentsCount: fragmentsCount,
                visitedCount: visitedCount
            ))
            return snapshot
        }

        guard !Task.isCancelled else {
            return finish(nil, status: .cancelled)
        }
        guard backend.isProcessTrusted() else {
            return finish(nil, status: .untrusted)
        }
        guard !backend.isSecureEventInputEnabled(),
              (backend.secureInputOwnerPID() ?? 0) == 0 else {
            return finish(nil, status: .secureInput)
        }

        let deadline = start.advanced(by: budget)
        func hasBudget() -> Bool {
            !Task.isCancelled && backend.now() < deadline
        }

        let appToken = backend.makeAppElement(appSnapshot.pid)
        backend.setMessagingTimeout(appToken, Self.perMessageTimeoutSeconds)

        // Inspect focused element FIRST; abort entire window capture if secure.
        var focused = hasBudget() ? backend.focusedElement(appToken) : nil
        if focused == nil && hasBudget() {
            focused = backend.systemFocusedElement(appSnapshot.pid)
        }
        func safeRole(_ token: AXElementToken) -> String? {
            guard hasBudget() else { return nil }
            backend.setMessagingTimeout(token, Self.perMessageTimeoutSeconds)
            guard let role = backend.elementRole(token), hasBudget() else { return nil }
            do {
                let subrole = try backend.elementSubrole(token)
                return Self.isSecure(role: role, subrole: subrole) ? nil : role
            } catch { return nil }
        }

        // Validate the chain before touching window metadata, values or siblings.
        var ancestors: [AXElementToken] = []
        if let focused {
            var current = focused
            while true {
                guard let role = safeRole(current), hasBudget() else {
                    return finish(nil, status: .secureFocused, focusedCount: 1)
                }
                if role == kAXWindowRole || role == kAXApplicationRole { break }
                do {
                    guard let parent = try backend.elementParent(current) else { break }
                    guard ancestors.count < Self.maxVisitedNodes, parent != focused, !ancestors.contains(parent) else {
                        return finish(nil, status: .secureFocused, focusedCount: 1)
                    }
                    ancestors.append(parent)
                    current = parent
                } catch {
                    return finish(nil, status: .secureFocused, focusedCount: 1)
                }
            }
        }
        let focusedCount = focused == nil ? 0 : 1

        var documentPathOrURL: String?
        var filename: String?
        var windowTitle: String?
        var fragments: [String] = []
        var remainingCharacters = Self.maxCollectedCharacters
        var visitedCount = 0

        func appendFragment(_ raw: String?) {
            guard remainingCharacters > 0, let raw else { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let cap = min(Self.maxFragmentCharacters, remainingCharacters)
            let bounded = trimmed.count > cap
                ? String(trimmed[..<trimmed.index(trimmed.startIndex, offsetBy: cap)])
                : trimmed
            fragments.append(bounded)
            remainingCharacters -= bounded.count
        }

        // Resolve window with fallbacks for Electron/Chromium apps that leave focusedWindow nil.
        var window: AXElementToken?
        var windowSource: WindowSource = .none
        if hasBudget(), let candidate = backend.focusedWindow(appToken) {
            window = candidate
            windowSource = .focusedWindow
        } else if hasBudget(), let candidate = backend.mainWindow(appToken) {
            window = candidate
            windowSource = .mainWindow
        } else if hasBudget(), let focused, let candidate = backend.elementWindow(focused) {
            window = candidate
            windowSource = .focusedAncestorWindow
        } else if hasBudget(), let candidate = backend.appWindows(appToken).first {
            window = candidate
            windowSource = .firstAppWindow
        }

        let windowCount = window == nil ? 0 : 1

        if let window {
            guard safeRole(window) != nil else {
                return finish(nil, status: .secureFocused, focusedCount: focusedCount)
            }
            // Read title first — most universally populated in Chrome/Electron/native apps.
            if hasBudget() {
                windowTitle = backend.elementStringAttribute(window, kAXTitleAttribute as String)
            }
            if hasBudget() {
                documentPathOrURL = backend.elementStringAttribute(window, kAXDocumentAttribute as String)
            }
            if hasBudget() {
                filename = backend.elementStringAttribute(window, kAXFilenameAttribute as String)
            }
        }

        // Focused element text (already verified non-secure above).
        if let focused, hasBudget() {
            appendFragment(backend.elementStringAttribute(focused, kAXValueAttribute as String))
        }

        // Bounded BFS traversal: seed from focused element's immediate non-secure ancestors
        // first (reaches deeply nested Electron/Chromium editors), then fall back to window root.
        if hasBudget(), remainingCharacters > 0 {
            var queue: [(token: AXElementToken, depth: Int)] = []
            var seenTokens: [AXElementToken] = []

            if let focused {
                seenTokens.append(focused)
                for parent in ancestors.prefix(Self.maxFocusedAncestorLevels) {
                    guard hasBudget() else { break }
                    for sibling in backend.elementChildren(parent).prefix(Self.maxVisitedNodes) {
                        Self.enqueueIfUnseen(sibling, depth: 1, queue: &queue, seenTokens: &seenTokens)
                    }
                }
            }

            if let window, hasBudget() {
                for child in backend.elementChildren(window).prefix(Self.maxVisitedNodes) {
                    Self.enqueueIfUnseen(child, depth: 1, queue: &queue, seenTokens: &seenTokens)
                }
            }

            var head = 0
            while head < queue.count,
                  visitedCount < Self.maxVisitedNodes,
                  remainingCharacters > 0,
                  hasBudget() {
                let node = queue[head]
                head += 1
                visitedCount += 1

                guard let role = safeRole(node.token) else { continue }
                guard hasBudget() else { break }

                if Self.isTextBearingRole(role) {
                    appendFragment(backend.elementStringAttribute(node.token, kAXValueAttribute as String))
                    if hasBudget(), remainingCharacters > 0 {
                        appendFragment(backend.elementStringAttribute(node.token, kAXTitleAttribute as String))
                    }
                }

                if node.depth < Self.maxDepth, hasBudget(), visitedCount < Self.maxVisitedNodes {
                    let children = backend.elementChildren(node.token)
                    let room = max(0, Self.maxVisitedNodes - (queue.count - head) - visitedCount)
                    for child in children.prefix(room) {
                        Self.enqueueIfUnseen(child, depth: node.depth + 1, queue: &queue, seenTokens: &seenTokens)
                    }
                }
            }
        }

        guard !Task.isCancelled else {
            return finish(
                nil,
                status: .cancelled,
                windowSource: windowSource,
                focusedCount: focusedCount,
                windowCount: windowCount,
                titleLen: windowTitle?.count ?? 0,
                docLen: documentPathOrURL?.count ?? 0,
                fragmentsCount: fragments.count,
                visitedCount: visitedCount
            )
        }

        let context = ScreenVocabularyExtractor.RawWindowContext(
            documentPathOrURL: documentPathOrURL,
            filename: filename,
            windowTitle: windowTitle,
            visibleTextFragments: fragments
        )
        let snapshot = ScreenVocabularyExtractor.extract(from: context, generation: generation)
        let finalStatus: CaptureStatus = windowCount == 0 && fragments.isEmpty ? .noWindow : (snapshot.isEmpty ? .empty : .ok)
        return finish(
            snapshot.isEmpty ? nil : snapshot,
            status: finalStatus,
            windowSource: windowSource,
            focusedCount: focusedCount,
            windowCount: windowCount,
            titleLen: windowTitle?.count ?? 0,
            docLen: documentPathOrURL?.count ?? 0,
            fragmentsCount: fragments.count,
            visitedCount: visitedCount
        )
    }

    private static func enqueueIfUnseen(
        _ token: AXElementToken,
        depth: Int,
        queue: inout [(token: AXElementToken, depth: Int)],
        seenTokens: inout [AXElementToken]
    ) {
        guard !seenTokens.contains(token),
              queue.count < Self.maxVisitedNodes else { return }
        seenTokens.append(token)
        queue.append((token, depth))
    }

    private static func isSecure(role: String?, subrole: String?) -> Bool {
        if role == (kAXSecureTextFieldSubrole as String) || subrole == (kAXSecureTextFieldSubrole as String) {
            return true
        }
        if let subrole, subrole.localizedCaseInsensitiveContains("secure") {
            return true
        }
        return false
    }

    private static func isTextBearingRole(_ role: String?) -> Bool {
        guard let role else { return false }
        switch role {
        case kAXStaticTextRole as String,
             kAXTextFieldRole as String,
             kAXTextAreaRole as String,
             "AXHeading",
             "AXLink",
             "AXWebArea":
            return true
        default:
            return false
        }
    }

    private nonisolated static func elementAttribute(_ attribute: String, of element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private nonisolated static func stringOrURLAttribute(_ attribute: String, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value else {
            return nil
        }
        if let string = value as? String {
            return string
        }
        if let url = value as? URL {
            return url.absoluteString
        }
        return nil
    }

    private nonisolated static func elementsAttribute(_ attribute: String, of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let elements = value as? [AXUIElement] else {
            return []
        }
        return elements
    }

    private nonisolated static func childrenAttribute(of element: AXUIElement) -> [AXUIElement] {
        elementsAttribute(kAXChildrenAttribute, of: element)
    }
}
