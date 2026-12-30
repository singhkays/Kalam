import AppKit
import Foundation

/// What the indicator surfaces render for the current overlay state. The
/// controller publishes once per transition and on waveform/timer ticks; the
/// SwiftUI parity surfaces read only this. No SwiftUI imports — AppKit appears
/// solely as NSImage for the target-app icon (plan §5.3 amendment).
@MainActor
final class IndicatorPresentationState: ObservableObject {

    struct Presentation {
        var message: String = ""
        var primaryActionTitle: String?
        var secondaryActionTitle: String?
        var primaryActionAccessibilityLabel: String?
        var secondaryActionAccessibilityLabel: String?
        var primaryAction: (() -> Void)?
        var secondaryAction: (() -> Void)?
        var targetAppName: String = ""
        var targetAppIcon: NSImage?
        var isStarting = false
        var isRecording: Bool = false
        /// Canonical K-48 state behind the overlay state; nil for the transient
        /// info/error forms (they always render the deck per the fallback law).
        var canonicalState: IndicatorState?

        static var idle: Presentation { Presentation() }

        var showsTranscribingLabel: Bool { message.hasPrefix("Transcribing") }
    }

    struct Session {
        var style: IndicatorStyle = .machined
        var reduceMotion: Bool = false
    }

    /// Monotonic counter: exactly one bump per publish. The probe asserts this
    /// and SwiftUI reads it for debug tracing.
    @Published private(set) var revision = 0
    @Published private(set) var presentation = Presentation()
    @Published private(set) var session = Session()
    @Published private(set) var elapsed = "00:00"
    @Published private(set) var isVisible = false
    @Published private(set) var isAnimating = false
    let waveform = IndicatorWaveformState()

    func publish(presentation: Presentation, session: Session) {
        if presentation.isStarting { elapsed = "00:00" }
        self.presentation = presentation
        self.session = session
        self.isVisible = true
        self.isAnimating = true
        revision += 1
    }

    func publishElapsed(_ text: String) {
        elapsed = text
    }

    /// Stops live frame-driven animations (such as `TimelineView`) during a
    /// hide fade-out without wiping the visible presentation text mid-fade.
    func pauseAnimations() {
        guard isAnimating else { return }
        isAnimating = false
    }

    /// Returns the indicator to `.idle` and unmounts animated SwiftUI surfaces
    /// once the overlay window is ordered out. Idempotent so repeated `hide()`
    /// calls do not spuriously bump `revision`.
    func resetToIdle() {
        guard isVisible
                || isAnimating
                || presentation.canonicalState != nil
                || presentation.isRecording
                || !presentation.message.isEmpty
                || elapsed != "00:00" else {
            return
        }
        presentation = .idle
        isVisible = false
        isAnimating = false
        elapsed = "00:00"
        waveform.reset()
        revision += 1
    }
}

/// Waveform + glyph live-data, split from the presentation so the 30Hz tick
/// invalidates only the bars/glyph views, never the whole surface tree
/// (plan §6.4/§9).
@MainActor
final class IndicatorWaveformState: ObservableObject {
    @Published private(set) var envelope = IndicatorWaveformMath.Envelope()
    @Published private(set) var glyph = IndicatorWaveformMath.GlyphEnvelope()

    func ingest(samples: [Float], active: Bool, adaptCeiling: Bool = true) {
        IndicatorWaveformMath.ingest(samples: samples, active: active, adaptCeiling: adaptCeiling, into: &envelope)
    }

    func ingestGlyph(samples: [Float], adaptCeiling: Bool = true) {
        glyph.ingest(samples, adaptCeiling: adaptCeiling)
    }

    func reset() {
        IndicatorWaveformMath.reset(&envelope)
        glyph = IndicatorWaveformMath.GlyphEnvelope()
    }
}