import XCTest
@testable import Kalam_test

@MainActor
final class EmptyRecordingStopTests: XCTestCase {
    func testCurrentEmptyStopSettlesAndTheNextDictationCanRecord() {
        var fixture = Fixture()
        let first = fixture.beginRecording()
        fixture.stop(first)

        fixture.finishEmpty(first)
        XCTAssertEqual(fixture.state, .done(session: first, outcome: .empty))
        XCTAssertEqual(fixture.feedback, .info("No audio captured"))

        let next = fixture.beginRecording()
        XCTAssertNotEqual(first, next)
        XCTAssertEqual(fixture.state, .recording(session: next, locked: false))
        XCTAssertEqual(fixture.feedback, .recording)
        XCTAssertTrue(fixture.effects.isEmpty, "Starting from a settled session needs no cancellation")

        fixture.stop(next)
        fixture.dispatch(.captureEnded(session: next, result: .delivered))
        fixture.dispatch(.asrFinished(session: next, result: .text("next dictation")))
        fixture.dispatch(.insertSucceeded(session: next, outcome: .pasted))
        XCTAssertEqual(fixture.state, .done(session: next, outcome: .pasted))
    }

    func testStaleEmptyStopCannotChangeNewRecordingOrItsOverlay() {
        var fixture = Fixture()
        let first = fixture.beginRecording()
        fixture.stop(first)
        let next = fixture.beginRecording()
        let effects = fixture.effects

        for interrupted in [false, true] {
            fixture.finishEmpty(first, interrupted: interrupted)
            XCTAssertEqual(fixture.state, .recording(session: next, locked: false))
            XCTAssertEqual(fixture.feedback, .recording)
            XCTAssertEqual(fixture.effects, effects)
        }
    }

    func testCancelledEmptyStopLeavesCurrentFeedbackAlone() {
        var fixture = Fixture()
        let session = fixture.beginRecording()
        fixture.stop(session)
        fixture.dispatch(.escPressed)
        fixture.feedback = .info("Recording canceled")

        fixture.finishEmpty(session, cancelled: true)
        XCTAssertEqual(fixture.state, .cancelled(session: session, reason: .userEsc))
        XCTAssertEqual(fixture.feedback, .info("Recording canceled"))
    }

    func testCurrentInterruptedEmptyStopKeepsMicrophoneAction() {
        var fixture = Fixture()
        let session = fixture.beginRecording()
        fixture.stop(session)

        fixture.finishEmpty(session, interrupted: true)
        XCTAssertEqual(fixture.state, .done(session: session, outcome: .empty))
        XCTAssertEqual(fixture.feedback, .microphoneError("Microphone disconnected before it captured audio", 5.0))
    }

    private struct Fixture {
        enum Feedback: Equatable {
            case recording, transcribing, info(String), microphoneError(String, TimeInterval?)
        }

        var sessions = RecordingSessionTracker()
        var state: DictationState = .idle
        var feedback: Feedback?
        var effects: [DictationEffect] = []

        mutating func beginRecording() -> SessionID {
            sessions.beginNewRecording()
            let id = sessions.currentSessionID!
            dispatch(.keyDown(session: id))
            dispatch(.captureStarted(session: id, locked: false))
            feedback = .recording
            return id
        }

        mutating func stop(_ session: SessionID) {
            dispatch(.keyUp(session: session))
            feedback = .transcribing
        }

        mutating func dispatch(_ event: DictationEvent) {
            guard let transition = DictationStateMachine.transition(state, event) else {
                return XCTFail("Unexpected event \(event) in \(state)")
            }
            state = transition.next
            effects += transition.effects
        }

        @MainActor
        mutating func finishEmpty(_ session: SessionID, cancelled: Bool = false, interrupted: Bool = false) {
            AppDelegate.finishEmptyStop(
                session: session, currentSession: sessions.currentSessionID,
                cancelled: cancelled, interrupted: interrupted,
                dispatch: { event, _ in dispatch(event) },
                showInfo: { feedback = .info($0) },
                showError: { message, action, duration in
                    guard case .openMicrophoneSettings? = action else {
                        return XCTFail("Expected microphone settings action")
                    }
                    feedback = .microphoneError(message, duration)
                }
            )
        }
    }
}
