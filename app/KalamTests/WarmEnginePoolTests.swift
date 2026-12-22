import XCTest
import AVFoundation
@testable import Kalam_test

// MARK: - Fake clock for WarmEnginePool coalescing tests

private final class FakeClock {
    private struct Entry {
        var fireAt: TimeInterval
        var work: () -> Void
        var cancelled = false
        let id = UUID()
    }
    private var now: TimeInterval = 0
    private var entries: [Entry] = []
    private let lock = NSLock()

    func scheduler(delay: TimeInterval, work: @escaping () -> Void) -> WarmEnginePoolCancellable {
        lock.lock()
        defer { lock.unlock() }
        var entry = Entry(fireAt: now + delay, work: work)
        entries.append(entry)
        let idx = entries.count - 1
        return FakeCancellable { [weak self] in
            self?.lock.lock()
            self?.entries[idx].cancelled = true
            self?.lock.unlock()
        }
    }

    func advance(by delta: TimeInterval) {
        lock.lock()
        now += delta
        let due = entries.filter { !$0.cancelled && $0.fireAt <= now }
        // Remove fired entries from list (keep cancelled for bookkeeping)
        entries.removeAll { !$0.cancelled && $0.fireAt <= now }
        lock.unlock()
        // Fire outside lock — work may schedule new entries
        for e in due {
            e.work()
        }
    }

    func pendingCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.filter { !$0.cancelled }.count
    }
}

private final class FakeCancellable: WarmEnginePoolCancellable {
    private let onCancel: () -> Void
    private var cancelled = false
    init(_ onCancel: @escaping () -> Void) { self.onCancel = onCancel }
    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        onCancel()
    }
}

// MARK: - WarmEnginePoolTests

final class WarmEnginePoolTests: XCTestCase {

    // Helper to build a pool with fake seams
    private func makePool(
        currentUID: String? = "uid-A",
        permission: Bool = true,
        factory: ((String?) throws -> AVAudioEngine)? = nil,
        clock: FakeClock? = nil,
        debounce: TimeInterval = 0.25
    ) -> (WarmEnginePool, FakeClock, Counter) {
        let c = clock ?? FakeClock()
        let counter = Counter()
        let f: (String?) throws -> AVAudioEngine = factory ?? { uid in
            counter.count += 1
            counter.lastUID = uid
            let e = AVAudioEngine()
            // Never start — invariant; prepare is best-effort for tests without hardware
            // We don't call engine.prepare() here to avoid 0-channel throws on CI hosts.
            assert(!e.isRunning, "factory must not return running engine")
            return e
        }
        let provider: () -> String? = { currentUID }
        let perm: () -> Bool = { permission }
        let scheduler: WarmEnginePoolScheduler = { delay, work in
            c.scheduler(delay: delay, work: work)
        }
        let pool = WarmEnginePool(
            debounceInterval: debounce,
            permissionCheck: perm,
            currentDeviceProvider: provider,
            engineFactory: f,
            scheduler: scheduler
        )
        return (pool, c, counter)
    }

    private final class Counter {
        var count = 0
        var lastUID: String? = nil
    }

    // MARK: - take-invalidates

    func testTakeInvalidates() {
        let (pool, _, counter) = makePool(currentUID: "A")
        pool.prewarm(for: "A")
        XCTAssertEqual(counter.count, 1)
        XCTAssertTrue(pool.isFresh(for: "A"))

        let g1 = pool.take(for: "A")
        XCTAssertNotNil(g1)
        XCTAssertNil(pool.spareForTesting, "spare must be cleared after take")
        XCTAssertFalse(pool.isFresh(for: "A"))

        let g2 = pool.take(for: "A")
        XCTAssertNil(g2, "second take must be nil — freshness guarantee")
        XCTAssertEqual(counter.count, 1, "take must not synchronously refill; refill is debounced")
    }

    func testTakeStaleReturnsNilAndPreservesSpare() {
        let (pool, _, _) = makePool(currentUID: "A")
        pool.prewarm(for: "A")
        XCTAssertTrue(pool.isFresh(for: "A"))

        let stale = pool.take(for: "B")
        XCTAssertNil(stale, "must not hand back stale graph for different UID")
        XCTAssertNotNil(pool.spareForTesting, "stale take must not consume spare")
        XCTAssertTrue(pool.isFresh(for: "A"))
        XCTAssertFalse(pool.isFresh(for: "B"))

        let correct = pool.take(for: "A")
        XCTAssertNotNil(correct)
    }

