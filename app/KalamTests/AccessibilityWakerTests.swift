import ApplicationServices
import XCTest
@testable import Kalam_test

final class AccessibilityWakerTests: XCTestCase {
    func testResolvedFocusSkipsWake() {
        let result = AccessibilityWaker.resolveRecordingFocus(pid: 42, resolve: { 17 }, wake: { _ in
            XCTFail("Focus resolution already contacted AX")
        })
        XCTAssertEqual(result, 17)
    }

    func testPartialAXWakesOnlyThePinnedDestinationAndKeepsFocusUnresolved() {
        var woken: [pid_t] = []
        let result: Int? = AccessibilityWaker.resolveRecordingFocus(
            pid: 42, resolve: { nil }, wake: { woken.append($0) }
        )
        XCTAssertNil(result)
        XCTAssertEqual(woken, [42])
    }
}
