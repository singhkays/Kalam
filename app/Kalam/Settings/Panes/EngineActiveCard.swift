import SwiftUI

struct EngineActiveCard: View {
    @Bindable var model: SettingsModel

    @State private var expandedInstallVersion: ASRModelVersion?
    @State private var showAllLanguages = false
    @State private var showHFToolHelp = false
    @State private var copiedDownloadCommand = false
    @State private var copiedInstallCommand = false
    @State private var revealFailed = false

    var body: some View {
        let rows = model.activeModelRows
        let isUnified = Self.isUnifiedModelsMode(rows: rows)
        let status = Self.headerStatus(for: rows)
        let activeTitle = rows.first(where: { $0.status == .active })?.version.shortTitle ?? "your active model"

        VStack(spacing: 0) {
            SettingsCardHeader(
                title: Self.cardTitle(for: rows),
                trailing: status.label,
                trailingColor: status.color,
                showsWash: isUnified
            )

            if isUnified {
                VStack(spacing: 6) {
                    ForEach(rows) { row in
                        peerModelRow(row, activeTitle: activeTitle)
                    }
                }
                .padding(EdgeInsets(top: 6, leading: 10, bottom: 8, trailing: 10))

                if rows.contains(where: { $0.version == .ultra && $0.status == .active }) {
                    ultraChunkingOption
                }
                if rows.contains(where: { $0.status == .active }) {
                    integrityRow
                }
            } else {
                let present = rows.filter { $0.status != .missing }
                if present.isEmpty {
                    emptyRow
                } else {
                    VStack(spacing: 6) {
                        ForEach(present) { row in
                            incompleteSetupStatusRow(row)
                        }
                    }
                    .padding(EdgeInsets(top: 6, leading: 10, bottom: 8, trailing: 10))
                }
            }
        }
        .settingsCard(continuous: true)
        .onChange(of: model.activeInstalledVersions) { _, installed in
            if let open = expandedInstallVersion, installed.contains(open) {
                expandedInstallVersion = nil
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: - Pure state helpers (unit-tested)

    static func isUnifiedModelsMode(rows: [ActiveModelRow]) -> Bool {
        rows.contains { $0.status == .active || $0.status == .installed }
    }

    static func cardTitle(for rows: [ActiveModelRow]) -> String {
        isUnifiedModelsMode(rows: rows) ? "Models" : "Active model"
    }

    static func headerStatus(for rows: [ActiveModelRow]) -> (label: String, color: Color) {
        if isUnifiedModelsMode(rows: rows) {
            let installedCount = rows.filter { $0.status == .active || $0.status == .installed }.count
            if installedCount == rows.count {
                return ("All \(rows.count) on disk", Color.kGreen)
            }
            if installedCount == 1 {
                return ("1 of \(rows.count) on disk", Color.kGreen)
            }
            if let active = rows.first(where: { $0.status == .active }) {
                return ("\(active.version.compactBadge) active · \(installedCount) of \(rows.count)", Color.kGreen)
            }
            return ("\(installedCount) of \(rows.count) on disk", Color.kGreen)
        }

        let present = rows.filter { $0.status != .missing }
        if present.isEmpty {
            return ("Missing", Color.kBad)
        }
        if present.count == 1, let row = present.first {
            return ("\(row.version.compactBadge) · \(row.presentFiles) of \(row.totalFiles) files", Color.kWarn)
        }
        return ("Incomplete", Color.kWarn)
    }

    static func installActionTitle(for status: ActiveModelRow.Status, isExpanded: Bool) -> String? {
        switch status {
        case .missing:
            return isExpanded ? "Close" : "Install…"
        case .incomplete:
            return isExpanded ? "Close" : "Resume…"
        case .active, .installed:
            return nil
        }
    }

    // MARK: - Unified peer model rows

    private func peerModelRow(_ row: ActiveModelRow, activeTitle: String) -> some View {
        let canInstall = row.status == .missing || row.status == .incomplete
        let isDrawerOpen = canInstall && expandedInstallVersion == row.version

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.version.shortTitle)
                        .font(SettingsType.styleRowTitle)
                        .compassTracking(SettingsType.trackRowTitle)
                        .foregroundStyle(Color.kInk)

                    Text(peerDetail(row))
                        .font(SettingsType.styleRowDetail)
                        .foregroundStyle(Color.kInk2)

                    if row.status == .incomplete, !row.missingFiles.isEmpty {
                        Text("Missing files: \(row.missingFiles.joined(separator: ", "))")
                            .font(SettingsType.styleRowDetail)
                            .foregroundStyle(Color.kWarn)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer()

                peerTrailingControl(row, isDrawerOpen: isDrawerOpen)
            }
            .padding(EdgeInsets(top: 11, leading: 14, bottom: 11, trailing: 14))

            if isDrawerOpen {
                installDrawer(for: row, activeTitle: activeTitle)
            }
        }
        .background(peerBackground(for: row.status, isDrawerOpen: isDrawerOpen))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(peerStroke(for: row.status, isDrawerOpen: isDrawerOpen), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    @ViewBuilder
    private func peerTrailingControl(_ row: ActiveModelRow, isDrawerOpen: Bool) -> some View {
        switch row.status {
        case .active:
            Text("ACTIVE")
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
                .accessibilityLabel("Active")

        case .installed:
            Button("Use") {
                model.selectActiveModel(row.version)
            }
            .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
            .accessibilityLabel("Use \(row.version.shortTitle)")

        case .missing, .incomplete:
            let title = Self.installActionTitle(for: row.status, isExpanded: isDrawerOpen) ?? "Install…"
            Button(title) {
                toggleInstallDrawer(for: row.version)
            }
            .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
            .accessibilityLabel(
                isDrawerOpen
                    ? "Close install instructions for \(row.version.shortTitle)"
                    : "\(row.status == .incomplete ? "Resume" : "Install") \(row.version.shortTitle)"
            )
        }
    }

    private func toggleInstallDrawer(for version: ASRModelVersion) {
        expandedInstallVersion = expandedInstallVersion == version ? nil : version
        copiedDownloadCommand = false
        copiedInstallCommand = false
        showAllLanguages = false
        showHFToolHelp = false
        revealFailed = false
    }

    private func installDrawer(for row: ActiveModelRow, activeTitle: String) -> some View {
        let command = model.downloadCommand(for: row.version)
        return VStack(alignment: .leading, spacing: 0) {
            Divider().background(Color.kHair2)

            VStack(alignment: .leading, spacing: 0) {
                Text(
                    row.status == .incomplete
                        ? "Run the command again in Terminal — hf skips files already on disk."
                        : "Downloads into your selected folder alongside \(activeTitle)."
                )
                .font(SettingsType.styleRowDetail)
                .foregroundStyle(Color.kInk2)
                .fixedSize(horizontal: false, vertical: true)

                if let languages = row.version.supportedLanguages {
                    EngineLanguagesDisclosure(languages: languages, isExpanded: $showAllLanguages)
                        .padding(.top, 8)
                }

                EngineCommandWell(command: command, background: Color.kPanel)
                    .padding(.top, 8)

                HStack(spacing: 8) {
                    Button(copiedDownloadCommand ? "Copied ✓" : "Copy download command") {
                        copyCommand(command) { copiedDownloadCommand = $0 }
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .frame(minHeight: 34)
                    .accessibilityLabel("Copy download command for \(row.version.shortTitle)")

                    Button("Reveal in Finder") {
                        revealFolder()
                    }
                    .buttonStyle(SettingsSecondaryButtonStyle())
                    .accessibilityLabel("Reveal model folder in Finder")

                    Button("Check again") {
                        model.rescanEngine()
                    }
                    .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                    .accessibilityLabel("Check again")
                }
                .padding(.top, 8)

                EngineRevealFallbackHint(isVisible: revealFailed)
                    .padding(.top, 6)

                Button {
                    showHFToolHelp.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showHFToolHelp ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                        Text("Need the hf download tool?")
                            .font(SettingsFont.mono(11, weight: 600))
                    }
                    .foregroundStyle(Color.kInk3)
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
                .padding(.top, 10)
                .accessibilityLabel(showHFToolHelp ? "Hide hf download tool install command" : "Show hf download tool install command")

                if showHFToolHelp {
                    HStack(spacing: 10) {
                        Text(model.installCommand)
                            .font(SettingsType.stylePathMono)
                            .foregroundStyle(Color.kInk)
                            .textSelection(.enabled)
                        Spacer()
                        Button(copiedInstallCommand ? "Copied ✓" : "Copy") {
                            copyCommand(model.installCommand) { copiedInstallCommand = $0 }
                        }
                        .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                        .accessibilityLabel("Copy install command")
                    }
                    .padding(.vertical, 9)
                    .padding(.horizontal, 11)
                    .background(Color.kWell)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.kHair, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.top, 6)
                }

                Text("Re-run if interrupted — hf skips files already on disk.")
                    .font(SettingsFont.body(11))
                    .foregroundStyle(Color.kInk3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            }
            .padding(EdgeInsets(top: 10, leading: 14, bottom: 14, trailing: 14))
        }
    }

    private func peerBackground(for status: ActiveModelRow.Status, isDrawerOpen: Bool) -> Color {
        if status == .active { return Color.kGreenT }
        if isDrawerOpen { return Color.kPaper }
        if status == .incomplete { return Color.kWarnWash }
        return Color.clear
    }

    private func peerStroke(for status: ActiveModelRow.Status, isDrawerOpen: Bool) -> Color {
        if status == .active { return Color.kGreen }
        if isDrawerOpen { return Color.kHair }
        if status == .incomplete { return Color.kWarnWashEdge }
        if status == .installed { return Color.kHair2 }
        return Color.clear
    }

    private func peerDetail(_ row: ActiveModelRow) -> String {
        switch row.status {
        case .active, .installed:
            return "\(row.version.activeKindLabel) · \(row.presentFiles) of \(row.totalFiles) · \(row.version.modelSize)"
        case .incomplete:
            return "Incomplete · \(row.presentFiles) of \(row.totalFiles) files · \(row.version.modelSize)"
        case .missing:
            let files = row.totalFiles > 0 ? row.totalFiles : ModelSetupSupport.requiredModelFiles(for: row.version).count
            return "\(row.version.activeKindLabel) · \(files) files · \(row.version.modelSize)"
        }
    }

    // MARK: - Setup-mode rows (0 installed models)

    private var emptyRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("No model found")
                    .font(SettingsType.styleModelName)
                    .compassTracking(SettingsType.trackModelName)
                    .foregroundStyle(Color.kInk)
                Text("Choose a model folder or finish setup above.")
                    .font(SettingsType.styleRowDetail)
                    .foregroundStyle(Color.kInk2)
            }
            Spacer()
        }
        .padding(SettingsLayout.diveRowPad)
        .rowTopEdge(first: true)
    }

    private func incompleteSetupStatusRow(_ row: ActiveModelRow) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.version.shortTitle)
                    .font(SettingsType.styleRowTitle)
                    .compassTracking(SettingsType.trackRowTitle)
                    .foregroundStyle(Color.kInk)
                Text("\(row.presentFiles) of \(row.totalFiles) files · incomplete")
                    .font(SettingsType.styleRowDetail)
                    .foregroundStyle(Color.kInk2)
                if !row.missingFiles.isEmpty {
                    Text("Missing files: \(row.missingFiles.joined(separator: ", "))")
                        .font(SettingsType.styleRowDetail)
                        .foregroundStyle(Color.kInk2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
        }
        .padding(EdgeInsets(top: 13, leading: 16, bottom: 13, trailing: 16))
        .background(Color.kWarnWash)
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.kWarnWashEdge, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Active-model utility rows

    private var ultraChunkingOption: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("Alternate chunking")
                    .font(SettingsType.styleRowTitle)
                    .compassTracking(SettingsType.trackRowTitle)
                    .foregroundStyle(Color.kInk)
                Text("Checks alternate chunk boundaries on long dictation. Processing can take longer.")
                    .font(SettingsType.styleRowDetail)
                    .foregroundStyle(Color.kInk2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            PaperToggle(label: "Alternate chunking", isOn: $model.ultraAlternateChunking)
                .accessibilityLabel("Alternate chunking")
                .accessibilityHint("Checks alternate chunk boundaries on long dictation. Processing can take longer.")
        }
        .padding(SettingsLayout.diveRowPad)
        .rowTopEdge(first: false)
    }

