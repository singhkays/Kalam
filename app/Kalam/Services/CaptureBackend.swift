@preconcurrency import AVFoundation

/// A raw microphone and an AVAudioEngine must never own the same recorder.
/// Tap, sink and bus bindings disappear with the graph they describe.
enum CaptureBackend {
    final class Graph {
        let engine: AVAudioEngine
        var tapInstalled = false
        var sinkNode: AVAudioSinkNode?
        var attachedSinkFormat: AudioFormatSignature?
        var attachedTapFormat: AudioFormatSignature?
        var hasBoundInputNode = false

        init(_ engine: AVAudioEngine) { self.engine = engine }
    }

    case idle
    case preparedInput(any LocalMicrophone)
    case preparedEngine(Graph)
    case activeInput(any LocalMicrophone)
    case activeEngine(Graph)
    case stopping

    var graph: Graph? {
        switch self {
        case .preparedEngine(let graph), .activeEngine(let graph): graph
        default: nil
        }
    }

    var canPrepare: Bool {
        switch self {
        case .idle, .preparedEngine, .preparedInput: true
        case .activeInput, .activeEngine, .stopping: false
        }
    }
}
