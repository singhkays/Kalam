import Foundation

/// A value snapshot taken before the recorder is released to the next attempt.
/// Only a recorder polled for this attempt may contribute SNR and exit details.
struct SessionDiagnostics: Sendable, Equatable {
    enum Path: String { case primary, backup, interrupted }
    enum Mode: String { case live, fixture }
    enum Stage: String { case capture, delivery }

    let context: String
    let postRoll: PostRollDecision.Diagnostics
    let snr: Float
    let postRollMode: String

    static let build: String = {
        let info = Bundle.main.infoDictionary
        return buildLabel(version: info?["CFBundleShortVersionString"] as? String,
                          number: info?["CFBundleVersion"] as? String)
    }()

    static func buildLabel(version: String?, number: String?) -> String {
        func numeric(_ value: String?) -> String {
            guard let value, (1...20).contains(value.utf8.count),
                  value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 })
            else { return "unknown" }
            return value
        }
        return "\(numeric(version))-\(numeric(number))"
    }

    init(attempt: UUID, path: Path, mode: Mode, startedWhileLoading: Bool,
         speculationEnabled: Bool, policy: PostRollDecision.ExtensionPolicy,
         recorderSNR: Float, recorderDiagnostics: PostRollDecision.Diagnostics, backupPolled: Bool = false,
         primaryPolled: Bool = true) {
        let polled = (path == .primary && primaryPolled) || (path == .backup && backupPolled)
        postRoll = polled ? recorderDiagnostics : .empty
        snr = polled ? recorderSNR : 0
        switch (polled, policy) {
        case (true, .snrAware(let constants)):
            postRollMode = snr < constants.trustSnrDb ? "snrAware-low" : "snrAware-trusted"
        case (true, .fixed):
            postRollMode = "fixed"
        default:
            postRollMode = "skipped"
        }
        // The main app has no Daily review gate. The configured speculation
        // policy is distinct from the eventual hit/miss in the delivery row.
        let spec = path == .primary && speculationEnabled ? "on" : "off"
        let startup = startedWhileLoading ? "loading" : "ready"
        context = "attempt=\(attempt.uuidString) build=\(Self.build) path=\(path.rawValue) spec=\(spec) drain=\(postRollMode) review=off mode=\(mode.rawValue) startup=\(startup)"
    }

    func fields(_ stage: Stage, elapsedMs: Int) -> String {
        "\(context) stage=\(stage.rawValue) elapsedMs=\(max(0, elapsedMs))"
    }
}
