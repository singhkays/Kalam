import AppKit
import ApplicationServices
import Foundation
import OSLog

enum PasteServiceError: LocalizedError {
    case accessibilityNotTrusted
    case pasteExecutionFailed(reason: String)
    case clipboardSnapshotUnsafe(PasteService.ClipboardSnapshotFailure)
    case secureField
    case secureInputActive
    case pidMismatch
    case frontmostChanged
    case destinationUnavailable
    case deliveryUnconfirmed

    var errorDescription: String? {
        switch self {
        case .accessibilityNotTrusted:
            return "Accessibility permission is required to insert text."
        case .pasteExecutionFailed(let reason):
            return "Failed to insert text via Accessibility: \(reason)"
        case .clipboardSnapshotUnsafe(let failure):
            switch failure {
            case .byteLimitExceeded:
                return "Clipboard content exceeds the safe backup size limit."
            case .unreadablePasteboardItems, .emptyItemTypes, .promisedRepresentation, .missingRepresentationData:
                return "Clipboard content could not be safely backed up."
            }
        case .secureField:
            return "Refused to paste into secure field."
        case .secureInputActive:
            return "Secure input is active; pasteboard exposure refused."
        case .pidMismatch:
            return "Focused element PID mismatch — hold."
        case .frontmostChanged:
            return "The destination is no longer focused."
        case .destinationUnavailable:
            return "The original destination is unavailable."
        case .deliveryUnconfirmed:
            return "The editor may have received the transcript."
        }
    }
}

@MainActor
final class PasteService {
    nonisolated private static let logger = Logger(subsystem: "singhkays.Kalam", category: "PasteService")
    nonisolated static let defaultMaxSnapshotBytes = 25 * 1024 * 1024
    static let verifyBackoffDelaysMs: [Int] = [0, 8, 20, 40, 52]
    static let hotkeyModifierMask: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
    static let minCleanModifierSettleMs = 12
    static let modifierSettlePollSliceMs = 10

    /// Injectable behavior for paste strategies. Production defaults are the real
    /// CGEvent/AX implementations; tests inject fakes so no real keystrokes or
    /// accessibility calls are ever posted (clipboard restore on failed paste regression coverage).
    @MainActor
    struct PasteStrategies {
        var isProcessTrusted: () -> Bool = { AXIsProcessTrusted() }
        var postUnicodeText: ((String) -> Bool)?
        var postUnicodeChunk: (([UInt16]) -> Bool)?
        var pasteKeyCode: () -> CGKeyCode = { [layout = PasteKeyboardLayout.shared] in layout.pasteKeyCode }
        var postCmdV: (CGKeyCode) -> Bool = { PasteService.postCmdV(keyCode: $0) }
        /// K-50 experiment: deliver the Cmd+V chord directly to a PID instead
        /// of posting globally. Some apps drop unfocused injected events —
        /// gated behind `internal.latency.pidPasteEnabled` (default OFF) with
        /// automatic fallback to the global post.
        var postCmdVToPid: (pid_t, CGKeyCode) -> Bool = { PasteService.postCmdV(keyCode: $1, toPid: $0) }
        var pasteboard: NSPasteboard = .general
        var maxClipboardSnapshotBytes: Int = PasteService.defaultMaxSnapshotBytes
        var writePasteboardObjects: (NSPasteboard, [NSPasteboardItem]) -> Bool = { $0.writeObjects($1) }
        /// Grace delay before restoring the user's clipboard after a Cmd+V
        /// paste, giving the target app time to read the pasteboard. Only the
        /// Cmd+V path uses this; AX/failure paths restore immediately (pasteboard exposure minimization).
        var restoreDelay: TimeInterval = 0.15
        var afterClipboardWrite: (() async -> Void)?
        var scheduleClipboardRestore: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, restore in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { restore() }
        }

        // MARK: Task 5 additions — Tier-1 hardening
        var getElementRole: (AXUIElement) -> String? = { PasteService.stringAttribute(kAXRoleAttribute, of: $0) }
        var getElementSubrole: (AXUIElement) -> String? = { PasteService.stringAttribute(kAXSubroleAttribute, of: $0) }
        var getSelection: (AXUIElement) -> NSRange? = { PasteService.selectedRange($0) }
        var getElementValue: (AXUIElement) -> String? = { PasteService.getElementValue($0) }
        var axSetSelectedText: (AXUIElement, String) -> AXError = { PasteService.axSetSelectedText($0, $1) }
        var axGetPid: (AXUIElement) -> pid_t? = { PasteService.axGetPid($0) }
        var bundleIDForPID: (pid_t) -> String? = { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
        var frontmostPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        var frontmostBundleID: () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
        var isSecureEventInputEnabled: () -> Bool = { SecureInput.isSecureEventInputEnabled() }
        var secureInputOwnerPID: () -> pid_t? = { SecureInput.secureInputOwnerPID() }
        var setMessagingTimeout: (AXUIElement, Float) -> Void = { AXUIElementSetMessagingTimeout($0, $1); _ = $0 }
        var resolveFocusedElement: (NSRunningApplication?) -> Result<AccessibilityFocusedElementResolution, AccessibilityFocusResolutionError> = { app in
            AccessibilityFocusResolver.resolveFocusedElement(frontmostApp: app)
        }
        var resolveFocusedElementWithoutDescendantSearch: (NSRunningApplication?) -> Result<AccessibilityFocusedElementResolution, AccessibilityFocusResolutionError> = { app in
            AccessibilityFocusResolver.resolveFocusedElement(frontmostApp: app, allowDescendantSearch: false)
        }
        var isElementFocused: (AXUIElement) -> Bool = { PasteService.boolAttribute(kAXFocusedAttribute, of: $0) == true }
        var sleepMilliseconds: (Int) async throws -> Void = {
            try await Task.sleep(for: .milliseconds($0))
        }
        var activeModifierFlags: () -> CGEventFlags = {
            CGEventSource.flagsState(.hidSystemState)
        }
    }

