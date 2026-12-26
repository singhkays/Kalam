import Foundation

enum GreekSibilant {
    /// At 16 kHz, look for a sustained high-frequency burst near the last
    /// decoded vowel. A fourth difference suppresses voiced low frequencies.
    static func detected(in samples: [Float], windowSeconds: Range<Double>) -> Bool {
        let rate = 16_000
        let duration = Double(samples.count) / Double(rate)
        guard windowSeconds.lowerBound >= 0, windowSeconds.lowerBound < duration else { return false }
        let start = Int((windowSeconds.lowerBound * Double(rate)).rounded())
        let stop = Int((min(duration, windowSeconds.upperBound) * Double(rate)).rounded())
        let window = rate / 100
        var run = 0
        for i in stride(from: start, through: stop - window, by: window / 2) {
            var total: Float = 0
            var high: Float = 0
            for j in (i + 4)..<(i + window) {
                let even = samples[j] + 6 * samples[j - 2] + samples[j - 4]
                let odd = 4 * (samples[j - 1] + samples[j - 3])
                let filtered = (even - odd) / 16
                high += filtered * filtered
                total += samples[j] * samples[j]
            }
            // About -41 dBFS and at least 1/40 of the frame's energy.
            run = high > Float(window - 4) * 0.00008 && high > total * 0.025 ? run + 1 : 0
            if run >= 4 { return true }
        }
        return false
    }
}
