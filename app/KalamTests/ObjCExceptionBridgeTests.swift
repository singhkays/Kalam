import XCTest
@testable import Kalam_test

final class ObjCExceptionBridgeTests: XCTestCase {
    private enum SyntheticSwiftError: Error, Equatable {
        case expectedFailure
    }

    func testReturnsValueWhenBlockSucceeds() throws {
        let value = try ObjCExceptionBridge.catching {
            42
        }
        XCTAssertEqual(value, 42)
    }

    func testRethrowsSwiftErrorUnchanged() {
        XCTAssertThrowsError(try ObjCExceptionBridge.catching {
            throw SyntheticSwiftError.expectedFailure
        }) { error in
            XCTAssertEqual(error as? SyntheticSwiftError, .expectedFailure)
        }
    }

    func testCatchesRealObjCExceptionAsObjCExceptionError() {
        XCTAssertThrowsError(try ObjCExceptionBridge.catching {
            ObjCExceptionBridge.throwTestExceptionForTesting(name: "KalamSyntheticAudioException")
        }) { error in
            XCTAssertEqual(
                error as? ObjCExceptionError,
                ObjCExceptionError(exceptionName: "KalamSyntheticAudioException")
            )
        }
    }
}