    private let strategies: PasteStrategies
    private var clipboardInUse = false
    private var clipboardWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(strategies: PasteStrategies = PasteStrategies()) {
        self.strategies = strategies
    }

    enum ClipboardSnapshotFailure: Error, Equatable {
        case unreadablePasteboardItems
        case emptyItemTypes
        case promisedRepresentation
        case missingRepresentationData
        case byteLimitExceeded(limitBytes: Int, observedBytes: Int)
    }

    struct PasteboardSnapshot: Equatable {
        private static let promisedFilePasteboardTypes: Set<String> = {
            var types: Set<String> = [
                "com.apple.pasteboard.promised-file-url",
                "com.apple.pasteboard.promised-file-content-type",
                "com.apple.NSFilePromiseItemMetaData",
                "com.apple.cocoa.pasteboard.promised-file-url",
                "Apple files promise pasteboard type"
            ]
            for type in NSFilePromiseReceiver.readableDraggedTypes {
                types.insert(type)
            }
            return types
        }()

        static func isPromisedRepresentationType(_ type: NSPasteboard.PasteboardType) -> Bool {
            let raw = type.rawValue
            return promisedFilePasteboardTypes.contains(raw) || raw.hasPrefix("com.apple.pasteboard.promised-")
        }

        let items: [[String: Data]]
        let totalBytes: Int
        let isComplete: Bool

        private init(items: [[String: Data]], totalBytes: Int, isComplete: Bool) {
            self.items = items
            self.totalBytes = totalBytes
            self.isComplete = isComplete
        }

        init(pasteboard: NSPasteboard) {
            switch Self.capture(from: pasteboard, maxBytes: PasteService.defaultMaxSnapshotBytes) {
            case .success(let snapshot):
                self = snapshot
            case .failure:
                self.items = []
                self.totalBytes = 0
                self.isComplete = false
            }
        }

        static func capture(
            from pasteboard: NSPasteboard,
            maxBytes: Int = PasteService.defaultMaxSnapshotBytes
        ) -> Result<PasteboardSnapshot, ClipboardSnapshotFailure> {
            let items = pasteboard.pasteboardItems ?? []
            if items.isEmpty {
                if !(pasteboard.types ?? []).isEmpty {
                    return .failure(.unreadablePasteboardItems)
                }
                return .success(PasteboardSnapshot(items: [], totalBytes: 0, isComplete: true))
            }

            // Pre-scan item metadata so file promises and empty items abort before reading any blob data.
            for item in items {
                let types = item.types
                if types.isEmpty {
                    return .failure(.emptyItemTypes)
                }
                if types.contains(where: Self.isPromisedRepresentationType) {
                    return .failure(.promisedRepresentation)
                }
            }

            guard maxBytes >= 0 else {
                return .failure(.byteLimitExceeded(limitBytes: maxBytes, observedBytes: 0))
            }

            var saved: [[String: Data]] = []
            saved.reserveCapacity(items.count)
            var totalBytes = 0

            for item in items {
                var itemDict: [String: Data] = [:]
                let types = item.types
                itemDict.reserveCapacity(types.count)
                for type in types {
                    guard let data = item.data(forType: type) else {
                        return .failure(.missingRepresentationData)
                    }
                    let count = data.count
                    if count > maxBytes || totalBytes > maxBytes - count {
                        return .failure(.byteLimitExceeded(limitBytes: maxBytes, observedBytes: totalBytes &+ count))
                    }
                    totalBytes += count
                    itemDict[type.rawValue] = data
                }
                guard !itemDict.isEmpty else {
                    return .failure(.emptyItemTypes)
                }
                saved.append(itemDict)
            }

            return .success(PasteboardSnapshot(items: saved, totalBytes: totalBytes, isComplete: true))
        }

        @discardableResult
        func restore(
            to pasteboard: NSPasteboard,
            writeObjects: (NSPasteboard, [NSPasteboardItem]) -> Bool = { $0.writeObjects($1) }
        ) -> Bool {
            guard isComplete else {
                PasteService.logger.warning("Refused to restore incomplete clipboard snapshot")
                return false
            }
            var objects: [NSPasteboardItem] = []
            objects.reserveCapacity(items.count)
            for itemDict in items {
                guard !itemDict.isEmpty else {
                    PasteService.logger.warning("Refused to restore clipboard snapshot with empty item")
                    return false
                }
                let item = NSPasteboardItem()
                for (type, data) in itemDict {
                    guard item.setData(data, forType: NSPasteboard.PasteboardType(rawValue: type)) else {
                        PasteService.logger.warning("Failed to populate pasteboard item during clipboard restore")
                        return false
                    }
                }
                objects.append(item)
            }
            pasteboard.clearContents()
            guard !objects.isEmpty else { return true }
            let wrote = writeObjects(pasteboard, objects)
            if !wrote {
                PasteService.logger.warning("Pasteboard writeObjects failed during clipboard restore itemCount=\(objects.count, privacy: .public)")
            }
            return wrote
        }
    }

