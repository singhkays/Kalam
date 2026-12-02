import AppKit
import SwiftUI

// MARK: - Onboarding deck adaptive tokens (v3 adoption, Task 1)
//
// Deck-scoped semantic colors that resolve per appearance. The shared `Color.k*`
// tokens in SettingsTokens.swift are likewise adaptive since v1.7 (same
// NSColor-provider pattern, identical light values) and are also used by the
// settings UI — this file deliberately does NOT touch them.
//
// Light values follow the landing-page design language (Option B, 2026-08-21):
// the card IS the window ground (#FAFAF7, edge-to-edge) and the rail is the
// site's instrument-panel dark (#222220 — DictationEngine/CleanupDemo panels),
// i.e. dark means "the machine", never window chrome. Dark values come from
// the v3.2 Tokens table (Obsidian Studio — carried forward from the v3.0
// handoff §2): charcoal card fills the window, rail stays #1F1F1C.
//
// Contrast targets (from the v3.2 Tokens table): dark body #D5D3C8 on card #181816,
// rail labels #52B788 (~6.5:1 on #222220), muted silver #8E8B82.

enum OnboardingDeckTokens {
    // MARK: Surfaces
    /// Card surface — warm cream / charcoal slate.
    static let card = Color.kPaper
    /// Control wells & tiles inside the card — white / dark matte slate.
    static let tile = Color.kPanel
    /// Inset wells (callout neutral background, footer bar).
    static let well = Color.kWell
    /// Card footer bar.
    /// Dark 2026-08-22: dissolved into card ground (#181816); light keeps #F4F3EE.
    static let footer = Color.adaptive(light: "F4F3EE", dark: "181816")

    // MARK: Inks
    static let ink = Color.kInk
    static let ink2 = Color.kInk2
    static let ink3 = Color.kInk3

    // MARK: Hairlines
    static let hair = Color.kHair
    static let hair2 = Color.kHair2

    // MARK: Accent
    /// Forest green / luminous emerald.
    static let accent = Color.kGreen
    /// Accent soft background (chips, selected rows).
    static let accentSoft = Color.kGreen.opacity(0.10)
    /// Accent for dark-shell surfaces (rail ticks/labels).
    static let accentOnShell = Color(hex: "52B788")
    /// Broken-gate tints for the rail specifically — bright variants that hold
    /// contrast on the dark instrument band in either appearance.
    static let railWarn = Color(hex: "E5A54B")
    static let railBad = Color(hex: "FB7185")

    // MARK: Status
    static let warn = Color.kWarn
    static let warnSoft = Color.kWarnSoft
    static let bad = Color.kBad
    static let badSoft = Color.kBadSoft

    // MARK: Rail inks (on the dark instrument band)
    static let shell2 = Color.adaptive(light: "222220", dark: "131311")
    static let shellInk = Color.adaptive(light: "F3EFE7", dark: "F5F4EE")
    static let shellInk3 = Color(hex: "8E8B82")

    // MARK: Control chrome
    /// Boxed-control recipe (hotkey onboarding card UX): tile/well core + defined edge + inset
    /// top highlight + whisper rest shadow.
    static let controlEdge = Color.adaptive(light: "D8D5CC", dark: "383833")
    /// Lit top edge: a white sheen reads on charcoal; an ink crease on cream.
    static let controlTopHighlight = Color.adaptive(light: "3D3C38", dark: "FFFFFF").opacity(0.06)
    /// Whisper rest shadow under boxed controls (settings v1.2 visual alignment rest-shadow scale).
    static let controlRestShadow = Color.black.opacity(0.05)
}