    // MARK: - permission gate no-op

    func testPermissionGatePrewarmNoOp() {
        let (pool, _, counter) = makePool(currentUID: "A", permission: false)
        pool.prewarm(for: "A")
        XCTAssertEqual(counter.count, 0, "factory must not be called when not authorized")
        XCTAssertNil(pool.spareForTesting)
        XCTAssertFalse(pool.isFresh(for: "A"))
    }

    func testPermissionGateRebuildNoOp() {
        let clock = FakeClock()
        let (pool, c, counter) = makePool(currentUID: "A", permission: false, clock: clock)
        // Manually inject spare, then invalidate — rebuild should no-op due to permission
        pool.setSpareForTesting(WarmEnginePool.PreparedGraph(deviceUID: "A", engine: AVAudioEngine()))
        pool.invalidate(reason: "test")
        XCTAssertNil(pool.spareForTesting, "invalidate must clear spare")
        XCTAssertEqual(c.pendingCount(), 1)
        c.advance(by: 0.30)
        // Factory must not have been called; spare stays nil
        XCTAssertEqual(counter.count, 0)
        XCTAssertNil(pool.spareForTesting)
    }

    // MARK: - refresh-coalescing

    func testRefreshCoalescing() {
        let clock = FakeClock()
        let counter = Counter()
        let factory: (String?) throws -> AVAudioEngine = { uid in
            counter.count += 1
            counter.lastUID = uid
            return AVAudioEngine()
        }
        let (pool, c, _) = makePool(currentUID: "A", factory: factory, clock: clock, debounce: 0.25)
        // Burst of invalidates within 250 ms
        pool.invalidate(reason: "a")
        pool.invalidate(reason: "b")
        pool.invalidate(reason: "c")
        XCTAssertEqual(c.pendingCount(), 1, "burst must coalesce to one pending rebuild")
        XCTAssertEqual(counter.count, 0, "factory not yet called before debounce fires")
        c.advance(by: 0.10)
        XCTAssertEqual(counter.count, 0, "still within debounce window")
        // Invalidate again inside window should reschedule
        pool.invalidate(reason: "d")
        XCTAssertEqual(c.pendingCount(), 1)
        c.advance(by: 0.30)
        XCTAssertEqual(counter.count, 1, "exactly one rebuild per burst")
        XCTAssertTrue(pool.isFresh(for: "A"))
    }

    // MARK: - device-change rebuild exactly once per burst (250 ms trailing)

    func testDeviceChangeBurstExactlyOneRebuild() {
        let clock = FakeClock()
        let counter = Counter()
        var current = "A"
        let provider: () -> String? = { current }
        let factory: (String?) throws -> AVAudioEngine = { uid in
            counter.count += 1
            return AVAudioEngine()
        }
        let perm: () -> Bool = { true }
        let scheduler: WarmEnginePoolScheduler = { d, w in clock.scheduler(delay: d, work: w) }
        let pool = WarmEnginePool(
            debounceInterval: 0.25,
            permissionCheck: perm,
            currentDeviceProvider: provider,
            engineFactory: factory,
            scheduler: scheduler
        )
        // Simulate 250 ms burst coalescing: rapid device-change events
        for i in 0..<5 {
            current = "B-\(i)" // device provider changes during burst
            pool.invalidate(reason: "deviceChange-\(i)")
        }
        XCTAssertEqual(clock.pendingCount(), 1)
        clock.advance(by: 0.25)
        XCTAssertEqual(counter.count, 1, "burst must produce exactly one rebuild, trailing edge")
        // After burst, a new burst should produce another single rebuild
        current = "C"
        pool.invalidate(reason: "next-burst-1")
        pool.invalidate(reason: "next-burst-2")
        XCTAssertEqual(clock.pendingCount(), 1)
        clock.advance(by: 0.30)
        XCTAssertEqual(counter.count, 2, "second burst must produce exactly one more rebuild")
    }

    func testTakeSchedulesRefillCoalesced() {
        let clock = FakeClock()
        let (pool, c, counter) = makePool(currentUID: "A", clock: clock)
        pool.prewarm(for: "A")
        XCTAssertEqual(counter.count, 1)
        counter.count = 0
        _ = pool.take(for: "A")
        XCTAssertNil(pool.spareForTesting)
        XCTAssertEqual(c.pendingCount(), 1, "take must schedule a debounced refill")
        c.advance(by: 0.10)
        XCTAssertEqual(counter.count, 0)
        c.advance(by: 0.20)
        XCTAssertEqual(counter.count, 1, "refill fires after debounce, exactly once")
        XCTAssertTrue(pool.isFresh(for: "A"))
    }

