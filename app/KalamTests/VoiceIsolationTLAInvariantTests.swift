import XCTest
@testable import Kalam_test

/// Exhaustive BFS model checker mirroring `app/docs/specs/VoiceIsolation.tla`,
/// plus a refinement check proving `VoiceIsolationPolicy` matches the spec on
/// every reachable policy state and fault-injection tests proving each safety
/// invariant detector catches its violation.
final class VoiceIsolationTLAInvariantTests: XCTestCase {
    private static let devices = ["builtin", "usb", "bt"]
    private static let maxReconfigures = 3

    private enum PolicyMode: String, Hashable {
        case off
        case active
        case fallback
    }

    private enum PreparedGraph: String, Hashable {
        case none
        case raw
        case vp
    }

    private enum EngineState: String, Hashable {
        case idle
        case startingVP
        case startingRaw
        case runningVP
        case runningRaw
        case selfCleaning
    }

    private enum AttemptOutcome: String, Hashable {
        case none
        case started
        case failed
        case timedOut
        case superseded
    }

    private enum WarmPoolSpare: String, Hashable {
        case none
        case raw
        case vp // Only used in fault-injection negative test; unreachable in model.
    }

    private struct ModelState: Hashable {
        var flag: Bool
        var targetDevice: String
        var vpPolicy: PolicyMode
        var policyDevice: String?
        var reconfigCount: Int
        var preparedGraph: PreparedGraph
        var preparedDevice: String?
        var engineState: EngineState
        var boundDevice: String?
        var attemptOutcome: AttemptOutcome
        var warmPoolSpare: WarmPoolSpare
        var fallbackUsedInAttempt: Bool
    }

    private enum Action: String, CaseIterable {
        case toggleFlag
        case switchDevice
        case warmPoolRefill
        case warmPoolInvalidate
        case beginStart
        case vpStartSucceedsExpectedDevice
        case vpStartFailsOrException
        case vpStartDeviceHijacked
        case rawStartSucceeds
        case rawStartFails
        case attemptTimedOutOrSuperseded
        case finishSelfClean
        case stopRecording
        case externalConfigChangeVP
        case windowExpire
    }

    private static func invariantViolations(for s: ModelState) -> [String] {
        var violations: [String] = []

        // 1. TypeOK
        let deviceSet = Set(devices)
        if !deviceSet.contains(s.targetDevice)
            || (s.policyDevice.map { !deviceSet.contains($0) } ?? false)
            || (s.preparedDevice.map { !deviceSet.contains($0) } ?? false)
            || (s.boundDevice.map { !deviceSet.contains($0) } ?? false)
            || s.reconfigCount < 0
            || s.reconfigCount > maxReconfigures + 1 {
            violations.append("TypeOK")
        }

        // 2. NoIdleVPIOSpare
        if s.warmPoolSpare == .vp {
            violations.append("NoIdleVPIOSpare")
        }

        // 3. NoWrongDeviceRunning
        if (s.engineState == .runningVP || s.engineState == .runningRaw)
            && s.boundDevice != s.targetDevice {
            violations.append("NoWrongDeviceRunning")
        }

        // 4. FallbackHonored
        if s.vpPolicy == .fallback && s.policyDevice == s.targetDevice
            && (s.engineState == .startingVP || s.engineState == .runningVP) {
            violations.append("FallbackHonored")
        }

        // 5. FlagOffMeansNoVP
        if !s.flag && (s.engineState == .startingVP || s.engineState == .runningVP) {
            violations.append("FlagOffMeansNoVP")
        }

        // 6. GraphModeMatchesPolicy
        if s.engineState == .runningVP
            && !(s.flag && s.vpPolicy == .active && s.policyDevice == s.targetDevice && s.preparedGraph == .vp) {
            violations.append("GraphModeMatchesPolicy")
        }

        // 7. NoUnattendedRunningEngine
        if (s.attemptOutcome == .timedOut || s.attemptOutcome == .superseded || s.attemptOutcome == .failed)
            && (s.engineState == .runningVP || s.engineState == .runningRaw) {
            violations.append("NoUnattendedRunningEngine")
        }

        // 8. ConfigStormBoundsRetries
        if s.reconfigCount > maxReconfigures && s.vpPolicy != .fallback {
            violations.append("ConfigStormBoundsRetries")
        }

        // 9. BoundedSingleFallbackRetry
        if s.fallbackUsedInAttempt && (s.engineState == .startingVP || s.engineState == .runningVP) {
            violations.append("BoundedSingleFallbackRetry")
        }

        // 10. BluetoothNeverUsesVP
        if s.targetDevice == "bt" && (s.engineState == .startingVP || s.engineState == .runningVP) {
            violations.append("BluetoothNeverUsesVP")
        }

        return violations
    }

