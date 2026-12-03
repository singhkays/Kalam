import AppKit
import QuartzCore
import SwiftUI

// MARK: - Stadium chrome

/// Flat obsidian stadium: the one surface fill + white 14% border + black 18%
/// rim stroke. Deliberately NOT a live blur (standing ruling) — the WindowServer
/// window shadow provides elevation outside this view.
struct IndicatorStadium<Content: View>: View {
    let cornerRadius: CGFloat
    @ViewBuilder let content: () -> Content

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    var body: some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(IndicatorTokens.obsidian)
            .clipShape(shape)
            .overlay(shape.stroke(IndicatorTokens.surfaceBorder, lineWidth: 1))
            .overlay(shape.stroke(IndicatorTokens.rimStroke, lineWidth: 1))
    }
}

// MARK: - Green ring (contrast-remedy spec)

/// Rotating conic arc masked to a 1.5px stadium stroke, plus its arc-bound
/// glow twin. The glow is derived FROM the arc (blur of the arc layer), so it
/// exists exactly where the arc exists and nowhere else — never a constant
/// full-perimeter blur ring. Reduce Motion resolves to the static hairline;
/// `period == nil` removes the ring (the gating law lives with the caller).
struct IndicatorRing: View {
    let period: Double?
    let cornerRadius: CGFloat
    let reduceMotion: Bool
    var isAnimating: Bool = true

    private var strokeShape: some InsettableShape {
        let inset = IndicatorTokens.ringLineWidth / 2
        return RoundedRectangle(cornerRadius: max(0, cornerRadius - inset), style: .continuous)
            .inset(by: inset)
    }

