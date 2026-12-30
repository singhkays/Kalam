import AppKit
import ApplicationServices
import Foundation
import KalamTextEngine
import OSLog

enum PasteServiceError: LocalizedError {
    case accessibilityNotTrusted
    case pasteExecutionFailed(reason: String)
    case clipboardSnapshotUnsafe(PasteService.ClipboardSnapshotFailure)
    case secureField
    case uncertainContent
    case modifiersHeld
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
        case .modifiersHeld:
            return "Release the modifier keys and retry."
        case .uncertainContent:
            return "The editor did not respond to the accessibility check."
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
    // Provisional ceiling for multi-key releases. Clean routes incur no extra sleep.
    static let modifierReleaseBudgetMs = 250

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
        var writeString: (NSPasteboard, String) -> Bool = { $0.setString($1, forType: .string) }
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
        var accessibilityWorker: AccessibilityWorker = .shared
        var frontmostAppSnapshot: () -> AccessibilityAppSnapshot? = {
            AccessibilityAppSnapshot(application: NSWorkspace.shared.frontmostApplication)
        }
        var getElementRole: ((AXUIElement) -> String?)? = nil
        var getElementSubrole: ((AXUIElement) -> String?)? = nil
        var getSelection: ((AXUIElement) -> NSRange?)? = nil
        var getElementValue: ((AXUIElement) -> String?)? = nil
        var axSetSelectedText: ((AXUIElement, String) -> AXError)? = nil
        var axGetPid: ((AXUIElement) -> pid_t?)? = nil
        var bundleIDForPID: (pid_t) -> String? = { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
        var frontmostPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        var frontmostBundleID: () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
        var isSecureEventInputEnabled: () -> Bool = { SecureInput.isSecureEventInputEnabled() }
        var secureInputOwnerPID: () -> pid_t? = { SecureInput.secureInputOwnerPID() }
        var setMessagingTimeout: ((AXUIElement, Float) -> Void)? = nil
        var resolveFocusedElement: ((NSRunningApplication?) -> Result<AccessibilityFocusedElementResolution, AccessibilityFocusResolutionError>)? = nil
        var resolveFocusedElementWithoutDescendantSearch: ((NSRunningApplication?) -> Result<AccessibilityFocusedElementResolution, AccessibilityFocusResolutionError>)? = nil
        var isElementFocused: ((AXUIElement) -> Bool)? = nil
        var contentKind: ((AXUIElement) -> AccessibilityWorker.ContentKind)?
        var forcePaste: (String?) -> Bool = AppQuirks.shouldForcePaste(bundleID:)
        var sleepMilliseconds: (Int) async throws -> Void = {
            try await Task.sleep(for: .milliseconds($0))
        }
        var now: @Sendable () -> ContinuousClock.Instant = { .now }
        var sleepDuration: (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
        var activeModifierFlags: () -> CGEventFlags = {
            CGEventSource.flagsState(.hidSystemState)
        }
    }

    private let strategies: PasteStrategies
    private var pasteInFlight = false
    private var pasteWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var clipboardInUse = false
    private var clipboardWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    var accessibilityWorker: AccessibilityWorker { strategies.accessibilityWorker }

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
            case modifiersHeld

            init?(error: Error) {
                switch error {
                case PasteServiceError.modifiersHeld:
                    self = .modifiersHeld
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
                case .modifiersHeld:
                    return "modifiersHeld"
                case .clipboardTooLarge:
                    return "clipboardTooLarge"
                }
            }
        }

