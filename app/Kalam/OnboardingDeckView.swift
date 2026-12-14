import AppKit
import SwiftUI

struct OnboardingDeckView: View {
    @ObservedObject var controller: OnboardingFlowController
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var headingFocused: Bool
    @State private var route: OnboardingDeckRoute
    @State private var reviewingStep = false
#if DEBUG
    @State private var isOptionKeyPressed = false
    @State private var modifierMonitor: Any?
#endif

    init(controller: OnboardingFlowController, onClose: @escaping () -> Void) {
        self.controller = controller
        self.onClose = onClose
        _route = State(initialValue: initialDeckRoute(mode: controller.snapshot.mode, snapshot: controller.snapshot))
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                OnboardingDeckCards(
                    route: route, controller: controller, onAdvance: advanceRoute, onBack: goBack,
                    onRecover: { failure in
                        setRoute(failure == .model ? .modelFolder : .microphoneSelection, reviewing: true)
                        focusHeading()
                    },
                    onEditSummaryRow: { row in
                        setRoute(row.destinationRoute, reviewing: true)
                        focusHeading()
                    },
                    headingFocused: $headingFocused
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Option B (2026-08-21): no horizontal/top padding — the card IS
            // the window ground, edge-to-edge; its top corners ride the
            // window's own rounded silhouette. No bottom padding either: the
            // squared card bottom sits flush on the rail (Task 4 junction);
            // a gap here would read as a detached card.

            // Option A (2026-08-21): the rail exists only once the journey
            // does — hidden on welcome (the poster owns the full silhouette,
            // and a pre-lit "step 1 active" band there was dishonest the same
            // way pre-lit future steps were), it rises from the bottom edge
            // as the first gate card arrives and retreats on Back. Move +
            // opacity only (GPU-safe); reduce-motion resolves to instant via
            // the nil animation below.
            if route != .welcome {
                OnboardingProgressRail(
                    snapshot: controller.snapshot,
                    activeRoute: route
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(width: 700, height: 600)
        // Scoped at the deck root so BOTH the card swap and the rail's
        // insertion/removal ride the same spring.
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.82), value: route)
        // No window background (Option B retired the dark shell): card +
        // rail are the only surfaces and fill the full silhouette; the system
        // clips them to the rounded window (transparent titlebar, clear
        // NSWindow background — see configureOnboardingWindow).
        .accentColor(OnboardingDeckTokens.accent)
        // Conventional window drag, made explicit (Option B follow-up): a
        // transparent strip along the top edge drives NSWindow.performDrag,
        // so the window stays movable WITHOUT isMovableByWindowBackground
        // (which swallows mouse-downs and turned the Task 7 icon drag into a
        // whole-window drag). Rendered BELOW the top-trailing controls
        // overlay so the DEBUG reset keeps hit priority.
        .overlay(alignment: .top) {
            WindowDragStrip()
                .frame(height: 28)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
        }
#if DEBUG
        .overlay(alignment: .topTrailing) {
            debugResetButton
                .padding(.top, 14)
                .padding(.trailing, 14)
        }
#endif
        .onAppear {
            SettingsFont.ensureBrandFontRegistered()
            focusHeading()
            // Continue on the model card confirms the library location and
            // then advances explicitly — the refreshed arrival from the app
            // would otherwise re-run the hold against the stale snapshot
            // (2026-08-22 acknowledgment stop).
            controller.onAdvanceAfterModelConfirmation = advanceRoute
#if DEBUG
            installModifierMonitor()
#endif
        }
        .onDisappear {
            controller.microphoneCheck.stop()
#if DEBUG
            removeModifierMonitor()
#endif
        }
        .onChange(of: controller.snapshot) { _, snapshot in
            // Welcome stays pinned until the user begins setup — snapshot
            // refreshes (TCC re-checks, audio prepare) must never bounce the
            // deck off the promise card. Begin setup is the only exit.
            // The microphone SELECTION card is likewise pinned (2026-08-21):
            // it is a multi-choice card whose rows refresh the snapshot on
            // every tap, which used to auto-advance before Continue was
            // touched. Both pins live in routeAfterSnapshotUpdate (tested);
            // permission cards intentionally keep snapshot-following —
            // "Check again" depends on it.
            let destination = routeAfterSnapshotUpdate(current: route, snapshot: snapshot, reviewingStep: reviewingStep)
            if reviewingStep && destination == route { return }
            setRoute(destination)
            focusHeading()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            guard (note.object as? NSWindow)?.identifier == NSUserInterfaceItemIdentifier("KalamOnboardingWindow") else { return }
            controller.microphoneCheck.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            guard (note.object as? NSWindow)?.identifier == NSUserInterfaceItemIdentifier("KalamOnboardingWindow") else { return }
            controller.microphoneCheck.stop()
#if DEBUG
            removeModifierMonitor()
#endif
        }
#if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard (note.object as? NSWindow)?.identifier == NSUserInterfaceItemIdentifier("KalamOnboardingWindow") else { return }
            installModifierMonitor()
        }
#endif
        .onExitCommand(perform: onClose)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Kalam onboarding")
    }

#if DEBUG
    private var debugResetButton: some View {
        Button {
            controller.resetAllOnboardingState()
        } label: {
            Text("Reset (Option+Click)")
                .font(SettingsFont.mono(9))
                .underline()
                // Sits on the light card ground now (Option B) — use the card
                // muted ink, not the retired rail-silver.
                .foregroundStyle(OnboardingDeckTokens.ink3)
        }
        .buttonStyle(.plain)
        .opacity(isOptionKeyPressed ? 0.75 : 0)
        .allowsHitTesting(isOptionKeyPressed)
        .accessibilityHidden(!isOptionKeyPressed)
        .animation(.easeInOut, value: isOptionKeyPressed)
    }

