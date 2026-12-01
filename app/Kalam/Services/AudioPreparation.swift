import Foundation

/// Prepares a session's PCM while the main actor remains available to start
/// another recording or handle cancellation.
actor AudioPreparation {
    struct Result: Sendable {
        let originalSampleCount: Int
        let trimmedSampleCount: Int
        let trimCompletedAt: CFAbsoluteTime
        let quality: SpeechQualityGuard.Diagnostics?
        var samples: [Float]
    }

    func prepare(samples: consuming [Float], padMs: Int) -> Result? {
        var input = consume samples
        defer { input.secureZero() }
        guard !Task.isCancelled else { return nil }

        let originalSampleCount = input.count
        var trimmed = SilenceTrimmer.trimAndNormalize(samples: input, sampleRate: 16_000, padMs: padMs)
        defer { trimmed.secureZero() }
        input.secureZero()
        input.removeAll(keepingCapacity: false)
        let trimCompletedAt = CFAbsoluteTimeGetCurrent()
        guard !Task.isCancelled else { return nil }

        let trimmedSampleCount = trimmed.count
        let quality = trimmed.isEmpty ? nil : SpeechQualityGuard.diagnose(samples: trimmed, sampleRate: 16_000)
        guard !Task.isCancelled else { return nil }

        var accepted: [Float] = []
        if quality?.verdict == true {
            // FluidAudio requires at least 300 ms. Copy short clips into
            // padded storage so the original allocation can be wiped.
            if trimmed.count < 4800 {
                accepted = [Float](repeating: 0, count: 4800)
                accepted.replaceSubrange(..<trimmed.count, with: trimmed)
            } else {
                swap(&accepted, &trimmed)
            }
        }
        return Result(
            originalSampleCount: originalSampleCount, trimmedSampleCount: trimmedSampleCount,
            trimCompletedAt: trimCompletedAt, quality: quality, samples: consume accepted
        )
    }
}
