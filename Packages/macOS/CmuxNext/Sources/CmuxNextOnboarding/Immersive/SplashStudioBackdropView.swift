import AppKit
import QuartzCore

/// Studio backdrop for `ImmersiveLaunchCurtain` and `ImmersiveBackdropContainerView`: three radial
/// gradient layers the render server draws on the GPU. The view has no `draw(_:)`, so showing it or
/// moving its lights costs the main thread no full-screen software fill.
final class SplashStudioBackdropNSView: NSView {
    private struct GradientKey: Equatable {
        let size: CGSize
        let winRectCSS: CGRect
    }

    override var isOpaque: Bool { true }
    private var winRectCSS: CGRect
    private var appliedGradientKey: GradientKey?
    private let keyLight = CAGradientLayer()
    private let floorWash = CAGradientLayer()
    private let vignette = CAGradientLayer()
    var onUpdateGradients: (@MainActor () -> Void)?

    /// One gradient stop: red, green, blue, alpha, then its place between the start and end radius.
    private typealias Stop = (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)

    /// Eased wide studio key light behind the upper bezel & cmux logo
    private static let keyLightStops: [Stop] = [
        (0.16, 0.28, 0.56, 0.24, 0.00), // colour-allow: approved immersive onboarding studio palette
        (0.13, 0.23, 0.46, 0.16, 0.22), // colour-allow: approved immersive onboarding studio palette
        (0.10, 0.17, 0.35, 0.09, 0.46), // colour-allow: approved immersive onboarding studio palette
        (0.07, 0.11, 0.22, 0.04, 0.70), // colour-allow: approved immersive onboarding studio palette
        (0.05, 0.07, 0.14, 0.012, 0.88), // colour-allow: approved immersive onboarding studio palette
        (0.0, 0.0, 0.0, 0.0, 1.00),
    ]

    /// Cool-cyan floor wash behind the lower window shoulders
    private static let floorWashStops: [Stop] = [
        (0.10, 0.34, 0.54, 0.11, 0.00), // colour-allow: approved immersive onboarding studio palette
        (0.08, 0.22, 0.38, 0.05, 0.42), // colour-allow: approved immersive onboarding studio palette
        (0.0, 0.0, 0.0, 0.0, 1.00),
    ]

    /// Soft studio vignette anchoring attention to the center product stage
    private static let vignetteStops: [Stop] = [
        (0.0, 0.0, 0.0, 0.0, 0.45),
        (0.0, 0.0, 0.0, 0.32, 0.82),
        (0.0, 0.0, 0.0, 0.56, 1.00),
    ]

    private static let keyLightColors: [CGColor] = buildColors(keyLightStops)
    private static let gradientActions: [String: any CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "colors": NSNull(), "locations": NSNull(), "startPoint": NSNull(), "endPoint": NSNull(),
    ]
    private static let floorWashColors: [CGColor] = buildColors(floorWashStops)
    private static let vignetteColors: [CGColor] = buildColors(vignetteStops)

    private static func buildColors(_ stops: [Stop]) -> [CGColor] {
        var colors = stops.map { CGColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: $0.3) } // colour-allow: approved immersive onboarding studio palette
        if let first = colors.first { colors.insert(first, at: 0) }
        return colors
    }

    init(frame: NSRect, winRectCSS: CGRect) {
        self.winRectCSS = winRectCSS
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        let studioDark = NSColor(srgbRed: 8.0 / 255.0, green: 9.0 / 255.0, blue: 14.0 / 255.0, alpha: 1) // colour-allow: approved immersive onboarding studio palette
        layer?.backgroundColor = studioDark.cgColor
        keyLight.colors = Self.keyLightColors
        floorWash.colors = Self.floorWashColors
        vignette.colors = Self.vignetteColors
        for gradient in [keyLight, floorWash, vignette] {
            gradient.type = .radial
            gradient.actions = Self.gradientActions
            layer?.addSublayer(gradient)
        }
        updateGradients()
    }

    func updateWinRectCSS(_ next: CGRect) {
        guard winRectCSS != next else { return }
        winRectCSS = next
        updateGradients()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        updateGradients()
    }

    /// Points every light at the stage window. `winRectCSS` and the centres below count y from the top;
    /// the layers count it from the bottom.
    private func updateGradients() {
        let key = GradientKey(size: bounds.size, winRectCSS: winRectCSS)
        if appliedGradientKey == key { return }
        appliedGradientKey = key
        let w = max(1, bounds.width)
        let h = max(1, bounds.height)
        let hasWin = winRectCSS.width > 300 && winRectCSS.height > 200
        let keyCenterX = hasWin ? (winRectCSS.midX / w) : 0.5
        let keyCenterY = hasWin ? max(0.18, (winRectCSS.minY - 24) / h) : 0.34
        let floorY = hasWin ? min(0.86, (winRectCSS.maxY + 12) / h) : 0.76

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        Self.apply(Self.keyLightStops, to: keyLight, size: CGSize(width: w, height: h), center: CGPoint(x: keyCenterX * w, y: keyCenterY * h), startR: 20, endR: max(w, h) * 0.62)
        Self.apply(Self.floorWashStops, to: floorWash, size: CGSize(width: w, height: h), center: CGPoint(x: keyCenterX * w, y: floorY * h), startR: 30, endR: max(w, h) * 0.48)
        Self.apply(Self.vignetteStops, to: vignette, size: CGSize(width: w, height: h), center: CGPoint(x: w * 0.5, y: h * 0.5), startR: min(w, h) * 0.25, endR: hypot(w, h) * 0.58)
        CATransaction.commit()
        onUpdateGradients?()
    }

    /// One radial light as a gradient layer over the whole view: the first colour holds from the centre
    /// to `startR`, the stops run from `startR` to `endR`, and the last colour holds past `endR`.
    private static func apply(_ stops: [Stop], to gradient: CAGradientLayer, size: CGSize, center: CGPoint, startR: CGFloat, endR: CGFloat) {
        var locations = stops.map { NSNumber(value: Double((startR + $0.4 * (endR - startR)) / endR)) }
        if !locations.isEmpty { locations.insert(0, at: 0) }
        let unitY = 1 - center.y / size.height
        let frame = CGRect(origin: .zero, size: size)
        if gradient.frame != frame { gradient.frame = frame }
        gradient.locations = locations
        let start = CGPoint(x: center.x / size.width, y: unitY)
        if gradient.startPoint != start { gradient.startPoint = start }
        let end = CGPoint(x: (center.x + endR) / size.width, y: unitY + endR / size.height)
        if gradient.endPoint != end { gradient.endPoint = end }
    }
}
