import SwiftUI

/// Scroll container with a thin auto-hiding indicator (mockup: no persistent scrollbar).
/// The 4 pt capsule fades in while scrolling and fades out ~0.6 s after scrolling stops —
/// deterministic regardless of the system "Show scroll bars" preference.
struct SettingsScrollView<Content: View>: View {
    @ViewBuilder var content: Content

    @State private var offset: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @State private var viewportHeight: CGFloat = 0
    @State private var indicatorVisible = false
    @State private var hideTask: Task<Void, Never>?

    private var fraction: CGFloat {
        let scrollable = contentHeight - viewportHeight
        guard scrollable > 0, viewportHeight > 0 else { return 0 }
        return min(max(offset / scrollable, 0), 1)
    }

    var body: some View {
        ScrollView {
            content
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: SettingsScrollMetricsKey.self,
                            value: SettingsScrollMetrics(
                                offset: -geo.frame(in: .named("compassScroll")).minY,
                                height: geo.size.height
                            )
                        )
                    }
                )
        }
        .coordinateSpace(name: "compassScroll")
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { viewportHeight = geo.size.height }
                    .onChange(of: geo.size.height) { _, h in viewportHeight = h }
            }
        )
        .scrollIndicators(.hidden)
        .onPreferenceChange(SettingsScrollMetricsKey.self) { metrics in
            contentHeight = metrics.height
            let moved = abs(metrics.offset - offset) > 0.5
            offset = metrics.offset
            guard moved, contentHeight > viewportHeight + 1 else { return }
            indicatorVisible = true
            hideTask = SettingsScrollIndicatorTimer.restart(replacing: hideTask) {
                indicatorVisible = false
            }
        }
        .overlay(alignment: .trailing) { indicator }
    }

    @ViewBuilder
    private var indicator: some View {
        if contentHeight > viewportHeight + 1 {
            GeometryReader { geo in
                let thumbH = max(36, viewportHeight * (viewportHeight / contentHeight))
                Capsule()
                    .fill(Color.kInk3.opacity(0.38))
                    .frame(width: 4, height: thumbH)
                    .offset(y: max(0, (geo.size.height - thumbH) * fraction))
                    .padding(.trailing, 5)
                    .opacity(indicatorVisible ? 1 : 0)
                    .animation(.easeOut(duration: 0.18), value: indicatorVisible)
                    .animation(.easeOut(duration: 0.12), value: fraction)
                    .allowsHitTesting(false)
            }
        }
    }
}

@MainActor
enum SettingsScrollIndicatorTimer {
    static func restart(
        replacing previous: Task<Void, Never>?,
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        hide: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        previous?.cancel()
        return Task {
            do {
                try await sleep(.milliseconds(600))
                try Task.checkCancellation()
            } catch {
                return
            }
            hide()
        }
    }
}

struct SettingsScrollMetrics: Equatable {
    var offset: CGFloat
    var height: CGFloat
}

struct SettingsScrollMetricsKey: PreferenceKey {
    static var defaultValue: SettingsScrollMetrics {
        SettingsScrollMetrics(offset: 0, height: 0)
    }
    static func reduce(value: inout SettingsScrollMetrics, nextValue: () -> SettingsScrollMetrics) {
        value = nextValue()
    }
}
