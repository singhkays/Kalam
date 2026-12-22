import SwiftUI

struct CleanupPane: View {
    @Bindable var model: SettingsModel
    var onNavigateToEngine: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // K-55 auto-degrade banner removed 2026-10-02 (owner: unrequested
            // feature). Rejects fall back to raw silently; there is no
            // degraded mode and no banner.
            SettingsDiveHeader(
                kicker: "Cleanup",
                titlePrefix: "Messy in, ",
                titleItalic: "Clean out.",
                lede: lede
            )

            // Master
            VStack(spacing: 0) {
                SettingsCardHeader(title: "Master")
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Deterministic cleanup")
                            .font(SettingsType.styleRowTitle).compassTracking(SettingsType.trackRowTitle)
                        Text("Turns the whole cleanup pass on or off.")
                            .font(SettingsType.styleRowDetail)
                            .foregroundStyle(Color.kInk2)
                    }
                    Spacer()
                    PaperToggle(isOn: $model.cleanupEnabled)
                }
                .padding(SettingsLayout.diveRowPad)
                .rowTopEdge(first: true)
            }
            .settingsCard()
            .padding(.top, 18)

            // Smart cleanup (Hex)
            VStack(spacing: 0) {
                SettingsCardHeader(
                    title: "Smart cleanup (Hex)",
                    trailing: model.hexCleanupModelStatus.badgeTitle,
                    trailingColor: hexBadgeColor
                )
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Use Hex neural tagger (English)")
                            .font(SettingsType.styleRowTitle).compassTracking(SettingsType.trackRowTitle)
                        Text("Runs after backtracks and before lists/ITN on English text. Falls back automatically to deterministic rules.")
                            .font(SettingsType.styleRowDetail)
                            .foregroundStyle(Color.kInk2)
                    }
                    Spacer()
                    PaperToggle(
                        isOn: hexToggleBinding,
                        disabled: !model.cleanupEnabled || !model.hexCleanupModelStatus.isVerified
                    )
                }
                .padding(SettingsLayout.diveRowPad)
                .rowTopEdge(first: true)

                if !model.hexCleanupModelStatus.isVerified {
                    HStack(spacing: 10) {
                        Text(hexStatusDetail)
                            .font(SettingsType.styleRowDetail)
                            .foregroundStyle(hexStatusDetailColor)
                        Spacer()
                        if let onNavigateToEngine {
                            Button(hexNavigateTitle) {
                                onNavigateToEngine()
                            }
                            .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                            .accessibilityLabel("Open The Engine to set up Hex cleanup model")
                        }
                    }
                    .padding(SettingsLayout.diveRowPad)
                    .rowTopEdge(first: false)
                }
            }
            .settingsCard()
            .opacity(model.cleanupEnabled ? 1 : SettingsLayout.dimOpacity)
            .allowsHitTesting(model.cleanupEnabled)
            .padding(.top, 18)

            // Rules
            VStack(spacing: 0) {
                SettingsCardHeader(
                    title: "Rules",
                    trailing: model.cleanupEnabled ? "\(model.cleanupRulesOnCount) of 4" : "Skipped",
                    trailingColor: model.cleanupEnabled ? Color.kGreen : Color.kInk3
                )
                ruleRow("Remove filler words", $model.removeFillers, first: true)
                if model.cleanupEnabled && model.removeFillers {
                    sampleWell(
                        messy: "So um I think we should ship it",
                        strike: "um",
                        clean: "So I think we should ship it"
                    )
                }
                ruleRow("Handle backtracks", $model.handleBacktracks)
                if model.cleanupEnabled && model.handleBacktracks {
                    sampleWell(
                        messy: "send this now scratch that send it tomorrow",
                        strike: "scratch that",
                        clean: "send it tomorrow"
                    )
                }
                ruleRow("Format spoken numbered lists", $model.formatLists)
                if model.cleanupEnabled && model.formatLists {
                    sampleWell(
                        messy: "one buy milk, two call Sam",
                        strike: "two call Sam",
                        clean: "1. Buy milk / 2. Call Sam"
                    )
                }
                ruleRow("Normalize punctuation and spacing", $model.normalizePunctuation)
            }
            .settingsCard()
            .opacity(model.cleanupEnabled ? 1 : SettingsLayout.dimOpacity)
            .allowsHitTesting(model.cleanupEnabled)
            .padding(.top, 18)

            // Grammar
            VStack(spacing: 0) {
                SettingsCardHeader(title: "Grammar pass")
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("How much to rewrite")
                            .font(SettingsType.styleRowTitle).compassTracking(SettingsType.trackRowTitle)
                        Text(grammarDetail)
                            .font(SettingsType.styleRowDetail)
                            .foregroundStyle(Color.kInk2)
                    }
                    Spacer()
                    PaperSegment(
                        selection: $model.grammarPass,
                        options: GrammarPass.allCases.map { ($0, $0.label) },
                        disabled: !model.cleanupEnabled
                    )
                }
                .padding(SettingsLayout.diveRowPad)
                .rowTopEdge(first: true)
            }
            .settingsCard()
            .opacity(model.cleanupEnabled ? 1 : SettingsLayout.dimOpacity)
            .padding(.top, 18)
        }
    }

    private var lede: String {
        model.cleanupEnabled
            ? "Fixed rules run on every transcript before it is typed; turn them off to type exactly what was heard."
            : "Cleanup is off, so Kalam types exactly what it heard. Turn the master on to use the rules below."
    }

    private var grammarDetail: String {
        guard model.cleanupEnabled else { return "Skipped while cleanup is off." }
        if model.hexCleanupEnabled && model.hexCleanupModelStatus.isVerified {
            return "Skipped while Hex smart cleanup is active (still used on fallback or non-English)."
        }
        return "Skipped past about 400 words."
    }

    private var hexToggleBinding: Binding<Bool> {
        Binding(
            get: { model.hexCleanupModelStatus.isVerified && model.hexCleanupEnabled },
            set: { model.hexCleanupEnabled = $0 }
        )
    }

    private var hexBadgeColor: Color {
        switch model.hexCleanupModelStatus {
        case .verified: Color.kGreen
        case .tampered: Color.kBad
        case .incomplete: Color.kWarn
        case .missing, .modelLibraryNotConfigured: Color.kInk3
        }
    }

    private var hexStatusDetailColor: Color {
        if case .tampered = model.hexCleanupModelStatus {
            return Color.kBad
        }
        return Color.kInk2
    }

    private var hexNavigateTitle: String {
        model.hexCleanupModelStatus == .incomplete ? "Verify in The Engine →" : "Set up in The Engine →"
    }

    private var hexStatusDetail: String {
        switch model.hexCleanupModelStatus {
        case .modelLibraryNotConfigured:
            return "Choose a models folder and install the optional ~30 MB model in The Engine."
        case .missing:
            return "Optional ~30 MB model not installed yet."
        case .incomplete:
            return "Model files found in your models folder — verify SHA-256 in The Engine."
        case .tampered(let reason):
            return reason
        case .verified:
            return ""
        }
    }

    private func ruleRow(_ title: String, _ binding: Binding<Bool>, first: Bool = false) -> some View {
        HStack {
            Text(title)
                .font(SettingsType.styleRowTitle).compassTracking(SettingsType.trackRowTitle)
            Spacer()
            PaperToggle(isOn: binding, disabled: !model.cleanupEnabled)
        }
        .padding(SettingsLayout.diveRowPad)
        .rowTopEdge(first: first)
    }

    private func sampleWell(messy: String, strike: String?, clean: String) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Messy input")
                    .font(SettingsType.styleSampleWellLabel)
                    .tracking(1.8)
                    .textCase(.uppercase)
                    .foregroundStyle(Color.kInk3)
                messyText(messy, strike: strike)
                    .font(SettingsFont.body(SettingsType.sampleWellBody))
                    .foregroundStyle(Color.kInk2)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 6) {
                Text("Clean output")
                    .font(SettingsType.styleSampleWellLabel)
                    .tracking(1.8)
                    .textCase(.uppercase)
                    .foregroundStyle(Color.kInk3)
                Text(clean)
                    .font(SettingsFont.body(SettingsType.sampleWellBody))
                    .foregroundStyle(Color.kInk)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(Color.kGreen.opacity(SettingsLayout.wellSplitOpacity))
                    .frame(width: 1)
            }
        }
        .background(Color.kPaper)
        .overlay(RoundedRectangle(cornerRadius: SettingsLayout.wellRadius).stroke(Color.kHair2))
        .cornerRadius(SettingsLayout.wellRadius)
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
    }

    /// Mockup `.ba p s`: struck span renders ink3 with a 2pt line at 45% ink.
    private func messyText(_ messy: String, strike: String?) -> Text {
        guard let strike, let range = messy.range(of: strike) else { return Text(messy) }
        let pre = String(messy[..<range.lowerBound])
        let mid = String(messy[range])
        let post = String(messy[range.upperBound...])
        return Text(pre)
            + Text(mid)
                .strikethrough(true, color: Color.kStrike)
                .foregroundStyle(Color.kInk3)
            + Text(post)
    }
}
