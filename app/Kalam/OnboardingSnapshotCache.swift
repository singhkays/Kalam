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
    struct FastReadyResult: Equatable {
        let needsBackgroundRefresh: Bool
    }

    private var entry: (snapshot: OnboardingStatusSnapshot, cachedAt: ContinuousClock.Instant)?

    // Freshness backstop for the event-driven invalidation in AppDelegate.
    private static let incompleteMaxAge: Duration = .seconds(2)
    private static let readyMaxAge: Duration = .seconds(30)

    /// Fast hot-path check for key-down: when setup was already verified ready and
    /// live TCC permissions (mic + AX) are still valid, returns immediately without
    /// rebuilding the snapshot (avoiding bookmark resolution, disk model scan, and
    /// CoreAudio device enumeration on the main thread). Returns `nil` when there is
    /// no ready cached snapshot or a permission was revoked, so the caller falls
    /// back to a synchronous rebuild.
    func fastReadyCheck(
        now: ContinuousClock.Instant,
        permissionsAreValid: () -> Bool
    ) -> FastReadyResult? {
        guard let entry, entry.snapshot.canStartDictating else { return nil }
        guard permissionsAreValid() else { return nil }
        let fresh = OnboardingSnapshotCacheDecision.shouldReuse(
            cachedAt: entry.cachedAt, now: now, maxAge: Self.readyMaxAge
        )
        return FastReadyResult(needsBackgroundRefresh: !fresh)
    }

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
