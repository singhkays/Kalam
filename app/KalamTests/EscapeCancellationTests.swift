import AppKit
import XCTest
@testable import Kalam_test

@MainActor
final class EscapeCancellationTests: XCTestCase {
    func testEscapeDuringFinalizationCancelsWorkAndLeavesTeardownWithTheStopTask() async throws {
        let delegate = AppDelegate()
        let defaults = makeDefaults(escapeCancels: true)
        let session = delegate.beginDictationForTesting(phase: .finalizing)
        var finishCount = 0
        let stop = Task {
            try? await Task.sleep(for: .seconds(30))
            finishCount += 1
            return CapturedPCM([0.25])
        }
        let transcription = Task {
            var samples = await stop.value.take()
            defer { samples.secureZero() }
            XCTAssertTrue(Task.isCancelled)
        }
        delegate.setDictationWorkForTesting(session: session, transcription: transcription, stop: stop)

        delegate.handleEscapeEvent(try keyDown(0), defaults: defaults)
        XCTAssertEqual(delegate.dictationStateForTesting, .finalizing(session: session))
        XCTAssertFalse(stop.isCancelled)
        XCTAssertFalse(transcription.isCancelled)

        let escape = try keyDown()
        delegate.handleEscapeEvent(escape, defaults: defaults)
        delegate.handleEscapeEvent(escape, defaults: defaults)
        XCTAssertEqual(delegate.dictationStateForTesting, .cancelled(session: session, reason: .userEsc))
        XCTAssertTrue(stop.isCancelled)
        XCTAssertTrue(transcription.isCancelled)
        await transcription.value
        XCTAssertEqual(finishCount, 1)
        XCTAssertNil(delegate.heldTranscriptForTesting)
    }

    func testEscapeRejectsAnASRResultThatArrivesAfterCancellation() async throws {
        let delegate = AppDelegate()
        let defaults = makeDefaults(escapeCancels: true)
        let session = delegate.beginDictationForTesting(phase: .transcribing)

        // A checked continuation models a recognizer that returns a normal
        // result even when its caller's task was canceled.
        let (continuations, publish) = AsyncStream.makeStream(of: CheckedContinuation<String, Never>.self)
        let transcription = Task {
            let text = await withCheckedContinuation { continuation in
                publish.yield(continuation)
            }
            XCTAssertTrue(Task.isCancelled)
            XCTAssertFalse(delegate.acceptTranscribedText(text, session: session, destination: nil))
        }
        delegate.setDictationWorkForTesting(session: session, transcription: transcription)
        var waiter = continuations.makeAsyncIterator()
        let next = await waiter.next()
        let result = try XCTUnwrap(next)
        publish.finish()
        delegate.handleEscapeEvent(try keyDown(), defaults: defaults)
        XCTAssertEqual(delegate.dictationStateForTesting, .cancelled(session: session, reason: .userEsc))

        // A newer result can already be committed by the time the canceled
        // recognizer returns. The late text must not replace it.
        let current = delegate.beginDictationForTesting(phase: .transcribing)
        XCTAssertTrue(delegate.acceptTranscribedText("Current transcript", session: current, destination: nil))
        result.resume(returning: "Canceled transcript")
        await transcription.value
        XCTAssertEqual(delegate.dictationStateForTesting, .inserting(session: current))
        XCTAssertNil(delegate.heldTranscriptForTesting)

        delegate.handleEscapeEvent(try keyDown(), defaults: defaults)
        XCTAssertEqual(delegate.heldTranscriptForTesting?.session, current)
        XCTAssertEqual(delegate.heldTranscriptForTesting?.text, "Current transcript")
    }

    func testCancelingNewerDictationDoesNotDiscardEarlierSupersededASR() throws {
        let delegate = AppDelegate()
        let defaults = makeDefaults(escapeCancels: true)
        let earlier = delegate.beginDictationForTesting(phase: .transcribing)
        let earlierWork = Task { }
        delegate.setDictationWorkForTesting(session: earlier, transcription: earlierWork)

        // The newer session has no transcription task yet. Escape must
        // cancel only its own work, even while the old task is still tracked.
        let newer = delegate.beginDictationForTesting(phase: .recording(locked: false))
        delegate.handleEscapeEvent(try keyDown(), defaults: defaults)

        XCTAssertFalse(earlierWork.isCancelled)
        XCTAssertEqual(delegate.dictationStateForTesting, .cancelled(session: newer, reason: .userEsc))
        XCTAssertFalse(delegate.acceptTranscribedText("Earlier transcript", session: earlier, destination: nil))
        XCTAssertEqual(delegate.heldTranscriptForTesting?.session, earlier)
        XCTAssertEqual(delegate.heldTranscriptForTesting?.text, "Earlier transcript")
    }

    func testEscapeDuringInsertionHoldsCommittedTextForItsDestination() throws {
        let delegate = AppDelegate()
        let defaults = makeDefaults(escapeCancels: true)
        let session = delegate.beginDictationForTesting(phase: .transcribing)
        let destination = PasteService.Destination(pid: 42, name: "Original Editor", isAlive: { true })
        XCTAssertTrue(delegate.acceptTranscribedText("Committed transcript", session: session, destination: destination))
        let transcription = Task { }
        delegate.setDictationWorkForTesting(session: session, transcription: transcription)

        let escape = try keyDown()
        delegate.handleEscapeEvent(escape, defaults: defaults)
        delegate.handleEscapeEvent(escape, defaults: defaults)

        XCTAssertTrue(transcription.isCancelled)
        XCTAssertEqual(delegate.dictationStateForTesting, .done(session: session, outcome: .held))
        XCTAssertEqual(delegate.heldTranscriptForTesting?.text, "Committed transcript")
        XCTAssertEqual(delegate.heldTranscriptForTesting?.destination?.pid, destination.pid)
    }

    func testDisabledPreferenceKeepsTranscribingAndStillAbandonsPendingStart() throws {
        let delegate = AppDelegate()
        let defaults = makeDefaults(escapeCancels: false)
        let session = delegate.beginDictationForTesting(phase: .transcribing)
        let transcription = Task { }
        delegate.setDictationWorkForTesting(session: session, transcription: transcription)
        let pendingStart = Task { }
        delegate.setPendingStartForTesting(pendingStart)

        let escape = try keyDown()
        delegate.handleEscapeEvent(escape, defaults: defaults)
        XCTAssertTrue(pendingStart.isCancelled)
        delegate.handleEscapeEvent(escape, defaults: defaults)
        XCTAssertFalse(transcription.isCancelled)
        XCTAssertEqual(delegate.dictationStateForTesting, .transcribing(session: session))
    }

    private func keyDown(_ code: UInt16 = 53) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: code
        ))
    }

    private func makeDefaults(escapeCancels: Bool) -> UserDefaults {
        let suite = "EscapeCancellationTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(escapeCancels, forKey: GeneralSettingsKeys.escapeCancelsRecording)
        return defaults
    }
}
