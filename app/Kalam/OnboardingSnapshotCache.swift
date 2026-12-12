/// Pure freshness decision for the per-press onboarding snapshot cache.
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

struct OnboardingSnapshotCache {
    private var entry: (snapshot: OnboardingStatusSnapshot, cachedAt: ContinuousClock.Instant)?

    // Freshness backstop for the event-driven invalidation in AppDelegate.
    private static let incompleteMaxAge: Duration = .seconds(2)
    private static let readyMaxAge: Duration = .seconds(30)

    mutating func snapshot(
        now: ContinuousClock.Instant,
        permissionsAreValid: () -> Bool,
        rebuild: () -> OnboardingStatusSnapshot
    ) -> OnboardingStatusSnapshot {
        if let entry {
            let cached = entry.snapshot
            let maxAge = OnboardingSnapshotCacheDecision.effectiveMaxAge(
                isReady: cached.canStartDictating,
                readyMaxAge: Self.readyMaxAge,
                incompleteMaxAge: Self.incompleteMaxAge
            )
            if OnboardingSnapshotCacheDecision.shouldReuse(
                cachedAt: entry.cachedAt, now: now, maxAge: maxAge
            ), cached.hasIncompleteRequirements || permissionsAreValid() {
                return cached
            }
        }

        let snapshot = rebuild()
        entry = (snapshot, now)
        return snapshot
    }
}
