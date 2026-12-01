import XCTest
@testable import Kalam_test

@MainActor
final class SettingsScrollIndicatorTimerTests: XCTestCase {
    func testSuccessiveScrollsKeepIndicatorVisibleUntilLatestTimerFinishes() async {
        let firstStarted = AsyncStream<Void>.makeStream()
        let firstDelay = AsyncStream<Void>.makeStream()
        let latestDelay = AsyncStream<Void>.makeStream()
        var firstDuration: Duration?
        var latestDuration: Duration?
        var hideCount = 0

        let first = SettingsScrollIndicatorTimer.restart(replacing: nil, sleep: { duration in
            firstDuration = duration
            firstStarted.continuation.finish()
            for await _ in firstDelay.stream {}
        }, hide: { hideCount += 1 })

        for await _ in firstStarted.stream {}

        let latest = SettingsScrollIndicatorTimer.restart(replacing: first, sleep: { duration in
            latestDuration = duration
            for await _ in latestDelay.stream {}
        }, hide: { hideCount += 1 })

        firstDelay.continuation.finish()
        await first.value
        XCTAssertTrue(first.isCancelled)
        XCTAssertEqual(firstDuration, .milliseconds(600))
        XCTAssertEqual(hideCount, 0, "An obsolete timer hid the indicator after the latest scroll")

        latestDelay.continuation.finish()
        await latest.value
        XCTAssertEqual(latestDuration, .milliseconds(600))
        XCTAssertEqual(hideCount, 1)
    }
}
