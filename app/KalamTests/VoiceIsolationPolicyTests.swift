import XCTest
@testable import Kalam_test

final class VoiceIsolationPolicyTests: XCTestCase {
    func testConfigurationDefaultsTrueAndHonorsExplicitKillSwitch() throws {
        let suite = "VoiceIsolationPolicyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(VoiceIsolationConfiguration.enabledKey, "internal.audio.voiceIsolationEnabled")
        XCTAssertTrue(VoiceIsolationConfiguration.defaultEnabled)
        XCTAssertTrue(VoiceIsolationConfiguration.isEnabled(defaults: defaults))

        defaults.set(false, forKey: VoiceIsolationConfiguration.enabledKey)
        XCTAssertFalse(VoiceIsolationConfiguration.isEnabled(defaults: defaults))

        defaults.set(true, forKey: VoiceIsolationConfiguration.enabledKey)
        XCTAssertTrue(VoiceIsolationConfiguration.isEnabled(defaults: defaults))
    }

    func testSupportsVoiceProcessingSkipsBluetoothOnly() {
        XCTAssertTrue(VoiceIsolationPolicy.supportsVoiceProcessing(transportTag: "builtin"))
        XCTAssertTrue(VoiceIsolationPolicy.supportsVoiceProcessing(transportTag: "usb"))
        XCTAssertTrue(VoiceIsolationPolicy.supportsVoiceProcessing(transportTag: "unknown"))
        XCTAssertTrue(VoiceIsolationPolicy.supportsVoiceProcessing(transportTag: nil))
        XCTAssertFalse(VoiceIsolationPolicy.supportsVoiceProcessing(transportTag: "bluetooth"))
    }

    func testResolveDesiredPathBypassesBluetoothWithoutLatchingFallback() {
        var policy = VoiceIsolationPolicy(enabled: true)
        XCTAssertEqual(policy.resolveDesiredPath(for: "airpods", transportTag: "bluetooth"), .raw)
        XCTAssertFalse(policy.isFallbackLatched)
        XCTAssertNil(policy.fallbackReason)

        XCTAssertEqual(policy.resolveDesiredPath(for: "builtin", transportTag: "builtin"), .voiceProcessing)
        XCTAssertFalse(policy.isFallbackLatched)
        XCTAssertEqual(policy.telemetryMode, .active)
    }

    func testDisabledPolicyResolvesRawAndIgnoresFailuresAndConfigChanges() {
        var policy = VoiceIsolationPolicy(enabled: false)
        XCTAssertFalse(policy.isEnabled)
        XCTAssertFalse(policy.isFallbackLatched)
        XCTAssertEqual(policy.telemetryMode, .off)
        XCTAssertNil(policy.fallbackReason)

        XCTAssertEqual(policy.resolveDesiredPath(for: "usb"), .raw)
        policy.recordFailure(.deviceHijacked, for: "usb")
        XCTAssertFalse(policy.isFallbackLatched)
        XCTAssertEqual(policy.telemetryMode, .off)
        XCTAssertNil(policy.fallbackReason)
        XCTAssertEqual(policy.recordConfigurationChange(at: 0, for: "usb"), .ignored)
        XCTAssertEqual(policy.resolveDesiredPath(for: "usb"), .raw)
    }

    func testEnabledPolicyResolvesVoiceProcessingAndTracksDeviceKey() {
        var policy = VoiceIsolationPolicy(enabled: true)
        XCTAssertTrue(policy.isEnabled)
        XCTAssertEqual(policy.telemetryMode, .active)
        XCTAssertEqual(policy.resolveDesiredPath(for: "usb"), .voiceProcessing)
        XCTAssertEqual(policy.activeDeviceKey, "usb")
        XCTAssertFalse(policy.isFallbackLatched)
    }

    func testRecordFailureLatchesSameDeviceUntilDeviceChanges() {
        var policy = VoiceIsolationPolicy(enabled: true)
        XCTAssertEqual(policy.resolveDesiredPath(for: "usb"), .voiceProcessing)

        policy.recordFailure(.deviceHijacked, for: "usb")
        XCTAssertTrue(policy.isFallbackLatched)
        XCTAssertEqual(policy.telemetryMode, .fallback)
        XCTAssertEqual(policy.fallbackReason, .deviceHijacked)
        XCTAssertEqual(policy.resolveDesiredPath(for: "usb"), .rawFallback(.deviceHijacked))

        // Switching to another mic clears the latch.
        XCTAssertEqual(policy.resolveDesiredPath(for: "builtin"), .voiceProcessing)
        XCTAssertFalse(policy.isFallbackLatched)
        XCTAssertEqual(policy.telemetryMode, .active)
        XCTAssertNil(policy.fallbackReason)
        XCTAssertEqual(policy.activeDeviceKey, "builtin")

        // Returning to usb gives it a fresh try at Voice Processing.
        XCTAssertEqual(policy.resolveDesiredPath(for: "usb"), .voiceProcessing)
        XCTAssertFalse(policy.isFallbackLatched)
        XCTAssertEqual(policy.telemetryMode, .active)
    }

