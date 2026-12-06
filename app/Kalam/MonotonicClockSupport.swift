import Foundation

extension Duration {
    var secondsDouble: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }

    var millisecondsDouble: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) * 1_000.0 + Double(attoseconds) / 1e15
    }

    var clampedNanoseconds: UInt64 {
        guard self > .zero else { return 0 }
        let (seconds, attoseconds) = components
        let maxSeconds = Int64(UInt64.max / 1_000_000_000) - 1
        if seconds >= maxSeconds { return UInt64.max }
        return UInt64(seconds) * 1_000_000_000 + UInt64(max(0, attoseconds) / 1_000_000_000)
    }

    static func secondsInterval(_ seconds: TimeInterval) -> Duration {
        .nanoseconds(Int64((max(0, seconds) * 1_000_000_000).rounded()))
    }
}
