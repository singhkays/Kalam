import XCTest
@testable import Kalam_test

@MainActor
final class TranscriptionFeedbackTests: XCTestCase {
    func testEmptyOrFailedASRAfterNewRecordingLeavesItsIndicatorAlone() async {
        for throwsError in [false, true] {
            let fixture = Fixture()
            let first = fixture.beginTranscribing()
            let (results, release) = AsyncThrowingStream.makeStream(of: String.self)
            let (started, notifyStart) = AsyncStream.makeStream(of: Void.self)
            let completion = Task { @MainActor in
                notifyStart.yield(())
                do {
                    for try await text in results {
                        XCTAssertTrue(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        fixture.finish(.asrEmpty, session: first)
                    }
                } catch {
                    fixture.finish(.asrFailed, session: first)
                }
            }

            for await _ in started { break }
            let next = fixture.beginRecording()
            XCTAssertEqual(fixture.pendingPreserveSession, first)
            if throwsError {
                release.finish(throwing: ASRFailure())
            } else {
                release.yield("  ")
                release.finish()
            }
            await completion.value

            XCTAssertEqual(fixture.state, .recording(session: next, locked: false))
            XCTAssertEqual(fixture.feedback, .recording)
            XCTAssertNil(fixture.pendingPreserveSession)
        }
    }

    func testEmptyPostProcessingAfterNewRecordingKeepsThePreserveEffect() async {
        let fixture = Fixture()
        let first = fixture.beginTranscribing()
        fixture.dispatch(.asrFinished(session: first, result: .text("first dictation")))
        let (results, release) = AsyncStream.makeStream(of: AppDelegate.TranscriptionOutcome.self)
        let completion = Task { @MainActor in
            for await result in results {
                fixture.finish(result, session: first)
            }
        }

        let next = fixture.beginRecording()
        XCTAssertEqual(fixture.effects.suffix(2), [
            .preserveTranscript(session: first, notice: .deferredUntilSettled),
            .cancelWork(sessions: [first])
        ])
        release.yield(.postProcessEmpty)
        release.finish()
        await completion.value

        XCTAssertEqual(fixture.state, .recording(session: next, locked: false))
        XCTAssertEqual(fixture.feedback, .recording)
        XCTAssertEqual(fixture.effects.count, 2)
    }

    func testCurrentEmptyAndFailedASRSettleWithFeedback() {
        let fixture = Fixture()
        let empty = fixture.beginTranscribing()
        fixture.finish(.asrEmpty, session: empty)
        XCTAssertEqual(fixture.state, .done(session: empty, outcome: .empty))
        XCTAssertEqual(fixture.feedback, .info("No speech detected"))

        let failed = fixture.beginTranscribing()
        fixture.finish(.asrFailed, session: failed)
        XCTAssertEqual(fixture.state, .failed(session: failed, reason: .asr))
        XCTAssertEqual(fixture.feedback, .error("Transcription failed", 4.0))
    }

    func testCurrentEmptyPostProcessingSettlesWithFeedback() {
        let fixture = Fixture()
        let session = fixture.beginTranscribing()
        fixture.dispatch(.asrFinished(session: session, result: .text("speech")))
        fixture.finish(.postProcessEmpty, session: session)
        XCTAssertEqual(fixture.state, .done(session: session, outcome: .empty))
        XCTAssertEqual(fixture.feedback, .info("No speech detected"))
    }

    func testCancelledOrAlreadySettledSessionCannotReplaceItsFeedback() {
        let fixture = Fixture()
        let session = fixture.beginTranscribing()
        fixture.finish(.asrFailed, session: session, cancelled: true)
        XCTAssertEqual(fixture.state, .transcribing(session: session))
        XCTAssertEqual(fixture.feedback, .transcribing)

        fixture.dispatch(.escPressed)
        fixture.feedback = .info("Recording canceled")
        fixture.finish(.asrEmpty, session: session)
        XCTAssertEqual(fixture.state, .cancelled(session: session, reason: .userEsc))
        XCTAssertEqual(fixture.feedback, .info("Recording canceled"))
    }

    private struct ASRFailure: Error {}

    @MainActor
    private final class Fixture {
        enum Feedback: Equatable {
            case recording, transcribing, info(String), error(String, TimeInterval?)
        }

        var sessions = RecordingSessionTracker()
        var state: DictationState = .idle
        var feedback: Feedback?
        var effects: [DictationEffect] = []
        var pendingPreserveSession: SessionID?

        func beginRecording() -> SessionID {
            sessions.beginNewRecording()
            let session = sessions.currentSessionID!
            dispatch(.keyDown(session: session))
            dispatch(.captureStarted(session: session, locked: false))
            feedback = .recording
            return session
        }

        func beginTranscribing() -> SessionID {
            let session = beginRecording()
            dispatch(.keyUp(session: session))
            dispatch(.captureEnded(session: session, result: .delivered))
            dispatch(.asrStarted(session: session))
            feedback = .transcribing
            return session
        }

        @discardableResult
        func dispatch(_ event: DictationEvent) -> Bool {
            guard let transition = DictationStateMachine.transition(state, event) else { return false }
            if case .transcribing = state {
                for case .preserveTranscript(let session, _) in transition.effects {
                    pendingPreserveSession = session
                }
            }
            state = transition.next
            effects += transition.effects
            return true
        }

        func finish(_ outcome: AppDelegate.TranscriptionOutcome, session: SessionID, cancelled: Bool = false) {
            AppDelegate.finishTranscription(
                outcome, session: session, currentSession: sessions.currentSessionID, cancelled: cancelled,
                clearPendingPreservation: {
                    if self.pendingPreserveSession == session { self.pendingPreserveSession = nil }
                },
                dispatch: { event, _ in self.dispatch(event) },
                showInfo: { self.feedback = .info($0) },
                showError: { message, action, duration in
                    XCTAssertNil(action)
                    self.feedback = .error(message, duration)
                }
            )
        }
    }
}