    func testTogglingFlagResetsLatchWhileRedundantSetEnabledPreservesIt() {
        var policy = VoiceIsolationPolicy(enabled: true)
        _ = policy.resolveDesiredPath(for: "usb")
        policy.recordFailure(.objcException, for: "usb")
        XCTAssertTrue(policy.isFallbackLatched)

        // Redundant setEnabled(true) must NOT clear a latched fallback.
        policy.setEnabled(true)
        XCTAssertTrue(policy.isFallbackLatched)
        XCTAssertEqual(policy.resolveDesiredPath(for: "usb"), .rawFallback(.objcException))

        // Toggling off and back on clears the latch.
        policy.setEnabled(false)
        XCTAssertFalse(policy.isEnabled)
        XCTAssertEqual(policy.telemetryMode, .off)
        XCTAssertFalse(policy.isFallbackLatched)

        policy.setEnabled(true)
        XCTAssertTrue(policy.isEnabled)
        XCTAssertEqual(policy.telemetryMode, .active)
        XCTAssertEqual(policy.resolveDesiredPath(for: "usb"), .voiceProcessing)
    }

    func testConfigurationChangeStormWindowInclusiveBoundaryLatchesOnFourthEvent() {
        var policy = VoiceIsolationPolicy(enabled: true)
        XCTAssertEqual(policy.resolveDesiredPath(for: "usb"), .voiceProcessing)

        XCTAssertEqual(policy.recordConfigurationChange(at: 0, for: "usb"), .keepVoiceProcessing)
        XCTAssertEqual(policy.recordConfigurationChange(at: 5_000, for: "usb"), .keepVoiceProcessing)
        XCTAssertEqual(policy.recordConfigurationChange(at: 10_000, for: "usb"), .keepVoiceProcessing)
        XCTAssertFalse(policy.isFallbackLatched)

        // Exactly 30_000 ms later: t = 0 is still inside the inclusive window.
        XCTAssertEqual(policy.recordConfigurationChange(at: 30_000, for: "usb"), .latchedFallback)
        XCTAssertTrue(policy.isFallbackLatched)
        XCTAssertEqual(policy.fallbackReason, .configChangeLoop)
        XCTAssertEqual(policy.telemetryMode, .fallback)
        XCTAssertEqual(policy.resolveDesiredPath(for: "usb"), .rawFallback(.configChangeLoop))

        // Subsequent events while already latched are ignored.
        XCTAssertEqual(policy.recordConfigurationChange(at: 31_000, for: "usb"), .ignored)
    }

    func testConfigurationChangeWindowExpiresAt30001Ms() {
        var policy = VoiceIsolationPolicy(enabled: true)
        _ = policy.resolveDesiredPath(for: "usb")

        XCTAssertEqual(policy.recordConfigurationChange(at: 0, for: "usb"), .keepVoiceProcessing)
        XCTAssertEqual(policy.recordConfigurationChange(at: 5_000, for: "usb"), .keepVoiceProcessing)
        XCTAssertEqual(policy.recordConfigurationChange(at: 10_000, for: "usb"), .keepVoiceProcessing)

        // 30_001 ms later: t = 0 has expired, leaving 3 events in window.
        XCTAssertEqual(policy.recordConfigurationChange(at: 30_001, for: "usb"), .keepVoiceProcessing)
        XCTAssertFalse(policy.isFallbackLatched)

        // 35_000 ms later: t = 5_000 is still inside (35_000 - 5_000 == 30_000), so 4th latches.
        XCTAssertEqual(policy.recordConfigurationChange(at: 35_000, for: "usb"), .latchedFallback)
        XCTAssertEqual(policy.fallbackReason, .configChangeLoop)
    }

    func testConfigurationChangeForDifferentDeviceIsIgnored() {
        var policy = VoiceIsolationPolicy(enabled: true)
        _ = policy.resolveDesiredPath(for: "usb")

        XCTAssertEqual(policy.recordConfigurationChange(at: 0, for: "builtin"), .ignored)
        XCTAssertEqual(policy.recordConfigurationChange(at: 100, for: nil), .ignored)
        XCTAssertFalse(policy.isFallbackLatched)
    }

    func testResetForDeviceChangeClearsFallbackAndWindow() {
        var policy = VoiceIsolationPolicy(enabled: true)
        _ = policy.resolveDesiredPath(for: "usb")
        policy.recordFailure(.enableThrew, for: "usb")
        XCTAssertTrue(policy.isFallbackLatched)

        policy.resetForDeviceChange()
        XCTAssertFalse(policy.isFallbackLatched)
        XCTAssertNil(policy.activeDeviceKey)
        XCTAssertNil(policy.fallbackReason)
        XCTAssertEqual(policy.telemetryMode, .active)
    }
}
