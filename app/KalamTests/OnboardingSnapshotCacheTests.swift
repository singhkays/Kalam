import XCTest
@testable import Kalam_test

final class OnboardingSnapshotCacheTests: XCTestCase {
    private let cachedAt = ContinuousClock().now
    private let maxAge: Duration = .seconds(2)

    func testNilTimestampAlwaysRebuilds() {
        XCTAssertFalse(OnboardingSnapshotCacheDecision.shouldReuse(
            cachedAt: nil, now: cachedAt, maxAge: maxAge))
    }

    func testCacheReusesImmediatelyBeforeExpiry() {
        XCTAssertTrue(OnboardingSnapshotCacheDecision.shouldReuse(
            cachedAt: cachedAt, now: cachedAt.advanced(by: maxAge - .nanoseconds(1)), maxAge: maxAge))
    }

    func testCacheRebuildsAtExpiry() {
        XCTAssertFalse(OnboardingSnapshotCacheDecision.shouldReuse(
            cachedAt: cachedAt, now: cachedAt.advanced(by: maxAge), maxAge: maxAge))
    }

    func testCacheRebuildsImmediatelyAfterExpiry() {
        XCTAssertFalse(OnboardingSnapshotCacheDecision.shouldReuse(
            cachedAt: cachedAt, now: cachedAt.advanced(by: maxAge + .nanoseconds(1)), maxAge: maxAge))
    }

    func testZeroMaxAgeNeverReuses() {
        XCTAssertFalse(OnboardingSnapshotCacheDecision.shouldReuse(
            cachedAt: cachedAt, now: cachedAt, maxAge: .zero))
    }
}
