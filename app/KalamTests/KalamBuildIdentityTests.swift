import XCTest
@testable import Kalam_test

final class KalamBuildIdentityTests: XCTestCase {
    func testProductionReleaseIdentity() {
        let id = KalamBuildIdentity(
            appName: "Kalam",
            shortVersion: "1.4",
            buildNumber: "1",
            bundleIdentifier: "singhkays.Kalam"
        )
        XCTAssertTrue(id.isProductionRelease)
        XCTAssertEqual(id.menuHeaderTitle, "Kalam 1.4")
        XCTAssertEqual(id.settingsVersionString, "1.4")
        XCTAssertEqual(id.quitMenuTitle, "Quit Kalam")
        XCTAssertEqual(id.detailTooltip, "singhkays.Kalam · 1.4 (1)")
    }

    func testLatencyVariantIdentity() {
        let id = KalamBuildIdentity(
            appName: "Kalam Latency v6",
            shortVersion: "1.2",
            buildNumber: "6",
            bundleIdentifier: "singhkays.Kalam.LatencyV6"
        )
        XCTAssertFalse(id.isProductionRelease)
        XCTAssertEqual(id.menuHeaderTitle, "Kalam Latency v6 · Build 6")
        XCTAssertEqual(id.settingsVersionString, "1.2 (6)")
        XCTAssertEqual(id.quitMenuTitle, "Quit Kalam Latency v6")
        XCTAssertEqual(id.detailTooltip, "singhkays.Kalam.LatencyV6 · 1.2 (6)")
    }

    func testVariantWithoutBuildNumber() {
        for build: String? in [nil, ""] {
            let id = KalamBuildIdentity(
                appName: "Kalam-test",
                shortVersion: "1.4",
                buildNumber: build,
                bundleIdentifier: "singhkays.Kalam-test"
            )
            XCTAssertFalse(id.isProductionRelease)
            XCTAssertEqual(id.menuHeaderTitle, "Kalam-test 1.4")
            XCTAssertEqual(id.settingsVersionString, "1.4")
            XCTAssertEqual(id.quitMenuTitle, "Quit Kalam-test")
            XCTAssertEqual(id.detailTooltip, "singhkays.Kalam-test · 1.4")
        }
    }
}
