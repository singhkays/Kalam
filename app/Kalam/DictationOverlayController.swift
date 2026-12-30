import Foundation
import AppKit
import ApplicationServices
import SwiftUI
import OSLog

/// Xcode-console diagnostics for the indicator ring/shimmer (geometry + flags only,
/// never transcript content). `.debug` level: visible when run from Xcode.
private let indicatorDiag = Logger(subsystem: "singhkays.Kalam", category: "Indicator")

// MARK: - Dictation Overlay
@MainActor
final class DictationOverlayController {
    private enum Metrics {
        static let overlayWidth: CGFloat = IndicatorTokens.machinedWidth
        static let compactHeight: CGFloat = IndicatorTokens.compactHeight
        static let recordingHeight: CGFloat = IndicatorTokens.deckHeight
        /// K-48: whisper pill height.
        static let pillHeight: CGFloat = IndicatorTokens.pillHeight
        static let topInset: CGFloat = 20
        static let bottomInset: CGFloat = 16
    }

    enum OverlayAction {
        case openMicrophoneSettings
        /// record-time paste target capture: paste a held transcript into the current frontmost app (explicit user action).
        case pasteHeldTranscript
        /// K-52 discard: drop a held transcript without delivering it.
        case destroyHeldTranscript
    }

    private enum OverlayState {
        case starting
        case recordingHold
        case recordingToggle
        case transcribing
        case preparingModel
        case info(message: String)
        case error(message: String, action: OverlayAction?)
    }

    struct PlacementScreen: Equatable {
        let id: String
        let frame: CGRect
        let visibleFrame: CGRect

        init(_ screen: NSScreen) {
            self.id = "\(ObjectIdentifier(screen))"
            self.frame = screen.frame
            self.visibleFrame = screen.visibleFrame
        }

        init(id: String, frame: CGRect, visibleFrame: CGRect) {
            self.id = id
            self.frame = frame
            self.visibleFrame = visibleFrame
        }

        @MainActor
        static func liveScreens() -> [PlacementScreen] {
            NSScreen.screens.map { PlacementScreen($0) }
        }
    }

    private var window: NSWindow?
    private var placementScreen: PlacementScreen?
    private var stateTask: Task<Void, Never>?
    private var placementTask: Task<Void, Never>?
    private var waveformTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private let accessibilityWorker: AccessibilityWorker
    private let screensProvider: () -> [PlacementScreen]
    private let mainScreenProvider: () -> PlacementScreen?
    private let frontmostAppSnapshotProvider: () -> AccessibilityAppSnapshot?
    private var waveformProvider: (() -> [Float])?
    /// record-time paste target capture: injected by the app — pastes a held transcript into the current frontmost app.
    private var pasteHeldTranscriptAction: (() -> Void)?
    /// K-52 discard: injected by the app — clears the held transcript slot.
    private var destroyHeldTranscriptAction: (() -> Void)?
    private var recordingStartTime: ContinuousClock.Instant?
    private var currentStateSetTime: ContinuousClock.Instant?
    private let minStateDwell: Duration = .milliseconds(250)
    private let fadeDuration: TimeInterval = 0.18
    /// Near-instant appearance for recording states; the general fade stays for
    /// transcribing/success/info/error transitions.
    private let compactWindowSize = NSSize(width: Metrics.overlayWidth, height: Metrics.compactHeight)
    private let recordingWindowSize = NSSize(width: Metrics.overlayWidth, height: Metrics.recordingHeight)
    private var currentWindowSize = NSSize(width: Metrics.overlayWidth, height: Metrics.compactHeight)
    /// K-48: indicator style captured ONCE per dictation session at the show/present entry point.
    /// Hook (sessionStyle): consumed by the compact-surface eligibility check in transition(to:).
    private var sessionStyle: IndicatorStyle = .machined
    private var sessionReduceMotion = false
    /// Phase 2/3: published presentation for the (sole) SwiftUI surfaces.
    private let presentationState = IndicatorPresentationState()
    /// Monotonic generation bumped on every show transition and hide request so
    /// a stale fade-out completion handler or AX placement lookup cannot hide,
    /// wipe, or move a hidden or newer session's overlay.
    private var visibilityGeneration: UInt64 = 0
    private var isPresentingHeldTranscript = false
    private var isOverlayActive = false
    private var ceilingAdaptHoldUntil: ContinuousClock.Instant?