    private var integrityRow: some View {
        let status = model.activeModelIntegrity
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Offline integrity")
                    .font(SettingsType.styleRowTitle)
                    .compassTracking(SettingsType.trackRowTitle)
                    .foregroundStyle(Color.kInk)
                Text(integritySubtitle(for: status))
                    .font(SettingsType.styleRowDetail)
                    .foregroundStyle(integritySubtitleColor(for: status))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            HStack(spacing: 8) {
                if case .unverifiedCustom = status {
                    Button("Trust local") {
                        Task { await model.trustCustomActiveModel() }
                    }
                    .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                    .disabled(model.isVerifyingModelIntegrity)
                    .accessibilityLabel("Trust custom local model")
                } else if case .tampered = status {
                    Button("Trust updated") {
                        Task { await model.trustCustomActiveModel() }
                    }
                    .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                    .disabled(model.isVerifyingModelIntegrity)
                    .accessibilityLabel("Trust updated model files")
                }
                Button(model.isVerifyingModelIntegrity ? "Verifying…" : "Verify integrity") {
                    Task { await model.verifyActiveModelIntegrity() }
                }
                .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                .disabled(model.isVerifyingModelIntegrity)
                .accessibilityLabel("Verify model integrity offline")
            }
        }
        .padding(SettingsLayout.diveRowPad)
        .rowTopEdge(first: false)
    }

    private func integritySubtitle(for status: ModelIntegrityStatus) -> String {
        switch status {
        case .unavailable:
            return "SHA-256 fingerprint checked offline on import or verification."
        case .verified(let provenance, let digest, let fileCount, _):
            let shortHash = String(digest.prefix(12))
            return "\(provenance.displayLabel) · \(fileCount) files · sha256:\(shortHash)"
        case .needsVerification:
            return "Verify integrity to update checks for this model."
        case .unverifiedCustom(let fileCount, _):
            return "Custom/unpinned local model (\(fileCount) files) — verify or trust to load."
        case .tampered(let reason, let paths):
            if paths.isEmpty {
                return reason
            }
            let preview = paths.prefix(2).joined(separator: ", ")
            let suffix = paths.count > 2 ? " (+\(paths.count - 2) more)" : ""
            return "\(reason) Changed: \(preview)\(suffix)"
        }
    }

    private func integritySubtitleColor(for status: ModelIntegrityStatus) -> Color {
        switch status {
        case .tampered:
            return Color.kBad
        case .unverifiedCustom, .needsVerification:
            return Color.kWarn
        case .verified, .unavailable:
            return Color.kInk2
        }
    }

    // MARK: - Actions

    private func copyCommand(_ command: String, setCopied: @MainActor @escaping (Bool) -> Void) {
        EngineCardSupport.copyToPasteboard(command)
        setCopied(true)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            setCopied(false)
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

#if DEBUG
// MARK: - Previews

#Preview("F1 — Empty (no installed)") {
    let store: InMemorySettingsStore = {
        let s = InMemorySettingsStore()
        s.applyModelFolderForTesting(URL(fileURLWithPath: NSHomeDirectory() + "/Kalam/models"), presence: .missing)
        s.testSetInstalledVersions([])
        return s
    }()
    return EngineActiveCard(model: SettingsModel(store: store))
        .padding(24)
        .background(Color.kPaper)
        .frame(width: 560)
}

