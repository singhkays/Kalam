import XCTest
import CoreAudio
@testable import Kalam_test

final class RecordingStartLatencyTests: XCTestCase {
    func testSummaryNilUntilAllStagesMarked() {
        var probe = RecordingStartLatencyProbe()
        probe.mark(.hotkeyReceived)
        XCTAssertFalse(probe.isComplete)
        XCTAssertNil(probe.summaryLine())
    }

    func testDeltasAreCumulativeFromHotkeyReceived() throws {
        var probe = RecordingStartLatencyProbe()
        let t0 = ContinuousClock.now
        probe.markWithTime(.hotkeyReceived, t0)
        probe.markWithTime(.guardsCompleted, t0 + .milliseconds(10))   // 10 ms after keydown
        probe.markWithTime(.audioPrepared, t0 + .milliseconds(30))     // 30 ms
        probe.markWithTime(.engineStarted, t0 + .milliseconds(90))     // 90 ms
        probe.markWithTime(.indicatorShown, t0 + .milliseconds(95))    // 95 ms
        let line = try XCTUnwrap(probe.summaryLine())
        XCTAssertTrue(line.contains("toGuardsMs=10"))
        XCTAssertTrue(line.contains("toPreparedMs=30"))
        XCTAssertTrue(line.contains("toEngineMs=90"))
        XCTAssertTrue(line.contains("toIndicatorMs=95"))
    }

    func testOutOfOrderMarkIgnored() {
        var probe = RecordingStartLatencyProbe()
        let t0 = ContinuousClock.now
        probe.markWithTime(.hotkeyReceived, t0)
        probe.markWithTime(.engineStarted, t0 + .milliseconds(90))
        // Late reply trying to backfill an earlier stage: must be ignored...
        probe.markWithTime(.guardsCompleted, t0 - .seconds(100))
        // ...so even completing every remaining stage leaves a permanent hole.
        probe.markWithTime(.audioPrepared, t0 + .milliseconds(97))
        probe.markWithTime(.indicatorShown, t0 + .milliseconds(99))
        XCTAssertFalse(probe.isComplete)
        XCTAssertNil(probe.summaryLine())
    }

    func testNonContiguousButOrderedMarksAccepted() throws {
        var probe = RecordingStartLatencyProbe()
        let t0 = ContinuousClock.now
        // Marks arrive out of ORDER (skipping stages) but each is later than its
        // predecessor: acceptance means the late fills complete the sequence.
        probe.markWithTime(.hotkeyReceived, t0)
        probe.markWithTime(.indicatorShown, t0 + .milliseconds(95))
        probe.markWithTime(.audioPrepared, t0 + .milliseconds(97))
        probe.markWithTime(.engineStarted, t0 + .milliseconds(120))
        probe.markWithTime(.guardsCompleted, t0 + .milliseconds(5))   // backward fill, still > hotkeyReceived
        let line = try XCTUnwrap(probe.summaryLine())
        XCTAssertTrue(line.contains("toGuardsMs=5"))
        XCTAssertTrue(line.contains("toPreparedMs=97"))
        XCTAssertTrue(line.contains("toEngineMs=120"))
        XCTAssertTrue(line.contains("toIndicatorMs=95"))
    }
}

// MARK: - Session timing marks + transport tag (Task 0)

final class SessionTimingMarksTests: XCTestCase {
    func testBeginSessionClearsTimestampsButKeepsTransport() {
        let marks = SessionTimingMarks()
        let t0 = ContinuousClock.now
        marks.setTransportTag("bluetooth")
        marks.markEngineStart(at: t0 + .seconds(10))
        marks.markFirstBufferIfNeeded(at: t0 + .seconds(10) + .milliseconds(50))

        marks.beginSession()
        let snap = marks.snapshot()
        XCTAssertNil(snap.engineStartAt)
        XCTAssertNil(snap.firstBufferAt)
        XCTAssertEqual(snap.transportTag, "bluetooth")
    }

    func testFirstBufferMarkIsIdempotentWithinSession() {
        let marks = SessionTimingMarks()
        let t0 = ContinuousClock.now
        marks.beginSession()
        marks.markFirstBufferIfNeeded(at: t0 + .seconds(5))
        marks.markFirstBufferIfNeeded(at: t0 + .seconds(5) + .milliseconds(500))
        marks.markFirstBufferIfNeeded(at: t0 + .seconds(6))
        XCTAssertEqual(marks.snapshot().firstBufferAt, t0 + .seconds(5))
    }

    func testEngineStartLatestWins() {
        let marks = SessionTimingMarks()
        let t0 = ContinuousClock.now
        marks.beginSession()
        marks.markEngineStart(at: t0 + .seconds(1))
        // Recovery path re-starts the engine: the later start supersedes.
        marks.markEngineStart(at: t0 + .seconds(2))
        XCTAssertEqual(marks.snapshot().engineStartAt, t0 + .seconds(2))
    }

    func testSnapshotIsValueCopyNotLiveView() {
        let marks = SessionTimingMarks()
        let t0 = ContinuousClock.now
        marks.setTransportTag("builtin")
        marks.markEngineStart(at: t0 + .seconds(1))
        let snap = marks.snapshot()
        marks.markEngineStart(at: t0 + .seconds(9))
        XCTAssertEqual(snap.engineStartAt, t0 + .seconds(1))      // stale copy unaffected
        XCTAssertEqual(marks.snapshot().engineStartAt, t0 + .seconds(9))
    }

    func testUnmarkedSessionYieldsNilStamps() {
        let marks = SessionTimingMarks(initialTransportTag: "usb")
        let snap = marks.snapshot()
        XCTAssertNil(snap.engineStartAt)
        XCTAssertNil(snap.firstBufferAt)
        XCTAssertEqual(snap.transportTag, "usb")
    }
}

final class AudioTransportTagTests: XCTestCase {
    private func assertLabel(_ raw: UInt32?, _ expected: String, line: UInt = #line) {
        XCTAssertEqual(AudioTransportTag.label(forTransportType: raw), expected, line: line)
    }

    func testKnownTransportsMapToBaselineBuckets() {
        assertLabel(kAudioDeviceTransportTypeBuiltIn, "builtin")
        assertLabel(kAudioDeviceTransportTypeUSB, "usb")
        assertLabel(kAudioDeviceTransportTypeBluetooth, "bluetooth")
        assertLabel(kAudioDeviceTransportTypeBluetoothLE, "bluetooth")
        assertLabel(kAudioDeviceTransportTypeAggregate, "aggregate")
        assertLabel(kAudioDeviceTransportTypeVirtual, "virtual")
        assertLabel(kAudioDeviceTransportTypeAutoAggregate, "virtual")
    }

    func testAbsentAndUnknownInputsClassifyHonesty() {
        assertLabel(nil, "unknown")                       // query unavailable
        assertLabel(0x9999_9999, "other")                // reserved/unmapped value
        XCTAssertEqual(AudioTransportTag.label(forDeviceID: nil), "unknown")
        XCTAssertEqual(AudioTransportTag.label(forDeviceID: 0), "unknown")  // kAudioObjectUnknown
    }
}