    /// Which strategy consumed the transcript, deciding how long it may sit on
    /// the pasteboard before the snapshot restore (pasteboard exposure minimization). Only the Cmd+V path
    /// hands the pasteboard to the target app, so only it keeps a grace delay.
    enum PasteOutcome {
        case cmdV              // target app is expected to read the pasteboard
        case accessibility     // text delivered via AX — pasteboard never consumed
        case failed            // every strategy failed — nothing consumed it
    }

    @MainActor
    struct Destination {
        let pid: pid_t
        let name: String
        let isAlive: () -> Bool

        init(_ app: NSRunningApplication) {
            self.init(pid: app.processIdentifier, name: app.localizedName ?? "the original app",
                      isAlive: { !app.isTerminated })
        }

        init(pid: pid_t, name: String, isAlive: @escaping () -> Bool) {
            self.pid = pid
            self.name = name
            self.isAlive = isAlive
        }
    }

    @MainActor
    struct HeldTranscript {
        enum HoldReason: Equatable {
            case deliveryUnconfirmed
            case clipboardIncomplete
            case clipboardTooLarge

            init?(error: Error) {
                switch error {
                case PasteServiceError.deliveryUnconfirmed:
                    self = .deliveryUnconfirmed
                case PasteServiceError.clipboardSnapshotUnsafe(let failure):
                    switch failure {
                    case .byteLimitExceeded:
                        self = .clipboardTooLarge
                    case .unreadablePasteboardItems, .emptyItemTypes, .promisedRepresentation, .missingRepresentationData:
                        self = .clipboardIncomplete
                    }
                default:
                    return nil
                }
            }

            var logName: String {
                switch self {
                case .deliveryUnconfirmed:
                    return "deliveryUnconfirmed"
                case .clipboardIncomplete:
                    return "clipboardIncomplete"
                case .clipboardTooLarge:
                    return "clipboardTooLarge"
                }
            }
        }

        let session: SessionID
        let text: String
        let destination: Destination?
        var holdReason: HoldReason?

        var deliveryUnconfirmed: Bool {
            get { holdReason == .deliveryUnconfirmed }
            set {
                if newValue {
                    holdReason = .deliveryUnconfirmed
                } else if holdReason == .deliveryUnconfirmed {
                    holdReason = nil
                }
            }
        }

        init(
            session: SessionID,
            text: String,
            destination: Destination?,
            deliveryUnconfirmed: Bool = false,
            holdReason: HoldReason? = nil
        ) {
            self.session = session
            self.text = text
            self.destination = destination
            self.holdReason = holdReason ?? (deliveryUnconfirmed ? .deliveryUnconfirmed : nil)
        }

        func deliver(
            using service: PasteService,
            bringToFront: (Destination) async -> Bool,
            stillOwned: @escaping () -> Bool = { true }
        ) async throws {
            guard let destination else { throw PasteServiceError.destinationUnavailable }
            let guarded = Destination(pid: destination.pid, name: destination.name) {
                stillOwned() && destination.isAlive()
            }
            try await service.pasteAfterActivation(text, destination: guarded, bringToFront: bringToFront)
        }
    }

    func pasteAfterActivation(
        _ text: String,
        destination: Destination,
        expectedElement: AXUIElement? = nil,
        bringToFront: (Destination) async -> Bool
    ) async throws {
        try Task.checkCancellation()
        guard destination.isAlive() else { throw PasteServiceError.destinationUnavailable }
        if strategies.frontmostPID() != destination.pid {
            guard await bringToFront(destination) else {
                try Task.checkCancellation()
                throw PasteServiceError.destinationUnavailable
            }
        }
        try await paste(text, preferPid: destination.pid, pidPostingEnabled: false,
                        targetIsAlive: destination.isAlive, expectedElement: expectedElement)
    }

    func paste(_ text: String) async throws {
        try await paste(text, preferPid: nil, pidPostingEnabled: false)
    }

    struct PrefetchedClipboardSnapshot {
        let changeCount: Int
        let result: Result<PasteboardSnapshot, ClipboardSnapshotFailure>
    }

    func capturePasteboardSnapshot(
        from pasteboard: NSPasteboard? = nil
    ) -> Result<PasteboardSnapshot, ClipboardSnapshotFailure> {
        PasteboardSnapshot.capture(
            from: pasteboard ?? strategies.pasteboard,
            maxBytes: strategies.maxClipboardSnapshotBytes
        )
    }

    private func logSnapshotFailure(_ failure: ClipboardSnapshotFailure) {
        switch failure {
        case .unreadablePasteboardItems:
            Self.logger.warning("Clipboard snapshot aborted: unreadable pasteboard items")
        case .emptyItemTypes:
            Self.logger.warning("Clipboard snapshot aborted: pasteboard item has no types")
        case .promisedRepresentation:
            Self.logger.warning("Clipboard snapshot aborted: promised representation cannot be safely restored")
        case .missingRepresentationData:
            Self.logger.warning("Clipboard snapshot aborted: representation data returned nil")
        case .byteLimitExceeded(let limitBytes, let observedBytes):
            Self.logger.warning("Clipboard snapshot aborted: size limit exceeded limitBytes=\(limitBytes, privacy: .public) observedBytes=\(observedBytes, privacy: .public)")
        }
    }