    var body: some View {
        ZStack {
            if let period {
                if reduceMotion {
                    // Reduce Motion: static 1px hairline at 48%, no glow, no rotation.
                    strokeShape
                        .stroke(IndicatorTokens.brandGreen, style: StrokeStyle(lineWidth: IndicatorTokens.ringLineWidth))
                        .opacity(IndicatorTokens.ringStaticOpacity)
                } else {
                    // Track 4C: GPU-composited CABasicAnimation over pre-rasterized conic
                    // arc and blurred glow textures (eliminates 30 Hz SwiftUI gradient/blur passes).
                    IndicatorRingCALayerView(
                        period: period,
                        cornerRadius: cornerRadius,
                        isAnimating: isAnimating
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// Bounded `@MainActor` cache of pre-rasterized conic gradient and glow-mask textures
/// keyed by quantized point dimensions and backing scale factor (Track 4C).
@MainActor
final class IndicatorRingTextureCache {
    static let shared = IndicatorRingTextureCache()

    private struct ConicKey: Hashable {
        let span: Int
        let scalePercent: Int
    }

    private struct GlowKey: Hashable {
        let width: Int
        let height: Int
        let cornerRadiusTenths: Int
        let scalePercent: Int
    }

    private var conicImages: [ConicKey: CGImage] = [:]
    private var glowImages: [GlowKey: CGImage] = [:]
    private let maxEntries = 12

    func conicImage(span: CGFloat, scale: CGFloat) -> CGImage? {
        let clampedScale = max(1, scale)
        let quantizedSpan = max(8, Int(ceil(span)))
        let key = ConicKey(span: quantizedSpan, scalePercent: Int((clampedScale * 100).rounded()))
        if let cached = conicImages[key] { return cached }
        guard let rendered = Self.renderConicImage(span: CGFloat(quantizedSpan), scale: clampedScale) else {
            return nil
        }
        if conicImages.count >= maxEntries { conicImages.removeAll() }
        conicImages[key] = rendered
        return rendered
    }

    func glowMaskImage(size: CGSize, cornerRadius: CGFloat, scale: CGFloat) -> CGImage? {
        let clampedScale = max(1, scale)
        let w = max(4, Int(size.width.rounded()))
        let h = max(4, Int(size.height.rounded()))
        let key = GlowKey(
            width: w,
            height: h,
            cornerRadiusTenths: Int((cornerRadius * 10).rounded()),
            scalePercent: Int((clampedScale * 100).rounded())
        )
        if let cached = glowImages[key] { return cached }
        guard let rendered = Self.renderGlowMaskImage(
            size: CGSize(width: CGFloat(w), height: CGFloat(h)),
            cornerRadius: cornerRadius,
            scale: clampedScale
        ) else {
            return nil
        }
        if glowImages.count >= maxEntries { glowImages.removeAll() }
        glowImages[key] = rendered
        return rendered
    }

    static var glowPadding: CGFloat {
        ceil(IndicatorTokens.ringGlowWidth * 2) + 4
    }

    private static func renderConicImage(span: CGFloat, scale: CGFloat) -> CGImage? {
        let px = max(1, Int((span * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: px,
                  height: px,
                  bitsPerComponent: 8,
                  bytesPerRow: px * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.scaleBy(x: scale, y: scale)
        let brandGreen = NSColor(
            srgbRed: 82.0 / 255.0,
            green: 183.0 / 255.0,
            blue: 136.0 / 255.0,
            alpha: 1.0
        ).cgColor
        let clear = NSColor.clear.cgColor
        let gradient = CAGradientLayer()
        gradient.type = .conic
        gradient.bounds = CGRect(x: 0, y: 0, width: span, height: span)
        gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        gradient.endPoint = CGPoint(x: 0.5, y: 0.0)
        gradient.colors = [clear, clear, brandGreen]
        gradient.locations = [0.0, NSNumber(value: 255.0 / 360.0), 1.0]
        gradient.render(in: ctx)
        return ctx.makeImage()
    }

    private static func renderGlowMaskImage(size: CGSize, cornerRadius: CGFloat, scale: CGFloat) -> CGImage? {
        let pad = glowPadding
        let canvasW = size.width + pad * 2
        let canvasH = size.height + pad * 2
        let pxW = max(1, Int((canvasW * scale).rounded()))
        let pxH = max(1, Int((canvasH * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: pxW,
                  height: pxH,
                  bitsPerComponent: 8,
                  bytesPerRow: pxW * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.scaleBy(x: scale, y: scale)
        let inset = IndicatorTokens.ringLineWidth / 2
        let strokeRect = CGRect(x: pad + inset, y: pad + inset, width: max(0, size.width - inset * 2), height: max(0, size.height - inset * 2))
        let r = max(0, cornerRadius - inset)
        let path = CGPath(roundedRect: strokeRect, cornerWidth: r, cornerHeight: r, transform: nil)
        let white = CGColor(colorSpace: colorSpace, components: [1, 1, 1, 1])!
        ctx.setLineWidth(IndicatorTokens.ringLineWidth)
        ctx.setLineCap(.round)
        ctx.setStrokeColor(white)
        ctx.setShadow(offset: .zero, blur: IndicatorTokens.ringGlowWidth, color: white)
        ctx.addPath(path)
        ctx.strokePath()
        return ctx.makeImage()
    }
}

@MainActor
final class IndicatorRingHostView: NSView {
    private let arcContainerLayer = CALayer()
    private let arcMaskLayer = CAShapeLayer()
    private let arcConicLayer = CALayer()

    private let glowContainerLayer = CALayer()
    private let glowMaskLayer = CALayer()
    private let glowConicLayer = CALayer()

    private var period: Double = IndicatorTokens.ringTranscribingPeriod
    private var cornerRadius: CGFloat = IndicatorTokens.cornerRadius
    private var isAnimating = false
    private var activeAnimationPeriod: Double?
    private var lastLayoutSize: CGSize = .zero
    private var lastLayoutRadius: CGFloat = -1
    private var lastLayoutScale: CGFloat = -1

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let root = CALayer()
        root.masksToBounds = false
        root.isGeometryFlipped = true
        self.layer = root

        arcContainerLayer.masksToBounds = false
        arcMaskLayer.fillColor = nil
        arcMaskLayer.strokeColor = CGColor.white
        arcMaskLayer.lineWidth = IndicatorTokens.ringLineWidth
        arcMaskLayer.lineCap = .round
        arcContainerLayer.mask = arcMaskLayer
        arcContainerLayer.addSublayer(arcConicLayer)

        glowContainerLayer.masksToBounds = false
        glowContainerLayer.opacity = Float(IndicatorTokens.ringGlowOpacity)
        glowContainerLayer.mask = glowMaskLayer
        glowContainerLayer.addSublayer(glowConicLayer)

        root.addSublayer(glowContainerLayer)
        root.addSublayer(arcContainerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(period: Double, cornerRadius: CGFloat, isAnimating: Bool) {
        let radiusChanged = abs(self.cornerRadius - cornerRadius) > 0.05
        let periodChanged = abs(self.period - period) > 0.001
        let animatingChanged = self.isAnimating != isAnimating
        self.period = period
        self.cornerRadius = cornerRadius
        self.isAnimating = isAnimating
        if radiusChanged {
            needsLayout = true
            layout()
        }
        if animatingChanged || periodChanged {
            updateAnimation()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
        layout()
        updateAnimation()
    }

    override func layout() {
        super.layout()
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        guard size != lastLayoutSize || abs(cornerRadius - lastLayoutRadius) > 0.05 || abs(scale - lastLayoutScale) > 0.01 else {
            return
        }
        lastLayoutSize = size
        lastLayoutRadius = cornerRadius
        lastLayoutScale = scale

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let inset = IndicatorTokens.ringLineWidth / 2
        let strokeRect = bounds.insetBy(dx: inset, dy: inset)
        let r = max(0, cornerRadius - inset)
        arcContainerLayer.frame = bounds
        arcMaskLayer.frame = bounds
        arcMaskLayer.path = CGPath(roundedRect: strokeRect, cornerWidth: r, cornerHeight: r, transform: nil)

        let pad = IndicatorRingTextureCache.glowPadding
        let glowFrame = bounds.insetBy(dx: -pad, dy: -pad)
        glowContainerLayer.frame = glowFrame
        glowMaskLayer.frame = glowContainerLayer.bounds
        glowMaskLayer.contentsScale = scale
        glowMaskLayer.contents = IndicatorRingTextureCache.shared.glowMaskImage(
            size: size,
            cornerRadius: cornerRadius,
            scale: scale
        )

        let span = ceil(max(size.width, size.height) * 2)
        let conicImg = IndicatorRingTextureCache.shared.conicImage(span: span, scale: scale)

        arcConicLayer.bounds = CGRect(x: 0, y: 0, width: span, height: span)
        arcConicLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        arcConicLayer.contentsScale = scale
        arcConicLayer.contents = conicImg

        glowConicLayer.bounds = CGRect(x: 0, y: 0, width: span, height: span)
        glowConicLayer.position = CGPoint(x: glowContainerLayer.bounds.midX, y: glowContainerLayer.bounds.midY)
        glowConicLayer.contentsScale = scale
        glowConicLayer.contents = conicImg

        CATransaction.commit()
    }

    func updateAnimation() {
        let shouldRun = isAnimating && window != nil && period > 0
        guard shouldRun else {
            arcConicLayer.removeAnimation(forKey: "sweep")
            glowConicLayer.removeAnimation(forKey: "sweep")
            activeAnimationPeriod = nil
            return
        }
        if activeAnimationPeriod == period,
           arcConicLayer.animation(forKey: "sweep") != nil,
           glowConicLayer.animation(forKey: "sweep") != nil {
            return
        }
        let anim = CABasicAnimation(keyPath: "transform.rotation.z")
        anim.fromValue = 0.0
        anim.toValue = Double.pi * 2.0
        anim.duration = period
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        anim.beginTime = CACurrentMediaTime()
        arcConicLayer.add(anim, forKey: "sweep")
        glowConicLayer.add(anim, forKey: "sweep")
        activeAnimationPeriod = period
    }

    var hasSweepAnimationForTesting: Bool {
        arcConicLayer.animation(forKey: "sweep") != nil && glowConicLayer.animation(forKey: "sweep") != nil
    }
}

private struct IndicatorRingCALayerView: NSViewRepresentable {
    let period: Double
    let cornerRadius: CGFloat
    let isAnimating: Bool

    func makeNSView(context: Context) -> IndicatorRingHostView {
        let view = IndicatorRingHostView(frame: .zero)
        view.update(period: period, cornerRadius: cornerRadius, isAnimating: isAnimating)
        return view
    }

    func updateNSView(_ nsView: IndicatorRingHostView, context: Context) {
        nsView.update(period: period, cornerRadius: cornerRadius, isAnimating: isAnimating)
    }
}

// MARK: - Shimmer + breathing dot

/// Transcribing shimmer: three brand-green dots, phase-staggered opacity cycle.
/// Reduce Motion freezes them at a mid opacity.
struct ShimmerDots: View {
    let reduceMotion: Bool

    @State private var phase = false

    var body: some View {
        HStack(spacing: IndicatorTokens.shimmerDotSpacing) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(IndicatorTokens.brandGreen)
                    .frame(width: IndicatorTokens.shimmerDotSize, height: IndicatorTokens.shimmerDotSize)
                    .opacity(reduceMotion ? 0.8 : (phase ? 1.0 : IndicatorTokens.shimmerOpacityFloor))
                    .animation(
                        reduceMotion ? nil : .linear(duration: IndicatorTokens.shimmerCycleDuration)
                            .repeatForever(autoreverses: true)
                            .delay(Double(index) * IndicatorTokens.shimmerStagger),
                        value: phase
                    )
            }
        }
        .onAppear { phase = true }
    }
}

/// The recording dot: brand green with a soft glow, breathing while live.
struct BreathingDot: View {
    let reduceMotion: Bool

    @State private var phase = false

    var body: some View {
        Circle()
            .fill(IndicatorTokens.brandGreen)
            .frame(width: IndicatorTokens.recordingDotSize, height: IndicatorTokens.recordingDotSize)
            .shadow(color: IndicatorTokens.brandGreen.opacity(0.6), radius: 2)
            .opacity(reduceMotion ? 1.0 : (phase ? 1.0 : 0.55))
            .animation(
                reduceMotion ? nil : .linear(duration: 1.6).repeatForever(autoreverses: true),
                value: phase
            )
            .onAppear { phase = true }
    }
}

// MARK: - Level glyph

/// The three-bar level glyph (whisper pill). Heights come from the
/// published glyph levels; the low floor keeps bars clearly bar-shaped.
struct IndicatorLevelGlyph: View {
    let levels: [CGFloat]
    let barWidth: CGFloat
    var maxBarHeight: CGFloat = 12

    var body: some View {
        HStack(spacing: IndicatorTokens.glyphBarGap) {
            ForEach(0..<3, id: \.self) { index in
                let level = index < levels.count ? min(1.0, max(0.0, levels[index])) : 0.0
                RoundedRectangle(cornerRadius: barWidth / 2, style: .continuous)
                    .fill(IndicatorTokens.brandGreen)
                    .frame(
                        width: barWidth,
                        height: IndicatorTokens.glyphMinBarHeight + (maxBarHeight - IndicatorTokens.glyphMinBarHeight) * level
                    )
            }
        }
    }
}

/// Target-app icon with the generic `app` fallback for iconless helpers.
struct IndicatorAppIcon: View {
    let image: NSImage?
    let side: CGFloat

    var body: some View {
        if let image {
            Image(nsImage: image)
                .resizable()
                .interpolation(.medium)
                .frame(width: side, height: side)
        } else {
            Image(systemName: "app")
                .resizable()
                .frame(width: side, height: side)
                .foregroundStyle(.white.opacity(0.55))
        }
    }
}

// MARK: - Surfaces

/// Shared transcribing label + shimmer row used by both deck and pill surfaces.
private struct IndicatorTranscribingRow: View {
    let message: String
    let font: Font
    let reduceMotion: Bool

    var body: some View {
        HStack(spacing: 6) {
            Text(message)
                .font(font)
                .foregroundStyle(.white)
            ShimmerDots(reduceMotion: reduceMotion)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, IndicatorTokens.hPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Machined deck: the full capsule. Recording states show icon row + waveform;
/// transcribing shows the shimmer row; held/blocked show message + actions.
struct IndicatorDeckSurface: View {
    let presentation: IndicatorPresentationState.Presentation
    let reduceMotion: Bool
    let elapsed: String
    let waveform: IndicatorWaveformState

    var body: some View {
        IndicatorStadium(cornerRadius: IndicatorTokens.cornerRadius) {
            if presentation.isRecording {
                VStack(spacing: IndicatorTokens.waveformTopSpacing) {
                    HStack(spacing: 7) {
                        IndicatorAppIcon(image: presentation.targetAppIcon, side: 16)
                        Text(presentation.targetAppName.isEmpty ? "App" : presentation.targetAppName)
                            .font(IndicatorTokens.appNameFont(compact: false))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 8)
                        BreathingDot(reduceMotion: reduceMotion)
                        Text(elapsed)
                            .font(IndicatorTokens.timerFont(compact: false))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .frame(height: IndicatorTokens.topRowHeight)
                    IndicatorWaveformView(waveform: waveform)
                        .frame(height: IndicatorTokens.waveformHeight)
                }
                .padding(.top, IndicatorTokens.topRowTopPadding)
                .padding(.horizontal, IndicatorTokens.hPadding)
            } else if presentation.showsTranscribingLabel {
                IndicatorTranscribingRow(
                    message: presentation.message,
                    font: IndicatorTokens.messageFont,
                    reduceMotion: reduceMotion
                )
            } else {
                HStack(spacing: 8) {
                    Text(presentation.message)
                        .font(IndicatorTokens.messageFont)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    if let title = presentation.secondaryActionTitle, let action = presentation.secondaryAction {
                        Button(title) { action() }
                            .font(IndicatorTokens.buttonFont)
                            .foregroundStyle(.white.opacity(0.7))
                            .buttonStyle(.plain)
                    }
                    if let title = presentation.primaryActionTitle, let action = presentation.primaryAction {
                        Button(title) { action() }
                            .font(IndicatorTokens.buttonFont)
                            .buttonStyle(.automatic)
                    }
                }
                .padding(.horizontal, IndicatorTokens.hPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

private struct IndicatorLiveLevelGlyph: View {
    @ObservedObject var waveform: IndicatorWaveformState
    let barWidth: CGFloat

    var body: some View {
        IndicatorLevelGlyph(levels: waveform.glyph.smoothed, barWidth: barWidth)
    }
}

/// Whisper pill: the compact surface. Listening/pausing show icon + name +
/// glyph + timer; transcribing shows the label + shimmer.
struct IndicatorPillSurface: View {
    let presentation: IndicatorPresentationState.Presentation
    let reduceMotion: Bool
    let elapsed: String
    let waveform: IndicatorWaveformState

    var body: some View {
        IndicatorStadium(cornerRadius: IndicatorTokens.pillCornerRadius) {
            if presentation.showsTranscribingLabel {
                IndicatorTranscribingRow(
                    message: presentation.message,
                    font: IndicatorTokens.appNameFont(compact: true),
                    reduceMotion: reduceMotion
                )
            } else {
                HStack(spacing: 7) {
                    IndicatorAppIcon(image: presentation.targetAppIcon, side: 14)
                    Text(presentation.targetAppName.isEmpty ? "App" : presentation.targetAppName)
                        .font(IndicatorTokens.appNameFont(compact: true))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 6)
                    IndicatorLiveLevelGlyph(waveform: waveform, barWidth: IndicatorTokens.glyphBarWidth)
                        .frame(width: IndicatorTokens.glyphSize.width, height: IndicatorTokens.glyphSize.height)
                    Text(elapsed)
                        .font(IndicatorTokens.timerFont(compact: true))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .padding(.horizontal, IndicatorTokens.hPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// MARK: - Window roots

/// Main capsule window root. Picks the surface from session style +
/// canonical state (whisper renders the compact pill, everything else the
/// deck); the controller owns window sizing.
struct IndicatorCapsuleRootView: View {
    @ObservedObject var state: IndicatorPresentationState

    private var isCompact: Bool {
        guard let canonical = state.presentation.canonicalState else { return false }
        return IndicatorStateModel.usesCompactSurface(style: state.session.style, state: canonical)
    }

    /// Ring gating law (D-2): transcribing only — see IndicatorTokens.ringPeriod.
    private var ringPeriod: Double? {
        IndicatorTokens.ringPeriod(style: state.session.style, canonicalState: state.presentation.canonicalState)
    }

    var body: some View {
        if state.isVisible {
            Group {
                if isCompact {
                    IndicatorPillSurface(
                        presentation: state.presentation,
                        reduceMotion: state.session.reduceMotion,
                        elapsed: state.elapsed,
                        waveform: state.waveform
                    )
                } else {
                    IndicatorDeckSurface(
                        presentation: state.presentation,
                        reduceMotion: state.session.reduceMotion,
                        elapsed: state.elapsed,
                        waveform: state.waveform
                    )
                }
            }
            .overlay(
                IndicatorRing(
                    period: ringPeriod,
                    cornerRadius: isCompact ? IndicatorTokens.pillCornerRadius : IndicatorTokens.cornerRadius,
                    reduceMotion: state.session.reduceMotion,
                    isAnimating: state.isAnimating
                )
            )
        } else {
            Color.clear
        }
    }
}