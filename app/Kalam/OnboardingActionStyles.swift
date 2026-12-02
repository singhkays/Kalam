import SwiftUI

enum OnboardingStyleMetrics {
    static let minimumDisclosureTapTarget: CGFloat = 44
    static let compactButtonHeight: CGFloat = 32
    static let compactGlassHorizontalPadding: CGFloat = 11
    static let compactGlassVerticalPadding: CGFloat = 6
    static let glassCornerRadius: CGFloat = 12
}

struct OnboardingGlassButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.bold())
            .foregroundStyle(.primary.opacity(configuration.isPressed ? 0.72 : 0.92))
            .padding(.horizontal, OnboardingStyleMetrics.compactGlassHorizontalPadding)
            .padding(.vertical, OnboardingStyleMetrics.compactGlassVerticalPadding)
            .frame(minHeight: OnboardingStyleMetrics.compactButtonHeight)
            .background(
                RoundedRectangle(cornerRadius: OnboardingStyleMetrics.glassCornerRadius)
                    .fill(.ultraThinMaterial.opacity(configuration.isPressed ? 0.72 : 0.88))
            )
            .overlay(
                RoundedRectangle(cornerRadius: OnboardingStyleMetrics.glassCornerRadius)
                    .stroke(Color.primary.opacity(0.16), lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(configuration.isPressed ? 0.08 : 0.14), radius: configuration.isPressed ? 2 : 6, y: 2)
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}