    func prefetchClipboardSnapshotForNonAX(
        targetElement: AXUIElement?,
        destinationPID: pid_t?
    ) -> PrefetchedClipboardSnapshot? {
        guard !clipboardInUse else { return nil }
        let forcePaste = AppQuirks.shouldForcePaste(bundleID: strategies.frontmostBundleID()) ||
            AppQuirks.shouldForcePaste(bundleID: destinationPID.flatMap(strategies.bundleIDForPID))
        if targetElement != nil && !forcePaste {
            return nil
        }
        let pasteboard = strategies.pasteboard
        let before = pasteboard.changeCount
        let result = capturePasteboardSnapshot(from: pasteboard)
        guard pasteboard.changeCount == before else { return nil }
        return PrefetchedClipboardSnapshot(changeCount: before, result: result)
    }

    func prefetchClipboardSnapshotIfLikelyCmdV(
        textUTF16Count: Int,
        targetElement: AXUIElement?,
        destinationPID: pid_t?
    ) -> PrefetchedClipboardSnapshot? {
        guard textUTF16Count > 200 else { return nil }
        return prefetchClipboardSnapshotForNonAX(targetElement: targetElement, destinationPID: destinationPID)
    }

    func paste(
        _ text: String,
        preferPid: pid_t?,
        pidPostingEnabled: Bool,
        targetIsAlive: () -> Bool = { true },
        expectedElement: AXUIElement? = nil,
        skipDescendantSearch: Bool = false,
        prefetchedClipboard: PrefetchedClipboardSnapshot? = nil,
        keyEventSettleDelayMs: Int = 0,
        keyEventSettleElapsedMs: Int = 0
    ) async throws {
        guard strategies.isProcessTrusted() else { throw PasteServiceError.accessibilityNotTrusted }
        let expectedPID = preferPid ?? strategies.frontmostPID()

        func validateFrontmost() throws {
            try validateSecureInput()
            guard targetIsAlive() else { throw PasteServiceError.destinationUnavailable }
            guard strategies.frontmostPID() == expectedPID else { throw PasteServiceError.frontmostChanged }
        }

        var pinnedElement = expectedElement
        var pinnedResolutionStrategy: String?

        func validateResolvedFocus(
            _ resolution: AccessibilityFocusedElementResolution?,
            allowUnresolvedFallback: Bool
        ) throws -> AXUIElement? {
            let element = resolution?.element
            if let element {
                try validateElement(element, expectedPID: expectedPID)
            }
            if let pinnedElement {
                if let element {
                    guard CFEqual(pinnedElement, element) else {
                        throw PasteServiceError.frontmostChanged
                    }
                } else if pinnedResolutionStrategy == "focused window descendant search",
                          strategies.isElementFocused(pinnedElement) {
                    try validateElement(pinnedElement, expectedPID: expectedPID)
                    return pinnedElement
                } else {
                    throw PasteServiceError.frontmostChanged
                }
            } else if !allowUnresolvedFallback, element != nil {
                throw PasteServiceError.frontmostChanged
            }
            try validateFrontmost()
            return element
        }

        func resolveAndValidateFocus() throws -> AXUIElement? {
            try validateFrontmost()
            let resolution = focusedResolution(skipDescendantSearch: skipDescendantSearch)
            let element = try validateResolvedFocus(resolution, allowUnresolvedFallback: true)
            if pinnedElement == nil, let element {
                pinnedElement = element
                pinnedResolutionStrategy = resolution?.strategy
            } else if let resolution {
                pinnedResolutionStrategy = resolution.strategy
            }
            return element
        }

        @discardableResult
        func recheckFocusForDelivery(allowNewlyResolvedElement: Bool = true) throws -> AXUIElement? {
            try validateFrontmost()
            // Avoid the 50 ms descendant crawl on partial-AX apps during delivery rechecks.
            let resolution = focusedResolution(skipDescendantSearch: true)
            let element = try validateResolvedFocus(
                resolution,
                allowUnresolvedFallback: allowNewlyResolvedElement
            )
            if pinnedElement == nil, let element {
                pinnedElement = element
                pinnedResolutionStrategy = resolution?.strategy
            }
            return element
        }

        let element = try resolveAndValidateFocus()
        var currentElement = element
        var focusResolvedAfterWrite = false
        let forcePaste = AppQuirks.shouldForcePaste(bundleID: strategies.frontmostBundleID()) ||
            AppQuirks.shouldForcePaste(bundleID: preferPid.flatMap(strategies.bundleIDForPID))
        if let element, !forcePaste,
           try await insertAndVerify(into: element, text: text, validate: validateFrontmost) {
            logLeg("ax", count: text.count)
            return
        }

        try await waitForKeyEventSettle(
            maxDelayMs: keyEventSettleDelayMs,
            elapsedSinceKeyUpMs: keyEventSettleElapsedMs
        )

        let willAttemptChunkedUnicode = strategies.postUnicodeText == nil &&
            !PasteService.unicodeEventChunks(text.utf16).isEmpty
        if !willAttemptChunkedUnicode {
            currentElement = try recheckFocusForDelivery()
        }

        let unicodePosted: Bool
        if let postUnicodeText = strategies.postUnicodeText {
            unicodePosted = postUnicodeText(text)
        } else {
            unicodePosted = try await Self.postUnicodeTextIfPossible(
                text,
                validate: { chunkIndex in
                    currentElement = try recheckFocusForDelivery(allowNewlyResolvedElement: chunkIndex == 0)
                },
                sleepMilliseconds: strategies.sleepMilliseconds,
                postChunk: strategies.postUnicodeChunk
            )
        }
        if unicodePosted {
            logLeg("unicode", count: text.count)
            return
        }

        let clipboardWaited = try await acquireClipboard()
        var restoration: (snapshot: PasteboardSnapshot, inserted: InsertedPasteboardState)?
        var outcome = PasteOutcome.failed
        defer {
            if let restoration {
                restoreClipboardIfNeeded(restoration.snapshot, insertedState: restoration.inserted,
                                         outcome: outcome, completion: releaseClipboard)
            } else {
                releaseClipboard()
            }
        }

        if clipboardWaited {
            currentElement = try resolveAndValidateFocus()
        } else {
            try validateFrontmost()
        }
        let pasteboard = strategies.pasteboard
        let snapshotChangeCount = pasteboard.changeCount
        let snapshotResult: Result<PasteboardSnapshot, ClipboardSnapshotFailure>
        if let prefetchedClipboard, prefetchedClipboard.changeCount == snapshotChangeCount {
            snapshotResult = prefetchedClipboard.result
        } else {
            snapshotResult = capturePasteboardSnapshot(from: pasteboard)
        }
        guard pasteboard.changeCount == snapshotChangeCount else {
            throw PasteServiceError.pasteExecutionFailed(reason: "The clipboard changed before the write.")
        }
        let snapshot: PasteboardSnapshot
        switch snapshotResult {
        case .success(let captured):
            snapshot = captured
        case .failure(let failure):
            logSnapshotFailure(failure)
            throw PasteServiceError.clipboardSnapshotUnsafe(failure)
        }
        try Task.checkCancellation()
        let inserted = writeAndTrackPasteboardState(pasteboard: pasteboard, text: text)
        restoration = (snapshot, inserted)
        let afterWriteRan: Bool
        if let afterClipboardWrite = strategies.afterClipboardWrite {
            await afterClipboardWrite()
            afterWriteRan = true
        } else {
            afterWriteRan = false
        }
        let commitStatus = await waitForPasteboardCommitStatus(pasteboard: pasteboard, targetChangeCount: inserted.changeCount)
        currentElement = try recheckFocusForDelivery()
        if afterWriteRan || commitStatus.didSuspend || currentElement != nil {
            focusResolvedAfterWrite = true
        }
        guard commitStatus.committed, pasteboardMatches(inserted) else {
            throw PasteServiceError.pasteExecutionFailed(reason: "The clipboard changed before posting.")
        }
        try Task.checkCancellation()
        let pasteKeyCode = strategies.pasteKeyCode()
        if pidPostingEnabled, let preferPid {
            if strategies.postCmdVToPid(preferPid, pasteKeyCode) {
                outcome = .cmdV
                logLeg("cmd-v-pid", count: text.count)
                return
            }
            currentElement = try recheckFocusForDelivery()
            guard pasteboardMatches(inserted) else {
                throw PasteServiceError.pasteExecutionFailed(reason: "The clipboard changed before posting.")
            }
            try Task.checkCancellation()
        }
        if strategies.postCmdV(pasteKeyCode) {
            outcome = .cmdV
            logLeg("cmd-v", count: text.count)
            return
        }

        // Try AX here if focus became resolvable or the app prefers key events.
        if !focusResolvedAfterWrite {
            currentElement = try resolveAndValidateFocus()
        }
        if let currentElement, forcePaste || element.map({ CFEqual($0, currentElement) }) != true {
            if try await insertAndVerify(into: currentElement, text: text, validate: validateFrontmost) {
                outcome = .accessibility
                logLeg("ax-fallback", count: text.count)
                return
            }
        }
        throw PasteServiceError.pasteExecutionFailed(reason: "The insertion methods declined the request.")
    }