    init(
        accessibilityWorker: AccessibilityWorker = .shared,
        screensProvider: @escaping () -> [PlacementScreen] = { PlacementScreen.liveScreens() },
        mainScreenProvider: @escaping () -> PlacementScreen? = { NSScreen.main.map { PlacementScreen($0) } },
        frontmostAppSnapshotProvider: @escaping () -> AccessibilityAppSnapshot? = {
            AccessibilityAppSnapshot(application: NSWorkspace.shared.frontmostApplication)
        }
    ) {
        self.accessibilityWorker = accessibilityWorker
        self.screensProvider = screensProvider
        self.mainScreenProvider = mainScreenProvider
        self.frontmostAppSnapshotProvider = frontmostAppSnapshotProvider
    }

    var presentationStateForTesting: IndicatorPresentationState { presentationState }
    var windowAlphaForTesting: CGFloat? { window?.alphaValue }
    var isWindowVisibleForTesting: Bool { window?.isVisible ?? false }
    var isShowingHeldTranscriptForTesting: Bool { isPresentingHeldTranscript }
    var placementScreenForTesting: PlacementScreen? { placementScreen }
    var windowFrameForTesting: CGRect? { window?.frame }
    var placementTaskForTesting: Task<Void, Never>? { placementTask }

    func invalidatePlacementScreenForTesting() {
        placementScreen = nil
    }

    func setWaveformProvider(_ provider: @escaping () -> [Float]) {
        waveformProvider = provider
    }

    /// record-time paste target capture: wire the held-transcript "Paste" action to the app (which owns the paste pipeline).
    func setPasteHeldTranscriptAction(_ action: @escaping () -> Void) {
        pasteHeldTranscriptAction = action
    }

    /// K-52 discard: wire the held-chip "Discard" action to the app, which
    /// clears the held-transcript slot (never delivers it).
    func setDestroyHeldTranscriptAction(_ action: @escaping () -> Void) {
        destroyHeldTranscriptAction = action
    }

    /// Builds the overlay window once at launch so the first recording start
    /// never pays window construction. The window stays unordered (invisible).
    func prewarm() {
        ensureWindow()
        // Stale-screen guard: a persisted placementScreen from a previous
        // launch never survives (new process), but a live window can outlive
        // a display reconfiguration between prewarm and first show — always
        // position on a screen that exists right now.
        if validatedPlacementScreen() == nil {
            placementScreen = fallbackScreen()
        }
        if let screen = validatedPlacementScreen() ?? fallbackScreen() {
            positionWindow(on: screen)
        }
        window?.alphaValue = 0.0
    }

    /// A persisted placementScreen pointing at a disconnected/slept display
    /// positions the window on a stale frame — off-screen on the remaining
    /// display, sticky until restart. Identity check: after a topology
    /// change AppKit drops the old instance from NSScreen.screens, so a
    /// non-member is stale by definition. False invalidation (same display,
    /// new instance) only costs one re-resolve to the same display.
    private func validatedPlacementScreen() -> PlacementScreen? {
        guard let ps = placementScreen else { return nil }
        return screensProvider().first(where: { $0.id == ps.id })
    }