        let session: SessionID
        let text: String
        let destination: Destination?
        var holdReason: HoldReason?
        let protectedLeadingWords: Set<String>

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
            holdReason: HoldReason? = nil,
            protectedLeadingWords: Set<String> = []
        ) {
            self.session = session
            self.text = text
            self.destination = destination
            self.holdReason = holdReason ?? (deliveryUnconfirmed ? .deliveryUnconfirmed : nil)
            self.protectedLeadingWords = protectedLeadingWords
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
            try await service.pasteAfterActivation(
                text,
                destination: guarded,
                bringToFront: bringToFront,
                protectedLeadingWords: protectedLeadingWords,
                skipInitialAX: holdReason == .deliveryUnconfirmed
            )
        }
    }

    @MainActor
    final class PasteMetricsCollector {
        enum UnicodePhase {
            case chunking
            case eventConstruction
            case posting
            case focusRecheck
            case burstWait
            case modifierQuery
        }

        private let nowNanos: () -> UInt64
        private var axResolveNanos: UInt64 = 0
        private var pasteSettleNanos: UInt64 = 0
        private var dispatchNanos: UInt64 = 0
        private var verifiedInsertNanos: UInt64 = 0
        private var unicodeChunkingNanos: UInt64 = 0
        private var unicodeConstructionNanos: UInt64 = 0
        private var unicodePostingNanos: UInt64 = 0
        private var unicodeFocusNanos: UInt64 = 0
        private var unicodeBurstWaitNanos: UInt64 = 0
        private var modifierQueryNanos: UInt64 = 0
        var pasteLeg: InteractionStageMetrics.PasteLeg = .none
        var recovery: InteractionStageMetrics.Recovery = .none

        init(nowNanos: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
            self.nowNanos = nowNanos
        }

        func mark() -> UInt64 { nowNanos() }

        func addAxResolve(since start: UInt64) {
            let end = nowNanos()
            if end >= start { axResolveNanos &+= (end - start) }
        }

        func addPasteSettle(since start: UInt64) {
            let end = nowNanos()
            if end >= start { pasteSettleNanos &+= (end - start) }
        }

        func addDispatch(since start: UInt64) {
            let end = nowNanos()
            if end >= start { dispatchNanos &+= (end - start) }
        }

        func addVerifiedInsert(since start: UInt64) {
            let end = nowNanos()
            if end >= start { verifiedInsertNanos &+= (end - start) }
        }

        func addUnicodePhase(_ phase: UnicodePhase, since start: UInt64) {
            let end = nowNanos()
            guard end >= start else { return }
            let elapsed = end - start
            switch phase {
            case .chunking:
                unicodeChunkingNanos &+= elapsed
                dispatchNanos &+= elapsed
            case .eventConstruction:
                unicodeConstructionNanos &+= elapsed
                dispatchNanos &+= elapsed
            case .posting:
                unicodePostingNanos &+= elapsed
                dispatchNanos &+= elapsed
            case .focusRecheck:
                unicodeFocusNanos &+= elapsed
                axResolveNanos &+= elapsed
            case .burstWait:
                unicodeBurstWaitNanos &+= elapsed
                pasteSettleNanos &+= elapsed
            case .modifierQuery:
                // The enclosing key-event settle timer already includes these polls.
                modifierQueryNanos &+= elapsed
            }
        }

        func logUnicodeTiming(plannedBurstCount: Int) {
            // Focus recheck includes AX worker scheduling, IPC and main-actor resumption.
            PasteService.logger.info("Unicode timing plannedBursts=\(plannedBurstCount, privacy: .public) chunkingUs=\(Int(self.unicodeChunkingNanos / 1_000), privacy: .public) constructionUs=\(Int(self.unicodeConstructionNanos / 1_000), privacy: .public) postingUs=\(Int(self.unicodePostingNanos / 1_000), privacy: .public) focusRecheckUs=\(Int(self.unicodeFocusNanos / 1_000), privacy: .public) burstWaitUs=\(Int(self.unicodeBurstWaitNanos / 1_000), privacy: .public) settleModifierQueryUs=\(Int(self.modifierQueryNanos / 1_000), privacy: .public)")
        }

        var axResolveMs: Int { Self.roundedMs(axResolveNanos) }
        var pasteSettleMs: Int { Self.roundedMs(pasteSettleNanos) }
        var dispatchMs: Int { Self.roundedMs(dispatchNanos) }
        var verifiedInsertMs: Int { Self.roundedMs(verifiedInsertNanos) }

        private static func roundedMs(_ nanos: UInt64) -> Int {
            Int((Double(nanos) / 1_000_000.0).rounded())
        }
    }

    func pasteAfterActivation(
        _ text: String,
        destination: Destination,
        expectedElement: AXUIElement? = nil,
        bringToFront: (Destination) async -> Bool,
        protectedLeadingWords: Set<String> = [],
        skipInitialAX: Bool = false,
        uncertainContent: Bool = false,
        metrics: PasteMetricsCollector? = nil
    ) async throws {
        try await acquirePasteTurn()
        defer { releasePasteTurn() }
        try Task.checkCancellation()
        guard destination.isAlive() else { throw PasteServiceError.destinationUnavailable }
        var activated = false
        if strategies.frontmostPID() != destination.pid {
            let activateStart = metrics?.mark() ?? 0
            let didActivate = await bringToFront(destination)
            if let metrics { metrics.addPasteSettle(since: activateStart) }
            guard didActivate else {
                try Task.checkCancellation()
                throw PasteServiceError.destinationUnavailable
            }
            activated = true
        }
        try await performPaste(text, preferPid: destination.pid, pidPostingEnabled: false,
                               targetIsAlive: destination.isAlive, expectedElement: expectedElement,
                               protectedLeadingWords: protectedLeadingWords,
                               skipInitialAX: skipInitialAX,
                               uncertainContent: uncertainContent,
                               metrics: metrics)
        if activated, let metrics, metrics.recovery == .none {
            metrics.recovery = .activatedApp
        }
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
        guard !clipboardInUse, (try? validateSecureInput()) != nil else { return nil }
        let forcePaste = strategies.forcePaste(strategies.frontmostBundleID()) ||
            strategies.forcePaste(destinationPID.flatMap(strategies.bundleIDForPID))
        if targetElement != nil && !forcePaste {
            return nil
        }
        let pasteboard = strategies.pasteboard
        let before = pasteboard.changeCount
        let result = capturePasteboardSnapshot(from: pasteboard)
        guard pasteboard.changeCount == before else { return nil }
        return PrefetchedClipboardSnapshot(changeCount: before, result: result)
    }

    var currentActiveModifierFlags: CGEventFlags {
        guard KalamDiagnosticFlags.verboseAudio else { return strategies.activeModifierFlags() }
        let start = DispatchTime.now().uptimeNanoseconds
        let flags = strategies.activeModifierFlags()
        let elapsedUs = (DispatchTime.now().uptimeNanoseconds - start) / 1_000
        Self.logger.info("Key-event settle preflight modifierQueryUs=\(Int(elapsedUs), privacy: .public)")
        return flags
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
        keyEventSettleElapsedMs: Int = 0,
        protectedLeadingWords: Set<String> = [],
        metrics: PasteMetricsCollector? = nil
    ) async throws {
        try await acquirePasteTurn()
        defer { releasePasteTurn() }
        try await performPaste(
            text,
            preferPid: preferPid,
            pidPostingEnabled: pidPostingEnabled,
            targetIsAlive: targetIsAlive,
            expectedElement: expectedElement,
            skipDescendantSearch: skipDescendantSearch,
            prefetchedClipboard: prefetchedClipboard,
            keyEventSettleDelayMs: keyEventSettleDelayMs,
            keyEventSettleElapsedMs: keyEventSettleElapsedMs,
            protectedLeadingWords: protectedLeadingWords,
            metrics: metrics
        )
    }

    private func performPaste(
        _ text: String,
        preferPid: pid_t?,
        pidPostingEnabled: Bool,
        targetIsAlive: () -> Bool = { true },
        expectedElement: AXUIElement? = nil,
        skipDescendantSearch: Bool = false,
        prefetchedClipboard: PrefetchedClipboardSnapshot? = nil,
        keyEventSettleDelayMs: Int = 0,
        keyEventSettleElapsedMs: Int = 0,
        protectedLeadingWords: Set<String> = [],
        skipInitialAX: Bool = false,
        uncertainContent: Bool = false,
        metrics: PasteMetricsCollector? = nil
    ) async throws {
        guard strategies.isProcessTrusted() else { throw PasteServiceError.accessibilityNotTrusted }
        let expectedPID = preferPid ?? strategies.frontmostPID()

        func validateFrontmost() throws {
            try validateSecureInput()
            guard targetIsAlive() else { throw PasteServiceError.destinationUnavailable }
            guard strategies.frontmostPID() == expectedPID else { throw PasteServiceError.frontmostChanged }
        }

        var focusedSubrole: String?
        var focusedRole: String?
        var requireKnownField = uncertainContent
        var pinnedElement = expectedElement
        var pinnedResolutionStrategy: String?

        func validateResolvedFocus(
            _ resolution: AccessibilityFocusedElementResolution?,
            allowUnresolvedFallback: Bool
        ) async throws -> AXUIElement? {
            var element = resolution?.element
            if let element {
                let metadata = try await validateElement(element, expectedPID: expectedPID)
                focusedRole = metadata.role
                focusedSubrole = metadata.subrole
                try Task.checkCancellation()
            }
            if let pinnedElement {
                if let element {
                    guard CFEqual(pinnedElement, element) else {
                        throw PasteServiceError.frontmostChanged
                    }
                } else if pinnedResolutionStrategy == "focused window descendant search",
                          await isElementFocused(pinnedElement) {
                    try Task.checkCancellation()
                    let metadata = try await validateElement(pinnedElement, expectedPID: expectedPID)
                    focusedRole = metadata.role
                    focusedSubrole = metadata.subrole
                    try Task.checkCancellation()
                    element = pinnedElement
                } else {
                    throw PasteServiceError.frontmostChanged
                }
            } else if !allowUnresolvedFallback, element != nil {
                throw PasteServiceError.frontmostChanged
            }
            if requireKnownField && (element == nil || focusedRole == nil) { throw PasteServiceError.frontmostChanged }
            try validateFrontmost()
            return element
        }

        func resolveAndValidateFocus() async throws -> AXUIElement? {
            let resolveStart = metrics?.mark() ?? 0
            defer {
                if let metrics { metrics.addAxResolve(since: resolveStart) }
            }
            try validateFrontmost()
            let resolution = await focusedResolution(skipDescendantSearch: skipDescendantSearch)
            try Task.checkCancellation()
            let element = try await validateResolvedFocus(resolution, allowUnresolvedFallback: true)
            if pinnedElement == nil, let element {
                pinnedElement = element
                pinnedResolutionStrategy = resolution?.strategy
            } else if let resolution {
                pinnedResolutionStrategy = resolution.strategy
            }
            return element
        }

        @discardableResult
        func recheckFocusForDelivery(
            allowNewlyResolvedElement: Bool = true,
            forUnicodeBurst: Bool = false
        ) async throws -> AXUIElement? {
            let resolveStart = metrics?.mark() ?? 0
            defer {
                if forUnicodeBurst {
                    metrics?.addUnicodePhase(.focusRecheck, since: resolveStart)
                } else {
                    metrics?.addAxResolve(since: resolveStart)
                }
            }
            try validateFrontmost()
            // Avoid the 50 ms descendant crawl on partial-AX apps during delivery rechecks.
            let resolution = await focusedResolution(skipDescendantSearch: true)
            try Task.checkCancellation()
            let element = try await validateResolvedFocus(
                resolution,
                allowUnresolvedFallback: allowNewlyResolvedElement
            )
            if pinnedElement == nil, let element {
                pinnedElement = element
                pinnedResolutionStrategy = resolution?.strategy
            }
            return element
        }

        let element = try await resolveAndValidateFocus()
        var currentElement = element
        var focusResolvedAfterWrite = false
        var deliveryText = text
        let forcePaste = strategies.forcePaste(strategies.frontmostBundleID()) ||
            strategies.forcePaste(preferPid.flatMap(strategies.bundleIDForPID))
        let kind: AccessibilityWorker.ContentKind
        if uncertainContent {
            kind = .uncertain
        } else if let element, !forcePaste, !skipInitialAX {
            kind = await contentKind(element)
            try Task.checkCancellation()
        } else {
            kind = .native
        }
        requireKnownField = kind == .uncertain
        let skipAXWrite = forcePaste || skipInitialAX || kind != .native
        let attemptedInitialAX = element != nil && !skipAXWrite
        if let element, !skipAXWrite {
            switch try await insertAndVerify(
                into: element,
                text: text,
                subrole: focusedSubrole,
                validate: validateFrontmost,
                protectedLeadingWords: protectedLeadingWords,
                metrics: metrics
            ) {
            case .inserted(let count):
                metrics?.pasteLeg = .ax
                logLeg("ax", count: count)
                return
            case .declined(let adjustedText):
                deliveryText = adjustedText
            }
        } else if let element, kind != .uncertain {
            let start = metrics?.mark() ?? 0
            let selection: NSRange?
            if let read = strategies.getSelection {
                selection = read(element)
            } else {
                selection = await strategies.accessibilityWorker.elementSelection(AXElementToken(element))
            }
            deliveryText = await adjustTextWithSmartSpacing(
                for: element, baseline: .init(value: nil, selection: selection), subrole: focusedSubrole,
                text: text, protectedLeadingWords: protectedLeadingWords
            )
            metrics?.addVerifiedInsert(since: start)
            try Task.checkCancellation()
        }

        let settleStart = metrics?.mark() ?? 0
        try await waitForKeyEventSettle(
            maxDelayMs: keyEventSettleDelayMs,
            elapsedSinceKeyUpMs: keyEventSettleElapsedMs,
            metrics: metrics
        )
        metrics?.addPasteSettle(since: settleStart)

        let unicodePosted: Bool
        if let postUnicodeText = strategies.postUnicodeText {
            currentElement = try await recheckFocusForDelivery()
            let start = metrics?.mark() ?? 0
            try requireReleasedModifiers()
            unicodePosted = postUnicodeText(deliveryText)
            metrics?.addDispatch(since: start)
        } else {
            let utf16 = deliveryText.utf16
            let start = metrics?.mark() ?? 0
            let chunks = Self.unicodeEventChunks(utf16)
            metrics?.addUnicodePhase(.chunking, since: start)
            if chunks.isEmpty {
                currentElement = try await recheckFocusForDelivery()
                if !utf16.isEmpty, KalamDiagnosticFlags.verboseAudio {
                    Self.logger.debug("CGEvent unicode skipped due to length=\(utf16.count, privacy: .public)")
                }
                unicodePosted = false
            } else {
                unicodePosted = try await Self.postUnicodeChunks(
                    chunks,
                    validate: { chunkIndex in
                        currentElement = try await recheckFocusForDelivery(
                            allowNewlyResolvedElement: chunkIndex == 0,
                            forUnicodeBurst: true
                        )
                        try requireReleasedModifiers()
                    },
                    sleepMilliseconds: strategies.sleepMilliseconds,
                    postChunk: strategies.postUnicodeChunk,
                    metrics: metrics
                )
            }
        }
        if unicodePosted {
            metrics?.pasteLeg = .unicode
            if attemptedInitialAX { metrics?.recovery = .fallbackUnicode }
            logLeg("unicode", count: deliveryText.count)
            return
        }

        let clipboardAcquireStart = metrics?.mark() ?? 0
        let clipboardWaited = try await acquireClipboard()
        if let metrics { metrics.addPasteSettle(since: clipboardAcquireStart) }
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
            currentElement = try await resolveAndValidateFocus()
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
        let writeStart = metrics?.mark() ?? 0
        try requireReleasedModifiers()
        try validateFrontmost()
        let inserted = try writeAndTrackPasteboardState(pasteboard: pasteboard, text: deliveryText, snapshot: snapshot)
        if let metrics { metrics.addDispatch(since: writeStart) }
        restoration = (snapshot, inserted)
        let afterWriteRan: Bool
        if let afterClipboardWrite = strategies.afterClipboardWrite {
            await afterClipboardWrite()
            afterWriteRan = true
        } else {
            afterWriteRan = false
        }
        let commitWaitStart = metrics?.mark() ?? 0
        let commitStatus = await waitForPasteboardCommitStatus(pasteboard: pasteboard, targetChangeCount: inserted.changeCount)
        if let metrics { metrics.addPasteSettle(since: commitWaitStart) }
        currentElement = try await recheckFocusForDelivery()
        if afterWriteRan || commitStatus.didSuspend || currentElement != nil {
            focusResolvedAfterWrite = true
        }
        guard commitStatus.committed, pasteboardMatches(inserted) else {
            throw PasteServiceError.pasteExecutionFailed(reason: "The clipboard changed before posting.")
        }
        try Task.checkCancellation()
        let pasteKeyCode = strategies.pasteKeyCode()
        if pidPostingEnabled, let preferPid {
            let pidPostStart = metrics?.mark() ?? 0
            try requireReleasedModifiers()
            let pidPosted = strategies.postCmdVToPid(preferPid, pasteKeyCode)
            if let metrics { metrics.addDispatch(since: pidPostStart) }
            if pidPosted {
                outcome = .cmdV
                metrics?.pasteLeg = .cmdVPid
                if attemptedInitialAX { metrics?.recovery = .fallbackCmdVPid }
                logLeg("cmd-v-pid", count: deliveryText.count)
                return
            }
            currentElement = try await recheckFocusForDelivery()
            guard pasteboardMatches(inserted) else {
                throw PasteServiceError.pasteExecutionFailed(reason: "The clipboard changed before posting.")
            }
            try Task.checkCancellation()
        }
        let cmdVStart = metrics?.mark() ?? 0
        try requireReleasedModifiers()
        let cmdVPosted = strategies.postCmdV(pasteKeyCode)
        if let metrics { metrics.addDispatch(since: cmdVStart) }
        if cmdVPosted {
            outcome = .cmdV
            metrics?.pasteLeg = .cmdV
            if attemptedInitialAX || (pidPostingEnabled && preferPid != nil) {
                metrics?.recovery = .fallbackCmdV
            }
            logLeg("cmd-v", count: deliveryText.count)
            return
        }

        // Try AX here if focus became resolvable or the app prefers key events.
        // Pass raw `text` (never `deliveryText`) so spacing is computed fresh
        // once and never double-applied.
        if !focusResolvedAfterWrite {
            currentElement = try await resolveAndValidateFocus()
        }
        if !skipInitialAX, kind != .uncertain,
           let currentElement,
           forcePaste || element.map({ CFEqual($0, currentElement) }) != true,
           await contentKind(currentElement) == .native {
            if case .inserted(let count) = try await insertAndVerify(
                into: currentElement,
                text: text,
                subrole: focusedSubrole,
                validate: validateFrontmost,
                protectedLeadingWords: protectedLeadingWords,
                metrics: metrics
            ) {
                outcome = .accessibility
                metrics?.pasteLeg = .axFallback
                metrics?.recovery = .fallbackAX
                logLeg("ax-fallback", count: count)
                return
            }
        }
        throw PasteServiceError.pasteExecutionFailed(reason: "The insertion methods declined the request.")
    }

    func paste(
        into element: AXUIElement,
        text: String,
        destination: Destination? = nil,
        protectedLeadingWords: Set<String> = [],
        metrics: PasteMetricsCollector? = nil
    ) async throws {
        try await acquirePasteTurn()
        defer { releasePasteTurn() }
        guard strategies.isProcessTrusted() else { throw PasteServiceError.accessibilityNotTrusted }
        @discardableResult
        func validate() async throws -> AccessibilityElementMetadata {
            try validateSecureInput()
            if let destination, !destination.isAlive() { throw PasteServiceError.destinationUnavailable }
            return try await validateElement(element, expectedPID: destination?.pid)
        }
        let validateStart = metrics?.mark() ?? 0
        let initialMetadata = try await validate()
        if let metrics { metrics.addAxResolve(since: validateStart) }
        let pid = destination?.pid ?? initialMetadata.pid
        guard !strategies.forcePaste(pid.flatMap(strategies.bundleIDForPID)) else {
            throw PasteServiceError.pasteExecutionFailed(reason: "The captured field declined insertion.")
        }
        switch await contentKind(element) {
        case .native: break
        case .uncertain: throw PasteServiceError.uncertainContent
        case .web: throw PasteServiceError.pasteExecutionFailed(reason: "The captured field declined insertion.")
        }
        switch try await insertAndVerify(
            into: element,
            text: text,
            subrole: initialMetadata.subrole,
            validate: { _ = try await validate() },
            protectedLeadingWords: protectedLeadingWords,
            metrics: metrics
        ) {
        case .inserted(let count):
            metrics?.pasteLeg = .axCaptured
            metrics?.recovery = .capturedElement
            logLeg("ax-captured", count: count)
        case .declined:
            throw PasteServiceError.pasteExecutionFailed(reason: "The captured field declined insertion.")
        }
    }

    private func focusedResolution(skipDescendantSearch: Bool = false) async -> AccessibilityFocusedElementResolution? {
        let customResolver = skipDescendantSearch
            ? (strategies.resolveFocusedElementWithoutDescendantSearch ?? strategies.resolveFocusedElement)
            : strategies.resolveFocusedElement
        if let customResolver {
            return try? customResolver(NSWorkspace.shared.frontmostApplication).get()
        }
        let appSnapshot = strategies.frontmostAppSnapshot()
        let result = await strategies.accessibilityWorker.resolveFocusedElement(
            appSnapshot: appSnapshot,
            allowDescendantSearch: !skipDescendantSearch
        )
        return try? result.get()
    }

    private func isElementFocused(_ element: AXUIElement) async -> Bool {
        if let customIsFocused = strategies.isElementFocused {
            return customIsFocused(element)
        }
        return await strategies.accessibilityWorker.elementIsFocused(AXElementToken(element))
    }

    private func contentKind(_ element: AXUIElement) async -> AccessibilityWorker.ContentKind {
        if let classify = strategies.contentKind { return classify(element) }
        if strategies.axSetSelectedText != nil || strategies.getElementRole != nil { return .native }
        return await strategies.accessibilityWorker.classify(AXElementToken(element))
    }

    @discardableResult
    private func validateElement(_ element: AXUIElement, expectedPID: pid_t?) async throws -> AccessibilityElementMetadata {
        let metadata = try await readElementMetadata(element)
        try Task.checkCancellation()
        if let expectedPID, metadata.pid != expectedPID {
            throw PasteServiceError.pidMismatch
        }
        if metadata.subrole == kAXSecureTextFieldSubrole ||
            metadata.role == kAXSecureTextFieldSubrole {
            throw PasteServiceError.secureField
        }
        return metadata
    }

    private func readElementMetadata(_ element: AXUIElement) async throws -> AccessibilityElementMetadata {
        let hasCustomHook = strategies.axGetPid != nil
            || strategies.getElementRole != nil
            || strategies.getElementSubrole != nil
        if !hasCustomHook {
            return try await strategies.accessibilityWorker.elementMetadata(AXElementToken(element))
        }
        let token = AXElementToken(element)
        let pid: pid_t?
        if let customPid = strategies.axGetPid {
            pid = customPid(element)
        } else {
            pid = await strategies.accessibilityWorker.elementPid(token)
        }
        let role: String?
        if let customRole = strategies.getElementRole {
            role = customRole(element)
        } else {
            role = await strategies.accessibilityWorker.elementRole(token)
        }
        let subrole: String?
        if let customSubrole = strategies.getElementSubrole {
            subrole = customSubrole(element)
        } else {
            subrole = try await strategies.accessibilityWorker.elementSubrole(token)
        }
        return AccessibilityElementMetadata(pid: pid, role: role, subrole: subrole)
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
        if let activeModifierFlags {
            if !activeModifierFlags.intersection(hotkeyModifierMask).isEmpty {
                return max(clampedConfigured, modifierReleaseBudgetMs)
            }
            targetDelayMs = min(clampedConfigured, minCleanModifierSettleMs)
        } else {
            targetDelayMs = clampedConfigured
        }
        return max(0, targetDelayMs - max(0, elapsedSinceKeyUpMs))
    }

    private func waitForKeyEventSettle(
        maxDelayMs: Int,
        elapsedSinceKeyUpMs: Int,
        metrics: PasteMetricsCollector?
    ) async throws {
        let started = strategies.now()
        var slept = 0
        while true {
            try Task.checkCancellation()
            let start = metrics?.mark() ?? 0
            let held = !strategies.activeModifierFlags().intersection(Self.hotkeyModifierMask).isEmpty
            metrics?.addUnicodePhase(.modifierQuery, since: start)
            // Account for scheduler stalls as well as the requested poll slices.
            let elapsed = max(slept, Int(started.duration(to: strategies.now()).millisecondsDouble))
            let cleanWait = min(maxDelayMs, Self.minCleanModifierSettleMs - elapsedSinceKeyUpMs)
            let limit = held ? max(maxDelayMs, Self.modifierReleaseBudgetMs) : cleanWait
            if elapsed >= limit {
                if held { throw PasteServiceError.modifiersHeld }
                return
            }
            let step = min(limit - elapsed, Self.modifierSettlePollSliceMs)
            try await strategies.sleepMilliseconds(step)
            slept += step
        }
    }

    // A new modifier can arrive during focus resolution, a burst gap or a
    // clipboard wait. Do not extend an in-progress delivery to wait again.
    private func requireReleasedModifiers() throws {
        guard strategies.activeModifierFlags().intersection(Self.hotkeyModifierMask).isEmpty else {
            throw PasteServiceError.modifiersHeld
        }
    }

    // Serialize paste operations in strict FIFO submission order so concurrent
    // sessions cannot interleave focus resolution, AX set/readback, or keystrokes.
    private func acquirePasteTurn() async throws {
        try Task.checkCancellation()
        guard pasteInFlight else {
            pasteInFlight = true
            return
        }

        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                pasteWaiters.append((id, continuation))
            }
        } onCancel: {
            Task { @MainActor in
                if let index = self.pasteWaiters.firstIndex(where: { $0.id == id }) {
                    self.pasteWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
                }
            }
        }
    }

    private func releasePasteTurn() {
        if pasteWaiters.isEmpty {
            pasteInFlight = false
        } else {
            pasteWaiters.removeFirst().continuation.resume()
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

    func writeAndTrackPasteboardState(
        pasteboard: NSPasteboard, text: String, snapshot: PasteboardSnapshot
    ) throws -> InsertedPasteboardState {
        let changeCount = pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard strategies.writeString(pasteboard, text) else {
            // Only the empty generation created by prepare belongs to us on failure.
            if pasteboard.pasteboardItems?.isEmpty != false, pasteboard.changeCount == changeCount {
                snapshot.restore(to: pasteboard, writeObjects: strategies.writePasteboardObjects)
            }
            throw PasteServiceError.pasteExecutionFailed(reason: "The clipboard rejected the write.")
        }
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
        let timeout = Duration.secondsInterval(timeoutSeconds)
        let pollInterval = Duration.secondsInterval(pollIntervalSeconds)
        let deadline = strategies.now().advanced(by: timeout)
        while strategies.now() < deadline {
            // cooperative pasteboard polling: cooperative sleep — yields the MainActor between polls so
            // the UI and overlay animations never stall. Cancellation aborts
            // promptly; the caller decides what that means.
            try? await strategies.sleepDuration(pollInterval)
            if Task.isCancelled { return (false, true) }
            if pasteboard.changeCount >= targetChangeCount {
                return (true, true)
            }
        }
        return (false, true)
    }

    private enum AXInsertOutcome {
        case inserted(count: Int)
        case declined(adjustedText: String)
    }

    private func readInsertBaseline(
        for element: AXUIElement,
        timeoutOverrideSeconds: Float?
    ) async -> AccessibilityInsertBaseline {
        let token = AXElementToken(element)
        if strategies.setMessagingTimeout == nil
            && strategies.getElementValue == nil
            && strategies.getSelection == nil {
            return await strategies.accessibilityWorker.prepareInsert(
                token: token,
                timeoutOverrideSeconds: timeoutOverrideSeconds
            )
        }
        if let timeoutOverrideSeconds {
            if let customSetTimeout = strategies.setMessagingTimeout {
                customSetTimeout(element, timeoutOverrideSeconds)
            } else {
                await strategies.accessibilityWorker.setMessagingTimeout(token, seconds: timeoutOverrideSeconds)
            }
        }
        let beforeValue: String?
        if let customGetValue = strategies.getElementValue {
            beforeValue = customGetValue(element)
        } else {
            beforeValue = await strategies.accessibilityWorker.elementValue(token)
        }
        let selectedRange: NSRange?
        if let customGetSelection = strategies.getSelection {
            selectedRange = customGetSelection(element)
        } else {
            selectedRange = await strategies.accessibilityWorker.elementSelection(token)
        }
        if var contiguousBefore = beforeValue {
            if selectedRange != nil { Self.makeAXValueContiguous(&contiguousBefore) }
            return AccessibilityInsertBaseline(value: contiguousBefore, selection: selectedRange)
        }
        return AccessibilityInsertBaseline(value: nil, selection: selectedRange)
    }

    private func adjustTextWithSmartSpacing(
        for element: AXUIElement,
        baseline: AccessibilityInsertBaseline,
        subrole: String?,
        text: String,
        protectedLeadingWords: Set<String>
    ) async -> String {
        let formatted = subrole == kAXSearchFieldSubrole ? SmartSpacing.searchQuery(text) : text
        guard let selection = baseline.selection else { return formatted }
        if let value = baseline.value {
            return SmartSpacing.adjust(formatted, in: value, selection: selection,
                                       protectedLeadingWords: protectedLeadingWords)
        }
        // A partial prefix can guide formatting but cannot verify an AX write.
        guard !Task.isCancelled, let prefix = await strategies.accessibilityWorker.caretPrefix(
            AXElementToken(element), selection: selection
        ) else { return formatted }
        return SmartSpacing.adjust(
            formatted, in: prefix, selection: NSRange(location: prefix.utf16.count, length: 0),
            protectedLeadingWords: protectedLeadingWords
        )
    }

    /// A successful SET with uncertain readback or a messaging failure
    /// may already have inserted. Only definitive refusals can fall through.
    private func insertAndVerify(
        into element: AXUIElement,
        text: String,
        subrole: String?,
        validate: () async throws -> Void,
        protectedLeadingWords: Set<String> = [],
        metrics: PasteMetricsCollector? = nil
    ) async throws -> AXInsertOutcome {
        let preReadStart = metrics?.mark() ?? 0
        let overrideMs = UserDefaults.standard.integer(forKey: "internal.paste.setVerifyTimeoutOverrideMs")
        let timeoutOverrideSeconds: Float? = overrideMs > 0 ? Float(overrideMs) / 1000 : nil
        let token = AXElementToken(element)

        let baseline = await readInsertBaseline(for: element, timeoutOverrideSeconds: timeoutOverrideSeconds)

        try Task.checkCancellation()
        let effectiveText = await adjustTextWithSmartSpacing(
            for: element, baseline: baseline, subrole: subrole,
            text: text, protectedLeadingWords: protectedLeadingWords
        )
        try Task.checkCancellation()
        try await validate()
        try Task.checkCancellation()
        if let metrics { metrics.addVerifiedInsert(since: preReadStart) }

        let setStart = metrics?.mark() ?? 0
        let setResult: AXError
        if let customSet = strategies.axSetSelectedText {
            setResult = customSet(element, effectiveText)
        } else {
            setResult = await strategies.accessibilityWorker.setSelectedText(token: token, text: effectiveText)
        }
        if let metrics { metrics.addDispatch(since: setStart) }
        switch setResult {
        case .success:
            break
        case .attributeUnsupported, .noValue, .illegalArgument, .invalidUIElement, .notImplemented:
            return .declined(adjustedText: effectiveText)
        default:
            throw PasteServiceError.deliveryUnconfirmed
        }
        let verifyStart = metrics?.mark() ?? 0
        defer {
            if let metrics { metrics.addVerifiedInsert(since: verifyStart) }
        }
        // Without a baseline, even an exact match cannot prove this write changed the field.
        guard !Task.isCancelled, let before = baseline.value else { throw PasteServiceError.deliveryUnconfirmed }
        let selected = baseline.selection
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
            if let customGetValue = strategies.getElementValue {
                if var after = customGetValue(element) {
                    if range != nil { Self.makeAXValueContiguous(&after) }
                    if after == before {
                        if let selected, let range, !range.isEmpty, before[range] == effectiveText,
                           strategies.getSelection?(element) == NSRange(location: NSMaxRange(selected), length: 0) {
                            return .inserted(count: effectiveText.count)
                        }
                        continue
                    }
                    if let range {
                        if Self.matchesEditBytes(before: before, range: range, text: effectiveText, after: after) {
                            return .inserted(count: effectiveText.count)
                        }
                        // Swift equality also accepts canonically equivalent Unicode. Compare
                        // the complete expected String for a non-byte-identical readback.
                        if expected == nil { expected = before.replacingCharacters(in: range, with: effectiveText) }
                        if after == expected { return .inserted(count: effectiveText.count) }
                    } else if after == effectiveText {
                        return .inserted(count: effectiveText.count)
                    }
                }
            } else {
                let verified = await strategies.accessibilityWorker.readAndVerifyEdit(
                    token: token,
                    before: before,
                    selection: selected,
                    text: effectiveText
                )
                if Task.isCancelled {
                    throw PasteServiceError.deliveryUnconfirmed
                }
                if verified {
                    return .inserted(count: effectiveText.count)
                }
            }
        }
        throw PasteServiceError.deliveryUnconfirmed
    }

    nonisolated static func makeAXValueContiguous(_ value: inout String) {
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
    nonisolated static func matchesEditBytes(before: String, range: Range<String.Index>, text: String, after: String) -> Bool {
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

    static func unicodeEvents(for chunk: [UInt16]) -> (keyDown: CGEvent, keyUp: CGEvent)? {
        let source = CGEventSource(stateID: .privateState)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        else {
            return nil
        }
        keyDown.flags = []
        keyUp.flags = []
        keyDown.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
        keyUp.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
        return (keyDown, keyUp)
    }

    private static func postUnicodeChunks(
        _ chunks: [[UInt16]],
        validate: (Int) async throws -> Void,
        sleepMilliseconds: (Int) async throws -> Void,
        postChunk: (([UInt16]) -> Bool)?,
        metrics: PasteMetricsCollector?
    ) async throws -> Bool {
        defer {
            if let metrics, KalamDiagnosticFlags.verboseAudio {
                metrics.logUnicodeTiming(plannedBurstCount: chunks.count)
            }
        }

        // Chromium-host hardening (Vivaldi denies AX, so Tier-1 verification
        // never runs and a dropped burst logs a false `inserted`): one giant
        // keyDown/keyUp pair carrying 100+ units is unlike real typing and is
        // intermittently swallowed by the browser pipeline. Post ≤64-unit
        // bursts mimicking keystrokes, with a cooperative 4ms gap so the runloop drains.
        for (index, chunk) in chunks.enumerated() {
            let events: (keyDown: CGEvent, keyUp: CGEvent)?
            if postChunk == nil {
                let start = metrics?.mark() ?? 0
                let created = Self.unicodeEvents(for: chunk)
                metrics?.addUnicodePhase(.eventConstruction, since: start)
                guard let created else {
                    Self.logger.warning("Failed to create CGEvent unicode events")
                    if index > 0 { throw PasteServiceError.deliveryUnconfirmed }
                    return false
                }
                events = created
            } else {
                events = nil
            }
            do {
                try await validate(index)
            } catch {
                if index > 0 { throw PasteServiceError.deliveryUnconfirmed }
                throw error
            }
            let postStart = metrics?.mark() ?? 0
            let posted: Bool
            if let postChunk {
                posted = postChunk(chunk)
            } else {
                events?.keyDown.post(tap: .cghidEventTap)
                events?.keyUp.post(tap: .cghidEventTap)
                posted = events != nil
            }
            metrics?.addUnicodePhase(.posting, since: postStart)
            guard posted else {
                if index > 0 { throw PasteServiceError.deliveryUnconfirmed }
                return false
            }
            if index + 1 < chunks.count {
                let waitStart = metrics?.mark() ?? 0
                defer { metrics?.addUnicodePhase(.burstWait, since: waitStart) }
                do {
                    try await sleepMilliseconds(4)
                } catch {
                    throw PasteServiceError.deliveryUnconfirmed
                }
            }
        }
        if KalamDiagnosticFlags.verboseAudio {
            let unitCount = chunks.reduce(0) { $0 + $1.count }
            Self.logger.debug("CGEvent unicode posted chunks=\(chunks.count, privacy: .public) length=\(unitCount, privacy: .public)")
        }
        return true
    }
}
