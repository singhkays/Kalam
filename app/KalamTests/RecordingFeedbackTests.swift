import AVFoundation
import XCTest
@testable import Kalam_test

@MainActor
final class RecordingFeedbackTests: XCTestCase {
    func testToggleAcknowledgedBeforeAnyAsyncStartupWork() {
        let overlay = DictationOverlayController()
        let runtime = DictationRuntime(overlay: overlay)
        runtime.handleHotkeyEvent(isDown: true, configuredMode: .toggle)
        XCTAssertTrue(overlay.presentationStateForTesting.presentation.isStarting)
        XCTAssertEqual(runtime.overlayMessageForTesting, "")
        XCTAssertTrue(overlay.isWindowVisibleForTesting)
        runtime.handleHotkeyEvent(isDown: false, configuredMode: .toggle)
        runtime.handleHotkeyEvent(isDown: true, configuredMode: .toggle)
        XCTAssertNil(runtime.startWorkForTesting)
        XCTAssertFalse(overlay.presentationStateForTesting.isAnimating)
    }

    func testAcknowledgementUsesListeningGeometryWithoutStartingTextAndCannotHideNewerState() {
        let overlay = DictationOverlayController()
        defer { overlay.hide() }
        let state = overlay.presentationStateForTesting
        overlay.showStarting()
        XCTAssertTrue(state.presentation.isStarting)
        XCTAssertFalse(state.presentation.isRecording)
        XCTAssertEqual(state.presentation.message, "")
        XCTAssertNil(state.presentation.canonicalState)
        let startingSize = overlay.windowFrameForTesting?.size
        overlay.showRecording(isHoldMode: false)
        overlay.hideIfStarting()
        XCTAssertEqual(overlay.windowFrameForTesting?.size, startingSize)
        XCTAssertTrue(state.isAnimating)
        XCTAssertEqual(state.presentation.canonicalState, .listening)
        overlay.showError("Microphone unavailable", action: nil)
        overlay.hideIfStarting()
        XCTAssertTrue(state.isAnimating)
        XCTAssertEqual(state.presentation.message, "Microphone unavailable")
    }

    func testHeldActionsSurviveAnAbortedPress() {
        let overlay = DictationOverlayController()
        defer { overlay.hide() }
        overlay.showHeldTranscript(message: "Held")
        overlay.showStarting()
        overlay.hideIfStarting()
        XCTAssertTrue(overlay.isShowingHeldTranscriptForTesting)
    }

    func testDuckingWaitsForAudiblePopTransientAndBoundsAStuckPlayer() async {
        // Normal Pop.aiff playback stays isPlaying == true for ~1.6s; ducking must
        // release right after the audible transient (~160 ms), not wait for 600 ms.
        var normalMs = 0
        await DictationRuntime.waitForCue(sleep: { normalMs += Int($0.components.attoseconds / 1_000_000_000_000_000) }) {
            (isPlaying: normalMs < 1600, currentTime: Double(normalMs) / 1000.0)
        }
        XCTAssertEqual(normalMs, 160)

        // Delayed HAL start: currentTime stays at 0 for the first 140 ms, then advances.
        var delayedMs = 0
        await DictationRuntime.waitForCue(sleep: { delayedMs += Int($0.components.attoseconds / 1_000_000_000_000_000) }) {
            (isPlaying: true, currentTime: Double(max(0, delayedMs - 140)) / 1000.0)
        }
        XCTAssertEqual(delayedMs, 300)

        // Already-finished player exits at the 120 ms floor.
        var finishedMs = 0
        await DictationRuntime.waitForCue(sleep: { finishedMs += Int($0.components.attoseconds / 1_000_000_000_000_000) }) {
            (isPlaying: false, currentTime: 0)
        }
        XCTAssertEqual(finishedMs, 120)

        // Stuck player (isPlaying == true, currentTime == 0 forever) caps at 600 ms.
        var stuckMs = 0
        await DictationRuntime.waitForCue(sleep: { stuckMs += Int($0.components.attoseconds / 1_000_000_000_000_000) }) {
            (isPlaying: true, currentTime: 0)
        }
        XCTAssertEqual(stuckMs, 600)
    }

    func testSystemPopCueDecodes() throws {
        let player = try AVAudioPlayer(contentsOf: DictationRuntime.recordingCueURL)
        XCTAssertGreaterThan(player.duration, DictationRuntime.recordingCueAudibleDuration)
    }
}
