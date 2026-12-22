import Foundation
import AppKit

enum KalamExternalLinks {
    static let latestReleaseURL = URL(string: "https://github.com/singhkays/Kalam/releases/latest")!

    @MainActor
    @discardableResult
    static func openLatestRelease() -> Bool {
        NSWorkspace.shared.open(latestReleaseURL)
    }
}

/// The user-facing app name for the *running build*. Debug builds ship as
/// "Kalam-test" (`singhkays.Kalam-test`, PRODUCT_NAME `$(TARGET_NAME)-test`);
/// Release is plain "Kalam". Copy that names the app (permission instructions,
/// drag tiles) must match what the user sees in System Settings and the Dock —
/// otherwise a -Test build tells the user to look for "Kalam" while the list
/// shows "Kalam-test".
enum KalamAppName {
    static var current: String {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
        if let name, !name.isEmpty {
            return name
        }
        // Fallback mirrors the PRODUCT_NAME scheme when CFBundleName is absent.
        #if DEBUG
        return "Kalam-test"
        #else
        return "Kalam"
        #endif
    }
}

struct KalamBuildIdentity: Equatable, Sendable {
    let appName: String
    let shortVersion: String
    let buildNumber: String?
    let bundleIdentifier: String?

    var isProductionRelease: Bool { appName == "Kalam" }

    var menuHeaderTitle: String {
        if !isProductionRelease, let buildNumber, !buildNumber.isEmpty {
            return "\(appName) · Build \(buildNumber)"
        }
        return "\(appName) \(shortVersion)"
    }

    var detailTooltip: String {
        let versionPart: String
        if let buildNumber, !buildNumber.isEmpty {
            versionPart = "\(shortVersion) (\(buildNumber))"
        } else {
            versionPart = shortVersion
        }
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            return "\(bundleIdentifier) · \(versionPart)"
        }
        return versionPart
    }

    var settingsVersionString: String {
        if !isProductionRelease, let buildNumber, !buildNumber.isEmpty {
            return "\(shortVersion) (\(buildNumber))"
        }
        return shortVersion
    }

    var quitMenuTitle: String { "Quit \(appName)" }

    static var current: KalamBuildIdentity {
        let bundle = Bundle.main
        let shortVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0"
        let buildNumber = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return KalamBuildIdentity(
            appName: KalamAppName.current,
            shortVersion: shortVersion,
            buildNumber: buildNumber,
            bundleIdentifier: bundle.bundleIdentifier
        )
    }
}