    private static func nextStates(from s: ModelState) -> [(Action, ModelState)] {
        var out: [(Action, ModelState)] = []

        // 1. ToggleFlag
        if s.engineState == .idle {
            var n = s
            n.flag.toggle()
            n.vpPolicy = n.flag ? .active : .off
            n.policyDevice = nil
            n.reconfigCount = 0
            out.append((.toggleFlag, n))
        }

        // 2. SwitchDevice(d)
        if s.engineState == .idle {
            for d in devices where d != s.targetDevice {
                var n = s
                n.targetDevice = d
                if n.vpPolicy != .off && d != n.policyDevice {
                    n.vpPolicy = .active
                    n.policyDevice = d
                    n.reconfigCount = 0
                }
                out.append((.switchDevice, n))
            }
        }

        // 3. WarmPoolRefill / WarmPoolInvalidate (strictly raw-only)
        if s.warmPoolSpare == .none {
            var n = s
            n.warmPoolSpare = .raw
            out.append((.warmPoolRefill, n))
        }
        if s.warmPoolSpare == .raw {
            var n = s
            n.warmPoolSpare = .none
            out.append((.warmPoolInvalidate, n))
        }

        // 4. BeginStart
        if s.engineState == .idle {
            var n = s
            n.attemptOutcome = .none
            n.boundDevice = nil
            n.fallbackUsedInAttempt = false
            if s.flag && s.targetDevice != "bt" && s.vpPolicy == .active && (s.policyDevice == nil || s.policyDevice == s.targetDevice) {
                n.engineState = .startingVP
                n.preparedGraph = .vp
                n.preparedDevice = s.targetDevice
                n.policyDevice = s.targetDevice
            } else {
                n.engineState = .startingRaw
                n.preparedGraph = .raw
                n.preparedDevice = s.targetDevice
            }
            out.append((.beginStart, n))
        }

        // 5. VPStartSucceedsExpectedDevice
        if s.engineState == .startingVP {
            var n = s
            n.engineState = .runningVP
            n.boundDevice = s.targetDevice
            n.attemptOutcome = .started
            out.append((.vpStartSucceedsExpectedDevice, n))
        }

        // 6. VPStartFailsOrException
        if s.engineState == .startingVP && !s.fallbackUsedInAttempt {
            var n = s
            n.vpPolicy = .fallback
            n.policyDevice = s.targetDevice
            n.reconfigCount = 0
            n.fallbackUsedInAttempt = true
            n.engineState = .startingRaw
            n.preparedGraph = .raw
            n.preparedDevice = s.targetDevice
            n.boundDevice = nil
            out.append((.vpStartFailsOrException, n))
        }

        // 7. VPStartDeviceHijacked(wrongDev)
        if s.engineState == .startingVP && !s.fallbackUsedInAttempt {
            for wrongDev in devices where wrongDev != s.targetDevice {
                var n = s
                n.vpPolicy = .fallback
                n.policyDevice = s.targetDevice
                n.reconfigCount = 0
                n.fallbackUsedInAttempt = true
                n.engineState = .startingRaw
                n.preparedGraph = .raw
                n.preparedDevice = s.targetDevice
                n.boundDevice = nil
                out.append((.vpStartDeviceHijacked, n))
            }
        }

        // 8. RawStartSucceeds
        if s.engineState == .startingRaw {
            var n = s
            n.engineState = .runningRaw
            n.boundDevice = s.targetDevice
            n.attemptOutcome = .started
            out.append((.rawStartSucceeds, n))
        }

        // 9. RawStartFails
        if s.engineState == .startingRaw {
            var n = s
            n.engineState = .selfCleaning
            n.attemptOutcome = .failed
            n.boundDevice = nil
            out.append((.rawStartFails, n))
        }

        // 10. AttemptTimedOutOrSuperseded
        if s.engineState == .startingVP || s.engineState == .startingRaw {
            for outcome in [AttemptOutcome.timedOut, .superseded] {
                var n = s
                n.engineState = .selfCleaning
                n.attemptOutcome = outcome
                n.boundDevice = nil
                out.append((.attemptTimedOutOrSuperseded, n))
            }
        }

        // 11. FinishSelfClean
        if s.engineState == .selfCleaning {
            var n = s
            n.engineState = .idle
            n.preparedGraph = .none
            n.preparedDevice = nil
            n.boundDevice = nil
            n.attemptOutcome = .none
            n.fallbackUsedInAttempt = false
            out.append((.finishSelfClean, n))
        }

        // 12. StopRecording
        if s.engineState == .runningVP || s.engineState == .runningRaw {
            var n = s
            n.engineState = .idle
            n.boundDevice = nil
            n.attemptOutcome = .none
            n.fallbackUsedInAttempt = false
            out.append((.stopRecording, n))
        }

        // 13. ExternalConfigChangeVP
        if s.vpPolicy == .active
            && s.policyDevice == s.targetDevice
            && (s.engineState == .idle || s.engineState == .runningVP)
            && s.reconfigCount <= maxReconfigures {
            var n = s
            let nextCount = s.reconfigCount + 1
            n.reconfigCount = nextCount
            if nextCount > maxReconfigures {
                n.vpPolicy = .fallback
            }
            n.preparedGraph = .none
            n.preparedDevice = nil
            if s.engineState == .runningVP {
                n.engineState = .selfCleaning
                n.boundDevice = nil
                n.attemptOutcome = .superseded
            }
            out.append((.externalConfigChangeVP, n))
        }

        // 14. WindowExpire
        if s.reconfigCount > 0 && s.vpPolicy == .active {
            var n = s
            n.reconfigCount -= 1
            out.append((.windowExpire, n))
        }

        return out
    }

