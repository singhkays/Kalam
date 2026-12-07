import SwiftUI

struct EnginePane: View {
    @Bindable var model: SettingsModel
    @State private var requestedAddModelVersion: ASRModelVersion?

    var body: some View {
            VStack(alignment: .leading, spacing: 0) {
            SettingsDiveHeader(
                kicker: "The engine",
                titlePrefix: "The engine ",
                titleItalic: "lives on your disk.",
                lede: model.setupStep.lede
            )

            EngineGetTheModelCard(model: model, requestedAddModelVersion: $requestedAddModelVersion)
                .padding(.top, 18)

            EngineActiveCard(model: model) { version in
                requestedAddModelVersion = version
            }
            .padding(.top, 18)

            VStack(alignment: .leading, spacing: 0) {
                SettingsCardHeader(title: "Why there is no auto download", showsWash: true)

                Text("Kalam is compiled without network entitlements, so you bring the model; the app never fetches one.")
                    .font(SettingsFont.body(12.5))
                    .foregroundStyle(Color.kInk2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 14)
            }
            .settingsCard()
            .padding(.top, 14)
        }
        // No rescan-on-appear: the body above already reads live state on
        // first render (populating the backing memo), and returning later
        // reuses it. An appear-time rescan would wipe the memo and force a
        // second full cold evaluation on every entry. Fresh disk truth comes
        // from Check again, folder change, and config notifications instead.
    }
}
