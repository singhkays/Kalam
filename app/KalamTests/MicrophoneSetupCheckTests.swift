import Combine
import XCTest
@testable import Kalam_test

@MainActor
final class MicrophoneSetupCheckTests: XCTestCase {
    func testMeterAndRecordingFollowSameDefault() {
        let config = MicrophonePriorityConfiguration(priorityUIDs: [], knownDeviceNames: [:])
        for id: UInt32 in [2, 1] {
            let route = MicrophoneDeviceService.mergedPriorityList(config: config, available: microphoneFixtures, defaultInput: { id })
            let meter = MicrophoneDeviceService.setupInputUID(
                config: config, available: microphoneFixtures, defaultInput: { id }
            )
            XCTAssertEqual(meter, microphoneFixtures[Int(id) - 1].uid)
            XCTAssertEqual(route.first?.uid, meter)
        }
    }


    func testStopDuringStartupSkipsReadingAndKeepsOwnershipUntilTeardown() async throws {
        let capture = TestLevelCapture(holdStartup: true)
        let check = MicrophoneSetupCheck(capture: capture, isAuthorized: { true })
        var events = capture.events.makeAsyncIterator()
        XCTAssertEqual(check.phase, .idle)

        let run = try XCTUnwrap(check.start(selectedUID: "selected"))
        let first = await events.next()
        XCTAssertEqual(first, .start("selected"))
        check.stop()
        XCTAssertEqual(check.phase, .stopping)
        XCTAssertNil(check.start(selectedUID: "another"))

        await capture.finishStarting()
        await run.value
        let second = await events.next()

        XCTAssertEqual(second, .stop)
        XCTAssertEqual(check.phase, .idle)
        XCTAssertEqual(check.level, 0)
    }

    func testStopDuringReadDiscardsTheLateLevel() async throws {
        let capture = TestLevelCapture(holdRead: true)
        let check = MicrophoneSetupCheck(capture: capture, isAuthorized: { true })
        var events = capture.events.makeAsyncIterator()
        var levels: [Double] = []
        let observation = check.$level.sink { levels.append($0) }
        defer { observation.cancel() }

        let run = try XCTUnwrap(check.start(selectedUID: nil))
        let first = await events.next()
        let second = await events.next()
        XCTAssertEqual(first, .start(nil))
        XCTAssertEqual(second, .read)

        check.stop()
        await capture.finishReading()
        await run.value

        let third = await events.next()
        XCTAssertEqual(third, .stop)
        XCTAssertEqual(check.phase, .idle)
        XCTAssertEqual(levels.filter { $0 > 0 }, [])
    }

    func testSuccessfulReadingAndDictationHandoff() async throws {
        let capture = TestLevelCapture(holdStop: true)
        let check = MicrophoneSetupCheck(capture: capture, isAuthorized: { true })
        let (levels, report) = AsyncStream<Double>.makeStream()
        var readings = levels.makeAsyncIterator()
        let observation = check.$level.filter { $0 > 0 }.sink { report.yield($0) }
        defer { observation.cancel() }
        let run = try XCTUnwrap(check.start(selectedUID: "chosen"))

        let level = await readings.next()
        XCTAssertEqual(level, 0.75)
        XCTAssertEqual(check.phase, .checking)

        let handoff = Task { await check.stopAndWait() }
        var events = capture.events.makeAsyncIterator()
        while let event = await events.next(), event != .stop {}
        XCTAssertEqual(check.phase, .stopping)
        XCTAssertEqual(check.level, 0)
        XCTAssertNil(check.start(selectedUID: "another"))

        await capture.finishStopping()
        await handoff.value
        await run.value
        XCTAssertEqual(check.phase, .idle)
    }

    func testPermissionLossDuringReadStopsAndClearsMeter() async throws {
        let capture = TestLevelCapture(holdRead: true)
        var authorized = true
        let check = MicrophoneSetupCheck(capture: capture, isAuthorized: { authorized })
        var events = capture.events.makeAsyncIterator()
        let run = try XCTUnwrap(check.start(selectedUID: nil))
        _ = await events.next()
        _ = await events.next()

        authorized = false
        await capture.finishReading()
        await run.value

        let last = await events.next()
        XCTAssertEqual(last, .stop)
        XCTAssertEqual(check.phase, .failed("Microphone access is off. Check System Settings and try again."))
        XCTAssertEqual(check.level, 0)
        XCTAssertNil(check.start(selectedUID: nil))
    }

    func testCaptureErrorStopsAndAllowsRetry() async throws {
        let capture = TestLevelCapture(failRead: true)
        let check = MicrophoneSetupCheck(capture: capture, isAuthorized: { true })
        var events = capture.events.makeAsyncIterator()

        for _ in 0..<2 {
            let run = try XCTUnwrap(check.start(selectedUID: "chosen"))
            await run.value

            let first = await events.next()
            let second = await events.next()
            let third = await events.next()
            XCTAssertEqual(first, .start("chosen"))
            XCTAssertEqual(second, .read)
            XCTAssertEqual(third, .stop)
            guard case .failed = check.phase else { return XCTFail("Expected capture failure") }
            XCTAssertEqual(check.level, 0)
        }
    }

    func testExpiredCheckStopsWithoutReading() async throws {
        let capture = TestLevelCapture()
        let check = MicrophoneSetupCheck(capture: capture, duration: .zero, isAuthorized: { true })
        var events = capture.events.makeAsyncIterator()
        let run = try XCTUnwrap(check.start(selectedUID: "chosen"))
        await run.value

        let first = await events.next()
        let second = await events.next()
        XCTAssertEqual(first, .start("chosen"))
        XCTAssertEqual(second, .stop)
        XCTAssertEqual(check.phase, .idle)
    }
}

private actor TestLevelCapture: MicrophoneLevelCapture {
    enum Event: Equatable {
        case start(String?)
        case read
        case stop
    }

    nonisolated let events: AsyncStream<Event>
    private let report: AsyncStream<Event>.Continuation
    private let holdStartup: Bool
    private let holdRead: Bool
    private let holdStop: Bool
    private let failRead: Bool
    private var startupGate: CheckedContinuation<Void, Never>?
    private var readGate: CheckedContinuation<Void, Never>?
    private var stopGate: CheckedContinuation<Void, Never>?

    init(holdStartup: Bool = false, holdRead: Bool = false, holdStop: Bool = false, failRead: Bool = false) {
        (events, report) = AsyncStream.makeStream()
        self.holdStartup = holdStartup
        self.holdRead = holdRead
        self.holdStop = holdStop
        self.failRead = failRead
    }

    func start(selectedUID: String?) async throws {
        if holdStartup {
            await withCheckedContinuation {
                startupGate = $0
                report.yield(.start(selectedUID))
            }
        } else {
            report.yield(.start(selectedUID))
        }
    }

    func readLevel() async throws -> Double {
        if holdRead {
            await withCheckedContinuation {
                readGate = $0
                report.yield(.read)
            }
        } else {
            report.yield(.read)
        }
        if failRead { throw CocoaError(.fileReadUnknown) }
        return 0.75
    }

    func stop() async {
        if holdStop {
            await withCheckedContinuation {
                stopGate = $0
                report.yield(.stop)
            }
        } else {
            report.yield(.stop)
        }
    }

    func finishStarting() {
        startupGate?.resume()
        startupGate = nil
    }

    func finishReading() {
        readGate?.resume()
        readGate = nil
    }

    func finishStopping() {
        stopGate?.resume()
        stopGate = nil
    }
}
