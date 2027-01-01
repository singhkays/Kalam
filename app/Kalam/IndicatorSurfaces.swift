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
        let brandGreen = kalamBrandGreenCGColor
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

private let kalamBrandGreenCGColor: CGColor = NSColor(
    srgbRed: 82.0 / 255.0,
    green: 183.0 / 255.0,
    blue: 136.0 / 255.0,
    alpha: 1.0
).cgColor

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

/// Shared host base behavior isn't needed for two small single-purpose layer views,
/// but keep their CA opacity animation setup parameterized via one helper.
@MainActor
private func attachInfiniteOpacityPulse(
    to layer: CALayer,
    key: String,
    fromValue: Double,
    toValue: Double,
    duration: Double,
    beginTime: CFTimeInterval
) {
    let anim = CABasicAnimation(keyPath: "opacity")
    anim.fromValue = fromValue
    anim.toValue = toValue
    anim.duration = duration
    anim.autoreverses = true
    anim.repeatCount = .infinity
    anim.isRemovedOnCompletion = false
    anim.timingFunction = CAMediaTimingFunction(name: .linear)
    anim.beginTime = beginTime
    anim.fillMode = .backwards
    layer.add(anim, forKey: key)
}

@MainActor
final class ShimmerDotsHostView: NSView {
    private let dotLayers: [CALayer] = (0..<3).map { _ in
        let layer = CALayer()
        let size = IndicatorTokens.shimmerDotSize
        layer.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        layer.cornerRadius = size / 2
        layer.backgroundColor = kalamBrandGreenCGColor
        layer.opacity = Float(IndicatorTokens.shimmerOpacityFloor)
        return layer
    }
    private var isAnimating = false

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        let size = IndicatorTokens.shimmerDotSize
        let width = size * 3 + IndicatorTokens.shimmerDotSpacing * 2
        return NSSize(width: width, height: size)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let root = CALayer()
        root.masksToBounds = false
        root.isGeometryFlipped = true
        self.layer = root
        for dot in dotLayers {
            root.addSublayer(dot)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(isAnimating: Bool) {
        guard self.isAnimating != isAnimating else { return }
        self.isAnimating = isAnimating
        updateAnimation()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
        layout()
        updateAnimation()
    }

    override func layout() {
        super.layout()
        let size = IndicatorTokens.shimmerDotSize
        let spacing = IndicatorTokens.shimmerDotSpacing
        let cy = bounds.height > 0 ? bounds.midY : size / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, dot) in dotLayers.enumerated() {
            let cx = CGFloat(index) * (size + spacing) + size / 2
            dot.position = CGPoint(x: cx, y: cy)
        }
        CATransaction.commit()
    }

    private func updateAnimation() {
        let shouldRun = isAnimating && window != nil
        guard shouldRun else {
            for dot in dotLayers {
                dot.removeAnimation(forKey: "shimmer")
            }
            return
        }
        if dotLayers.allSatisfy({ $0.animation(forKey: "shimmer") != nil }) {
            return
        }
        let now = CACurrentMediaTime()
        for (index, dot) in dotLayers.enumerated() {
            attachInfiniteOpacityPulse(
                to: dot,
                key: "shimmer",
                fromValue: IndicatorTokens.shimmerOpacityFloor,
                toValue: 1.0,
                duration: IndicatorTokens.shimmerCycleDuration,
                beginTime: now + Double(index) * IndicatorTokens.shimmerStagger
            )
        }
    }

    var hasShimmerAnimationForTesting: Bool {
        dotLayers.allSatisfy { $0.animation(forKey: "shimmer") != nil }
    }
}

private struct ShimmerDotsCALayerView: NSViewRepresentable {
    let isAnimating: Bool

    func makeNSView(context: Context) -> ShimmerDotsHostView {
        let view = ShimmerDotsHostView(frame: .zero)
        view.update(isAnimating: isAnimating)
        return view
    }

    func updateNSView(_ nsView: ShimmerDotsHostView, context: Context) {
        nsView.update(isAnimating: isAnimating)
    }
}

/// Transcribing shimmer: three brand-green dots, phase-staggered opacity cycle.
/// Reduce Motion freezes them at a mid opacity.
struct ShimmerDots: View {
    let reduceMotion: Bool
    var isAnimating: Bool = true