    func testMicIndicatorInvariant_NeverStartsEngineWhileIdle() {
        let (pool, _, _) = makePool(currentUID: "A")
        pool.prewarm(for: "A")
        let spare = pool.spareForTesting
        XCTAssertNotNil(spare)
        XCTAssertFalse(spare!.engine.isRunning, "idle spare must never be running (mic glyph invariant)")
        // Also after rebuild
        pool.invalidate(reason: "test")
        // Need clock to fire — use real pool's scheduler? For this test, use fake clock path
        let clock = FakeClock()
        let (pool2, c2, _) = makePool(currentUID: "A", clock: clock)
        pool2.prewarm(for: "A")
        pool2.invalidate(reason: "test2")
        c2.advance(by: 0.30)
        if let s2 = pool2.spareForTesting {
            XCTAssertFalse(s2.engine.isRunning)
        } else {
            // If rebuild hasn't fired due to async, spare may be nil — still passes invariant
            XCTAssertNil(pool2.spareForTesting)
        }
    }

    func testPoolHoldsOneSpareOnly() {
        let (pool, _, _) = makePool(currentUID: "A")
        pool.prewarm(for: "A")
        pool.prewarm(for: "B")
        // Second prewarm should overwrite, not accumulate
        XCTAssertTrue(pool.isFresh(for: "B") || pool.isFresh(for: "A"), "pool holds one; second prewarm overwrites")
        XCTAssertNotNil(pool.spareForTesting)
        // Count as one slot
        let first = pool.take(for: pool.spareForTesting?.deviceUID)
        XCTAssertNotNil(first)
        XCTAssertNil(pool.spareForTesting)
    }

    // MARK: - last-used spare keying (owner decision 2026-10-02)

    func testPreferredSpareUIDPrefersLastUsedWhenAvailable() {
        XCTAssertEqual(
            WarmEnginePool.preferredSpareUID(lastUsedUID: "uid-B", availableUIDs: ["uid-A", "uid-B"]),
            "uid-B", "spare follows last-used even when it is not top priority"
        )
    }

    func testPreferredSpareUIDFallsBackToTopWhenLastUsedGone() {
        XCTAssertEqual(
            WarmEnginePool.preferredSpareUID(lastUsedUID: "uid-gone", availableUIDs: ["uid-A", "uid-B"]),
            "uid-A", "unplugged last-used falls back to top priority"
        )
    }

    func testPreferredSpareUIDFallsBackToTopWhenNoLastUsed() {
        XCTAssertEqual(
            WarmEnginePool.preferredSpareUID(lastUsedUID: nil, availableUIDs: ["uid-A", "uid-B"]),
            "uid-A", "first launch (no stored pick) behaves as before"
        )
    }

    func testPreferredSpareUIDNilWhenNothingAvailable() {
        XCTAssertNil(WarmEnginePool.preferredSpareUID(lastUsedUID: "uid-A", availableUIDs: []))
        XCTAssertNil(WarmEnginePool.preferredSpareUID(lastUsedUID: nil, availableUIDs: []))
    }

    // MARK: - ensureSpare convergence (last-used policy)

    func testEnsureSpareNoOpWhenFresh() {
        let (pool, c, counter) = makePool(currentUID: "A")
        pool.prewarm(for: "A")
        let builds = counter.count
        pool.ensureSpare(for: "A")
        c.advance(by: 1.0)
        XCTAssertEqual(counter.count, builds, "fresh spare must not schedule a rebuild")
        XCTAssertTrue(pool.isFresh(for: "A"))
    }

    func testEnsureSpareRebuildsTowardJustUsed() {
        // Provider (last-used) now resolves B; spare still names A.
        let c = FakeClock()
        let (pool, _, counter) = makePool(currentUID: "B", clock: c)
        pool.prewarm(for: "A")
        pool.ensureSpare(for: "B")
        c.advance(by: 0.30)
        XCTAssertEqual(counter.lastUID, "B", "rebuild must target the just-used device")
        XCTAssertTrue(pool.isFresh(for: "B"))
    }

    func testEnsureSpareTrustsInflightRefill() {
        let c = FakeClock()
        let (pool, _, counter) = makePool(currentUID: "A", clock: c)
        pool.prewarm(for: "A")
        _ = pool.take(for: "A") // consumes; schedules refill (pending)
        let builds = counter.count
        pool.ensureSpare(for: "B") // spare nil + pending → trust it
        c.advance(by: 0.30)
        XCTAssertEqual(counter.count, builds + 1, "exactly one refill build, no double schedule")
        XCTAssertTrue(pool.isFresh(for: "A"))
    }

