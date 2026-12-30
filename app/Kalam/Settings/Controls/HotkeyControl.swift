import AppKit
import SwiftUI

/// Preset menu (live catalogue) + Record shortcut… capture.
///
/// `showsNoneOption` (hotkey onboarding card UX): onboarding hides "Not specified" — the deck's
/// router requires a key before advancing, so a no-key choice there is a
/// dead end. Settings keeps it.
struct HotkeyControl: View {
    @Binding var hotkey: KeyChord?
    var showsNoneOption = true
    /// Rendering surface (hotkey onboarding card UX follow-up): `.compass` keeps the Settings
    /// tokens; `.deck` renders in OnboardingDeckTokens so the control belongs
    /// to the onboarding card's material language (Settings' kPanel/kHair are
    /// static LIGHT literals — imported onto the charcoal deck they read as
    /// white foreign chrome).
    var surface: Surface = .compass

    enum Surface { case compass, deck }

    private struct SurfacePalette {
        let chipBackground: Color
        let chipEdge: Color
        let restShadowOpacity: Double
        let chipInk: Color
        let chipMutedInk: Color
        let chipMutedInk2: Color
        let chipRadius: CGFloat
        let captureStrokeActive: Color
        let captureStrokeReject: Color
        let captureShadow: Color
        let badInk: Color

        static let compass = SurfacePalette(
            chipBackground: Color.kPanel,
            chipEdge: Color.kHair,
            restShadowOpacity: 0,
            chipInk: Color.kInk,
            chipMutedInk: Color.kInk3,
            chipMutedInk2: Color.kInk2,
            chipRadius: SettingsLayout.radiusButton,
            captureStrokeActive: Color.kGreen.opacity(0.45),
            captureStrokeReject: Color.kInk2,
            captureShadow: Color.kGreen.opacity(0.10),
            badInk: Color.kBad
        )

        static let deck = SurfacePalette(
            chipBackground: OnboardingDeckTokens.tile,
            chipEdge: OnboardingDeckTokens.controlEdge,
            restShadowOpacity: 0.05,
            chipInk: OnboardingDeckTokens.ink,
            chipMutedInk: OnboardingDeckTokens.ink3,
            chipMutedInk2: OnboardingDeckTokens.ink2,
            chipRadius: 7,
            captureStrokeActive: OnboardingDeckTokens.accent.opacity(0.5),
            captureStrokeReject: OnboardingDeckTokens.ink2,
            captureShadow: OnboardingDeckTokens.accent.opacity(0.12),
            badInk: OnboardingDeckTokens.bad
        )
    }

    private var palette: SurfacePalette { surface == .deck ? .deck : .compass }

    /// State split for depth: resting/hover = raised press target;
    /// capture = the recessed well on deck. Silhouette never changes.
    private var plateBackground: Color {
        guard surface == .deck, capturing else { return palette.chipBackground }
        return OnboardingDeckTokens.well
    }

    private var restingStroke: Color {
        hovering ? palette.chipInk.opacity(0.35) : palette.chipEdge
    }

    private var restingShadow: Color {
        Color.black.opacity(hovering ? 0.09 : palette.restShadowOpacity)
    }

    /// Inset lit edge along the top of the boxed control (Double-Bezel law).
    private var chipTopHighlight: some View {
        Rectangle()
            .fill(OnboardingDeckTokens.controlTopHighlight)
            .frame(height: 1)
            .frame(maxHeight: .infinity, alignment: .top)
            .allowsHitTesting(false)
    }

