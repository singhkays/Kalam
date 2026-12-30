import XCTest
@testable import Kalam_test

final class SessionDiagnosticsTests: XCTestCase {
    private func snapshot(
        id: UUID = UUID(), path: SessionDiagnostics.Path = .primary,
        policy: PostRollDecision.ExtensionPolicy = .snrAware(.init()),
        snr: Float = 18, loading: Bool = false,
        diagnostic: PostRollDecision.Diagnostics = .init(exitReason: .quietSettled, quietResetCount: 3)
    ) -> SessionDiagnostics {
        SessionDiagnostics(attempt: id, path: path, mode: .fixture, startedWhileLoading: loading,
                           speculationEnabled: true, policy: policy,
                           recorderSNR: snr, recorderDiagnostics: diagnostic)
    }

    private func fields(_ line: String) -> [String: String] {
        Dictionary(uniqueKeysWithValues: line.split(separator: " ").map {
            let pair = $0.split(separator: "=", maxSplits: 1)
            return (String(pair[0]), String(pair[1]))
        })
    }

    func testInterleavedPairsKeepTheirAttemptAndPolicies() {
        let id = UUID()
        let first = snapshot(id: id, loading: true)
        let capture = fields(first.fields(.capture, elapsedMs: 8))
        let next = snapshot(policy: .fixed)
        let other = fields(next.fields(.delivery, elapsedMs: 12))
        let delivery = fields(first.fields(.delivery, elapsedMs: 31))
        XCTAssertNotEqual(capture["attempt"], other["attempt"])
        XCTAssertEqual(other["startup"], "ready")
        XCTAssertEqual(other["drain"], "fixed")
        let common = ["attempt": id.uuidString, "build": SessionDiagnostics.build,
                      "path": "primary", "drain": "snrAware-trusted", "spec": "on",
                      "review": "off", "mode": "fixture", "startup": "loading"]
        XCTAssertEqual(capture, common.merging(["stage": "capture", "elapsedMs": "8"]) { _, b in b })
        XCTAssertEqual(delivery, common.merging(["stage": "delivery", "elapsedMs": "31"]) { _, b in b })
    }

    func testLaterRecorderValuesCannotReplaceTheSnapshot() {
        var recorder = PostRollDecision.Diagnostics(exitReason: .relativeCap, quietResetCount: 6)
        let first = snapshot(snr: 11.9, diagnostic: recorder)
        recorder.exitReason = .cancelled
        recorder.quietResetCount = 0
        let second = snapshot(snr: 12, diagnostic: recorder)
        XCTAssertEqual(first.postRoll.exitReason, .relativeCap)
        XCTAssertEqual(first.postRoll.quietResetCount, 6)
        XCTAssertEqual(first.postRollMode, "snrAware-low")
        XCTAssertEqual(second.postRollMode, "snrAware-trusted")
        XCTAssertEqual(second.postRoll.exitReason, .cancelled)
    }

    func testBypassedDrainNeverInheritsRecorderData() {
        for path in [SessionDiagnostics.Path.backup, .interrupted] {
            let d = snapshot(path: path)
            let row = fields(d.fields(.delivery, elapsedMs: -1))
            XCTAssertEqual(d.postRoll, .empty)
            XCTAssertEqual(d.snr, 0)
            XCTAssertEqual(row["elapsedMs"], "0")
            XCTAssertEqual(row["drain"], "skipped")
            XCTAssertEqual(row["path"], path.rawValue)
            XCTAssertEqual(row["spec"], "off")
        }
    }

    func testOnlyNumericBuildMetadataIsPublic() {
        XCTAssertEqual(SessionDiagnostics.buildLabel(version: "1.5.1", number: "12"), "1.5.1-12")
        XCTAssertEqual(SessionDiagnostics.buildLabel(version: "/private/path", number: "1 extra=value"),
                       "unknown-unknown")
        XCTAssertEqual(SessionDiagnostics.buildLabel(version: nil, number: String(repeating: "7", count: 21)),
                       "unknown-unknown")
    }
}