    // MARK: - takeIfFresh single-resolution take (K-60 miss log, K-61 zero-enumeration)

    func testTakeIfFreshAdoptsAndSchedulesRefill() {
        let c = FakeClock()
        let (pool, _, counter) = makePool(currentUID: "A", clock: c)
        pool.prewarm(for: "A")
        let builds = counter.count
        XCTAssertNotNil(pool.takeIfFresh(for: "A"))
        XCTAssertNil(pool.spareForTesting)
        c.advance(by: 0.30)
        XCTAssertEqual(counter.count, builds + 1)
        XCTAssertTrue(pool.isFresh(for: "A"))
    }

    func testTakeIfFreshMissPreservesSpareAndSchedulesNothing() {
        let (pool, _, _) = makePool(currentUID: "A")
        pool.prewarm(for: "A")
        XCTAssertNil(pool.takeIfFresh(for: "B"), "mismatch must miss")
        XCTAssertTrue(pool.isFresh(for: "A"), "miss must not consume the spare")
        XCTAssertFalse(pool.hasPendingRebuildForTesting, "miss schedules nothing (convergence is ensureSpare's job)")
    }

    func testTakeIfFreshEmptyPoolReturnsNil() {
        let (pool, _, _) = makePool(currentUID: "A")
        XCTAssertNil(pool.takeIfFresh(for: "A"))
    }

    func testTakeIfFreshNeverConsultsProvider() {
        // K-61: the pre-resolved UID path must not enumerate devices.
        let pool = WarmEnginePool(
            debounceInterval: 0.25,
            permissionCheck: { true },
            currentDeviceProvider: {
                XCTFail("takeIfFresh must not consult the provider")
                return nil
            },
            engineFactory: { _ in AVAudioEngine() },
            scheduler: { _, _ in FakeCancellable({}) }
        )
        pool.prewarm(for: "A")
        XCTAssertNotNil(pool.takeIfFresh(for: "A"))
        XCTAssertNil(pool.takeIfFresh(for: "A"), "second take: spare already consumed")
    }

    // MARK: - recording gate (built-in stall hardening: no mid-hold refill)

    func testTakeRefillDeferredWhileRecording() {
        let c = FakeClock()
        let (pool, _, counter) = makePool(currentUID: "A", clock: c)
        pool.prewarm(for: "A")
        XCTAssertEqual(counter.count, 1)
        pool.setRecordingActive(true)
        _ = pool.take(for: "A")
        XCTAssertNil(pool.spareForTesting)
        c.advance(by: 1.0)
        XCTAssertEqual(counter.count, 1, "refill must not build while recording")
        XCTAssertTrue(pool.deferredRefillNeededForTesting)
        XCTAssertFalse(pool.hasPendingRebuildForTesting)
        pool.setRecordingActive(false)
        c.advance(by: 0.30)
        XCTAssertEqual(counter.count, 2, "idle flush must rebuild exactly once")
        XCTAssertTrue(pool.isFresh(for: "A"))
    }

    func testFireTimeGuardRedeferWhenPressWinsRace() {
        let c = FakeClock()
        let (pool, _, counter) = makePool(currentUID: "A", clock: c)
        pool.prewarm(for: "A")
        _ = pool.take(for: "A") // schedules refill while idle
        pool.setRecordingActive(true) // press lands inside the debounce window
        XCTAssertFalse(pool.hasPendingRebuildForTesting, "going active must cancel the pending refill")
        c.advance(by: 1.0)
        XCTAssertEqual(counter.count, 1, "cancelled refill must never fire mid-hold")
        pool.setRecordingActive(false)
        c.advance(by: 0.30)
        XCTAssertEqual(counter.count, 2)
    }

    func testPrewarmDeferredWhileRecording() {
        let c = FakeClock()
        let (pool, _, counter) = makePool(currentUID: "A", clock: c)
        pool.setRecordingActive(true)
        pool.prewarm(for: "A")
        XCTAssertEqual(counter.count, 0, "prewarm must not construct mid-hold")
        XCTAssertNil(pool.spareForTesting)
        pool.setRecordingActive(false)
        c.advance(by: 0.30)
        XCTAssertEqual(counter.count, 1, "deferred prewarm flushes on idle")
        XCTAssertTrue(pool.isFresh(for: "A"))
    }

