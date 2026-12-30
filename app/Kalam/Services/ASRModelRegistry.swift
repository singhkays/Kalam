import Foundation

/// A value owned by ASRService. A superseded load may finish for an existing
/// recording but cannot replace the current selection.
struct ASRModelRegistry {
    // The loader can publish its result to a recording even after Settings
    // requests a different model. Only a recording keeps this handle alive.
    final class LoadLifetime {
        weak var recordingModel: ASRService.RecordingModel?
    }

    struct PendingLoad {
        let selection: ASRModelSelection
        let task: Task<Void, Error>
        let lifetime: LoadLifetime
    }

    var backend: (any ASRBackend)?
    var currentSelection: ASRModelSelection?
    var pendingLoad: PendingLoad?
    var loadGeneration = 0
    var encoderLadderSeconds: [Double] = []

    mutating func beginLoad() -> Int {
        if let pendingLoad, pendingLoad.lifetime.recordingModel == nil {
            pendingLoad.task.cancel()
        }
        pendingLoad = nil
        encoderLadderSeconds = []
        backend = nil
        currentSelection = nil
        loadGeneration += 1
        return loadGeneration
    }

    mutating func activate(_ loaded: any ASRBackend, for selection: ASRModelSelection,
                           generation: Int, ladder: [Double]) -> Bool {
        guard generation == loadGeneration else { return false }
        backend = loaded
        currentSelection = selection
        encoderLadderSeconds = ladder
        return true
    }
}

struct EncoderFunctions {
    let requiresStandardLoader: Bool
    let seconds: [Double]

    init(names: [String] = []) {
        let functions = names.filter { $0.hasPrefix("enc_") && $0.hasSuffix("ms") }
        requiresStandardLoader = !functions.isEmpty
        let milliseconds = functions.compactMap { Int($0.dropFirst(4).dropLast(2)) }.filter { $0 > 0 }
        seconds = Set(milliseconds).sorted().map { Double($0) / 1000 }
    }
}