    private func exploreFullStateSpace() -> (states: Set<ModelState>, firedActions: Set<Action>) {
        var visited = Set<ModelState>()
        var queue: [ModelState] = []
        var firedActions = Set<Action>()

        for device in Self.devices {
            let initState = ModelState(
                flag: false,
                targetDevice: device,
                vpPolicy: .off,
                policyDevice: nil,
                reconfigCount: 0,
                preparedGraph: .none,
                preparedDevice: nil,
                engineState: .idle,
                boundDevice: nil,
                attemptOutcome: .none,
                warmPoolSpare: .none,
                fallbackUsedInAttempt: false
            )
            if visited.insert(initState).inserted {
                queue.append(initState)
            }
        }

        var head = 0
        while head < queue.count {
            let current = queue[head]
            head += 1

            let violations = Self.invariantViolations(for: current)
            XCTAssertTrue(violations.isEmpty, "Invariant(s) \(violations) violated in state: \(current)")
            if !violations.isEmpty { break }

            for (action, next) in Self.nextStates(from: current) {
                firedActions.insert(action)
                if visited.insert(next).inserted {
                    queue.append(next)
                }
            }
        }

        return (visited, firedActions)
    }

    func testExhaustiveTLAStateSpaceSatisfiesAllSafetyInvariants() {
        let (states, firedActions) = exploreFullStateSpace()
        XCTAssertGreaterThan(states.count, 100, "Expected substantial reachable state space")
        XCTAssertEqual(firedActions, Set(Action.allCases), "Every TLA+ action should fire at least once")
    }