#Preview("Unified — Single verified (v2)") {
    let store: InMemorySettingsStore = {
        let s = InMemorySettingsStore()
        s.applyModelFolderForTesting(URL(fileURLWithPath: NSHomeDirectory() + "/Models"), presence: .verified(ModelInfo(name: "Parakeet TDT v2", detail: "English-only · 5 of 5 · ~450 MB")))
        s.testSetInstalledVersions([.v2])
        s.testSetManifest(presentCount: ModelSetupSupport.requiredModelFiles(for: .v2).count, totalFor: .v2)
        return s
    }()
    return EngineActiveCard(model: SettingsModel(store: store))
        .padding(24)
        .background(Color.kPaper)
        .frame(width: 560)
}

#Preview("Setup — Single incomplete") {
    let store: InMemorySettingsStore = {
        let s = InMemorySettingsStore()
        s.applyModelFolderForTesting(URL(fileURLWithPath: NSHomeDirectory() + "/Models"), presence: .incomplete)
        s.testSetManifest(presentCount: 3, totalFor: .v2)
        return s
    }()
    return EngineActiveCard(model: SettingsModel(store: store))
        .padding(24)
        .background(Color.kPaper)
        .frame(width: 560)
}

#Preview("Unified — Multiple verified") {
    EngineActiveCard(model: SettingsModel(store: InMemorySettingsStore.fixtureEngineMultiple()))
        .padding(24)
        .background(Color.kPaper)
        .frame(width: 560)
}

#Preview("Unified — Multiple + incomplete peer") {
    EngineActiveCard(model: SettingsModel(store: InMemorySettingsStore.fixtureEngineMultipleIncomplete()))
        .padding(24)
        .background(Color.kPaper)
        .frame(width: 560)
}

#Preview("F8 — Empty repo guard") {
    let store: InMemorySettingsStore = {
        let s = InMemorySettingsStore()
        s.applyModelFolderForTesting(URL(fileURLWithPath: NSHomeDirectory() + "/Models/parakeet-tdt-0.6b-v2"), presence: .missing)
        s.testSetInstalledVersions([])
        return s
    }()
    return EngineActiveCard(model: SettingsModel(store: store))
        .padding(24)
        .background(Color.kPaper)
        .frame(width: 560)
}
#endif