    func paste(into element: AXUIElement, text: String, destination: Destination? = nil) async throws {
        guard strategies.isProcessTrusted() else { throw PasteServiceError.accessibilityNotTrusted }
        func validate() throws {
            try validateSecureInput()
            if let destination, !destination.isAlive() { throw PasteServiceError.destinationUnavailable }
            try validateElement(element, expectedPID: destination?.pid)
        }
        try validate()
        let pid = destination?.pid ?? strategies.axGetPid(element)
        guard !AppQuirks.shouldForcePaste(bundleID: pid.flatMap(strategies.bundleIDForPID)),
              try await insertAndVerify(into: element, text: text, validate: validate) else {
            throw PasteServiceError.pasteExecutionFailed(reason: "The captured field declined insertion.")
        }
        logLeg("ax-captured", count: text.count)
    }

    private func focusedResolution(skipDescendantSearch: Bool = false) -> AccessibilityFocusedElementResolution? {
        let resolver = skipDescendantSearch
            ? strategies.resolveFocusedElementWithoutDescendantSearch
            : strategies.resolveFocusedElement
        return try? resolver(NSWorkspace.shared.frontmostApplication).get()
    }

    private func validateElement(_ element: AXUIElement, expectedPID: pid_t?) throws {
        if let expectedPID, strategies.axGetPid(element) != expectedPID {
            throw PasteServiceError.pidMismatch
        }
        if strategies.getElementSubrole(element) == kAXSecureTextFieldSubrole ||
            strategies.getElementRole(element) == kAXSecureTextFieldSubrole {
            throw PasteServiceError.secureField
        }
    }

    private func validateSecureInput() throws {
        try Task.checkCancellation()
        if strategies.isSecureEventInputEnabled() || (strategies.secureInputOwnerPID() ?? 0) != 0 {
            throw PasteServiceError.secureInputActive
        }
        try Task.checkCancellation()
    }

    private func logLeg(_ leg: String, count: Int) {
        Self.logger.info("Paste leg=\(leg, privacy: .public) length=\(count, privacy: .public)")
    }