    func testLivenessRecoveryFromFallbackAndHijack() {
        let (states, _) = exploreFullStateSpace()

        let startingVPStates = states.filter { $0.engineState == .startingVP }
        XCTAssertFalse(startingVPStates.isEmpty)
        for s in startingVPStates {
            let nexts = Self.nextStates(from: s)
            // After hijack/exception, a path to running_raw on targetDevice exists.
            let rawFallbackStarts = nexts.filter { $0.1.engineState == .startingRaw && $0.1.fallbackUsedInAttempt }
            XCTAssertFalse(rawFallbackStarts.isEmpty, "starting_vp must be able to fall back to starting_raw")
            for (_, fb) in rawFallbackStarts {
                let fbNexts = Self.nextStates(from: fb).map(\.1)
                XCTAssertTrue(fbNexts.contains { $0.engineState == .runningRaw && $0.boundDevice == s.targetDevice })
                XCTAssertTrue(fbNexts.contains { $0.engineState == .selfCleaning && $0.attemptOutcome == .failed })
            }
        }

        // From every idle latched fallback state, switching to a non-BT device OR toggling flag re-enables starting_vp;
        // Bluetooth always stays on raw capture.
        let idleFallbackStates = states.filter { $0.engineState == .idle && $0.vpPolicy == .fallback }
        XCTAssertFalse(idleFallbackStates.isEmpty)
        for s in idleFallbackStates {
            let recoveryMoves = Self.nextStates(from: s).filter { $0.0 == .switchDevice }
            XCTAssertFalse(recoveryMoves.isEmpty)
            for (_, switched) in recoveryMoves {
                if switched.targetDevice == "bt" {
                    let startsRaw = Self.nextStates(from: switched).contains { $0.0 == .beginStart && $0.1.engineState == .startingRaw }
                    XCTAssertTrue(startsRaw, "Bluetooth must always start raw even after switching from a latched device")
                } else {
                    let canStartVP = Self.nextStates(from: switched).contains { $0.0 == .beginStart && $0.1.engineState == .startingVP }
                    XCTAssertTrue(canStartVP, "Switching away from latched device to non-BT must allow starting_vp")
                }
            }

            let toggled = Self.nextStates(from: s).first { $0.0 == .toggleFlag }?.1
            XCTAssertNotNil(toggled)
            let retoggled = toggled.flatMap { Self.nextStates(from: $0).first { $0.0 == .toggleFlag }?.1 }
            XCTAssertNotNil(retoggled)
            if s.targetDevice != "bt" {
                let canStartVPAfterToggle = retoggled.map { r in
                    Self.nextStates(from: r).contains { $0.0 == .beginStart && $0.1.engineState == .startingVP }
                } ?? false
                XCTAssertTrue(canStartVPAfterToggle, "Toggling flag off/on must allow starting_vp on non-BT devices")
            }
        }
    }

