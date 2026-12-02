import CoreGraphics
import Foundation

/// Canonical states of the recording indicator lifecycle (K-48).
/// Raw values may be persisted; never rename a case's rawValue.
enum IndicatorState: String, Sendable {
    case listening
    case pausing
    case transcribing
    case held
    case blocked
}

/// Pure state model behind the recording indicator (K-48).
/// Deliberately AppKit-free and SwiftUI-free so it stays unit-testable;
/// views translate these values into pixels.
enum IndicatorStateModel {

    /// Canonical full-capsule width. DictationOverlayController.Metrics.overlayWidth consumes this.
    static let machinedFormWidth: CGFloat = 290

    /// Fallback law: held/blocked ALWAYS present in machined form regardless of
    /// style, because actionable states need the full surface. Transient states
    /// render compact for whisper only; machined is never compact.
    /// (The caret chip was removed 2026-09-12; it never used this surface.)
    static func usesCompactSurface(style: IndicatorStyle, state: IndicatorState) -> Bool {
        switch state {
        case .listening, .pausing, .transcribing:
            return style == .whisper
        case .held, .blocked:
            return false
        }
    }

    /// Pill width for compact surfaces: 200 listening/pausing, 150 transcribing.
    /// held/blocked keep the machined-form width even though they never render
    /// compact, so callers can size without branching on style first.
    static func compactWidth(state: IndicatorState) -> CGFloat {
        switch state {
        case .listening, .pausing: 200
        case .transcribing: 150
        case .held, .blocked: machinedFormWidth
        }
    }
}