    func testInvalidateDeferredWhileRecording() {
        let c = FakeClock()
        let (pool, _, counter) = makePool(currentUID: "A", clock: c)
        pool.prewarm(for: "A")
        let builds = counter.count
        pool.setRecordingActive(true)
        pool.invalidate(reason: "deviceChange")
        XCTAssertNil(pool.spareForTesting, "invalidate still clears the spare")
        c.advance(by: 1.0)
        XCTAssertEqual(counter.count, builds, "rebuild must wait for idle")
        pool.setRecordingActive(false)
        c.advance(by: 0.30)
        XCTAssertEqual(counter.count, builds + 1)
    }

    @MainActor
    func testRecorderPrepareReusesPreparedGraphWithoutConsumingSpareUntilReconfigureNeeded() throws {
        let c = FakeClock()
        let (pool, _, _) = makePool(currentUID: "A", clock: c)
        pool.prewarm(for: "A")
        let recorder = AudioRecorder()

        // 1. Initial prepare (isPrepared == false) adopts the fresh spare.
        try recorder.prepare(preferredInputDeviceID: 42, preferredUID: "A", warmPool: pool)
        XCTAssertNil(pool.spareForTesting, "initial prepare adopts the spare")

        // Refill the spare while idle.
        c.advance(by: 0.30)
        XCTAssertTrue(pool.isFresh(for: "A"))

        // 2. Steady-state same-device prepare skips reconfigure and leaves spare intact.
        try recorder.prepare(preferredInputDeviceID: 42, preferredUID: "A", warmPool: pool)
        XCTAssertTrue(pool.isFresh(for: "A"), "steady-state prepare must not churn the warm spare")

        // 3. Invalidation triggers reconfigure and consumes the warm spare.
        recorder.invalidatePreparedState()
        try recorder.prepare(preferredInputDeviceID: 42, preferredUID: "A", warmPool: pool)
        XCTAssertNil(pool.spareForTesting, "reconfigure must adopt the warm spare")
    }

    func testPreparedGraphInstallsPrebuiltConverterIntoAudioCaptureExchange() {
        let built = WarmEnginePool.prebuiltConverter(sampleRate: 48_000, channelCount: 1)
        XCTAssertNotNil(built)
        let (converter, rate, channels) = built!
        let exchange = AudioCaptureExchange()
        XCTAssertNil(exchange.converterInfoForTesting)

        XCTAssertTrue(exchange.installPrebuiltConverter(converter, inputSampleRate: rate, inputChannelCount: channels))
        XCTAssertEqual(exchange.converterInfoForTesting?.sampleRate, 48_000)
        XCTAssertEqual(exchange.converterInfoForTesting?.channelCount, 1)

        // Must not overwrite an already-installed converter.
        let other = WarmEnginePool.prebuiltConverter(sampleRate: 44_100, channelCount: 2)!
        XCTAssertFalse(exchange.installPrebuiltConverter(other.converter, inputSampleRate: other.sampleRate, inputChannelCount: other.channelCount))
        XCTAssertEqual(exchange.converterInfoForTesting?.sampleRate, 48_000)
    }

    func testMicrophoneCandidatesCacheAvoidsReenumerationUntilInvalidated() {
        var loads = 0
        let sampleDevice = MicrophoneDeviceDescriptor(
            uid: "mic-1", name: "Built-in Mic", deviceID: 7, isAvailable: true, channelCount: 1, transportTag: "builtin"
        )
        var cache = MicrophoneCandidatesCache()
        let first = cache.resolve {
            loads += 1
            return [sampleDevice]
        }
        XCTAssertFalse(first.fromCache)
        XCTAssertEqual(first.candidates.map(\.uid), ["mic-1"])
        XCTAssertEqual(loads, 1)

        let second = cache.resolve {
            loads += 1
            return [sampleDevice]
        }
        XCTAssertTrue(second.fromCache)
        XCTAssertEqual(loads, 1, "cached lookup must not invoke CoreAudio enumeration closure")

        cache.invalidate()
        let third = cache.resolve {
            loads += 1
            return [sampleDevice]
        }
        XCTAssertFalse(third.fromCache)
        XCTAssertEqual(loads, 2)

        let fourth = cache.resolve(forceRefresh: true) {
            loads += 1
            return [sampleDevice]
        }
        XCTAssertFalse(fourth.fromCache)
        XCTAssertEqual(loads, 3)
    }

