import Foundation

/// Prepares a session's PCM while the main actor remains available to start
/// another recording or handle cancellation.
actor AudioPreparation {
    struct Result: Sendable {
        let originalSampleCount: Int
        let trimmedSampleCount: Int
        let trimCompletedAt: CFAbsoluteTime
        let quality: SpeechQualityGuard.Diagnostics?
        let usedLockedAnchor: Bool
        var samples: [Float]
    }

    func prepare(
        samples: consuming [Float],
        padMs: Int,
        windowReuseAnchor: SilenceTrimmer.WindowReuseAnchor? = nil
    ) -> Result? {
        var input = consume samples
        defer { input.secureZero() }
        guard !Task.isCancelled else { return nil }

        let originalSampleCount = input.count
        var usedLockedAnchor = false
        var trimmedResult: SilenceTrimmer.TrimmedNormalizedResult
        if let anchor = windowReuseAnchor,
           let anchored = SilenceTrimmer.prepareWithLockedAnchor(
               samples: input,
               anchor: anchor,
               sampleRate: 16_000
           ) {
            trimmedResult = anchored
            usedLockedAnchor = true
        } else {
            trimmedResult = SilenceTrimmer.trimAndNormalizeWithEnergies(
                samples: input,
                sampleRate: 16_000,
                padMs: padMs
            )
        }
        defer { trimmedResult.samples.secureZero() }
        input.secureZero()
        input.removeAll(keepingCapacity: false)
        let trimCompletedAt = CFAbsoluteTimeGetCurrent()
        guard !Task.isCancelled else { return nil }

        let trimmedSampleCount = trimmedResult.samples.count
        let quality = trimmedResult.samples.isEmpty ? nil : SpeechQualityGuard.diagnose(energiesDb: trimmedResult.energiesDb)
        guard !Task.isCancelled else { return nil }

        var accepted: [Float] = []
        if quality?.verdict == true {
            // FluidAudio requires at least 300 ms. Copy short clips into
            // padded storage so the original allocation can be wiped.
            if trimmedResult.samples.count < 4800 {
                accepted = [Float](repeating: 0, count: 4800)
                accepted.replaceSubrange(..<trimmedResult.samples.count, with: trimmedResult.samples)
            } else {
                swap(&accepted, &trimmedResult.samples)
            }
        }
        return Result(
            originalSampleCount: originalSampleCount,
            trimmedSampleCount: trimmedSampleCount,
            trimCompletedAt: trimCompletedAt,
            quality: quality,
            usedLockedAnchor: usedLockedAnchor,
            samples: consume accepted
        )
    }
}
