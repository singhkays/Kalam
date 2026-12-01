import AppKit
import SwiftUI

struct UpdatesPane: View {
    @Bindable var model: SettingsModel
    @State private var diagnosticsCopied = false
    @State private var diagnosticsFailed = false
    @State private var diagnosticsCopyGeneration = 0

    var body: some View {
            VStack(alignment: .leading, spacing: 0) {
            Text("Maintenance")
                .font(SettingsType.styleDiveKicker)
                .compassTracking(SettingsType.trackDiveKicker)
                .textCase(.uppercase)
                .foregroundStyle(Color.kGreen)
                .accessibilityAddTraits(.isHeader)

            HStack(alignment: .firstTextBaseline, spacing: 18) {
                Text(model.versionString)
                    .font(SettingsType.styleUpdatesFigure).compassTracking(SettingsType.trackUpdatesFigure)
                    .foregroundStyle(Color.kInk)
                Text("Universal build for Apple silicon and Intel.")
                    .font(SettingsFont.body(13))
                    .foregroundStyle(Color.kInk2)
                    .frame(maxWidth: 320, alignment: .leading)
            }
            .padding(.top, 12)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Check for a newer release")
                        .font(SettingsType.styleRowTitle).compassTracking(SettingsType.trackRowTitle)
                    Text("Opens the release page in your browser without sending anything from this Mac.")
                        .font(SettingsType.styleRowDetail)
                        .foregroundStyle(Color.kInk2)
                }
                Spacer()
                Button("View latest release") {
                    NSWorkspace.shared.open(model.releaseURL)
                }
                .buttonStyle(SettingsPrimaryButtonStyle())
            }
            .padding(SettingsLayout.diveRowPad)
            .background(Color.kPanel)
            .overlay(RoundedRectangle(cornerRadius: SettingsLayout.cardRadius).stroke(Color.kHair))
            .cornerRadius(SettingsLayout.cardRadius)
            .padding(.top, 16)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Copy diagnostics for support")
                        .font(SettingsType.styleRowTitle).compassTracking(SettingsType.trackRowTitle)
                    Text("Replaces your clipboard with app and system versions, settings flags, and counts for support.")
                        .font(SettingsType.styleRowDetail)
                        .foregroundStyle(Color.kInk2)
                        .fixedSize(horizontal: false, vertical: true)
                    if diagnosticsCopied {
                        Text("Copied to the clipboard.")
                            .font(SettingsType.styleRowDetail)
                            .foregroundStyle(Color.kGreen)
                    }
                    if diagnosticsFailed {
                        Text("Couldn't copy diagnostics. Try again.")
                            .font(SettingsType.styleRowDetail)
                            .foregroundStyle(Color.kBad)
                    }
                }
                Spacer()
                Button(diagnosticsCopied ? "Copied" : "Copy diagnostics") {
                    copyDiagnostics()
                }
                .buttonStyle(SettingsPrimaryButtonStyle())
            }
            .padding(SettingsLayout.diveRowPad)
            .background(Color.kPanel)
            .overlay(RoundedRectangle(cornerRadius: SettingsLayout.cardRadius).stroke(Color.kHair))
            .cornerRadius(SettingsLayout.cardRadius)
            .padding(.top, 14)

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Why there is no auto update")
                        .font(SettingsType.styleCardHeaderLabel)
                        .compassTracking(SettingsType.trackCardHeaderLabel)
                        .textCase(.uppercase)
                        .foregroundStyle(Color.kInk3)
                    Spacer()
                }
                .padding(SettingsLayout.diveCardHeaderPad)
                // Header casts its own shadow into its bottom padding
                // (v1.3.8): matches the Setup / Active model / Key headers.
                .overlay(alignment: .bottom) {
                    HeaderWash()
                }

                Text("Kalam makes no outbound requests for telemetry, crash reports, license checks, or update pings. Audio and transcripts stay on this Mac, which is simpler to guarantee with no network code in the app. Release notes open in the browser so you can read what changed before you replace the build.")
                    .font(SettingsFont.body(12.5))
                    .foregroundStyle(Color.kInk2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 14)
            }
            .background(Color.kPanel)
            .overlay(RoundedRectangle(cornerRadius: SettingsLayout.cardRadius).stroke(Color.kHair))
            .cornerRadius(SettingsLayout.cardRadius)
            .padding(.top, 14)
        }
    }

    // MARK: - Diagnostics export

    @MainActor
    private func copyDiagnostics() {
        diagnosticsCopied = false
        diagnosticsFailed = false
        diagnosticsCopyGeneration += 1
        let generation = diagnosticsCopyGeneration
        let bundle = DiagnosticsSnapshot.makeBundle(
            model: model, dictionaryEntries: CustomDictionaryManager.shared.entries
        )
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(bundle, forType: .string) else {
            diagnosticsFailed = true
            return
        }

        diagnosticsCopied = true
        Task {
            try? await Task.sleep(for: .milliseconds(2_500))
            if generation == diagnosticsCopyGeneration {
                diagnosticsCopied = false
            }
        }
    }
}