    var body: some View {
        if reduceMotion {
            HStack(spacing: IndicatorTokens.shimmerDotSpacing) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle()
                        .fill(IndicatorTokens.brandGreen)
                        .frame(width: IndicatorTokens.shimmerDotSize, height: IndicatorTokens.shimmerDotSize)
                        .opacity(0.8)
                }
            }
        } else {
            ShimmerDotsCALayerView(isAnimating: isAnimating)
                .frame(
                    width: IndicatorTokens.shimmerDotSize * 3 + IndicatorTokens.shimmerDotSpacing * 2,
                    height: IndicatorTokens.shimmerDotSize
                )
        }
    }
}

@MainActor
final class BreathingDotHostView: NSView {
    private let dotLayer: CALayer = {
        let layer = CALayer()
        let size = IndicatorTokens.recordingDotSize
        layer.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        layer.cornerRadius = size / 2
        layer.backgroundColor = kalamBrandGreenCGColor
        layer.shadowColor = kalamBrandGreenCGColor
        layer.shadowOpacity = 0.6
        layer.shadowRadius = 2
        layer.shadowOffset = .zero
        layer.opacity = 0.55
        return layer
    }()
    private var isAnimating = false

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        let size = IndicatorTokens.recordingDotSize
        return NSSize(width: size, height: size)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let root = CALayer()
        root.masksToBounds = false
        root.isGeometryFlipped = true
        self.layer = root
        root.addSublayer(dotLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(isAnimating: Bool) {
        guard self.isAnimating != isAnimating else { return }
        self.isAnimating = isAnimating
        updateAnimation()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
        layout()
        updateAnimation()
    }

    override func layout() {
        super.layout()
        let size = IndicatorTokens.recordingDotSize
        let cx = bounds.width > 0 ? bounds.midX : size / 2
        let cy = bounds.height > 0 ? bounds.midY : size / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.position = CGPoint(x: cx, y: cy)
        CATransaction.commit()
    }

    private func updateAnimation() {
        let shouldRun = isAnimating && window != nil
        guard shouldRun else {
            dotLayer.removeAnimation(forKey: "breathe")
            return
        }
        guard dotLayer.animation(forKey: "breathe") == nil else { return }
        attachInfiniteOpacityPulse(
            to: dotLayer,
            key: "breathe",
            fromValue: 0.55,
            toValue: 1.0,
            duration: 1.6,
            beginTime: CACurrentMediaTime()
        )
    }

    var hasBreathingAnimationForTesting: Bool {
        dotLayer.animation(forKey: "breathe") != nil
    }
}

private struct BreathingDotCALayerView: NSViewRepresentable {
    let isAnimating: Bool

    func makeNSView(context: Context) -> BreathingDotHostView {
        let view = BreathingDotHostView(frame: .zero)
        view.update(isAnimating: isAnimating)
        return view
    }

    func updateNSView(_ nsView: BreathingDotHostView, context: Context) {
        nsView.update(isAnimating: isAnimating)
    }
}

/// The recording dot: brand green with a soft glow, breathing while live.
struct BreathingDot: View {
    let reduceMotion: Bool
    var isAnimating: Bool = true

