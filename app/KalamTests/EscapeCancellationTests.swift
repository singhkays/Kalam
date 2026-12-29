import AppKit
import XCTest
@testable import Kalam_test

@MainActor
final class EscapeCancellationTests: XCTestCase {
    func testEscapeIsSilent() throws {
        let runtime = DictationRuntime()
        runtime.chimeProbe = { XCTFail("Unexpected sound on Escape") }
        let session = runtime.beginSyntheticRecordingForTesting()
        runtime.handleEscapeEvent(try keyDown(), defaults: makeDefaults(escapeCancels: true))
        XCTAssertEqual(runtime.dictationStateForTesting, .cancelled(session: session, reason: .userEsc))
    }

    func testEscapeDuringFinalizationCancelsWorkAndLeavesTeardownWithTheStopTask() async throws {
        let runtime = DictationRuntime()
        let defaults = makeDefaults(escapeCancels: true)
        let session = runtime.beginDictationForTesting(phase: .finalizing)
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
        runtime.setDictationWorkForTesting(session: session, transcription: transcription, stop: stop)

        runtime.handleEscapeEvent(try keyDown(0), defaults: defaults)
        XCTAssertEqual(runtime.dictationStateForTesting, .finalizing(session: session))
        XCTAssertFalse(stop.isCancelled)
        XCTAssertFalse(transcription.isCancelled)

        let escape = try keyDown()
        runtime.handleEscapeEvent(escape, defaults: defaults)
        runtime.handleEscapeEvent(escape, defaults: defaults)
        XCTAssertEqual(runtime.dictationStateForTesting, .cancelled(session: session, reason: .userEsc))
        XCTAssertTrue(stop.isCancelled)
        XCTAssertTrue(transcription.isCancelled)
        await transcription.value
        XCTAssertEqual(finishCount, 1)
        XCTAssertNil(runtime.heldTranscriptForTesting)
    }

    func testEscapeRejectsAnASRResultThatArrivesAfterCancellation() async throws {
        let runtime = DictationRuntime()
        let defaults = makeDefaults(escapeCancels: true)
        let session = runtime.beginDictationForTesting(phase: .transcribing)

        // A checked continuation models a recognizer that returns a normal
        // result even when its caller's task was canceled.
        let (continuations, publish) = AsyncStream.makeStream(of: CheckedContinuation<String, Never>.self)
        let transcription = Task {
            let text = await withCheckedContinuation { continuation in
                publish.yield(continuation)
            }
            XCTAssertTrue(Task.isCancelled)
            XCTAssertFalse(runtime.acceptTranscribedText(text, session: session, destination: nil))
        }
        runtime.setDictationWorkForTesting(session: session, transcription: transcription)
        var waiter = continuations.makeAsyncIterator()
        let next = await waiter.next()
        let result = try XCTUnwrap(next)
        publish.finish()
        runtime.handleEscapeEvent(try keyDown(), defaults: defaults)
        XCTAssertEqual(runtime.dictationStateForTesting, .cancelled(session: session, reason: .userEsc))

        // A newer result can already be committed by the time the canceled
        // recognizer returns. The late text must not replace it.
        let current = runtime.beginDictationForTesting(phase: .transcribing)
        XCTAssertTrue(runtime.acceptTranscribedText("Current transcript", session: current, destination: nil))
        result.resume(returning: "Canceled transcript")
        await transcription.value
        XCTAssertEqual(runtime.dictationStateForTesting, .inserting(session: current))
        XCTAssertNil(runtime.heldTranscriptForTesting)

        runtime.handleEscapeEvent(try keyDown(), defaults: defaults)
        XCTAssertEqual(runtime.heldTranscriptForTesting?.session, current)
        XCTAssertEqual(runtime.heldTranscriptForTesting?.text, "Current transcript")
    }

    func testCancelingNewerDictationDoesNotDiscardEarlierSupersededASR() throws {
        let runtime = DictationRuntime()
        let defaults = makeDefaults(escapeCancels: true)
        let earlier = runtime.beginDictationForTesting(phase: .transcribing)
        let earlierWork = Task { }
        runtime.setDictationWorkForTesting(session: earlier, transcription: earlierWork)

        // The newer session has no transcription task yet. Escape must
        // cancel only its own work, even while the old task is still tracked.
        let newer = runtime.beginDictationForTesting(phase: .recording(locked: false))
        runtime.handleEscapeEvent(try keyDown(), defaults: defaults)

        XCTAssertFalse(earlierWork.isCancelled)
        XCTAssertEqual(runtime.dictationStateForTesting, .cancelled(session: newer, reason: .userEsc))
        XCTAssertFalse(runtime.acceptTranscribedText("Earlier transcript", session: earlier, destination: nil))
        XCTAssertEqual(runtime.heldTranscriptForTesting?.session, earlier)
        XCTAssertEqual(runtime.heldTranscriptForTesting?.text, "Earlier transcript")
    }

    func testEscapeDuringInsertionHoldsCommittedTextForItsDestination() throws {
        let runtime = DictationRuntime()
        let defaults = makeDefaults(escapeCancels: true)
        let session = runtime.beginDictationForTesting(phase: .transcribing)
        let destination = PasteService.Destination(pid: 42, name: "Original Editor", isAlive: { true })
        XCTAssertTrue(runtime.acceptTranscribedText("Committed transcript", session: session, destination: destination))
        let transcription = Task { }
        runtime.setDictationWorkForTesting(session: session, transcription: transcription)

        let escape = try keyDown()
        runtime.handleEscapeEvent(escape, defaults: defaults)
        runtime.handleEscapeEvent(escape, defaults: defaults)

        XCTAssertTrue(transcription.isCancelled)
        XCTAssertEqual(runtime.dictationStateForTesting, .done(session: session, outcome: .held))
        XCTAssertEqual(runtime.heldTranscriptForTesting?.text, "Committed transcript")
        XCTAssertEqual(runtime.heldTranscriptForTesting?.destination?.pid, destination.pid)
    }

    func testDisabledPreferenceKeepsTranscribingAndStillAbandonsPendingStart() throws {
        let runtime = DictationRuntime()
        let defaults = makeDefaults(escapeCancels: false)
        let session = runtime.beginDictationForTesting(phase: .transcribing)
        let transcription = Task { }
        runtime.setDictationWorkForTesting(session: session, transcription: transcription)
        let pendingStart = Task { }
        runtime.setPendingStartForTesting(pendingStart)

        let escape = try keyDown()
        runtime.handleEscapeEvent(escape, defaults: defaults)
        XCTAssertTrue(pendingStart.isCancelled)
        runtime.handleEscapeEvent(escape, defaults: defaults)
        XCTAssertFalse(transcription.isCancelled)
        XCTAssertEqual(runtime.dictationStateForTesting, .transcribing(session: session))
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
