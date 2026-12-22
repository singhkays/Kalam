import AVFoundation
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

    func testEffectiveMaxAgeUsesLongerWindowOnlyWhenReady() {
        let ready: Duration = .seconds(30)
        let incomplete: Duration = .seconds(2)
        XCTAssertEqual(
            OnboardingSnapshotCacheDecision.effectiveMaxAge(isReady: true, readyMaxAge: ready, incompleteMaxAge: incomplete),
            ready
        )
        XCTAssertEqual(
            OnboardingSnapshotCacheDecision.effectiveMaxAge(isReady: false, readyMaxAge: ready, incompleteMaxAge: incomplete),
            incomplete
        )
    }

    func testExpiredReadySnapshotReadsPermissionsOnlyDuringRebuild() {
        let probe = SnapshotProbe()
        XCTAssertTrue(probe.snapshot(at: .zero).canStartDictating)
        probe.calls = []

        XCTAssertTrue(probe.snapshot(at: .seconds(31)).canStartDictating)
        XCTAssertEqual(probe.calls, [.rebuild, .microphone, .accessibility])
    }

    func testReadySnapshotChecksPermissionsOnEveryHitThenRebuildsAtThirtySeconds() {
        let probe = SnapshotProbe()
        let cached = probe.snapshot(at: .zero)

        for age: Duration in [.seconds(1), .seconds(30) - .nanoseconds(1)] {
            probe.calls = []
            XCTAssertEqual(probe.snapshot(at: age), cached)
            XCTAssertEqual(probe.calls, [.microphone, .accessibility])
        }

        probe.calls = []
        XCTAssertEqual(probe.snapshot(at: .seconds(30)), cached)
        XCTAssertEqual(probe.calls, [.rebuild, .microphone, .accessibility])
    }

    func testMicrophoneRevocationRebuildsImmediately() {
        let probe = SnapshotProbe()
        XCTAssertTrue(probe.snapshot(at: .zero).canStartDictating)
        probe.microphoneAuthorization = .denied
        probe.calls = []

        XCTAssertEqual(probe.snapshot(at: .seconds(1)).brokenRequirements, [.microphone])
        XCTAssertEqual(probe.calls, [.microphone, .rebuild, .microphone, .accessibility])
    }

    func testAccessibilityRevocationRebuildsImmediately() {
        let probe = SnapshotProbe()
        XCTAssertTrue(probe.snapshot(at: .zero).canStartDictating)
        probe.accessibilityTrusted = false
        probe.calls = []

        XCTAssertEqual(probe.snapshot(at: .seconds(1)).brokenRequirements, [.accessibility])
        XCTAssertEqual(probe.calls, [.microphone, .accessibility, .rebuild, .microphone, .accessibility])
    }

    func testIncompleteSnapshotSkipsPermissionChecksUntilTwoSecondExpiry() {
        let probe = SnapshotProbe()
        probe.microphoneAuthorization = .denied
        let cached = probe.snapshot(at: .zero)
        XCTAssertTrue(cached.hasIncompleteRequirements)
        probe.microphoneAuthorization = .authorized
        probe.calls = []

        XCTAssertEqual(probe.snapshot(at: .seconds(2) - .nanoseconds(1)), cached)
        XCTAssertEqual(probe.calls, [])

        XCTAssertTrue(probe.snapshot(at: .seconds(2)).canStartDictating)
        XCTAssertEqual(probe.calls, [.rebuild, .microphone, .accessibility])
    }

    func testCompletedSnapshotStillPreparingChecksPermissionsAndUsesShortTTL() {
        let probe = SnapshotProbe()
        probe.isASRReady = false
        let cached = probe.snapshot(at: .zero)
        XCTAssertFalse(cached.hasIncompleteRequirements)
        XCTAssertFalse(cached.canStartDictating)
        probe.calls = []

        XCTAssertEqual(probe.snapshot(at: .seconds(2) - .nanoseconds(1)), cached)
        XCTAssertEqual(probe.calls, [.microphone, .accessibility])

        probe.isASRReady = true
        probe.calls = []
        XCTAssertTrue(probe.snapshot(at: .seconds(2)).canStartDictating)
        XCTAssertEqual(probe.calls, [.rebuild, .microphone, .accessibility])
    }

    func testFastReadyCheckReturnsNilWhenEmpty() {
        let probe = SnapshotProbe()
        XCTAssertNil(probe.fastReadyCheck(at: .zero))
        XCTAssertEqual(probe.calls, [])
    }

    func testFastReadyCheckFreshReadySkipsRebuildAndRefresh() {
        let probe = SnapshotProbe()
        XCTAssertTrue(probe.snapshot(at: .zero).canStartDictating)
        probe.calls = []

        XCTAssertEqual(
            probe.fastReadyCheck(at: .seconds(30) - .nanoseconds(1)),
            .init(needsBackgroundRefresh: false)
        )
        XCTAssertEqual(probe.calls, [.microphone, .accessibility])
    }

    func testFastReadyCheckExpiredReadyRequestsBackgroundRefreshWithoutRebuild() {
        let probe = SnapshotProbe()
        XCTAssertTrue(probe.snapshot(at: .zero).canStartDictating)
        probe.calls = []

        XCTAssertEqual(
            probe.fastReadyCheck(at: .seconds(30)),
            .init(needsBackgroundRefresh: true)
        )
        XCTAssertEqual(probe.calls, [.microphone, .accessibility])
    }

    func testFastReadyCheckReturnsNilWhenPermissionRevoked() {
        let probe = SnapshotProbe()
        XCTAssertTrue(probe.snapshot(at: .zero).canStartDictating)

        probe.microphoneAuthorization = .denied
        probe.calls = []
        XCTAssertNil(probe.fastReadyCheck(at: .seconds(1)))
        XCTAssertEqual(probe.calls, [.microphone])

        probe.microphoneAuthorization = .authorized
        probe.accessibilityTrusted = false
        probe.calls = []
        XCTAssertNil(probe.fastReadyCheck(at: .seconds(1)))
        XCTAssertEqual(probe.calls, [.microphone, .accessibility])
    }

    func testFastReadyCheckReturnsNilWhenIncomplete() {
        let probe = SnapshotProbe()
        probe.microphoneAuthorization = .denied
        XCTAssertTrue(probe.snapshot(at: .zero).hasIncompleteRequirements)
        probe.microphoneAuthorization = .authorized
        probe.calls = []

        XCTAssertNil(probe.fastReadyCheck(at: .seconds(1)))
        XCTAssertEqual(probe.calls, [])
    }

    private final class SnapshotProbe {
        enum Call: Equatable {
            case microphone
            case accessibility
            case rebuild
        }

        private let start = ContinuousClock.now
        private var cache = OnboardingSnapshotCache()
        var microphoneAuthorization: AVAuthorizationStatus = .authorized
        var accessibilityTrusted = true
        var isASRReady = true
        var calls: [Call] = []

        func snapshot(at age: Duration) -> OnboardingStatusSnapshot {
            cache.snapshot(
                now: start.advanced(by: age),
                permissionsAreValid: { self.readMicrophone() == .authorized && self.readAccessibility() },
                rebuild: rebuild
            )
        }

        func fastReadyCheck(at age: Duration) -> OnboardingSnapshotCache.FastReadyResult? {
            cache.fastReadyCheck(
                now: start.advanced(by: age),
                permissionsAreValid: { self.readMicrophone() == .authorized && self.readAccessibility() }
            )
        }

        private func readMicrophone() -> AVAuthorizationStatus {
            calls.append(.microphone)
            return microphoneAuthorization
        }

        private func readAccessibility() -> Bool {
            calls.append(.accessibility)
            return accessibilityTrusted
        }

        private func rebuild() -> OnboardingStatusSnapshot {
            calls.append(.rebuild)
            return OnboardingStatusSnapshot.evaluate(
                microphoneAuthorization: readMicrophone(),
                selectedMicrophoneName: nil,
                accessibilityTrusted: readAccessibility(),
                hasAttemptedAccessibilitySetup: false,
                hotkeyConfig: .defaults,
                hasPickedHotkey: true,
                selectedModelVersion: .v2,
                modelLibraryURL: URL(fileURLWithPath: "/tmp/models", isDirectory: true),
                selectedModelAvailability: .installed(path: "/tmp/models/parakeet-tdt-0.6b-v2"),
                installedModelVersions: [.v2],
                hasCompletedRequiredSetup: true,
                hasConfirmedModelLocation: true,
                isAudioReady: true,
                isASRReady: isASRReady
            )
        }
    }
}