    var body: some View {
        if reduceMotion {
            Circle()
                .fill(IndicatorTokens.brandGreen)
                .frame(width: IndicatorTokens.recordingDotSize, height: IndicatorTokens.recordingDotSize)
                .shadow(color: IndicatorTokens.brandGreen.opacity(0.6), radius: 2)
        } else {
            BreathingDotCALayerView(isAnimating: isAnimating)
                .frame(width: IndicatorTokens.recordingDotSize, height: IndicatorTokens.recordingDotSize)
        }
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
    var isAnimating: Bool = true

    var body: some View {
        HStack(spacing: 6) {
            Text(message)
                .font(font)
                .foregroundStyle(.white)
            ShimmerDots(reduceMotion: reduceMotion, isAnimating: isAnimating)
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
    var isAnimating: Bool = true

    var body: some View {
        IndicatorStadium(cornerRadius: IndicatorTokens.cornerRadius) {
            if presentation.isRecording || presentation.isStarting {
                VStack(spacing: IndicatorTokens.waveformTopSpacing) {
                    HStack(spacing: 7) {
                        IndicatorAppIcon(image: presentation.targetAppIcon, side: 16)
                        Text(presentation.targetAppName.isEmpty ? "App" : presentation.targetAppName)
                            .font(IndicatorTokens.appNameFont(compact: false))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 8)
                        BreathingDot(reduceMotion: reduceMotion, isAnimating: isAnimating && !presentation.isStarting)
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
                    reduceMotion: reduceMotion,
                    isAnimating: isAnimating
                )
            } else {
                IndicatorNoticeRow(presentation: presentation)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// Shared by the deck and its window measurement so button sizes and spacing agree.
struct IndicatorNoticeRow: View {
    let presentation: IndicatorPresentationState.Presentation

    private static let spacing: CGFloat = 10
    private static let actionPadding: CGFloat = 11

    // Escape can park a transcript synchronously. Avoid creating a second SwiftUI
    // host on that path unless the screen cap actually requires wrapping.
    func windowSize(minimum: CGSize, maxWidth: CGFloat) -> CGSize {
        func width(_ text: String, _ font: NSFont) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }
        var natural = 2 * IndicatorTokens.hPadding + width(presentation.message, IndicatorTokens.noticeMessageFont)
        if let title = presentation.secondaryActionTitle {
            natural += Self.spacing + width(title, IndicatorTokens.noticeButtonFont)
        }
        if let title = presentation.primaryActionTitle {
            natural += Self.spacing + width(title, IndicatorTokens.noticeButtonFont) + 2 * Self.actionPadding
        }
        if natural <= maxWidth {
            return CGSize(width: max(minimum.width, natural), height: minimum.height)
        }
        let wrapped = NSHostingView(rootView: frame(width: maxWidth).fixedSize()).fittingSize
        return CGSize(width: maxWidth, height: max(minimum.height, ceil(wrapped.height)))
    }

    var body: some View {
        HStack(spacing: Self.spacing) {
            Text(presentation.message)
                .font(IndicatorTokens.messageFont)
                .foregroundStyle(.white)
                .lineLimit(presentation.primaryActionTitle == nil ? 1 : nil)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let title = presentation.secondaryActionTitle, let action = presentation.secondaryAction {
                Button(title) { action() }
                    .font(IndicatorTokens.buttonFont)
                    .foregroundStyle(.white.opacity(0.8))
                    .buttonStyle(.plain)
                    .fixedSize()
                    .accessibilityLabel(presentation.secondaryActionAccessibilityLabel ?? title)
            }
            if let title = presentation.primaryActionTitle, let action = presentation.primaryAction {
                Button(title) { action() }
                    .buttonStyle(NoticeActionStyle())
                    .fixedSize()
                    .accessibilityLabel(presentation.primaryActionAccessibilityLabel ?? title)
            }
        }
        .padding(.horizontal, IndicatorTokens.hPadding)
        .padding(.vertical, 5)
    }

    private struct NoticeActionStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(IndicatorTokens.buttonFont)
                .foregroundStyle(IndicatorTokens.obsidian)
                .padding(.horizontal, IndicatorNoticeRow.actionPadding)
                .frame(minHeight: 24)
                .background(Color.white.opacity(configuration.isPressed ? 0.8 : 1), in: Capsule())
                .contentShape(Capsule())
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
    var isAnimating: Bool = true

    var body: some View {
        IndicatorStadium(cornerRadius: IndicatorTokens.pillCornerRadius) {
            if presentation.showsTranscribingLabel {
                IndicatorTranscribingRow(
                    message: presentation.message,
                    font: IndicatorTokens.appNameFont(compact: true),
                    reduceMotion: reduceMotion,
                    isAnimating: isAnimating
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
        if state.presentation.isStarting { return state.session.style == .whisper }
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
                        waveform: state.waveform,
                        isAnimating: state.isAnimating
                    )
                } else {
                    IndicatorDeckSurface(
                        presentation: state.presentation,
                        reduceMotion: state.session.reduceMotion,
                        elapsed: state.elapsed,
                        waveform: state.waveform,
                        isAnimating: state.isAnimating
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