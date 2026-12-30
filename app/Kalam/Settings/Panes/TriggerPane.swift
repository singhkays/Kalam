import SwiftUI

struct TriggerPane: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsDiveHeader(
                kicker: "The trigger",
                titlePrefix: "One key, ",
                titleItalic: "two ways to press it.",
                lede: lede
            )

            // Key card
            VStack(spacing: 0) {
                SettingsCardHeader(title: "Key")

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Start recording with")
                            .font(SettingsType.styleRowTitle).compassTracking(SettingsType.trackRowTitle)
                        // Helper reserves no space once a key is set: an
                        // opacity-hidden line still centers the title against
                        // a two-line block and floats it above the chip.
                        if let error = model.hotkeyRegistrationError {
                            Text(error)
                                .font(SettingsType.styleRowDetail)
                                .foregroundStyle(Color.kInk2)
                        } else if model.hotkey == nil {
                            Text("Pick a preset or record a shortcut.")
                                .font(SettingsType.styleRowDetail)
                                .foregroundStyle(Color.kInk2)
                        }
                    }
                    Spacer()
                    HotkeyControl(hotkey: $model.hotkey)
                }
                .padding(SettingsLayout.diveRowPad)
                .rowTopEdge(first: true)
            }
            .settingsCard()
            .padding(.top, 18)

            // Modes as radio list (not a dropdown)
            VStack(spacing: 0) {
                SettingsCardHeader(title: "When you press it", showsWash: true)

                let lastIndex = ActivationMode.allCases.count - 1
                ForEach(Array(ActivationMode.allCases.enumerated()), id: \.element) { index, mode in
                    let on = model.activation == mode
                    // First row stands 8pt below the header in every state
                    // (mockup `.radiolist` 4 + `.rrow` 4): the header-cast wash
                    // then never abuts the ring, so both states read the same.
                    // Static air only — never selection-dependent.
                    modeRowButton(mode: mode, on: on, bottomMargin: index == 0 ? 4 : (index == lastIndex ? 6 : 4))
                        .padding(.top, index == 0 ? 8 : 0)
                }
            }
            .settingsCard()
            .padding(.top, 18)
        }
    }

    @ViewBuilder
    private func modeRowButton(mode: ActivationMode, on: Bool, bottomMargin: CGFloat) -> some View {
        Button {
            model.activation = mode
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(mode.title)
                        .font(SettingsType.styleRowTitle).compassTracking(SettingsType.trackRowTitle)
                        .foregroundStyle(Color.kInk)
                    Text(mode.detail)
                        .font(SettingsFont.body(11.5))
                        .foregroundStyle(Color.kInk2)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                if on {
                    Text("ON")
                        .font(SettingsFont.mono(10))
                        .tracking(0.8)
                        .foregroundStyle(Color.kGreen)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .background(on ? Color.kGreenT : Color.clear)
            // Green ring on the selected row — onboarding .opt.on grammar (F-10).
            // Inset from the card edge by the outer margins (mockup `.rrow`
            // grammar shared with the Engine Active list); the ring never
            // touches the card border.
            .overlay(
                RoundedRectangle(cornerRadius: SettingsLayout.radiusButton)
                    .stroke(on ? Color.kGreen : Color.clear)
            )
            .cornerRadius(SettingsLayout.radiusButton)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, bottomMargin)
    }

    private var lede: String {
        if model.hotkey == nil {
            return "Pick a preset or record a shortcut. Until then Kalam has nothing to start a recording."
        }
        return "The key that starts a recording, and how you press it decides when it stops."
    }
}
