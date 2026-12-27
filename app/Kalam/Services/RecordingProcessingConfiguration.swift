import Foundation
import KalamTextEngine

/// The model and text pipeline captured when a recording commits.
struct RecordingProcessingConfiguration: Sendable {
    let model: ASRService.RecordingModel
    let asrOptions: ASRTranscriptionOptions
    let postProcessor: TranscriptPostProcessor

    @MainActor
    init(
        model: ASRService.RecordingModel,
        defaults: UserDefaults = .standard,
        dictionaryEngine: CompiledReplacementEngine = CustomDictionaryManager.shared.currentCompiledEngine
    ) {
        self.model = model
        let cleanupConfig = TextCleanupConfiguration.load(from: defaults)
        asrOptions = ASRTranscriptionOptions(cleanupConfig: cleanupConfig)
        postProcessor = TranscriptPostProcessor(
            cleanupConfig: cleanupConfig,
            dictionaryEngine: dictionaryEngine,
            defaults: defaults,
            modelVersion: model.selection.version,
            isEnglishOnlyModel: !model.selection.version.isMultilingual,
            hexAsrMode: (!model.selection.version.emitsPunctuation || cleanupConfig.punctuation) ? .parakeet : .qwen3,
            libraryURL: model.selection.library
        )
    }
}
