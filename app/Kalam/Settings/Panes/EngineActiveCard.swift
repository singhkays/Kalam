import SwiftUI

struct EngineActiveCard: View {
    @Bindable var model: SettingsModel
    var onRequestDownload: ((ASRModelVersion) -> Void)? = nil

    var body: some View {
        let rows = model.activeModelRows
        let present = rows.filter { $0.status != .missing }
        let status = headerStatus(for: present)
        VStack(spacing: 0) {
            SettingsCardHeader(title: "Active model", trailing: status.label, trailingColor: status.color)
            if present.isEmpty {
                emptyRow
            } else if let row = present.first, present.count == 1, row.status == .active {
                singleActiveRow(row)
                if let recommended = model.preferredAdditionalDownloadVersion, onRequestDownload != nil {
                    moreModelsRow(recommended)
                }
            } else {
                ForEach(present) { row in
                    modelRow(row)
                }
                if present.count > 1 {
                    ForEach(rows.filter { $0.status == .missing }) { row in
                        modelRow(row)
                    }
                }
            }
            if present.contains(where: { $0.version == .ultra && $0.status == .active }) {
                ultraChunkingOption
            }
            if present.contains(where: { $0.status == .active }) {
                integrityRow
            }
        }
        .settingsCard(continuous: true)
        .accessibilityElement(children: .contain)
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
        case .unverifiedCustom:
            return Color.kWarn
        case .verified, .unavailable:
            return Color.kInk2
        }
    }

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
            PaperToggle(isOn: $model.ultraAlternateChunking)
                .accessibilityLabel("Alternate chunking")
                .accessibilityHint("Checks alternate chunk boundaries on long dictation. Processing can take longer.")
        }
        .padding(SettingsLayout.diveRowPad)
        .rowTopEdge(first: false)
    }

    private func headerStatus(for rows: [ActiveModelRow]) -> (label: String, color: Color) {
        if let active = rows.first(where: { $0.status == .active }) {
            let label = rows.count == 1 ? "Verified" : "\(active.version.compactBadge) active"
            return (label, Color.kGreen)
        }
        if rows.contains(where: { $0.status == .installed }) {
            return ("Model available", Color.kInk3)
        }
        if let row = rows.first, rows.count == 1 {
            return ("\(row.version.compactBadge) · \(row.presentFiles) of \(row.totalFiles) files", Color.kWarn)
        }
        return rows.isEmpty ? ("Missing", Color.kBad) : ("Incomplete", Color.kWarn)
    }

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

    private func singleActiveRow(_ row: ActiveModelRow) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.version.shortTitle)
                    .font(SettingsType.styleModelName)
                    .compassTracking(SettingsType.trackModelName)
                    .foregroundStyle(Color.kInk)
                Text(detail(row))
                    .font(SettingsType.styleRowDetail)
                    .foregroundStyle(Color.kInk2)
            }
            Spacer()
            Text("ON DISK")
                .font(SettingsFont.mono(10))
                .tracking(0.8)
                .foregroundStyle(Color.kGreen)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.kGreen.opacity(0.07))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color.kGreen.opacity(0.20), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityLabel("On disk")
        }
        .padding(SettingsLayout.diveRowPad)
        .rowTopEdge(first: true)
    }

    private func moreModelsRow(_ version: ASRModelVersion) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(version.shortTitle)
                    .font(SettingsType.styleRowTitle)
                    .compassTracking(SettingsType.trackRowTitle)
                    .foregroundStyle(Color.kInk)
                Text("\(version.activeKindLabel) · \(version.modelSize)")
                    .font(SettingsType.styleRowDetail)
                    .foregroundStyle(Color.kInk2)
            }
            Spacer()
            Button(version == .ultra ? "Get Ultra" : "Get \(version.compactBadge)") {
                onRequestDownload?(version)
            }
            .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
            .accessibilityLabel("Add \(version.shortTitle)")
        }
        .padding(SettingsLayout.diveRowPad)
        .rowTopEdge(first: false)
    }

    private func modelRow(_ row: ActiveModelRow) -> some View {
        let isActive = row.status == .active
        let isIncomplete = row.status == .incomplete
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.version.shortTitle)
                    .font(SettingsType.styleRowTitle)
                    .compassTracking(SettingsType.trackRowTitle)
                    .foregroundStyle(Color.kInk)
                Text(detail(row))
                    .font(SettingsType.styleRowDetail)
                    .foregroundStyle(Color.kInk2)
                if isIncomplete {
                    Text("Missing files: \(row.missingFiles.joined(separator: ", "))")
                        .font(SettingsType.styleRowDetail)
                        .foregroundStyle(Color.kInk2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if isActive {
                Text("ON")
                    .font(SettingsFont.mono(10))
                    .tracking(0.8)
                    .foregroundStyle(Color.kGreen)
                    .accessibilityLabel("On")
            } else if row.status == .installed {
                Button("Use") {
                    model.selectActiveModel(row.version)
                }
                .buttonStyle(SettingsSecondaryButtonStyle())
                .accessibilityLabel("Use \(row.version.shortTitle)")
            } else if row.status == .missing {
                if let onRequestDownload {
                    Button("Get") {
                        onRequestDownload(row.version)
                    }
                    .buttonStyle(SettingsSecondaryButtonStyle(compact: true))
                    .accessibilityLabel("Get \(row.version.shortTitle)")
                } else {
                    Text("Missing")
                        .font(SettingsFont.mono(10))
                        .foregroundStyle(Color.kInk3)
                }
            }
        }
        .padding(EdgeInsets(top: 13, leading: 16, bottom: 13, trailing: 16))
        .background(isActive ? Color.kGreenT : (isIncomplete ? Color.kWarnWash : Color.clear))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(isActive ? Color.kGreen : (isIncomplete ? Color.kWarnWashEdge : Color.clear), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .opacity(row.status == .missing ? 0.55 : 1)
    }

    private func detail(_ row: ActiveModelRow) -> String {
        switch row.status {
        case .incomplete:
            return "\(row.presentFiles) of \(row.totalFiles) files · incomplete"
        case .missing:
            return "Model folder missing or empty"
        case .active, .installed:
            return "\(row.version.activeKindLabel) · \(row.presentFiles) of \(row.totalFiles) · \(row.version.modelSize)"
        }
    }
}

#if DEBUG
// MARK: - Previews — 4 Active states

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

#Preview("F6 — Single verified") {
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

#Preview("F6 — Single incomplete") {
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

#Preview("F6b — Multiple verified") {
    EngineActiveCard(model: SettingsModel(store: InMemorySettingsStore.fixtureEngineMultiple()))
        .padding(24)
        .background(Color.kPaper)
        .frame(width: 560)
}

#Preview("F6c — Multiple incomplete") {
    EngineActiveCard(model: SettingsModel(store: InMemorySettingsStore.fixtureEngineMultipleIncomplete()))
        .padding(24)
        .background(Color.kPaper)
        .frame(width: 560)
}

#Preview("F8 — Empty repo guard (missing dimmed)") {
    // F8 Active is still Missing empty, but folder points inside repo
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