    func testSwiftVoiceIsolationPolicyRefinesTLASpec() {
        struct PolicyPair: Hashable {
            let flag: Bool
            let targetDevice: String
            let vpPolicy: PolicyMode
            let policyDevice: String?
            let reconfigCount: Int
            let policy: VoiceIsolationPolicy
            let clockMs: Int64
            let timestamps: [Int64]

            static func == (lhs: PolicyPair, rhs: PolicyPair) -> Bool {
                lhs.flag == rhs.flag
                    && lhs.targetDevice == rhs.targetDevice
                    && lhs.vpPolicy == rhs.vpPolicy
                    && lhs.policyDevice == rhs.policyDevice
                    && lhs.reconfigCount == rhs.reconfigCount
            }

            func hash(into hasher: inout Hasher) {
                hasher.combine(flag)
                hasher.combine(targetDevice)
                hasher.combine(vpPolicy)
                hasher.combine(policyDevice)
                hasher.combine(reconfigCount)
            }
        }

        let startPair = PolicyPair(
            flag: false,
            targetDevice: "builtin",
            vpPolicy: .off,
            policyDevice: nil,
            reconfigCount: 0,
            policy: VoiceIsolationPolicy(enabled: false),
            clockMs: 0,
            timestamps: []
        )

        var visited = Set<PolicyPair>([startPair])
        var queue: [PolicyPair] = [startPair]
        var head = 0

        func assertRefines(_ pair: PolicyPair, context: String) {
            XCTAssertEqual(pair.policy.isEnabled, pair.flag, "isEnabled drift (\(context))")
            XCTAssertEqual(pair.policy.telemetryMode.rawValue, pair.vpPolicy.rawValue, "telemetryMode drift (\(context))")
            XCTAssertEqual(pair.policy.isFallbackLatched, pair.vpPolicy == .fallback, "isFallbackLatched drift (\(context))")
            XCTAssertEqual(pair.policy.activeDeviceKey, pair.policyDevice, "activeDeviceKey drift (\(context))")
        }

        while head < queue.count {
            let cur = queue[head]
            head += 1
            assertRefines(cur, context: "visited")

            // ToggleFlag
            do {
                var p = cur.policy
                let nextFlag = !cur.flag
                p.setEnabled(nextFlag)
                let next = PolicyPair(
                    flag: nextFlag,
                    targetDevice: cur.targetDevice,
                    vpPolicy: nextFlag ? .active : .off,
                    policyDevice: nil,
                    reconfigCount: 0,
                    policy: p,
                    clockMs: cur.clockMs,
                    timestamps: []
                )
                assertRefines(next, context: "ToggleFlag")
                if visited.insert(next).inserted { queue.append(next) }
            }

            // SwitchDevice + BeginAttempt (resolveDesiredPath)
            for d in Self.devices where d != cur.targetDevice {
                var p = cur.policy
                let desired = p.resolveDesiredPath(for: d)
                let nextPolicyMode: PolicyMode = cur.flag ? .active : .off
                let nextPolicyDev: String? = cur.flag ? d : nil
                if cur.flag {
                    XCTAssertEqual(desired, .voiceProcessing)
                } else {
                    XCTAssertEqual(desired, .raw)
                }
                let next = PolicyPair(
                    flag: cur.flag,
                    targetDevice: d,
                    vpPolicy: nextPolicyMode,
                    policyDevice: nextPolicyDev,
                    reconfigCount: 0,
                    policy: p,
                    clockMs: cur.clockMs,
                    timestamps: []
                )
                assertRefines(next, context: "SwitchDevice(\(d))")
                if visited.insert(next).inserted { queue.append(next) }
            }

            // BeginAttempt on current device
            do {
                var p = cur.policy
                let desired = p.resolveDesiredPath(for: cur.targetDevice)
                var nextPolicyDev = cur.policyDevice
                var nextReconfig = cur.reconfigCount
                var nextTimestamps = cur.timestamps
                if cur.flag && cur.vpPolicy == .active {
                    if cur.policyDevice != cur.targetDevice {
                        nextPolicyDev = cur.targetDevice
                        nextReconfig = 0
                        nextTimestamps = []
                    }
                    XCTAssertEqual(desired, .voiceProcessing)
                } else if cur.flag && cur.vpPolicy == .fallback {
                    if cur.policyDevice != cur.targetDevice {
                        nextPolicyDev = cur.targetDevice
                        nextReconfig = 0
                        nextTimestamps = []
                        XCTAssertEqual(desired, .voiceProcessing)
                    } else {
                        if case .rawFallback = desired { } else {
                            XCTFail("Expected rawFallback on latched device \(cur.targetDevice), got \(desired)")
                        }
                    }
                } else {
                    XCTAssertEqual(desired, .raw)
                }
                let next = PolicyPair(
                    flag: cur.flag,
                    targetDevice: cur.targetDevice,
                    vpPolicy: (cur.flag && cur.vpPolicy == .fallback && cur.policyDevice == cur.targetDevice) ? .fallback : (cur.flag ? .active : .off),
                    policyDevice: nextPolicyDev,
                    reconfigCount: nextReconfig,
                    policy: p,
                    clockMs: cur.clockMs,
                    timestamps: nextTimestamps
                )
                assertRefines(next, context: "BeginAttempt")
                if visited.insert(next).inserted { queue.append(next) }
            }

            // RecordFailure (deviceHijacked / objcException)
            if cur.flag && cur.vpPolicy == .active && cur.policyDevice == cur.targetDevice {
                var p = cur.policy
                p.recordFailure(.deviceHijacked, for: cur.targetDevice)
                let next = PolicyPair(
                    flag: cur.flag,
                    targetDevice: cur.targetDevice,
                    vpPolicy: .fallback,
                    policyDevice: cur.targetDevice,
                    reconfigCount: 0,
                    policy: p,
                    clockMs: cur.clockMs,
                    timestamps: []
                )
                assertRefines(next, context: "RecordFailure")
                if visited.insert(next).inserted { queue.append(next) }
            }

            // ExternalConfigChangeVP
            if cur.flag && cur.vpPolicy == .active && cur.policyDevice == cur.targetDevice && cur.reconfigCount <= Self.maxReconfigures {
                var p = cur.policy
                let outcome = p.recordConfigurationChange(at: cur.clockMs, for: cur.targetDevice)
                let nextCount = cur.reconfigCount + 1
                let latched = nextCount > Self.maxReconfigures
                XCTAssertEqual(outcome, latched ? .latchedFallback : .keepVoiceProcessing)
                let next = PolicyPair(
                    flag: cur.flag,
                    targetDevice: cur.targetDevice,
                    vpPolicy: latched ? .fallback : .active,
                    policyDevice: cur.targetDevice,
                    reconfigCount: nextCount,
                    policy: p,
                    clockMs: cur.clockMs + 1,
                    timestamps: latched ? [] : cur.timestamps + [cur.clockMs]
                )
                assertRefines(next, context: "ExternalConfigChangeVP")
                if visited.insert(next).inserted { queue.append(next) }
            }

            // WindowExpire (advance simulated clock past 30 s window)
            if cur.vpPolicy == .active && cur.reconfigCount > 0 {
                var p = cur.policy
                let expireAt = cur.clockMs + VoiceIsolationPolicy.reconfigureWindowMs + 1
                // One new event after expiry clears all stale timestamps, leaving count = 1.
                let outcome = p.recordConfigurationChange(at: expireAt, for: cur.targetDevice)
                XCTAssertEqual(outcome, .keepVoiceProcessing)
                let next = PolicyPair(
                    flag: cur.flag,
                    targetDevice: cur.targetDevice,
                    vpPolicy: .active,
                    policyDevice: cur.targetDevice,
                    reconfigCount: 1,
                    policy: p,
                    clockMs: expireAt + 1,
                    timestamps: [expireAt]
                )
                assertRefines(next, context: "WindowExpire")
                if visited.insert(next).inserted { queue.append(next) }
            }
        }

        XCTAssertEqual(visited.count, 24, "Expected all 24 reachable abstract policy states (3 off + 3 active-unscoped + 12 active-scoped + 3 failure-fallback + 3 storm-fallback)")
    }

