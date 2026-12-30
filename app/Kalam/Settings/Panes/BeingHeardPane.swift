import AppKit
import SwiftUI

struct BeingHeardPane: View {
    @Bindable var model: SettingsModel

    private var behaviorOnCount: Int {
        [model.launchAtLogin, model.showInDock, model.escapeCancels, model.muteOtherAudio, model.backupMicrophone]
            .filter(\.self).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsDiveHeader(
                kicker: "Being heard",
                titlePrefix: "How Kalam ",
                titleItalic: "hears you.",
                lede: lede
            )

            behaviorCard
            stylePreviewStrip
            microphoneCard
        }
        .onAppear {
            // Live check on landing: statuses come from a cached enumeration and
            // the backing may have been created before a device finished
            // connecting (AirPods input side registers late). Cheap one-shot query.
            model.refreshMicrophones()
        }
    }

    private var lede: String {
        switch model.microphonePermission {
        case .denied:
            return "macOS has not allowed microphone access, so Kalam cannot hear you until you allow it."
        case .granted, .notDetermined:
            if model.microphones.isEmpty || model.connectedMicrophone == nil {
                return "Nothing on this list is connected; Kalam will use the highest-priority device that comes back."
            }
            return "Behaviors and microphone priority: Kalam records with the highest connected device on this list."
        }
    }

    private var behaviorCard: some View {
        VStack(spacing: 0) {
            SettingsCardHeader(title: "Behavior", trailing: "\(behaviorOnCount) on")
            toggleRow("Launch at login", "Starts with the Mac and waits in the menu bar.", $model.launchAtLogin, first: true)
            toggleRow("Show in Dock", "Off keeps Kalam out of the app switcher.", $model.showInDock)
            toggleRow("Escape cancels recording", "Discards the take.", $model.escapeCancels)
            toggleRow("Mute other audio while recording", "Mutes supported speakers while playback continues.", $model.muteOtherAudio)
            toggleRow("Backup microphone", "Record a second mic in case the first goes silent or stops.", $model.backupMicrophone)
            indicatorRow
            styleRow
            appearanceRow
        }
        .settingsCard()
        .padding(.top, 18)
    }

    private func menuChipRow<MenuContent: View>(
        title: String,
        detail: String,
        chipLabel: String,
        @ViewBuilder menuContent: () -> MenuContent
    ) -> some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(SettingsType.styleRowTitle)
                    .compassTracking(SettingsType.trackRowTitle)
                Text(detail)
                    .font(SettingsType.styleRowDetail)
                    .foregroundStyle(Color.kInk2)
            }
            Spacer()
            // D.1e: Menu anchored to chip — single-select, never toggles inside.
            Menu {
                menuContent()
            } label: {
                HStack(spacing: 8) {
                    Text(chipLabel)
                        .font(SettingsFont.mono(SettingsType.hotkeyChip))
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.kInk3)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.kPanel)
                .overlay(RoundedRectangle(cornerRadius: SettingsLayout.radiusButton).stroke(Color.kHair))
                .cornerRadius(SettingsLayout.radiusButton)
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(chipLabel))
            .fixedSize()
        }
        .padding(SettingsLayout.diveRowPad)
        .overlay(alignment: .top) { Divider().background(Color.kHair2) }
    }

    private var indicatorRow: some View {
        menuChipRow(
            title: "Recording indicator position",
            detail: "Where the listening pill appears.",
            chipLabel: model.indicator.label
        ) {
            ForEach(IndicatorPlacement.allCases, id: \.self) { place in
                Button {
                    model.indicator = place
                } label: {
                    HStack {
                        Text(place.label)
                        if model.indicator == place {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        }
    }

    private var styleRow: some View {
        menuChipRow(
            title: "Recording indicator style",
            detail: "What listening looks like on screen.",
            chipLabel: model.indicatorStyle.label
        ) {
            ForEach(IndicatorStyle.allCases, id: \.self) { style in
                Button {
                    model.indicatorStyle = style
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(style.label)
                            Text(style.subtitle)
                                .font(SettingsType.styleRowDetail)
                                .foregroundStyle(Color.kInk2)
                        }
                        if model.indicatorStyle == style {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        }
    }

    private var appearanceRow: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Appearance")
                    .font(SettingsType.styleRowTitle)
                    .compassTracking(SettingsType.trackRowTitle)
                Text("System follows this Mac; Light and Dark pin it.")
                    .font(SettingsType.styleRowDetail)
                    .foregroundStyle(Color.kInk2)
            }
            Spacer()
            PaperSegment(
                selection: $model.appearance,
                options: AppearancePreference.allCases.map { ($0, $0.label) }
            )
        }
        .padding(SettingsLayout.diveRowPad)
        .overlay(alignment: .top) { Divider().background(Color.kHair2) }
    }

    private var stylePreviewStrip: some View {
        HStack(spacing: 10) {
            ForEach(IndicatorStyle.allCases, id: \.self) { style in
                let selected = model.indicatorStyle == style
                Button {
                    model.indicatorStyle = style
                } label: {
                    VStack(spacing: 8) {
                        ZStack {
                            RoundedRectangle(cornerRadius: SettingsLayout.radiusControl)
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            Color(red: 0.14, green: 0.14, blue: 0.15),
                                            Color(red: 0.06, green: 0.06, blue: 0.07)
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                                .frame(height: 72)
                            switch style {
                            case .machined:
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(Color.white.opacity(0.04))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7)
                                            .stroke(Color.white.opacity(0.14))
                                    )
                                    .frame(width: 64, height: 22)
                                    .overlay(levelBars(width: 3, spacing: 3, heights: [6, 13, 9]))
                            case .whisper:
                                // Populated pill per study v2: icon + name + level glyph + timer.
                                HStack(spacing: 4) {
                                    RoundedRectangle(cornerRadius: 2.5)
                                        .fill(Color.white.opacity(0.75))
                                        .frame(width: 8, height: 8)
                                    RoundedRectangle(cornerRadius: 2)
                                        .fill(Color.white.opacity(0.85))
                                        .frame(width: 16, height: 4)
                                    Spacer(minLength: 3)
                                    levelBars(width: 1.5, spacing: 1.5, heights: [4, 7, 5])
                                    Text("0:07")
                                        .font(.system(size: 6.5, weight: .medium).monospacedDigit())
                                        .foregroundStyle(Color.white.opacity(0.62))
                                }
                                .padding(.horizontal, 5)
                                .frame(width: 64, height: 15)
                                .background(
                                    Capsule().fill(Color.black.opacity(0.55))
                                )
                                .overlay(
                                    Capsule().stroke(Color.white.opacity(0.28))
                                )
                            }
                        }
                        HStack(spacing: 6) {
                            Text(style.rawValue.uppercased())
                                .font(SettingsType.styleSampleWellLabel)
                                .compassTracking(SettingsType.trackMonoState)
                                .foregroundStyle(selected ? Color.kGreen : Color.kInk3)
                            Spacer(minLength: 4)
                            if selected {
                                Text("SELECTED")
                                    .font(SettingsType.styleSampleWellLabel)
                                    .compassTracking(SettingsType.trackMonoState)
                                    .foregroundStyle(Color.kGreen)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 8)
                    .overlay(
                        RoundedRectangle(cornerRadius: SettingsLayout.radiusControl)
                            .stroke(selected ? Color.kGreen : Color.kHair, lineWidth: selected ? 2 : 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(style.label)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.top, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording indicator style")
    }

    private func levelBars(width: CGFloat, spacing: CGFloat, heights: [CGFloat]) -> some View {
        HStack(spacing: spacing) {
            ForEach(Array(heights.enumerated()), id: \.offset) { _, h in
                Capsule().fill(Color(hex: "52B788")).frame(width: width, height: h)
            }
        }
    }

    private var microphoneCard: some View {
        VStack(spacing: 0) {
            SettingsCardHeader(
                title: "Microphone priority",
                trailing: micHeaderTrailing ?? "Highest connected wins",
                trailingColor: model.connectedMicrophone == nil ? Color.kInk3 : Color.kGreen
            )

            if model.microphonePermission == .denied {
                // True failure state → shared bad callout, matching onboarding .callout.bad (F-07).
                VStack(alignment: .leading, spacing: 4) {
                    Label("Microphone access is off", systemImage: "mic.slash")
                        .font(SettingsFont.body(13.5).weight(.semibold))
                        .foregroundStyle(Color.kBad)
                    Text("Privacy & Security → Microphone → Kalam")
                        .font(SettingsFont.body(13))
                        .foregroundStyle(Color.kInk2)
                    Button("Open System Settings") {
                        openMicrophonePrivacySettings()
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .padding(.top, 14)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
                .background(Color.kBadSoft)
                .cornerRadius(SettingsLayout.radiusControl)
                .padding(12)
            } else if model.microphones.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No microphones yet")
                        .font(SettingsFont.body(13.5).weight(.semibold))
                    Text("When macOS lists an input it shows up here. Plug in a mic or enable one in System Settings.")
                        .font(SettingsFont.body(13))
                        .foregroundStyle(Color.kInk2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
            } else {
                ForEach(Array(model.microphones.enumerated()), id: \.element.id) { index, mic in
                    let status = model.microphoneStatus(for: mic)
                    let inUse = status == "IN USE"
                    let offline = status == "OFFLINE"
                    let ready = status == "READY"
                    HStack(spacing: 12) {
                        Text("\(index + 1)")
                            .font(SettingsType.styleMicRank)
                            .foregroundStyle(inUse ? Color.kGreen : Color.kInk3)
                            .frame(width: 28, alignment: .center)

                        Text(mic.name)
                            .font(SettingsType.styleMicName)
                            .compassTracking(SettingsType.trackRowTitle)
                            .foregroundStyle(offline ? Color.kInk2 : Color.kInk)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if mic.isWakeable {
                            // Present-but-idle Bluetooth (A2DP): offer an explicit
                            // one-tap HFP engagement instead of a dead OFFLINE badge.
                            Button(status) {
                                model.wakeMicrophone(uid: mic.id)
                            }
                            .buttonStyle(.plain)
                            .font(SettingsType.styleStatusTag)
                            .compassTracking(SettingsType.trackStatusTag)
                            .foregroundStyle(Color.kGreen)
                            .accessibilityLabel("Wake Bluetooth microphone \(mic.name)")
                        } else {
                            Text(status)
                                .font(SettingsType.styleStatusTag)
                                .compassTracking(SettingsType.trackStatusTag)
                                .foregroundStyle(inUse ? Color.kGreen : ready ? Color.kInk : Color.kInk3)
                        }

                        VStack(spacing: 2) {
                            Button {
                                model.moveMicrophoneUp(id: mic.id)
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(.system(size: 9, weight: .semibold))
                                    .frame(width: 28, height: 18)
                            }
                            .buttonStyle(MicStepButtonStyle())
                            .disabled(index == 0)
                            .accessibilityLabel("Move \(mic.name) up")

                            Button {
                                model.moveMicrophoneDown(id: mic.id)
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                    .frame(width: 28, height: 18)
                            }
                            .buttonStyle(MicStepButtonStyle())
                            .disabled(index >= model.microphones.count - 1)
                            .accessibilityLabel("Move \(mic.name) down")
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(inUse ? Color.kGreenT : Color.clear) // selected grammar (F-10)
                    .opacity(offline ? 0.72 : 1)
                    .rowTopEdge(first: index == 0)
                }
            }
        }
        .settingsCard()
        .padding(.top, 18)
    }

    private var micHeaderTrailing: String? {
        if model.microphonePermission == .denied { return "Permission denied" }
        if model.microphones.isEmpty { return "None found" }
        if model.connectedMicrophone == nil { return "None connected" }
        return nil
    }

    private func toggleRow(_ title: String, _ detail: String, _ binding: Binding<Bool>, first: Bool = false) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(SettingsType.styleRowTitle).compassTracking(SettingsType.trackRowTitle)
                Text(detail).font(SettingsType.styleRowDetail).foregroundStyle(Color.kInk2)
            }
            Spacer()
            PaperToggle(label: title, isOn: binding)
        }
        .padding(SettingsLayout.diveRowPad)
        .rowTopEdge(first: first)
    }

    private func openMicrophonePrivacySettings() {
        // Live helper with legacy + modern deep links (never requestAccess from this button).
        SystemSettingsNavigator.open(.microphone)
    }
}

struct MicStepButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? Color.kInk2 : Color.kInk3.opacity(0.35))
            .background(Color.kPanel)
            .overlay(
                RoundedRectangle(cornerRadius: SettingsLayout.radiusButton)
                    .stroke(Color.kHair)
            )
            .cornerRadius(SettingsLayout.radiusButton)
            .opacity(configuration.isPressed && isEnabled ? 0.85 : 1)
    }
}
