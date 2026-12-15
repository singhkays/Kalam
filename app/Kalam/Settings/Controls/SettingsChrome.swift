import SwiftUI

// MARK: - Shared Settings Chrome & Display Helpers

struct SettingsTopBar<Leading: View>: View {
    var privacyLine: PrivacyLine
    var wordmarkLeadingPadding: CGFloat = 0
    @ViewBuilder var leading: () -> Leading

    var body: some View {
        HStack(spacing: 12) {
            leading()

            Text("Kalam")
                .font(SettingsType.styleBarWordmark)
                .compassTracking(SettingsType.trackBarWordmark)
                .foregroundStyle(Color.kInk)
                .padding(.leading, wordmarkLeadingPadding)

            Spacer()
            PrivacyPill(line: privacyLine)
        }
        .padding(.horizontal, 18)
        .frame(height: SettingsLayout.bar)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.kBarHair).frame(height: 1)
        }
    }
}

struct SettingsDiveHeader: View {
    var kicker: String
    var titlePrefix: String
    var titleItalic: String
    var lede: String
    var kickerIsHeader: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(kicker)
                .font(SettingsType.styleDiveKicker)
                .compassTracking(SettingsType.trackDiveKicker)
                .textCase(.uppercase)
                .foregroundStyle(Color.kGreen)
                .accessibilityAddTraits(kickerIsHeader ? .isHeader : [])

            (
                Text(titlePrefix)
                    .font(SettingsType.styleDiveDisplay)
                    .compassTracking(SettingsType.trackDiveDisplay)
                    .foregroundStyle(Color.kInk)
                    + Text(titleItalic)
                        .font(SettingsType.styleDiveDisplayItalic)
                        .compassTracking(SettingsType.trackDiveDisplay)
                        .foregroundStyle(Color.kInk2)
            )
            .padding(.top, 9)

            Text(lede)
                .font(SettingsType.styleLede)
                .foregroundStyle(Color.kInk2)
                .padding(.top, 10)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct SettingsCardHeader: View {
    var title: String
    var trailing: String? = nil
    var trailingColor: Color = Color.kGreen
    var showsWash: Bool = false

    var body: some View {
        HStack {
            Text(title)
                .font(SettingsType.styleCardHeaderLabel)
                .compassTracking(SettingsType.trackCardHeaderLabel)
                .textCase(.uppercase)
                .foregroundStyle(Color.kInk3)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(SettingsType.styleCardHeaderState)
                    .compassTracking(SettingsType.trackMonoState)
                    .textCase(.uppercase)
                    .foregroundStyle(trailingColor)
            }
        }
        .padding(SettingsLayout.diveCardHeaderPad)
        .overlay(alignment: .bottom) {
            if showsWash {
                HeaderWash()
            }
        }
    }
}

extension View {
    func settingsCard(continuous: Bool = false) -> some View {
        let shape = RoundedRectangle(
            cornerRadius: SettingsLayout.cardRadius,
            style: continuous ? .continuous : .circular
        )
        return self
            .background(Color.kPanel, in: shape)
            .overlay(shape.stroke(Color.kHair, lineWidth: 1))
            .clipShape(shape)
    }
}

struct SettingsPrimaryButtonStyle: ButtonStyle {
    var disabled: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(SettingsFont.body(12.5))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 13)
            .padding(.vertical, 6)
            .background(Color.kGreen)
            .overlay(RoundedRectangle(cornerRadius: SettingsLayout.radiusButton).stroke(Color.kGreenD))
            .cornerRadius(SettingsLayout.radiusButton)
            .opacity(disabled ? SettingsLayout.disabledPrimaryOpacity : (configuration.isPressed ? 0.9 : 1))
    }
}

struct SettingsSecondaryButtonStyle: ButtonStyle {
    var compact: Bool = false
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(SettingsFont.body(compact ? 11.5 : 12.5))
            .foregroundStyle(Color.kInk)
            .padding(.horizontal, compact ? 10 : 13)
            .padding(.vertical, compact ? 4 : 6)
            .background(configuration.isPressed || hovering ? Color.kWell : Color.kPanel)
            .overlay(RoundedRectangle(cornerRadius: SettingsLayout.radiusButton).stroke(Color.kHair))
            .cornerRadius(SettingsLayout.radiusButton)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .onHover { hovering = $0 }
    }
}

extension ASRModelVersion {
    var shortTitle: String {
        switch self {
        case .v2: return "Parakeet TDT v2"
        case .ultra: return "Parakeet Ultra"
        case .tdtCtc110m: return "Parakeet TDT-CTC 110M"
        case .cohere2Nano: return "Cohere Transcribe 2.0 Nano"
        }
    }

    var mapShortName: String {
        switch self {
        case .v2: return "Parakeet v2"
        case .ultra: return "Parakeet Ultra"
        case .tdtCtc110m: return "Parakeet 110m"
        case .cohere2Nano: return "Cohere 2.0 Nano"
        }
    }

    var compactBadge: String {
        switch self {
        case .v2: return "v2"
        case .ultra: return "Ultra"
        case .tdtCtc110m: return "110M"
        case .cohere2Nano: return "Nano"
        }
    }

    var pickerLabel: String {
        switch self {
        case .v2: return "English only (default)"
        case .ultra: return "25 European languages"
        case .tdtCtc110m: return "English, smaller download"
        case .cohere2Nano: return "14 global languages (auto-detect)"
        }
    }

    var activeKindLabel: String {
        switch self {
        case .v2: return "English-only"
        case .ultra: return "Multilingual · 25 European languages"
        case .tdtCtc110m: return "Lightweight"
        case .cohere2Nano: return "Multilingual · 14 global languages"
        }
    }
}