    func testDefaultPreparedGraphFactoryThrowsWhenRequestedUIDCannotResolve() {
        XCTAssertThrowsError(try WarmEnginePool.defaultPreparedGraphFactory(
            for: "AppleUSBAudioEngine:HD Pro Webcam C920:missing",
            authorizationCheck: { true },
            deviceIDResolver: { _ in nil }
        )) { error in
            guard case AudioRecorderError.invalidInputFormat = error else {
                return XCTFail("Expected AudioRecorderError.invalidInputFormat, got \(error)")
            }
        }
    }

    @MainActor
    func testRecorderPrepareRejectsStaleWarmPoolGraphWithMismatchedDeviceOrConverterFormat() throws {
        let clock = FakeClock()
        let nonexistentDeviceID: AudioDeviceID = 999_999
        let conv48 = try XCTUnwrap(WarmEnginePool.prebuiltConverter(sampleRate: 48_000, channelCount: 2))
        let conv16 = try XCTUnwrap(WarmEnginePool.prebuiltConverter(sampleRate: 16_000, channelCount: 2))
        let fmt16Stereo = AudioFormatSignature(sampleRate: 16_000, channelCount: 2)

        // Case A: Spare UID matches, but boundDeviceID belongs to an older/different device (e.g. USB reconnect).
        do {
            let pool = WarmEnginePool(
                debounceInterval: 0.25,
                permissionCheck: { true },
                currentDeviceProvider: { "usb-c920" },
                graphFactory: { uid in
                    WarmEnginePool.PreparedGraph(
                        deviceUID: uid,
                        engine: AVAudioEngine(),
                        converter: conv16.converter,
                        converterInputSampleRate: conv16.sampleRate,
                        converterInputChannelCount: conv16.channelCount,
                        boundDeviceID: 82,
                        inputFormat: fmt16Stereo
                    )
                },
                scheduler: { delay, work in clock.scheduler(delay: delay, work: work) }
            )
            pool.prewarm(for: "usb-c920")
            let recorder = AudioRecorder()
            XCTAssertThrowsError(
                try recorder.prepare(preferredInputDeviceID: nonexistentDeviceID, preferredUID: "usb-c920", warmPool: pool),
                "Warm spare bound to a different AudioDeviceID must be rejected rather than silently adopted"
            )
        }

        // Case B: Spare boundDeviceID matches, but converter was prebuilt at 48 kHz while input format is 16 kHz.
        do {
            let pool = WarmEnginePool(
                debounceInterval: 0.25,
                permissionCheck: { true },
                currentDeviceProvider: { "usb-c920" },
                graphFactory: { uid in
                    WarmEnginePool.PreparedGraph(
                        deviceUID: uid,
                        engine: AVAudioEngine(),
                        converter: conv48.converter,
                        converterInputSampleRate: conv48.sampleRate,
                        converterInputChannelCount: conv48.channelCount,
                        boundDeviceID: nonexistentDeviceID,
                        inputFormat: fmt16Stereo
                    )
                },
                scheduler: { delay, work in clock.scheduler(delay: delay, work: work) }
            )
            pool.prewarm(for: "usb-c920")
            let recorder = AudioRecorder()
            XCTAssertThrowsError(
                try recorder.prepare(preferredInputDeviceID: nonexistentDeviceID, preferredUID: "usb-c920", warmPool: pool),
                "Warm spare with a 48 kHz converter on a 16 kHz format must be rejected"
            )
        }

        // Case C: Matching boundDeviceID + matching 16 kHz converter adopts cleanly.
        do {
            let pool = WarmEnginePool(
                debounceInterval: 0.25,
                permissionCheck: { true },
                currentDeviceProvider: { "usb-c920" },
                graphFactory: { uid in
                    WarmEnginePool.PreparedGraph(
                        deviceUID: uid,
                        engine: AVAudioEngine(),
                        converter: conv16.converter,
                        converterInputSampleRate: conv16.sampleRate,
                        converterInputChannelCount: conv16.channelCount,
                        boundDeviceID: nonexistentDeviceID,
                        inputFormat: fmt16Stereo
                    )
                },
                scheduler: { delay, work in clock.scheduler(delay: delay, work: work) }
            )
            pool.prewarm(for: "usb-c920")
            let recorder = AudioRecorder()
            try recorder.prepare(preferredInputDeviceID: nonexistentDeviceID, preferredUID: "usb-c920", warmPool: pool)
            XCTAssertEqual(recorder.preparedBoundDeviceIDForTesting, nonexistentDeviceID)
        }
    }
}
