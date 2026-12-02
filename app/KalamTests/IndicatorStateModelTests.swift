import XCTest
@testable import Kalam_test

final class IndicatorStateModelTests: XCTestCase {

    // MARK: - Fallback law (5 states x 3 styles, pinned explicitly)

    func testFallbackLawMatrix() {
        // held/blocked ALWAYS present machined regardless of style;
        // transient states go compact for whisper only.
        let expected: [IndicatorState: [IndicatorStyle: Bool]] = [
            .listening: [.machined: false, .whisper: true],
            .pausing: [.machined: false, .whisper: true],
            .transcribing: [.machined: false, .whisper: true],
            .held: [.machined: false, .whisper: false],
            .blocked: [.machined: false, .whisper: false],
        ]

        for state in [IndicatorState.listening, .pausing, .transcribing, .held, .blocked] {
            for style in IndicatorStyle.allCases {
                XCTAssertEqual(
                    IndicatorStateModel.usesCompactSurface(style: style, state: state),
                    expected[state]?[style],
                    "usesCompactSurface(style: \(style), state: \(state)) violates the fallback law"
                )
            }
        }
    }

    // MARK: - Compact widths

    func testCompactWidthListening() {
        XCTAssertEqual(IndicatorStateModel.compactWidth(state: .listening), 200)
    }

    func testCompactWidthPausing() {
        XCTAssertEqual(IndicatorStateModel.compactWidth(state: .pausing), 200)
    }

    func testCompactWidthTranscribing() {
        XCTAssertEqual(IndicatorStateModel.compactWidth(state: .transcribing), 150)
    }

    func testCompactWidthHeldUsesMachinedFormWidth() {
        XCTAssertEqual(IndicatorStateModel.compactWidth(state: .held), 290)
    }

    func testCompactWidthBlockedUsesMachinedFormWidth() {
        XCTAssertEqual(IndicatorStateModel.compactWidth(state: .blocked), 290)
    }

    func testMachinedFormWidthMatchesControllerMetric() {
        XCTAssertEqual(IndicatorStateModel.machinedFormWidth, 290)
    }
}