    func testInvariantValidatorRejectsViolatingStates() {
        let base = ModelState(
            flag: true,
            targetDevice: "usb",
            vpPolicy: .active,
            policyDevice: "usb",
            reconfigCount: 0,
            preparedGraph: .vp,
            preparedDevice: "usb",
            engineState: .idle,
            boundDevice: nil,
            attemptOutcome: .none,
            warmPoolSpare: .none,
            fallbackUsedInAttempt: false
        )
        XCTAssertTrue(Self.invariantViolations(for: base).isEmpty)

        var badSpare = base; badSpare.warmPoolSpare = .vp
        XCTAssertTrue(Self.invariantViolations(for: badSpare).contains("NoIdleVPIOSpare"))

        var wrongDev = base; wrongDev.engineState = .runningVP; wrongDev.boundDevice = "builtin"
        XCTAssertTrue(Self.invariantViolations(for: wrongDev).contains("NoWrongDeviceRunning"))

        var ignoredFallback = base; ignoredFallback.vpPolicy = .fallback; ignoredFallback.engineState = .startingVP
        XCTAssertTrue(Self.invariantViolations(for: ignoredFallback).contains("FallbackHonored"))

        var vpWhileOff = base; vpWhileOff.flag = false; vpWhileOff.engineState = .runningVP; vpWhileOff.boundDevice = "usb"
        XCTAssertTrue(Self.invariantViolations(for: vpWhileOff).contains("FlagOffMeansNoVP"))

        var mismatchedGraph = base; mismatchedGraph.engineState = .runningVP; mismatchedGraph.boundDevice = "usb"; mismatchedGraph.preparedGraph = .raw
        XCTAssertTrue(Self.invariantViolations(for: mismatchedGraph).contains("GraphModeMatchesPolicy"))

        var unattended = base; unattended.engineState = .runningRaw; unattended.boundDevice = "usb"; unattended.attemptOutcome = .timedOut
        XCTAssertTrue(Self.invariantViolations(for: unattended).contains("NoUnattendedRunningEngine"))

        var storm = base; storm.reconfigCount = Self.maxReconfigures + 1; storm.vpPolicy = .active
        XCTAssertTrue(Self.invariantViolations(for: storm).contains("ConfigStormBoundsRetries"))

        var doubleRetry = base; doubleRetry.fallbackUsedInAttempt = true; doubleRetry.engineState = .startingVP
        XCTAssertTrue(Self.invariantViolations(for: doubleRetry).contains("BoundedSingleFallbackRetry"))

        var btVP = base; btVP.targetDevice = "bt"; btVP.engineState = .startingVP
        XCTAssertTrue(Self.invariantViolations(for: btVP).contains("BluetoothNeverUsesVP"))
    }
}