    /// Where a transcript should be pasted (record-time paste target capture).
    enum PasteTarget: Equatable {
        /// No capture, or the frontmost app is still the record-time target — existing pipeline.
        case frontmost
        /// The user switched apps during transcription — insert into the captured element.
        case capturedElement(AXUIElement)
        /// partial-AX target capture no-op: the record-time app has partial AX support (no element resolvable),
        /// but its pid was captured — reactivate it and paste via the frontmost path.
        case capturedApp(pid_t)
    }

    /// Pure decision for the paste target (headless-testable).
    enum PasteRouting {
        static func target(capturedPID: pid_t?, capturedElement: AXUIElement?, frontmostPID: pid_t?) -> PasteTarget {
            guard let capturedPID, capturedPID != frontmostPID else {
                return .frontmost
            }
            if let capturedElement {
                return .capturedElement(capturedElement)
            }
            // partial-AX target capture no-op: element unavailable (partial-AX app) — the pid alone still
            // identifies the record-time target.
            return .capturedApp(capturedPID)
        }
    }

    /// K-50: only the frontmost CGEvent route depends on the frontmost app
    /// having settled. Captured-element pastes via AX set-value are focus-
    /// independent; captured-app performs its own activate + settle poll.
    static func requiresFrontmostSettle(_ target: PasteTarget) -> Bool {
        if case .frontmost = target { return true }
        return false
    }

    /// Remaining frontmost settle delay (ms) after subtracting time already
    /// elapsed since key-up (post-roll, audio prep, ASR, post-processing).
    /// When `activeModifierFlags` is provided and no hotkey modifier is held,
    /// caps the required settle window to `minCleanModifierSettleMs` (12 ms).
    static func frontmostSettleDelayMs(
        target: PasteTarget,
        configuredDelayMs: Int,
        elapsedSinceKeyUpMs: Int,
        activeModifierFlags: CGEventFlags? = nil
    ) -> Int {
        guard requiresFrontmostSettle(target) else { return 0 }
        let clampedConfigured = max(0, configuredDelayMs)
        let targetDelayMs: Int
        if let activeModifierFlags, activeModifierFlags.intersection(hotkeyModifierMask).isEmpty {
            targetDelayMs = min(clampedConfigured, minCleanModifierSettleMs)
        } else {
            targetDelayMs = clampedConfigured
        }
        return max(0, targetDelayMs - max(0, elapsedSinceKeyUpMs))
    }

    private func waitForKeyEventSettle(maxDelayMs: Int, elapsedSinceKeyUpMs: Int) async throws {
        guard maxDelayMs > 0 else { return }
        var remaining = maxDelayMs
        var slept = 0
        while remaining > 0 {
            if strategies.activeModifierFlags().intersection(Self.hotkeyModifierMask).isEmpty,
               elapsedSinceKeyUpMs + slept >= Self.minCleanModifierSettleMs {
                return
            }
            let step = min(remaining, Self.modifierSettlePollSliceMs)
            try await strategies.sleepMilliseconds(step)
            try Task.checkCancellation()
            slept += step
            remaining -= step
        }
    }

