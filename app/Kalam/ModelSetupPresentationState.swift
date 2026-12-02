import Foundation

enum ModelSetupWizardStep: Equatable {
    case folder
    case cli
    case download
}

struct ModelSetupWizardState: Equatable {
    let currentStep: ModelSetupWizardStep
    let isFolderComplete: Bool
    let isCLIComplete: Bool
    let isCLIManuallyConfirmed: Bool
    let isDownloadComplete: Bool
}

enum ModelSetupPresentationState: Equatable {
    case needsFolder
    case needsModel(folderURL: URL, version: ASRModelVersion, statusMessage: String)
    case repoFolderSelected(folderURL: URL, selectedRepo: ASRModelVersion, version: ASRModelVersion, statusMessage: String)
    /// Some required files arrived but not all (v3 adoption Task 6). Renders the
    /// S7-style recovery card naming the missing files.
    case partialDownload(expectedPath: String, missing: [String], total: Int, version: ASRModelVersion, statusMessage: String)
    case ready(folderURL: URL, version: ASRModelVersion, statusMessage: String)
}

extension OnboardingFlowController {
    var isModelCLIManuallyConfirmed: Bool {
        if snapshot.modelStatus.isReady {
            return true
        }
        return loadOnboardingConfiguration().hasConfirmedHFCLIInstall
    }

    var modelSetupWizardState: ModelSetupWizardState {
        let isFolderComplete = snapshot.modelLibraryURL != nil && selectedModelRepoFolderVersion == nil
        let isCLIComplete = isFolderComplete && isModelCLIManuallyConfirmed
        let isDownloadComplete = snapshot.modelStatus.isReady

        let currentStep: ModelSetupWizardStep
        if !isFolderComplete {
            currentStep = .folder
        } else if !isCLIComplete {
            currentStep = .cli
        } else {
            currentStep = .download
        }

        return ModelSetupWizardState(
            currentStep: currentStep,
            isFolderComplete: isFolderComplete,
            isCLIComplete: isCLIComplete,
            isCLIManuallyConfirmed: isModelCLIManuallyConfirmed,
            isDownloadComplete: isDownloadComplete
        )
    }

    var modelSetupPresentationState: ModelSetupPresentationState {
        guard let folderURL = snapshot.modelLibraryURL else {
            return .needsFolder
        }

        if snapshot.modelStatus.isReady {
            return .ready(
                folderURL: folderURL,
                version: snapshot.selectedModelVersion,
                statusMessage: snapshot.modelStatus.message
            )
        }

        if let selectedRepo = selectedModelRepoFolderVersion {
            return .repoFolderSelected(
                folderURL: folderURL,
                selectedRepo: selectedRepo,
                version: selectedDownloadVersion,
                statusMessage: snapshot.modelStatus.message
            )
        }

        // v3 adoption Task 6: a partial download (some files arrived) renders the
        // dedicated recovery card with the per-file manifest.
        if case .partial(let expectedPath, let missing, let total) = snapshot.modelAvailability {
            return .partialDownload(
                expectedPath: expectedPath,
                missing: missing,
                total: total,
                version: snapshot.selectedModelVersion,
                statusMessage: snapshot.modelStatus.message
            )
        }

        return .needsModel(
            folderURL: folderURL,
            version: selectedDownloadVersion,
            statusMessage: snapshot.modelStatus.message
        )
    }
}
