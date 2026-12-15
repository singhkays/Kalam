import AppKit
import SwiftUI

struct EnginePane: View {
    @Bindable var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsDiveHeader(
                kicker: "The engine",
                titlePrefix: "The engine ",
                titleItalic: "lives on your disk.",
                lede: model.setupStep.lede
            )

            if model.setupStep.activeStep == .done {
                EngineActiveCard(model: model)
                    .padding(.top, 18)

                EngineModelFolderCard(model: model)
                    .padding(.top, 14)
            } else {
                EngineGetTheModelCard(model: model)
                    .padding(.top, 18)

                EngineActiveCard(model: model)
                    .padding(.top, 18)
            }

            whyCard
                .padding(.top, 14)
        }
        // No rescan-on-appear: the body above already reads live state on
        // first render (populating the backing memo), and returning later
        // reuses it. An appear-time rescan would wipe the memo and force a
        // second full cold evaluation on every entry. Fresh disk truth comes
        // from Check again, folder change, and config notifications instead.
    }

    private var whyCard: some View {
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
    }
}

// MARK: - Compact post-install folder card

struct EngineModelFolderCard: View {
    @Bindable var model: SettingsModel
    @State private var revealFailed = false

    var body: some View {
        VStack(spacing: 0) {
            SettingsCardHeader(title: "Model folder", trailing: "Verified", trailingColor: Color.kGreen)

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(EngineCardSupport.displayPath(for: model.modelFolder))
                        .font(SettingsType.styleRowTitle)
                        .compassTracking(SettingsType.trackRowTitle)
                        .foregroundStyle(Color.kInk)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(detailLine)
                        .font(SettingsType.styleRowDetail)
                        .foregroundStyle(Color.kInk2)

                    EngineRevealFallbackHint(isVisible: revealFailed)
                }

                Spacer()

                HStack(spacing: 8) {
                    Button("Open") {
                        revealFolder()
                    }
                    .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                    .accessibilityLabel("Open model folder in Finder")

                    Button("Change") {
                        Task { await model.chooseModelFolder() }
                    }
                    .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                    .accessibilityLabel("Change model folder")
                }
            }
            .padding(SettingsLayout.diveRowPad)
            .rowTopEdge(first: true)
        }
        .settingsCard(continuous: true)
        .accessibilityElement(children: .contain)
    }

    private var detailLine: String {
        let count = model.activeInstalledVersions.count
        let countText = "\(count) \(count == 1 ? "model" : "models") on disk"
        return model.hasConfirmedHFCLIInstall ? "\(countText) · tool confirmed" : countText
    }

    private func revealFolder() {
        if EngineCardSupport.revealInFinder(model.modelFolder) {
            revealFailed = false
        } else {
            revealFailed = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                revealFailed = false
            }
        }
    }
}

// MARK: - Shared Engine card helpers

enum EngineCardSupport {
    static func displayPath(for url: URL) -> String {
        let home = NSHomeDirectory()
        let path = url.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    static func copyToPasteboard(_ string: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(string, forType: .string)
    }

    /// Reveal holding the same security-scoped access the availability check
    /// uses (`ModelsConfiguration.withSecurityScopedAccess`). Opening a
    /// manually-picked folder without it strands the user on a raw system
    /// permission dialog. If access genuinely cannot be obtained, stay inside
    /// our UI — quiet inline hint + path on the clipboard.
    @MainActor
    @discardableResult
    static func revealInFinder(_ url: URL) -> Bool {
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started { url.stopAccessingSecurityScopedResource() }
        }
        if NSWorkspace.shared.open(url) {
            return true
        }
        copyToPasteboard(url.path)
        return false
    }
}

struct EngineCommandWell: View {
    let command: String
    var background: Color = Color.kPaper

    var body: some View {
        Text(command)
            .font(SettingsType.stylePathMono)
            .foregroundStyle(Color.kInk)
            .lineSpacing(11 * 0.55)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 10)
            .padding(.horizontal, 11)
            .background(background)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.kHair2, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .textSelection(.enabled)
            .accessibilityLabel(command)
    }
}

struct EngineLanguagesDisclosure: View {
    let languages: [String]
    @Binding var isExpanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                    Text("All \(languages.count) languages")
                        .font(SettingsFont.mono(11, weight: 600))
                }
                .foregroundStyle(Color.kInk3)
                .padding(.vertical, 2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                isExpanded
                    ? "All \(languages.count) languages, expanded"
                    : "All \(languages.count) languages, collapsed"
            )

            if isExpanded {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 80), spacing: 6)], spacing: 6) {
                    ForEach(languages, id: \.self) { language in
                        Text(language)
                            .font(SettingsFont.mono(10.5))
                            .foregroundStyle(Color.kInk2)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity)
                            .background(Color.kWell)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(Color.kHair, lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .accessibilityLabel(language)
                    }
                }
                .padding(.top, 8)
            }
        }
    }
}

struct EngineRevealFallbackHint: View {
    let isVisible: Bool

    var body: some View {
        if isVisible {
            Text("Finder couldn't open this folder — its path is on the clipboard.")
                .font(SettingsFont.body(11))
                .foregroundStyle(Color.kInk3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

#if DEBUG
#Preview("EnginePane — Verified single") {
    EnginePane(model: SettingsModel(store: InMemorySettingsStore.fixtureSetupVerifiedSingle()))
        .padding(24)
        .background(Color.kPaper)
        .frame(width: 640)
}

#Preview("EnginePane — Verified multi") {
    EnginePane(model: SettingsModel(store: InMemorySettingsStore.fixtureSetupVerifiedMulti()))
        .padding(24)
        .background(Color.kPaper)
        .frame(width: 640)
}

#Preview("EnginePane — First run") {
    EnginePane(model: SettingsModel(store: InMemorySettingsStore.fixtureSetupMissingDefault()))
        .padding(24)
        .background(Color.kPaper)
        .frame(width: 640)
}
#endif