    private func captureAppearance() {
        sessionStyle = GeneralSettingsConfiguration.load().indicatorStyle
        sessionReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    func showStarting() {
        guard !isPresentingHeldTranscript else { return }
        ceilingAdaptHoldUntil = nil
        captureAppearance()
        let frontApp = NSWorkspace.shared.frontmostApplication
        let targetName = frontApp?.localizedName ?? ""
        let targetIcon = frontApp?.icon
        transition(to: .starting, autoHideAfter: nil, targetAppName: targetName, targetAppIcon: targetIcon)
    }

    func hideIfStarting() {
        if isOverlayActive && presentationState.presentation.isStarting { hide() }
    }

    func showRecording(isHoldMode: Bool) {
        if !presentationState.presentation.isStarting { captureAppearance() }
        // Capture the frontmost app that will receive the pasted text.
        let frontApp = NSWorkspace.shared.frontmostApplication
        let targetName = frontApp?.localizedName ?? ""
        let targetIcon = frontApp?.icon
        recordingStartTime = ContinuousClock.now
        let state: OverlayState = isHoldMode ? .recordingHold : .recordingToggle
        transition(to: state, autoHideAfter: nil, targetAppName: targetName, targetAppIcon: targetIcon)
    }

    func showPreparingModel() {
        transition(to: .preparingModel, autoHideAfter: nil)
    }

    func showTranscribing() {
        transition(to: .transcribing, autoHideAfter: nil)
    }

    func showInfoAndAutoHide(_ message: String) {
        transition(to: .info(message: message), autoHideAfter: 0.7)
    }

    func showError(_ message: String, action: OverlayAction?, autoHideAfter: TimeInterval? = nil) {
        transition(to: .error(message: message, action: action), autoHideAfter: autoHideAfter)
    }

    /// K-52 discard: surface a held transcript with a primary Paste button and a
    /// secondary Discard link. Called when a superseded session's committed text
    /// is preserved (or parked by a same-session paste failure). The window is
    /// sized to fit the full message + Paste + Discard row (never clips).
    func showHeldTranscript(message: String) {
        transition(to: .error(message: message, action: .pasteHeldTranscript), autoHideAfter: nil)
    }

    /// Text measurement for the held-transcript grow, using the same point
    /// sizes as IndicatorTokens (deck message 13pt semibold, buttons 11pt
    /// semibold) plus row padding, so the window fits the full line exactly
    /// where Auto Layout used to decide it.
    private static func heldRowWidth(message: String, primaryTitle: String?, secondaryTitle: String?) -> CGFloat {
        let messageFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let buttonFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        var width = (message as NSString).size(withAttributes: [.font: messageFont]).width
        width += 2 * 12 // horizontal padding (IndicatorTokens.hPadding)
        if let secondaryTitle {
            width += ((secondaryTitle as NSString).size(withAttributes: [.font: buttonFont]).width) + 12
        }
        if let primaryTitle {
            width += ((primaryTitle as NSString).size(withAttributes: [.font: buttonFont]).width) + 16
        }
        return ceil(width)
    }

    func hideIfShowingHeldTranscript() {
        guard isPresentingHeldTranscript else { return }
        hide()
    }

    func holdWaveformCeilingAdaptation(for duration: Duration) {
        ceilingAdaptHoldUntil = ContinuousClock.now.advanced(by: duration)
    }

    func hide() {
        visibilityGeneration &+= 1
        let hideGeneration = visibilityGeneration
        isPresentingHeldTranscript = false
        ceilingAdaptHoldUntil = nil
        window?.ignoresMouseEvents = true
        isOverlayActive = false
        stateTask?.cancel()
        stateTask = nil
        placementTask?.cancel()
        placementTask = nil
        stopWaveformUpdates()
        stopTimerUpdates()
        // Pause frame-driven SwiftUI animations (TimelineView) immediately
        // during the fade, then reset presentationState to `.idle` when the
        // window orders out so retained NSHostingView surfaces cannot leak
        // CVDisplayLink / repeatForever CPU work at idle.
        // Next show uses a local fallback and refines placement asynchronously.
        placementScreen = nil
        presentationState.pauseAnimations()
        guard let w = window, w.isVisible else {
            window?.alphaValue = 0.0
            window?.orderOut(nil)
            presentationState.resetToIdle()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = fadeDuration
            w.animator().alphaValue = 0.0
        }
        // AppKit can defer animation completions when the display is asleep.
        // Use the same deadline for cleanup even when no frames are presented.
        let deadline = ContinuousClock.now + .secondsInterval(fadeDuration)
        stateTask = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) }
            catch { return }
            guard let self, self.visibilityGeneration == hideGeneration else { return }
            self.window?.orderOut(nil)
            self.presentationState.resetToIdle()
            self.stateTask = nil
        }
    }

    private func transition(to state: OverlayState, autoHideAfter: TimeInterval?,
                            targetAppName: String = "", targetAppIcon: NSImage? = nil) {
        visibilityGeneration &+= 1
        let showGeneration = visibilityGeneration
        isOverlayActive = true
        stateTask?.cancel()
        stateTask = nil
        if case .error(_, .pasteHeldTranscript) = state {
            isPresentingHeldTranscript = true
        } else {
            isPresentingHeldTranscript = false
        }
        placementTask?.cancel()
        placementTask = nil
        ensureWindow()
        let showsWaveform = isRecordingState(state)
        // K-48: whisper shrinks listening+transcribing to the pill; everything else keeps the deck.
        let compact = usesCompactSurface(for: state)
        // Hoisted: the K-52 hold notice must be measured for width before the
        // window frame is applied, and reused below for the label/button.
        let presentation = presentation(for: state, targetAppName: targetAppName, targetAppIcon: targetAppIcon)
        if compact {
            let mapped = indicatorState(for: state) ?? .listening
            currentWindowSize = NSSize(width: IndicatorStateModel.compactWidth(state: mapped), height: Metrics.pillHeight)
        } else {
            currentWindowSize = showsWaveform || presentation.isStarting ? recordingWindowSize : compactWindowSize
            // K-52 UX: the held-transcript notice must show its full line, app
            // name included. Grow the deck to fit message + Paste (+ Discard)
            // (capped to the screen) instead of clipping the tail. Recording
            // surfaces keep the canonical machined width.
            if !showsWaveform, presentation.primaryActionTitle != nil || presentation.secondaryActionTitle != nil {
                let needed = Self.heldRowWidth(
                    message: presentation.message,
                    primaryTitle: presentation.primaryActionTitle,
                    secondaryTitle: presentation.secondaryActionTitle
                )
                let maxWidth = ((validatedPlacementScreen() ?? fallbackScreen())?.visibleFrame.width ?? Metrics.overlayWidth) * 0.7
                let width = min(max(needed, Metrics.overlayWidth), maxWidth)
                if width > Metrics.overlayWidth {
                    currentWindowSize = NSSize(width: width, height: Metrics.compactHeight)
                }
            }
        }
        if validatedPlacementScreen() == nil {
            placementScreen = fallbackScreen()
            schedulePlacementResolution(generation: showGeneration)
        }
        if let screen = validatedPlacementScreen() ?? fallbackScreen() {
            positionWindow(on: screen)
        }
        guard let w = window else { return }
        currentStateSetTime = ContinuousClock.now
        // overlay action buttons unclickable: the overlay is click-through EXCEPT while an actionable state
        // (held-transcript "Paste", error "Open") is presented — with
        // ignoresMouseEvents stuck on, those buttons can never be clicked.
        w.ignoresMouseEvents = (presentation.primaryAction == nil && presentation.secondaryAction == nil)
        presentationState.publish(
            presentation: presentation,
            session: IndicatorPresentationState.Session(
                style: sessionStyle,
                reduceMotion: sessionReduceMotion
            )
        )
        // Telemetry (DEBUG, Xcode console): confirms the transition reached the
        // SwiftUI surfaces. The ring/glow law is the published state's: ringPeriod
        // is non-nil only for transcribing; listening/pausing/held/blocked
        // carry no ring and no glow in ANY style (owner ruling 2026-09-09).
        let canonical = presentation.canonicalState
        let ringOn = IndicatorTokens.ringPeriod(style: sessionStyle, canonicalState: canonical) != nil
        let glowOn = IndicatorTokens.ringGlowVisible(style: sessionStyle, canonicalState: canonical)
        indicatorDiag.debug("SwiftUI indicator presented style=\(self.sessionStyle.rawValue, privacy: .public) state=\(String(describing: canonical), privacy: .public) ring=\(ringOn, privacy: .public) glow=\(glowOn, privacy: .public)")
        // Show starting and recording states immediately with zero fade-in.
        let instant = presentation.isStarting || showsWaveform
        w.alphaValue = instant ? 1 : 0
        w.orderFrontRegardless()
        // Log geometry at INFO for local troubleshooting of a stuck overlay.
        let f = w.frame
        indicatorDiag.info("Indicator visible frameX=\(Int(f.origin.x), privacy: .public) frameY=\(Int(f.origin.y), privacy: .public) frameW=\(Int(f.size.width), privacy: .public) frameH=\(Int(f.size.height), privacy: .public) alpha=\(w.alphaValue, privacy: .public) isVisible=\(w.isVisible, privacy: .public) screens=\(NSScreen.screens.count, privacy: .public) style=\(self.sessionStyle.rawValue, privacy: .public) state=\(String(describing: canonical), privacy: .public)")
        NSAnimationContext.runAnimationGroup { context in
            context.duration = instant ? 0 : fadeDuration
            w.animator().alphaValue = 1.0
        }
        if let autoHideAfter {
            stateTask = Task { [weak self] in
                guard let self else { return }
                if let setTime = self.currentStateSetTime {
                    let elapsed = setTime.duration(to: .now)
                    let remainDwell = self.minStateDwell - elapsed
                    if remainDwell > .zero {
                        try? await Task.sleep(for: remainDwell)
                    }
                }
                if autoHideAfter > 0 {
                    try? await Task.sleep(for: .secondsInterval(autoHideAfter))
                }
                guard !Task.isCancelled else { return }
                self.hide()
            }
        }
        if showsWaveform {
            startWaveformUpdates()
            startTimerUpdates()
        } else {
            stopWaveformUpdates()
            stopTimerUpdates()
            presentationState.waveform.reset()
        }
    }

    private func isRecordingState(_ state: OverlayState) -> Bool {
        switch state {
        case .recordingHold, .recordingToggle:
            return true
        default:
            return false
        }
    }

    /// K-48: design-state vocabulary. Transient auto-hide states are never compact-eligible:
    /// a pill that flashes for a fraction of a second is unreadable, so they stay machined-form.
    private func indicatorState(for state: OverlayState) -> IndicatorState? {
        switch state {
        case .recordingHold, .recordingToggle: return .listening
        case .transcribing: return .transcribing
        case .starting, .preparingModel, .info, .error: return nil
        }
    }

    /// K-48: ONLY whisper renders the compact pill; machined keeps the deck.
    private func usesCompactSurface(for state: OverlayState) -> Bool {
        if case .starting = state { return sessionStyle == .whisper }
        guard sessionStyle == .whisper,
              let mapped = indicatorState(for: state),
              IndicatorStateModel.usesCompactSurface(style: sessionStyle, state: mapped) else { return false }
        return true
    }

    private func presentation(for state: OverlayState,
                              targetAppName: String = "",
                              targetAppIcon: NSImage? = nil) -> IndicatorPresentationState.Presentation {
        let canonical = indicatorState(for: state)
        switch state {
        case .starting:
            return .init(
                message: "",
                targetAppName: targetAppName,
                targetAppIcon: targetAppIcon,
                isStarting: true,
                isRecording: false,
                canonicalState: nil
            )
        case .recordingHold:
            return .init(
                message: "Release to stop",
                targetAppName: targetAppName,
                targetAppIcon: targetAppIcon,
                isRecording: true,
                canonicalState: canonical
            )
        case .recordingToggle:
            return .init(
                message: "Tap hotkey to stop",
                targetAppName: targetAppName,
                targetAppIcon: targetAppIcon,
                isRecording: true,
                canonicalState: canonical
            )
        case .transcribing:
            return .init(message: "Transcribing…", canonicalState: canonical)
        case .preparingModel:
            return .init(message: "Preparing model…", canonicalState: canonical)
        case .info(let message):
            return .init(message: message, canonicalState: canonical)
        case .error(let message, let action):
            let primaryAction: (() -> Void)? = action.map { act in { [weak self] in self?.handle(action: act) } }
            let isHeld = action == .pasteHeldTranscript
            return .init(
                message: message,
                primaryActionTitle: actionTitle(for: action),
                secondaryActionTitle: isHeld ? "Discard" : nil,
                primaryActionAccessibilityLabel: isHeld ? "Paste held transcript" : actionTitle(for: action),
                secondaryActionAccessibilityLabel: isHeld ? "Discard held transcript" : nil,
                primaryAction: primaryAction,
                secondaryAction: isHeld ? { [weak self] in self?.handle(action: .destroyHeldTranscript) } : nil,
                canonicalState: canonical
            )
        }
    }

    private func actionTitle(for action: OverlayAction?) -> String? {
        switch action {
        case .openMicrophoneSettings:
            return "Open"
        case .pasteHeldTranscript:
            return "Paste"
        case .destroyHeldTranscript, .none:
            return nil
        }
    }

    private func handle(action: OverlayAction) {
        switch action {
        case .openMicrophoneSettings:
            _ = SystemSettingsNavigator.open(.microphone)
        case .pasteHeldTranscript:
            pasteHeldTranscriptAction?()
        case .destroyHeldTranscript:
            destroyHeldTranscriptAction?()
        }
        hide()
    }

    private func startWaveformUpdates() {
        stopWaveformUpdates()
        waveformTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                var samples = self.waveformProvider?() ?? []
                let adaptCeiling = self.ceilingAdaptHoldUntil.map { ContinuousClock.now >= $0 } ?? true
                if self.presentationState.session.style == .whisper {
                    self.presentationState.waveform.ingestGlyph(samples: samples, adaptCeiling: adaptCeiling)
                } else {
                    self.presentationState.waveform.ingest(samples: samples, active: true, adaptCeiling: adaptCeiling)
                }
                samples.secureZero()
                try? await Task.sleep(nanoseconds: 33_000_000)
            }
        }
    }

    private func stopWaveformUpdates() {
        waveformTask?.cancel()
        waveformTask = nil
    }

    private func startTimerUpdates() {
        stopTimerUpdates()
        timerTask = Task { [weak self] in
            guard let self else { return }
            let startTime = self.recordingStartTime ?? .now
            while !Task.isCancelled {
                let elapsed = max(0, Int(startTime.duration(to: .now).components.seconds))
                let formatted = String(format: "%02d:%02d", elapsed / 60, elapsed % 60)
                self.presentationState.publishElapsed(formatted)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func stopTimerUpdates() {
        timerTask?.cancel()
        timerTask = nil
    }

    private func ensureWindow() {
        guard window == nil else { return }
        // Telemetry (DEBUG, Xcode console): confirms the SwiftUI content path
        // built this window. Sole content path since the Phase 4 cutover.
        indicatorDiag.debug("SwiftUI indicator surfaces ACTIVE (capsule hosting view)")
        let host = NSHostingView(rootView: IndicatorCapsuleRootView(state: presentationState))
        host.frame = NSRect(origin: .zero, size: currentWindowSize)
        let w = NSWindow(
            contentRect: NSRect(origin: .zero, size: currentWindowSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        w.isOpaque = false
        w.backgroundColor = .clear
        w.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.ignoresMouseEvents = true
        // Corner-halo fix: elevation moves to the WindowServer. A CALayer shadow on the
        // content view cannot render past the window's own backing rect, so it was clipped
        // SQUARE at the frame edges — that was the translucent rectangle behind the pill.
        // A window shadow is composited OUTSIDE the frame and derives from the content's
        // alpha shape (the stadium) automatically; invalidateShadow() after setFrame keeps
        // the shape synced across the 290<->200<->150 width switches.
        w.hasShadow = true
        w.contentView = host
        window = w
    }

    private func positionWindow(on screen: PlacementScreen) {
        guard let w = window else { return }
        // Belt-and-suspenders: never position on a screen that no longer
        // exists (sleep/disconnect between resolve and position).
        let live = screensProvider().first(where: { $0.id == screen.id }) ?? fallbackScreen() ?? screen
        if live != screen { placementScreen = live }
        let screenFrame = live.visibleFrame
        let placement = GeneralSettingsConfiguration.load().indicatorPlacement
        let frame = frameForPlacement(placement, visibleFrame: screenFrame, screenFrame: live.frame)
        w.setFrame(frame, display: false)
        // Re-derive the WindowServer shadow from the content alpha after every frame
        // change (surface switches resize the window; stale shape = wrong halo).
        w.invalidateShadow()
    }

    private func frameForPlacement(_ placement: IndicatorPlacement, visibleFrame: CGRect, screenFrame: CGRect) -> CGRect {
        let ww = currentWindowSize.width
        let wh = currentWindowSize.height
        // Center X on the PHYSICAL screen, not the visible frame (owner decision
        // 2026-10-08): a side dock shrinks visibleFrame asymmetrically, so
        // visible-centering sat ~half a dock width off physical center —
        // noticeable on the narrow built-in screen, invisible on wide externals.
        // The capsule (~300 pt) can never reach a side dock on any real Mac;
        // the clamp below keeps it inside the visible area regardless. Y stays
        // on visibleFrame so the bottom inset still clears a bottom dock.
        let centeredX = screenFrame.midX - (ww * 0.5)
        let maxX = visibleFrame.maxX - ww
        let maxY = visibleFrame.maxY - wh
        let clampedCenterX = max(visibleFrame.minX, min(centeredX, maxX))

        let origin: CGPoint
        switch placement {
        case .topCenter:
            origin = CGPoint(x: clampedCenterX, y: max(visibleFrame.minY, min(maxY - Metrics.topInset, maxY)))
        case .bottomCenter:
            origin = CGPoint(x: clampedCenterX, y: max(visibleFrame.minY, min(visibleFrame.minY + Metrics.bottomInset, maxY)))
        }
        return NSRect(x: origin.x, y: origin.y, width: ww, height: wh)
    }

    // MARK: Focus helpers

    func flipAXRect(_ rect: CGRect) -> CGRect {
        let screens = screensProvider()
        let primaryScreenHeight = screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? screens.first?.frame.height ?? mainScreenProvider()?.frame.height ?? 0
        return CGRect(
            x: rect.minX,
            y: primaryScreenHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    private func fallbackScreen() -> PlacementScreen? {
        mainScreenProvider() ?? screensProvider().first
    }

    private func schedulePlacementResolution(generation: UInt64) {
        let appSnapshot = frontmostAppSnapshotProvider()
        placementTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.visibilityGeneration == generation {
                    self.placementTask = nil
                }
            }
            let rect = await self.accessibilityWorker.focusedElementFrame(appSnapshot: appSnapshot)
            guard !Task.isCancelled,
                  self.visibilityGeneration == generation,
                  self.isOverlayActive,
                  let rect,
                  let screen = self.screenContainingAXRect(rect),
                  screen != self.placementScreen else { return }
            self.placementScreen = screen
            self.positionWindow(on: screen)
        }
    }

    /// Called once the bounded record-time focus capture lands. Repositions
    /// silently ONLY if the freshly learned screen differs from the one the
    /// capsule was placed on. No second system-wide AX walk, and AX frame lookup
    /// runs off `@MainActor` gated on `visibilityGeneration`.
    func refinePlacementIfMoved(focusHint: AXUIElement?) {
        guard isOverlayActive, let element = focusHint else { return }
        let generation = visibilityGeneration
        let token = AXElementToken(element)
        placementTask?.cancel()
        placementTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.visibilityGeneration == generation {
                    self.placementTask = nil
                }
            }
            let rect = await self.accessibilityWorker.elementFrame(token)
            guard !Task.isCancelled,
                  self.visibilityGeneration == generation,
                  self.isOverlayActive,
                  let rect,
                  let screen = self.screenContainingAXRect(rect),
                  screen != self.placementScreen else { return }
            self.placementScreen = screen
            self.positionWindow(on: screen)
        }
    }

    private func screenContainingAXRect(_ rect: CGRect) -> PlacementScreen? {
        let appKitRect = flipAXRect(rect)
        let center = CGPoint(x: appKitRect.midX, y: appKitRect.midY)
        return screensProvider().first(where: { $0.frame.contains(center) })
    }
}

