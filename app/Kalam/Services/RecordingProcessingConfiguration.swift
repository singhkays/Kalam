import Foundation
import KalamTextEngine

/// The model and text pipeline captured when a recording commits.
struct RecordingProcessingConfiguration: Sendable {
    let model: ASRService.RecordingModel
    let postProcessor: TranscriptPostProcessor

    @MainActor
    init(
        model: ASRService.RecordingModel,
        defaults: UserDefaults = .standard,
        dictionaryEngine: CompiledReplacementEngine = CustomDictionaryManager.shared.currentCompiledEngine
    ) {
        self.model = model
        postProcessor = TranscriptPostProcessor(
            cleanupConfig: TextCleanupConfiguration.load(from: defaults),
            dictionaryEngine: dictionaryEngine,
            defaults: defaults
        )
    }
}
