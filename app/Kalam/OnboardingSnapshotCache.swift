/// Pure freshness decision for the per-press onboarding snapshot cache.
/// Headless-testable; the AppDelegate owns the actual cached value and
/// invalidation wiring.
enum OnboardingSnapshotCacheDecision {
    static func effectiveMaxAge(isReady: Bool, readyMaxAge: Duration, incompleteMaxAge: Duration) -> Duration {
        isReady ? readyMaxAge : incompleteMaxAge
    }

    static func shouldReuse(
        cachedAt: ContinuousClock.Instant?, now: ContinuousClock.Instant, maxAge: Duration
    ) -> Bool {
        guard let cachedAt, maxAge > .zero else { return false }
        return cachedAt.duration(to: now) < maxAge
    }
}
