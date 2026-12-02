import SwiftUI

struct MicrophoneCheckControl: View {
    @ObservedObject var check: MicrophoneSetupCheck
    let isAuthorized: Bool
    let start: () -> Void

    private var isActive: Bool { check.phase == .starting || check.phase == .checking }

    var body: some View {
        HStack(spacing: 12) {
            Button(isActive ? "Stop check" : "Check input level") {
                if isActive { check.stop() } else { start() }
            }
            .buttonStyle(OnboardingActionButtonStyle(prominent: false))
            .disabled(check.phase == .stopping || (!isActive && !isAuthorized))

            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: check.level)
                    .progressViewStyle(.linear)
                    .tint(OnboardingDeckTokens.accent)
                    .accessibilityLabel("Microphone input level")
                    .accessibilityValue("\(Int((check.level * 100).rounded())) percent")
                    .accessibilityHidden(check.phase != .checking)
                Text(message)
                    .font(SettingsFont.body(12, weight: 400))
                    .foregroundStyle(OnboardingDeckTokens.ink2)
            }
        }
        .padding(.bottom, 4)
    }

    private var message: String {
        if !isAuthorized { return "Allow microphone access in System Settings to check the input." }
        switch check.phase {
        case .idle: return "Check which microphone responds when you speak."
        case .starting: return "Opening microphone…"
        case .checking: return "Speak to see the input level."
        case .stopping: return "Closing microphone…"
        case .failed(let message): return message
        }
    }
}
