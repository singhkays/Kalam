import Foundation

/// Task handles and cancellation remain with the runtime. These snapshots
/// travel with a single attempt across actor suspensions.
struct ActiveCapture {
    let generation: Int
    let processing: RecordingProcessingConfiguration?
    let postProcessor: TranscriptPostProcessor
    let startedWhileLoading: Bool
    let destination: PasteService.Destination?

    func replacingGeneration(_ generation: Int) -> Self {
        Self(generation: generation, processing: processing, postProcessor: postProcessor,
             startedWhileLoading: startedWhileLoading, destination: destination)
    }
}

struct DrainedAudio {
    let stats: CaptureStats
    let timing: SessionTimingSnapshot
    let diagnostics: SessionDiagnostics
    let expectedMs: Int
    var postRollSNR: Float { diagnostics.snr }
}

struct ProcessedTranscript {
    let text: String
    let destination: PasteService.Destination?
    let protectedLeadingWords: Set<String>
}
