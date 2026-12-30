/// A completed stop task holds the wrapper. Taking the PCM empties its
/// storage so the task has no Array alias when the consumer wipes it.
@MainActor
final class CapturedPCM {
    private var samples: [Float]

    init(_ samples: consuming [Float]) {
        self.samples = consume samples
    }

    func take() -> [Float] {
        var result: [Float] = []
        swap(&result, &samples)
        return result
    }

    var count: Int { samples.count }

    var hasSpeechEvidence: Bool {
        SpeechQualityGuard.isSpeechLike(samples: samples, sampleRate: 16_000)
    }

    func discard() {
        samples.secureZero()
        samples.removeAll()
    }

    deinit { samples.secureZero() }
}
