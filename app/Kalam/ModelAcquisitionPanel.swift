import SwiftUI

struct ModelAcquisitionPanel: View {
    let folderURL: URL?
    let statusMessage: String
    let wizardState: ModelSetupWizardState
    @Binding var selectedVersion: ASRModelVersion
    let downloadCommand: String
    let downloadCommandCopied: Bool
    let installCommand: String
    let installCommandCopied: Bool
    let onChooseFolder: () -> Void
    let onOpenInFinder: () -> Void
    let onClearFolder: () -> Void
    var selectedRepo: String?
    var onUseParentFolder: (() -> Void)?
    let onConfirmCLIInstalled: () -> Void
    let onCopyDownloadCommand: () -> Void
    let onCopyInstallCommand: () -> Void
    @State private var showAllLanguages = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            folderStep
            Divider()
            cliStep
            Divider()
            downloadStep
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: selectedVersion) { _, newValue in
            if newValue != .ultra {
                showAllLanguages = false
            }
        }
    }

    private var folderStep: some View {
        wizardStepContainer(
            number: 1,
            title: "Model folder",
            isComplete: wizardState.isFolderComplete,
            isActive: wizardState.currentStep == .folder,
            summary: folderStepSummary,
            trailingActionTitle: wizardState.isFolderComplete && wizardState.currentStep != .folder ? "Change" : nil,
            trailingAction: wizardState.isFolderComplete && wizardState.currentStep != .folder ? onChooseFolder : nil
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Choose the folder where Kalam will store your local speech models. Kalam keeps these files on your Mac and checks this folder when loading dictation.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let folderURL {
                    Text(folderURL.path)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .textSelection(.enabled)

                    HStack(spacing: 10) {
                        Button("Change", action: onChooseFolder)
                            .buttonStyle(OnboardingGlassButtonStyle())

                        folderOverflowMenu
                    }

                    if let selectedRepo {
                        repoWarning(selectedRepo)
                    }
                } else {
                    Button("Choose Folder…", action: onChooseFolder)
                        // Deck-green action style (2026-08-22): this was the
                        // last OnboardingPremiumButtonStyle in the deck — its
                        // controlAccentColor blue predated the dark-mode theme
                        // and broke the green accent system. A working control
                        // takes the standard action style, not the hero bar.
                        .buttonStyle(OnboardingActionButtonStyle(prominent: true))
                }
            }
        }
    }

    private var cliStep: some View {
        wizardStepContainer(
            number: 2,
            title: "Install Hugging Face CLI (hf)",
            isComplete: wizardState.isCLIComplete,
            isActive: folderStepUnlocked && wizardState.currentStep == .cli,
            summary: cliStepSummary,
            isLocked: !folderStepUnlocked
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Kalam uses models from Hugging Face, a library of downloadable AI models. This command installs Hugging Face's CLI tool so you can download the speech model onto your Mac.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                installCommandRow

                Text("After it finishes, open a new Terminal window or restart Terminal. Then come back here and continue to step 3 to download the model.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button("I've Installed Hugging Face CLI (hf)", action: onConfirmCLIInstalled)
                    .buttonStyle(OnboardingGlassButtonStyle())
            }
        }
    }

    private var downloadStep: some View {
        wizardStepContainer(
            number: 3,
            title: "Download model",
            isComplete: wizardState.isDownloadComplete,
            // Accordion rule (2026-08-22): a COMPLETED step never renders
            // expanded. currentStep parks on .download once folder + CLI are
            // done, which kept the whole download machinery (dropdown, copy
            // row, instructions) open on the READY card — flooding content
            // past the fold exactly when nothing needed doing. Completion
            // collapses to the summary row; the Model-ready callout carries
            // the news.
            isActive: wizardState.currentStep == .download
                && folderStepUnlocked
                && wizardState.isCLIComplete
                && !wizardState.isDownloadComplete,
            summary: downloadStepSummary,
            isLocked: !folderStepUnlocked || !wizardState.isCLIComplete
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text(statusMessage)
                    .font(.headline)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Model version")
                        .font(.subheadline.bold())

                    SetupDropdownField(
                        selection: $selectedVersion,
                        options: ASRModelVersion.allCases,
                        label: { $0.displayName }
                    )

                    Text("\(selectedVersion.description) · \(selectedVersion.modelSize)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    if selectedVersion == .ultra {
                        DisclosureGroup("All 25 languages", isExpanded: $showAllLanguages) {
                            Text(ASRModelVersion.ultraSupportedLanguages.joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 4)
                        }
                        .font(.footnote.weight(.medium))
                    }
                }

                CommandCopyRow(
                    buttonTitle: "Copy Download Command",
                    copiedTitle: "Copied",
                    commandText: downloadCommand,
                    disclosureTitle: "Download command",
                    helpText: "Run this after the CLI is installed to download the selected model into your folder.",
                    isCopied: downloadCommandCopied,
                    copyAction: onCopyDownloadCommand
                )
            }
        }
    }

    private var folderStepUnlocked: Bool {
        folderURL != nil && selectedRepo == nil
    }

    private var cliStepSummary: String {
        if wizardState.isCLIManuallyConfirmed {
            return "Hugging Face CLI (hf) install confirmed. You're ready for the model download step."
        }
        return "Install the Hugging Face CLI (hf) that Kalam uses to download a speech model from Hugging Face."
    }

    private var folderStepSummary: String {
        if let folderURL, selectedRepo == nil {
            return folderURL.path
        }
        if selectedRepo != nil {
            return "Choose the parent folder for your model library."
        }
        return "Choose where Kalam will store your local speech models."
    }

    /// Collapsed summary for the download step. When complete it names WHAT
    /// was installed (the row is proof), not what to do — instruction text
    /// would be stale guidance on a finished step.
    private var downloadStepSummary: String {
        if wizardState.isDownloadComplete {
            return selectedVersion.displayName
        }
        return "Choose a model version, then download it into the selected folder."
    }

    private var folderOverflowMenu: some View {
        Menu("More", systemImage: "ellipsis.circle") {
            Button("Open Folder", action: onOpenInFinder)
            Button("Clear", role: .destructive, action: onClearFolder)
        }
        .buttonStyle(OnboardingGlassButtonStyle())
    }

    private var installCommandRow: some View {
        HStack(spacing: 12) {
            Text(installCommand)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)

            Button(action: onCopyInstallCommand) {
                Image(systemName: installCommandCopied ? "checkmark" : "doc.on.doc")
                    .font(.footnote.bold())
                    .foregroundStyle(installCommandCopied ? .green : .secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(installCommandCopied ? "Copied Install Command" : "Copy Install Command")
            .accessibilityInputLabels([
                Text("Copy Install Command"),
                Text("Copied Install Command")
            ])
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        )
    }

    private func wizardStepContainer<Content: View>(
        number: Int,
        title: String,
        isComplete: Bool,
        isActive: Bool,
        summary: String,
        isLocked: Bool = false,
        trailingActionTitle: String? = nil,
        trailingAction: (() -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            stepBadge(number: number, isComplete: isComplete, isLocked: isLocked)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.bold())
                    .foregroundStyle(isLocked ? .tertiary : .primary)

                if !isActive {
                    Text(summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    content()
                        .padding(.top, 2)
                        .padding(.bottom, 4)
                }
            }

            Spacer(minLength: 0)

            if !isActive, let trailingActionTitle, let trailingAction {
                Button(trailingActionTitle, action: trailingAction)
                    .buttonStyle(OnboardingGlassButtonStyle())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(isLocked ? 0.6 : 1)
    }

    private func stepBadge(number: Int, isComplete: Bool, isLocked: Bool) -> some View {
        ZStack {
            Circle()
                .fill(isComplete ? AnyShapeStyle(Color.green.opacity(0.18)) : AnyShapeStyle(.quaternary))
                .frame(width: 28, height: 28)

            if isComplete {
                Image(systemName: "checkmark")
                    .font(.footnote.bold())
                    .foregroundStyle(.green)
            } else {
                Text("\(number)")
                    .font(.footnote.bold())
                    .foregroundStyle(isLocked ? .tertiary : .secondary)
            }
        }
        .accessibilityHidden(true)
    }

    private func repoWarning(_ selectedRepo: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("This is the model folder for \(selectedRepo).", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.bold())
                .foregroundStyle(.orange)

            Text("Choose the parent folder instead so Kalam can manage your model library consistently.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            if let onUseParentFolder {
                Button("Use Parent Folder Instead", action: onUseParentFolder)
                    .buttonStyle(OnboardingGlassButtonStyle())
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.orange.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.orange.opacity(0.4), lineWidth: 1)
        )
    }
}
