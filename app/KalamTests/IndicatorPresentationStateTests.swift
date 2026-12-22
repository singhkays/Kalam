import XCTest
@testable import Kalam_test

/// Phase 2 probe: the published presentation state must replace its whole value
/// exactly once per transition and keep timer ticks out of the revision count.
@MainActor
final class IndicatorPresentationStateTests: XCTestCase {

    func testPublishReplacesTheWholePresentationAndBumpsRevisionOnce() {
        let state = IndicatorPresentationState()
        let before = state.revision

        var presentation = IndicatorPresentationState.Presentation()
        presentation.message = "Transcribing…"
        presentation.canonicalState = .transcribing
        state.publish(
            presentation: presentation,
            session: IndicatorPresentationState.Session(style: .whisper, reduceMotion: false)
        )

        XCTAssertEqual(state.revision, before + 1, "exactly one publish per transition")
        XCTAssertEqual(state.presentation.message, "Transcribing…")
        XCTAssertEqual(state.session.style, .whisper)
        XCTAssertEqual(state.presentation.canonicalState, .transcribing)
    }

    func testPublishElapsedMovesOnlyTheClock() {
        let state = IndicatorPresentationState()
        let before = state.revision

        state.publishElapsed("00:07")

        XCTAssertEqual(state.elapsed, "00:07")
        XCTAssertEqual(state.revision, before, "timer ticks never count as transitions")
    }

    func testWaveformIngestPushesOneBarThroughThePureMath() {
        let state = IndicatorPresentationState()
        let loud: [Float] = [0.5, -0.5, 0.5, -0.5]

        for _ in 0..<3 {
            state.waveform.ingest(samples: loud, active: true)
        }

        XCTAssertEqual(state.waveform.envelope.history.count, 3)
    }

    func testWaveformResetReturnsToSilence() {
        let state = IndicatorPresentationState()
        let loud: [Float] = [0.5, -0.5, 0.5, -0.5]
        state.waveform.ingest(samples: loud, active: true)

        state.waveform.reset()

        XCTAssertTrue(state.waveform.envelope.history.isEmpty)
        XCTAssertEqual(state.waveform.glyph.smoothed, [0.0, 0.0, 0.0])
    }

    func testWaveformAndGlyphIngestStayIndependentForStyleGating() {
        let state = IndicatorPresentationState()
        let loud: [Float] = (0..<512).map { $0.isMultiple(of: 2) ? 0.5 : -0.5 }

        // Machined style only ingests envelope — glyph stays at rest.
        state.waveform.ingest(samples: loud, active: true)
        XCTAssertEqual(state.waveform.envelope.history.count, 1)
        XCTAssertEqual(state.waveform.glyph.smoothed, [0.0, 0.0, 0.0])

        state.waveform.reset()

        // Whisper style only ingests glyph — envelope stays empty.
        state.waveform.ingestGlyph(samples: loud)
        XCTAssertTrue(state.waveform.envelope.history.isEmpty)
        XCTAssertGreaterThan(state.waveform.glyph.smoothed.max() ?? 0, 0)
    }

    func testIndicatorRingLayerCacheBuildsConicAndGlowTexturesAndManagesSweepLifecycle() {
        let cache = IndicatorRingTextureCache.shared
        let conic = cache.conicImage(span: 480, scale: 2.0)
        let glow = cache.glowMaskImage(size: CGSize(width: 240, height: 72), cornerRadius: 14, scale: 2.0)
        XCTAssertNotNil(conic)
        XCTAssertNotNil(glow)
        XCTAssertEqual(conic?.width, 960)
        XCTAssertEqual(conic?.height, 960)
        XCTAssertGreaterThan(glow?.width ?? 0, 480)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 72),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let host = IndicatorRingHostView(frame: NSRect(x: 0, y: 0, width: 240, height: 72))
        window.contentView?.addSubview(host)
        host.layout()
        host.update(period: IndicatorTokens.ringTranscribingPeriod, cornerRadius: 14, isAnimating: true)
        XCTAssertTrue(host.hasSweepAnimationForTesting)

        host.update(period: IndicatorTokens.ringTranscribingPeriod, cornerRadius: 14, isAnimating: false)
        XCTAssertFalse(host.hasSweepAnimationForTesting)
    }

    func testShimmerDotsAndBreathingDotAttachAndRemoveCAAnimationsWithIsAnimating() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 72),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        let shimmer = ShimmerDotsHostView(frame: NSRect(x: 0, y: 0, width: 18, height: 4))
        window.contentView?.addSubview(shimmer)
        shimmer.layout()
        shimmer.update(isAnimating: true)
        XCTAssertTrue(shimmer.hasShimmerAnimationForTesting)
        shimmer.update(isAnimating: false)
        XCTAssertFalse(shimmer.hasShimmerAnimationForTesting)

        let dot = BreathingDotHostView(frame: NSRect(x: 0, y: 0, width: 7, height: 7))
        window.contentView?.addSubview(dot)
        dot.layout()
        dot.update(isAnimating: true)
        XCTAssertTrue(dot.hasBreathingAnimationForTesting)
        dot.update(isAnimating: false)
        XCTAssertFalse(dot.hasBreathingAnimationForTesting)
    }
}