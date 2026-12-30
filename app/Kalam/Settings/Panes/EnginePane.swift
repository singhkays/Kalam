import AppKit
import SwiftUI

struct EnginePane: View {
    @Bindable var model: SettingsModel
    var onNavigateToCleanup: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsDiveHeader(
                kicker: "The engine",
                titlePrefix: "The engine ",
                titleItalic: "lives on your disk.",
                lede: model.setupStep.lede
            )

            if !model.activeInstalledVersions.isEmpty {
                EngineActiveCard(model: model)
                    .padding(.top, 18)

                if model.activeSelection == .ultra {
                    languageCard.padding(.top, 14)
                }

                EngineModelFolderCard(model: model)
                    .padding(.top, 14)

                EngineHexCleanupCard(model: model, onNavigateToCleanup: onNavigateToCleanup)
                    .padding(.top, 14)
            } else {
                EngineGetTheModelCard(model: model)
                    .padding(.top, 18)

                EngineHexCleanupCard(model: model, onNavigateToCleanup: onNavigateToCleanup)
                    .padding(.top, 14)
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

    private var languageCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsCardHeader(title: "Dictation languages")
            Menu {
                Button("All languages (Auto)") { model.ultraLanguages = [] }
                Divider()
                ForEach(ASRModelVersion.ultraSupportedLanguages, id: \.self) { language in
                    Toggle(language, isOn: Binding(
                        get: { model.ultraLanguages.contains(language) },
                        set: { selected in
                            if selected { model.ultraLanguages.insert(language) }
                            else { model.ultraLanguages.remove(language) }
                        }
                    ))
                }
            } label: {
                Text(model.ultraLanguages.isEmpty ? "All languages (Auto)" :
                     model.ultraLanguages.sorted().joined(separator: ", "))
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel("Dictation languages")
            .padding(.horizontal, 18)
            Text("Choose languages to filter out other alphabets after transcription. Latin letters and numbers always stay. If filtering leaves only punctuation, Kalam skips the paste. Languages that share an alphabet stay together.")
                .font(SettingsFont.body(12.5))
                .foregroundStyle(Color.kInk2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 18)
                .padding(.bottom, 14)
        }
        .settingsCard()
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
        var parts = ["\(count) \(count == 1 ? "model" : "models") on disk"]
        if model.hexCleanupModelStatus.isVerified {
            parts.append("Hex cleanup")
        }
        if model.hasConfirmedHFCLIInstall {
            parts.append("tool confirmed")
        }
        return parts.joined(separator: " · ")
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

// MARK: - Optional Hex smart cleanup model card

struct EngineHexCleanupCard: View {
    @Bindable var model: SettingsModel
    var onNavigateToCleanup: (() -> Void)? = nil

    @State private var isInstallDrawerOpen = false
    @State private var copiedCommand = false
    @State private var verifying = false
    @State private var revealFailed = false

    // MARK: - Pure state helpers (unit-tested)

    static func installActionTitle(
        for status: HexCleanupModelSupport.HexCleanupModelStatus,
        isExpanded: Bool
    ) -> String? {
        switch status {
        case .modelLibraryNotConfigured, .missing, .incomplete:
            return isExpanded ? "Close" : "Install…"
        case .tampered:
            return isExpanded ? "Close" : "Reinstall…"
        case .needsVerification, .verified:
            return nil
        }
    }

    static func showsVerifyAction(
        for status: HexCleanupModelSupport.HexCleanupModelStatus
    ) -> Bool {
        switch status {
        case .needsVerification, .incomplete, .tampered:
            return true
        case .modelLibraryNotConfigured, .missing, .verified:
            return false
        }
    }

    var body: some View {
        let status = model.hexCleanupModelStatus
        let canShowDrawer = !status.isVerified && status != .modelLibraryNotConfigured

        VStack(spacing: 0) {
            SettingsCardHeader(
                title: "Smart cleanup model",
                trailing: status.badgeTitle,
                trailingColor: badgeColor(for: status),
                showsWash: true
            )

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Hex CleanupTaggerV3")
                        .font(SettingsType.styleRowTitle)
                        .compassTracking(SettingsType.trackRowTitle)
                        .foregroundStyle(Color.kInk)

                    Text(detailText(for: status))
                        .font(SettingsType.styleRowDetail)
                        .foregroundStyle(detailColor(for: status))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                trailingControls(for: status)
            }
            .padding(SettingsLayout.diveRowPad)
            .rowTopEdge(first: true)

            if isInstallDrawerOpen && canShowDrawer {
                installDrawer
            }
        }
        .settingsCard(continuous: true)
        .onChange(of: model.hexCleanupModelStatus) { _, newStatus in
            if newStatus.isVerified {
                isInstallDrawerOpen = false
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func trailingControls(for status: HexCleanupModelSupport.HexCleanupModelStatus) -> some View {
        switch status {
        case .modelLibraryNotConfigured:
            Button("Install…") {}
                .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                .disabled(true)
                .accessibilityLabel("Choose a model folder above before installing Hex cleanup model")

        case .missing:
            if let title = Self.installActionTitle(for: status, isExpanded: isInstallDrawerOpen) {
                Button(title) {
                    isInstallDrawerOpen.toggle()
                    copiedCommand = false
                    revealFailed = false
                }
                .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                .accessibilityLabel(isInstallDrawerOpen ? "Close Hex install instructions" : "Install Hex cleanup model")
            }

        case .needsVerification, .incomplete, .tampered:
            HStack(spacing: 8) {
                if Self.showsVerifyAction(for: status) {
                    Button(verifying ? "Verifying…" : "Verify") {
                        runVerify()
                    }
                    .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                    .disabled(verifying)
                    .accessibilityLabel("Verify Hex cleanup model checksum")
                }

                if let title = Self.installActionTitle(for: status, isExpanded: isInstallDrawerOpen) {
                    Button(title) {
                        isInstallDrawerOpen.toggle()
                        copiedCommand = false
                        revealFailed = false
                    }
                    .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                    .accessibilityLabel(isInstallDrawerOpen ? "Close Hex install instructions" : "Install Hex cleanup model")
                }
            }

        case .verified:
            HStack(spacing: 8) {
                Text("VERIFIED")
                    .font(SettingsFont.mono(10))
                    .tracking(0.8)
                    .foregroundStyle(Color.kGreen)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.kGreenT)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color.kCardEdge, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityLabel("Verified")

                Button(verifying ? "Verifying…" : "Re-verify") {
                    runVerify()
                }
                .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                .disabled(verifying)
                .accessibilityLabel("Re-verify Hex cleanup model checksum")

                if let onNavigateToCleanup {
                    Button("Open Cleanup →") {
                        onNavigateToCleanup()
                    }
                    .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                    .accessibilityLabel("Open Cleanup settings")
                }
            }
        }
    }

    private var installDrawer: some View {
        let command = model.hexCleanupInstallCommand
        return VStack(alignment: .leading, spacing: 0) {
            Divider().background(Color.kHair2)

            VStack(alignment: .leading, spacing: 0) {
                Text("Downloads CleanupTaggerV3 (~30 MB) into \(EngineCardSupport.displayPath(for: model.modelFolder))/cleanup-v3 and verifies its pinned SHA-256.")
                    .font(SettingsType.styleRowDetail)
                    .foregroundStyle(Color.kInk2)
                    .fixedSize(horizontal: false, vertical: true)

                EngineCommandWell(command: command, background: Color.kPanel)
                    .padding(.top, 8)

                HStack(spacing: 8) {
                    Button(copiedCommand ? "Copied ✓" : "Copy install command") {
                        EngineCardSupport.copyToPasteboard(command)
                        copiedCommand = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2))
                            copiedCommand = false
                        }
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .frame(minHeight: 34)
                    .accessibilityLabel("Copy Hex install command")

                    Button("Reveal in Finder") {
                        revealFolder()
                    }
                    .buttonStyle(SettingsSecondaryButtonStyle())
                    .accessibilityLabel("Reveal model folder in Finder")

                    Button(verifying ? "Verifying…" : "Check & verify") {
                        runVerify()
                    }
                    .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                    .disabled(verifying)
                    .accessibilityLabel("Check disk and verify Hex cleanup model checksum")
                }
                .padding(.top, 8)

                EngineRevealFallbackHint(isVisible: revealFailed)
                    .padding(.top, 6)
            }
            .padding(SettingsLayout.diveRowPad)
        }
    }

    private func badgeColor(for status: HexCleanupModelSupport.HexCleanupModelStatus) -> Color {
        switch status {
        case .verified: Color.kGreen
        case .tampered: Color.kBad
        case .needsVerification, .incomplete: Color.kWarn
        case .missing, .modelLibraryNotConfigured: Color.kInk3
        }
    }

    private func detailColor(for status: HexCleanupModelSupport.HexCleanupModelStatus) -> Color {
        if case .tampered = status {
            return Color.kBad
        }
        return Color.kInk2
    }

    private func detailText(for status: HexCleanupModelSupport.HexCleanupModelStatus) -> String {
        switch status {
        case .modelLibraryNotConfigured:
            return "Optional ~30 MB English neural cleanup · Choose a model folder above first."
        case .missing:
            return "Optional ~30 MB · English · Runs locally on CPU · Installs into cleanup-v3/"
        case .needsVerification, .incomplete:
            return "Files found in cleanup-v3/ — click Verify to confirm upstream SHA-256."
        case .tampered(let reason):
            return reason
        case .verified:
            return "Upstream SHA-256 verified · Runs locally on CPU."
        }
    }

    private func runVerify() {
        guard !verifying else { return }
        verifying = true
        Task {
            await model.verifyHexCleanupModel()
            verifying = false
        }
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