    private func installModifierMonitor() {
        isOptionKeyPressed = NSEvent.modifierFlags.contains(.option)
        guard modifierMonitor == nil else { return }
        modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            let isPressed = event.modifierFlags.contains(.option)
            if isPressed != isOptionKeyPressed {
                isOptionKeyPressed = isPressed
            }
            return event
        }
    }

    private func removeModifierMonitor() {
        if let monitor = modifierMonitor {
            NSEvent.removeMonitor(monitor)
            modifierMonitor = nil
        }
        isOptionKeyPressed = false
    }
#endif

    private func advanceRoute() {
        setRoute(routeAfterAdvance(from: route, snapshot: controller.snapshot, reviewingFromReady: reviewingStep))
        focusHeading()
    }

    private func goBack() {
        // Back skips satisfied gates (2026-08-22): the forward router holds
        // the model card open for first-run acknowledgment, so returning to
        // the naive predecessor would snapshot-advance straight back here.
        let destination = routeAfterBack(from: route, snapshot: controller.snapshot, reviewingFromReady: reviewingStep)
        setRoute(destination, reviewing: route == .ready)
        focusHeading()
    }

    private func setRoute(_ destination: OnboardingDeckRoute, reviewing: Bool = false) {
        if route == .microphoneSelection && destination != route {
            controller.microphoneCheck.stop()
        }
        reviewingStep = reviewing
        route = destination
    }

    private func focusHeading() {
        headingFocused = true
    }
}

/// Transparent AppKit strip along the deck's top edge that makes the window
/// draggable by its "titlebar" region — the conventional affordance the deck
/// keeps even though the window is borderless and the traffic lights are
/// hidden. `performDrag` runs the system move loop, so dragging works even
/// with `isMovableByWindowBackground = false` (required by the Task 7 drag
/// tile, which needs mouse-downs in the content).
private struct WindowDragStrip: NSViewRepresentable {
    func makeNSView(context: Context) -> DragStripView {
        let view = DragStripView()
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        return view
    }

    func updateNSView(_ nsView: DragStripView, context: Context) {}

    final class DragStripView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }

        // The strip is invisible chrome: never the first responder, never
        // part of the accessibility tree (hidden at the SwiftUI layer too).
        override var acceptsFirstResponder: Bool { false }
        override func accessibilityIsIgnored() -> Bool { true }
    }
}