    // Hold ownership until restoration finishes, even though Cmd+V returns at posting.
    // Returns true when the caller suspended waiting for an earlier clipboard restore.
    private func acquireClipboard() async throws -> Bool {
        try Task.checkCancellation()
        guard clipboardInUse else {
            clipboardInUse = true
            return false
        }

        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                clipboardWaiters.append((id, continuation))
            }
        } onCancel: {
            Task { @MainActor in
                if let index = self.clipboardWaiters.firstIndex(where: { $0.id == id }) {
                    self.clipboardWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
                }
            }
        }
        return true
    }

    private func releaseClipboard() {
        if clipboardWaiters.isEmpty {
            clipboardInUse = false
        } else {
            clipboardWaiters.removeFirst().continuation.resume()
        }
    }

    struct InsertedPasteboardState {
        let text: String
        let changeCount: Int
    }

    func restoreClipboardIfNeeded(
        _ snapshot: PasteboardSnapshot,
        insertedState: InsertedPasteboardState,
        outcome: PasteOutcome,
        completion: @escaping @MainActor () -> Void = {}
    ) {
        // pasteboard exposure minimization: only the Cmd+V path hands the pasteboard to the target app, so
        // only it keeps a (short) grace delay for the app to read it. The AX
        // path and failures restore immediately — the transcript never needs to
        // linger. The changeCount + string-equality guard is unchanged.
        //
        // NSPasteboard commits writes asynchronously, so a restore that runs
        // before the commit lands (immediate path, or a canceled wait) retries
        // briefly until the guard matches. A user copy that replaced the
        // transcript never matches the guard and is left alone — retrying only
        // restores when the pasteboard still holds exactly what Kalam wrote.
        let delay: TimeInterval = outcome == .cmdV ? strategies.restoreDelay : 0
        let retryInterval: TimeInterval = 0.02
        let maxAttempts = 10   // ~200 ms retry budget for a slow commit

        func attemptRestore(attempt: Int) {
            let pasteboard = self.strategies.pasteboard
            guard self.pasteboardMatches(insertedState) else {
                guard pasteboard.changeCount <= insertedState.changeCount, attempt < maxAttempts else {
                    if KalamDiagnosticFlags.verboseAudio { Self.logger.debug("Clipboard restore skipped: pasteboard no longer matches Kalam's write") }
                    completion()
                    return
                }
                strategies.scheduleClipboardRestore(retryInterval) {
                    attemptRestore(attempt: attempt + 1)
                }
                return
            }
            let restored = snapshot.restore(to: pasteboard, writeObjects: strategies.writePasteboardObjects)
            if restored {
                if KalamDiagnosticFlags.verboseAudio { Self.logger.debug("Clipboard restored after paste") }
            } else {
                Self.logger.warning("Clipboard restore did not complete cleanly")
            }
            completion()
        }

        if delay > 0 {
            strategies.scheduleClipboardRestore(delay) {
                attemptRestore(attempt: 0)
            }
        } else {
            attemptRestore(attempt: 0)
        }
    }

    private func pasteboardMatches(_ inserted: InsertedPasteboardState) -> Bool {
        strategies.pasteboard.changeCount == inserted.changeCount &&
            strategies.pasteboard.string(forType: .string) == inserted.text
    }

    func writeAndTrackPasteboardState(pasteboard: NSPasteboard, text: String) -> InsertedPasteboardState {
        let changeCount = pasteboard.prepareForNewContents(with: .currentHostOnly)
        pasteboard.setString(text, forType: .string)
        return InsertedPasteboardState(text: text, changeCount: changeCount)
    }

    func waitForPasteboardCommit(
        pasteboard: NSPasteboard,
        targetChangeCount: Int,
        timeoutSeconds: TimeInterval = 0.15,
        pollIntervalSeconds: TimeInterval = 0.005
    ) async -> Bool {
        await waitForPasteboardCommitStatus(
            pasteboard: pasteboard,
            targetChangeCount: targetChangeCount,
            timeoutSeconds: timeoutSeconds,
            pollIntervalSeconds: pollIntervalSeconds
        ).committed
    }

    private func waitForPasteboardCommitStatus(
        pasteboard: NSPasteboard,
        targetChangeCount: Int,
        timeoutSeconds: TimeInterval = 0.15,
        pollIntervalSeconds: TimeInterval = 0.005
    ) async -> (committed: Bool, didSuspend: Bool) {
        if targetChangeCount <= pasteboard.changeCount {
            return (true, false)
        }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            // cooperative pasteboard polling: cooperative sleep — yields the MainActor between polls so
            // the UI and overlay animations never stall. Cancellation aborts
            // promptly; the caller decides what that means.
            try? await Task.sleep(nanoseconds: UInt64(pollIntervalSeconds * 1_000_000_000))
            if Task.isCancelled { return (false, true) }
            if pasteboard.changeCount >= targetChangeCount {
                return (true, true)
            }
        }
        return (false, true)
    }

    /// A successful SET with uncertain readback or a messaging failure
    /// may already have inserted. Only definitive refusals can fall through.
    private func insertAndVerify(
        into element: AXUIElement,
        text: String,
        validate: () throws -> Void
    ) async throws -> Bool {
        let overrideMs = UserDefaults.standard.integer(forKey: "internal.paste.setVerifyTimeoutOverrideMs")
        if overrideMs > 0 { strategies.setMessagingTimeout(element, Float(overrideMs) / 1000) }
        let before = strategies.getElementValue(element)
        let selected = before.flatMap { _ in strategies.getSelection(element) }
        try validate()
        switch strategies.axSetSelectedText(element, text) {
        case .success:
            break
        case .attributeUnsupported, .noValue, .illegalArgument, .invalidUIElement, .notImplemented:
            return false
        default:
            throw PasteServiceError.deliveryUnconfirmed
        }
        // Without a baseline, even an exact match cannot prove this write changed the field.
        guard !Task.isCancelled, var before else { throw PasteServiceError.deliveryUnconfirmed }
        // AX can bridge NSString-backed values. Convert before resolving the UTF-16
        // selection so index traversal and byte comparison use native storage.
        if selected != nil { Self.makeAXValueContiguous(&before) }
        let range = selected.flatMap { Range($0, in: before) }
        var expected: String?
        for delayMs in Self.verifyBackoffDelaysMs {
            if delayMs > 0 {
                do {
                    try await strategies.sleepMilliseconds(delayMs)
                } catch {
                    throw PasteServiceError.deliveryUnconfirmed
                }
            }
            if Task.isCancelled {
                throw PasteServiceError.deliveryUnconfirmed
            }
            if var after = strategies.getElementValue(element) {
                if range != nil { Self.makeAXValueContiguous(&after) }
                guard after != before else { continue }
                if let range {
                    if Self.matchesEditBytes(before: before, range: range, text: text, after: after) { return true }
                    // Swift equality also accepts canonically equivalent Unicode. Compare
                    // the complete expected String for a non-byte-identical readback.
                    if expected == nil { expected = before.replacingCharacters(in: range, with: text) }
                    if after == expected { return true }
                } else if after == text {
                    return true
                }
            }
        }
        throw PasteServiceError.deliveryUnconfirmed
    }

    private static func makeAXValueContiguous(_ value: inout String) {
        guard !value.isContiguousUTF8 else { return }
        // NSString can encode in bulk. Swift's foreign-string traversal can read
        // each code unit individually on large AppKit text storage.
        if let data = (value as NSString).data(using: String.Encoding.utf8.rawValue) {
            value = String(decoding: data, as: UTF8.self)
        } else {
            value.makeContiguousUTF8()
        }
    }

    /// Verify the entire readback as three byte spans without allocating the expected document.
    /// AX range/count/selection metadata alone cannot rule out an edit outside the insertion.
    private static func matchesEditBytes(before: String, range: Range<String.Index>, text: String, after: String) -> Bool {
        let start = before.utf8.distance(from: before.utf8.startIndex, to: range.lowerBound)
        let end = before.utf8.distance(from: before.utf8.startIndex, to: range.upperBound)
        return before.utf8.withContiguousStorageIfAvailable { originalBytes in
            text.utf8.withContiguousStorageIfAvailable { insertedBytes in
                after.utf8.withContiguousStorageIfAvailable { resultBytes in
                    let suffixCount = originalBytes.count - end
                    guard resultBytes.count - insertedBytes.count == start + suffixCount else { return false }

                    func matches(_ bytes: UnsafeBufferPointer<UInt8>, from source: Int, at target: Int, count: Int) -> Bool {
                        count == 0 || memcmp(bytes.baseAddress! + source, resultBytes.baseAddress! + target, count) == 0
                    }

                    return matches(originalBytes, from: 0, at: 0, count: start)
                        && matches(insertedBytes, from: 0, at: start, count: insertedBytes.count)
                        && matches(originalBytes, from: end, at: start + insertedBytes.count, count: suffixCount)
                } ?? false
            } ?? false
        } ?? false
    }

    /// K-50 experiment: when `pid` is non-nil, post the Cmd+V chord directly to that PID
    /// instead of `.cghidEventTap`. Returning `true` means events were posted, not consumed.
    private static func postCmdV(keyCode: CGKeyCode, toPid pid: pid_t? = nil) -> Bool {
        guard let events = cmdVEvents(keyCode: keyCode) else {
            Self.logger.warning("Failed to create \(pid == nil ? "Cmd+V" : "PID-posted Cmd+V", privacy: .public) CGEvents")
            return false
        }
        for event in events {
            if let pid {
                event.postToPid(pid)
            } else {
                event.post(tap: .cghidEventTap)
            }
        }
        return true
    }

    static func cmdVEvents(keyCode: CGKeyCode) -> [CGEvent]? {
        let source = CGEventSource(stateID: .combinedSessionState)
        let cmdKey: CGKeyCode = 55
        guard let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: cmdKey, keyDown: true),
              let vDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let vUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false),
              let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: cmdKey, keyDown: false)
        else { return nil }
        vDown.flags = .maskCommand
        vUp.flags = .maskCommand
        return [cmdDown, vDown, vUp, cmdUp]
    }

    static func unicodeEventChunks(_ utf16: String.UTF16View) -> [[UInt16]] {
        guard utf16.count <= 200 else { return [] }
        let units = Array(utf16)
        var chunks: [[UInt16]] = []
        var offset = 0
        while offset < units.count {
            var end = min(offset + 64, units.count)
            // Move a high surrogate at the boundary into the next event with its pair.
            if end < units.count, (0xD800...0xDBFF).contains(units[end - 1]) {
                end -= 1
            }
            chunks.append(Array(units[offset..<end]))
            offset = end
        }
        return chunks
    }

    private static func postUnicodeTextIfPossible(
        _ text: String,
        validate: (Int) throws -> Void,
        sleepMilliseconds: (Int) async throws -> Void,
        postChunk: (([UInt16]) -> Bool)? = nil
    ) async throws -> Bool {
        let utf16 = text.utf16
        let chunks = unicodeEventChunks(utf16)
        guard !chunks.isEmpty else {
            if !utf16.isEmpty, KalamDiagnosticFlags.verboseAudio {
                Self.logger.debug("CGEvent unicode skipped due to length=\(utf16.count)")
            }
            return false
        }

        // Chromium-host hardening (Vivaldi denies AX, so Tier-1 verification
        // never runs and a dropped burst logs a false `inserted`): one giant
        // keyDown/keyUp pair carrying 100+ units is unlike real typing and is
        // intermittently swallowed by the browser pipeline. Post ≤64-unit
        // bursts mimicking keystrokes, with a cooperative 4ms gap so the runloop drains.
        for (index, chunk) in chunks.enumerated() {
            let events: (keyDown: CGEvent, keyUp: CGEvent)?
            if postChunk == nil {
                guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                      let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
                else {
                    Self.logger.warning("Failed to create CGEvent unicode events")
                    if index > 0 { throw PasteServiceError.deliveryUnconfirmed }
                    return false
                }
                keyDown.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                keyUp.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                events = (keyDown, keyUp)
            } else {
                events = nil
            }
            do {
                try validate(index)
            } catch {
                if index > 0 { throw PasteServiceError.deliveryUnconfirmed }
                throw error
            }
            if let postChunk {
                guard postChunk(chunk) else {
                    if index > 0 { throw PasteServiceError.deliveryUnconfirmed }
                    return false
                }
            } else if let events {
                events.keyDown.post(tap: .cghidEventTap)
                events.keyUp.post(tap: .cghidEventTap)
            }
            if index + 1 < chunks.count {
                do {
                    try await sleepMilliseconds(4)
                } catch {
                    throw PasteServiceError.deliveryUnconfirmed
                }
            }
        }
        if KalamDiagnosticFlags.verboseAudio {
            Self.logger.debug("CGEvent unicode posted chunks=\(chunks.count, privacy: .public) length=\(utf16.count, privacy: .public)")
        }
        return true
    }

    private static func stringAttribute(_ attribute: String, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func boolAttribute(_ attribute: String, of element: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? Bool
    }

    private static func getElementValue(_ element: AXUIElement) -> String? {
        stringAttribute(kAXValueAttribute, of: element)
    }

    private static func selectedRange(_ element: AXUIElement) -> NSRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0, range.location < Int.max - range.length else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    private static func axSetSelectedText(_ element: AXUIElement, _ text: String) -> AXError {
        AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef)
    }

    private static func axGetPid(_ element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return nil }
        return pid
    }
}