    @State private var capturing = false
    @State private var rejectFlash = false
    @State private var monitor: Any?
    @State private var captureWindow: NSWindow?
    @State private var capture = ShortcutCapture()
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // hotkey onboarding card UX final composition: ONE trigger template serves rest + capture.
        Group {
            if capturing {
                triggerBody(
                    content: {
                        Text("···")
                            .font(SettingsFont.mono(13))
                            .foregroundStyle(palette.chipInk)
                    },
                    stroke: rejectFlash ? palette.captureStrokeReject : palette.captureStrokeActive,
                    shadow: palette.captureShadow
                )
                if rejectFlash {
                    Text("That key cannot be used.")
                        .font(SettingsFont.mono(12))
                        .foregroundStyle(palette.badInk)
                }
            } else {
                Menu {
                    ForEach(HotkeyPreset.allCases.filter { $0 != .record && (showsNoneOption || $0 != .none) }) { preset in
                        Button {
                            apply(preset)
                        } label: {
                            HStack(spacing: 6) {
                                Text(preset.menuLabel)
                                    .font(preset.usesMonoLabel
                                          ? SettingsFont.mono(12.5)
                                          : SettingsFont.body(13))
                                if let hint = preset.plainNameHint {
                                    Text(hint)
                                        .font(SettingsFont.body(11.5))
                                        .foregroundStyle(.secondary)
                                }
                                if matches(preset) {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Record shortcut…") {
                        startCapture()
                    }
                } label: {
                    triggerBody(
                        content: {
                            Text(chipLabel)
                                .font(hotkey == nil
                                      ? SettingsFont.body(12.5).weight(.medium)
                                      : SettingsFont.mono(13))
                                .foregroundStyle(hotkey == nil ? palette.chipMutedInk : palette.chipInk)
                        },
                        stroke: restingStroke,
                        shadow: restingShadow
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel(Text("Dictation key, \(chipLabel)"))
                .accessibilityHint("Opens a menu of presets, or records a custom shortcut.")
            }
        }
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : SettingsLayout.hoverAnim, value: hovering)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if let captureWindow, note.object as? NSWindow === captureWindow { stopCapture(commit: nil) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            if let captureWindow, note.object as? NSWindow === captureWindow { stopCapture(commit: nil) }
        }
        .onDisappear { stopCapture(commit: nil) }
    }

    private func triggerBody<Content: View>(
        @ViewBuilder content: () -> Content,
        stroke: Color,
        shadow: Color
    ) -> some View {
        HStack(spacing: 8) {
            content()
            Spacer(minLength: 8)
            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hovering ? palette.chipInk : palette.chipMutedInk2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .frame(minWidth: 72, minHeight: 32)
        .background(plateBackground)
        .overlay(RoundedRectangle(cornerRadius: palette.chipRadius).stroke(stroke))
        .background(chipTopHighlight, alignment: .top)
        .cornerRadius(palette.chipRadius)
        .shadow(color: shadow, radius: hovering ? 3 : 2, y: hovering ? 2 : 1)
    }

    private var chipLabel: String {
        hotkey?.displayCompact ?? "Not specified"
    }

    private func matches(_ preset: HotkeyPreset) -> Bool {
        if preset == .none { return hotkey == nil }
        guard let hotkey else { return false }
        return hotkey.displayCompact == preset.menuLabel
    }

    private func apply(_ preset: HotkeyPreset) {
        hotkey = preset.makeChord()
    }

    private func startCapture() {
        guard let window = NSApp.keyWindow else { return }
        capturing = true
        rejectFlash = false
        removeMonitor()
        captureWindow = window
        capture = ShortcutCapture()
        monitor = NSEvent.addLocalMonitorForEvents(matching: ShortcutCapture.eventMask) { event in
            guard let captureWindow, captureWindow.isKeyWindow, event.window === captureWindow else { return event }
            switch capture.handle(event) {
            case .waiting: break
            case .cancel: stopCapture(commit: nil)
            case .commit(let chord): stopCapture(commit: chord)
            case .reject: flashReject()
            }
            return nil
        }
    }

    private func stopCapture(commit: KeyChord?) {
        removeMonitor()
        captureWindow = nil
        capturing = false
        rejectFlash = false
        if let commit {
            hotkey = commit
        }
    }

    private func flashReject() {
        rejectFlash = true
        Task {
            try? await Task.sleep(nanoseconds: SettingsLayout.rejectFlashNanos)
            await MainActor.run { rejectFlash = false }
        }
    }

    private func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}
