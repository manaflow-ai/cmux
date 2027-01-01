import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// `glassFill` (the original overlay) and `morph`: Liquid Glass filling the
/// target with the label centered in it. Morph differs only in where it
/// starts and which spring moves it (`DropHighlightView`).
final class GlassFillRenderer: DropOverlayRenderer {
    private struct ColorKey: Equatable {
        let r, g, b, a: CGFloat
        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            r = resolved.redComponent; g = resolved.greenComponent; b = resolved.blueComponent; a = resolved.alphaComponent
        }
    }

    private struct ThemeKey: Equatable {
        let material: OverlayMaterial
        let isDark, drawsLines: Bool
        let scale: CGFloat
        let opaqueOverlayLift, cardOpacity, glassOverlayTintStrength: Double
        let textPrimary, glassTint, windowBackground, separator, hoverFill: ColorKey
    }

    let style: DropOverlayStyle
    let view = DropOverlayRenderers.container()
    let surface: OverlaySurfaceView
    private let label = ChromeLabel(labelWithString: "")
    private var appliedThemeKey: ThemeKey?
    var onApplyTheme: (@MainActor () -> Void)?

    init(style: DropOverlayStyle, material: OverlayMaterial?) {
        self.style = style
        surface = OverlaySurfaceView(material: material)
        let content = surface.contentView
        label.font = Typography.bodyEmphasized
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: Metrics.space3),
        ])
        view.addSubview(surface)
    }

    var material: OverlayMaterial? { surface.material }
    func pinMaterial(_ material: OverlayMaterial?) {
        surface.materialOverride = material
        appliedThemeKey = nil
    }

    func update(_ frame: DropOverlayFrame) {
        if surface.frame != frame.target { surface.frame = frame.target }
        if surface.cornerRadius != frame.cornerRadius { surface.cornerRadius = frame.cornerRadius }
        let bodyFont = Typography.bodyEmphasized
        if label.font != bodyFont { label.font = bodyFont }
        if label.stringValue != frame.label { label.stringValue = frame.label }
        let shouldHide = !frame.showsLabel || frame.label.isEmpty || frame.finalTarget.width < CGFloat(DropOverlayTunables.labelMinWidth.value)
        if label.isHidden != shouldHide { label.isHidden = shouldHide }
    }

    func applyTheme() {
        let material = surface.material
        let isDark = view.themeTokens.isDark
        let drawsLines = Borders.drawsLines
        let scale = view.window?.backingScaleFactor ?? 2
        let opaqueOverlayLift = ChromeTunables.opaqueOverlayLift.value
        let cardOpacity = ChromeTunables.cardOpacity.value
        let glassOverlayTintStrength = ChromeTunables.glassOverlayTintStrength.value
        let shouldApply: Bool = view.performWithTheme {
            let textPrimary = Palette.textPrimary
            let key = ThemeKey(
                material: material, isDark: isDark, drawsLines: drawsLines, scale: scale,
                opaqueOverlayLift: opaqueOverlayLift, cardOpacity: cardOpacity, glassOverlayTintStrength: glassOverlayTintStrength,
                textPrimary: ColorKey(textPrimary), glassTint: ColorKey(Palette.glassTint),
                windowBackground: ColorKey(Palette.windowBackground), separator: ColorKey(Palette.separator),
                hoverFill: ColorKey(Palette.hoverFill)
            )
            guard appliedThemeKey != key else { return false }
            appliedThemeKey = key
            label.textColor = textPrimary
            return true
        }
        guard shouldApply else { return }
        surface.applyTheme()
        onApplyTheme?()
    }
}

/// `glassOutline`: a band of glass tracing the target's rounded edge (the
/// surface masked to a ring), so the content stays readable inside.
final class GlassOutlineRenderer: DropOverlayRenderer {
    private struct ColorKey: Equatable {
        let r, g, b, a: CGFloat
        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            r = resolved.redComponent; g = resolved.greenComponent; b = resolved.blueComponent; a = resolved.alphaComponent
        }
    }

    private struct RingKey: Equatable {
        let target: CGRect
        let cornerRadius: CGFloat
        let width: CGFloat
    }

    private struct ThemeKey: Equatable {
        let material: OverlayMaterial
        let isDark, drawsLines: Bool
        let scale: CGFloat
        let opaqueOverlayLift, cardOpacity, glassOverlayTintStrength: Double
        let textPrimary, glassTint, windowBackground, separator, hoverFill: ColorKey
    }

    let style = DropOverlayStyle.glassOutline
    let view = DropOverlayRenderers.container()
    private let surface: OverlaySurfaceView
    private let ring = DropOverlayRenderers.shape()
    private let label = DropOverlayLabel()
    private var lastRingKey: RingKey?
    private var appliedThemeKey: ThemeKey?
    var onUpdateRing: (@MainActor () -> Void)?
    var onApplyTheme: (@MainActor () -> Void)?

    init(material: OverlayMaterial?) {
        surface = OverlaySurfaceView(material: material)
        surface.wantsLayer = true
        ring.fillRule = .evenOdd
        ring.fillColor = NSColor.black.cgColor
        surface.layer?.mask = ring
        view.addSubview(surface)
        view.addSubview(label.field)
    }

    var material: OverlayMaterial? { surface.material }
    func pinMaterial(_ material: OverlayMaterial?) {
        surface.materialOverride = material
        appliedThemeKey = nil
    }

    func update(_ frame: DropOverlayFrame) {
        let width = CGFloat(DropOverlayTunables.outlineWidth.value)
        let key = RingKey(target: frame.target, cornerRadius: frame.cornerRadius, width: width)
        if lastRingKey != key {
            lastRingKey = key
            if surface.frame != frame.target { surface.frame = frame.target }
            if surface.cornerRadius != frame.cornerRadius { surface.cornerRadius = frame.cornerRadius }
            let bounds = CGRect(origin: .zero, size: frame.target.size)
            Motion.panes.transaction(nil) {
                ring.frame = bounds
                ring.path = DropOverlayGeometry.ringPath(bounds, cornerRadius: frame.cornerRadius, width: width)
            }
            onUpdateRing?()
        }
        label.place(in: frame.target, frame: frame)
    }

    func applyTheme() {
        let material = surface.material
        let isDark = view.themeTokens.isDark
        let drawsLines = Borders.drawsLines
        let scale = view.window?.backingScaleFactor ?? 2
        let opaqueOverlayLift = ChromeTunables.opaqueOverlayLift.value
        let cardOpacity = ChromeTunables.cardOpacity.value
        let glassOverlayTintStrength = ChromeTunables.glassOverlayTintStrength.value
        let shouldApply: Bool = view.performWithTheme {
            let textPrimary = Palette.textPrimary
            let key = ThemeKey(
                material: material, isDark: isDark, drawsLines: drawsLines, scale: scale,
                opaqueOverlayLift: opaqueOverlayLift, cardOpacity: cardOpacity, glassOverlayTintStrength: glassOverlayTintStrength,
                textPrimary: ColorKey(textPrimary), glassTint: ColorKey(Palette.glassTint),
                windowBackground: ColorKey(Palette.windowBackground), separator: ColorKey(Palette.separator),
                hoverFill: ColorKey(Palette.hoverFill)
            )
            guard appliedThemeKey != key else { return false }
            appliedThemeKey = key
            label.applyTheme(textPrimary)
            return true
        }
        guard shouldApply else { return }
        surface.applyTheme()
        onApplyTheme?()
    }
}

/// `insetCard`: a faint tint over the target with a glass card in its
/// middle carrying the split glyph and the label.
final class InsetCardRenderer: DropOverlayRenderer {
    private struct ColorKey: Equatable {
        let r, g, b, a: CGFloat
        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            r = resolved.redComponent; g = resolved.greenComponent; b = resolved.blueComponent; a = resolved.alphaComponent
        }
    }

    private struct GeometryKey: Equatable {
        let target: CGRect
        let cornerRadius: CGFloat
        let opacity: Float
        let widthFraction, maxWidth, height: Double
        let panelCornerRadius: CGFloat
    }

    private struct ThemeKey: Equatable {
        let material: OverlayMaterial
        let isDark, drawsLines: Bool
        let scale: CGFloat
        let opaqueOverlayLift, cardOpacity, glassOverlayTintStrength: Double
        let tintColor, textPrimary, glassTint, windowBackground, separator, hoverFill: ColorKey
    }

    let style = DropOverlayStyle.insetCard
    let view = DropOverlayRenderers.container()
    private let tint = DropOverlayRenderers.shape()
    private let card: OverlaySurfaceView
    private let icon = NSImageView()
    private let label = ChromeLabel(labelWithString: "")
    private var zone: DropOverlayZone?
    private var lastGeometryKey: GeometryKey?
    private var appliedThemeKey: ThemeKey?
    var onUpdateGeometry: (@MainActor () -> Void)?
    var onApplyTheme: (@MainActor () -> Void)?

    init(material: OverlayMaterial?) {
        card = OverlaySurfaceView(material: material)
        view.layer?.addSublayer(tint)
        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.spacing = Metrics.space3
        stack.translatesAutoresizingMaskIntoConstraints = false
        label.font = Typography.bodyEmphasized
        label.lineBreakMode = .byTruncatingTail
        let content = card.contentView
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: Metrics.space4),
        ])
        view.addSubview(card)
    }

    var material: OverlayMaterial? { card.material }
    func pinMaterial(_ material: OverlayMaterial?) {
        card.materialOverride = material
        appliedThemeKey = nil
    }

    func update(_ frame: DropOverlayFrame) {
        let opacity = Float(DropOverlayTunables.cardRegionOpacity.value)
        let widthFraction = DropOverlayTunables.cardWidthFraction.value
        let maxWidth = DropOverlayTunables.cardMaxWidth.value
        let height = DropOverlayTunables.cardHeight.value
        let panelCornerRadius = Metrics.panelCornerRadius
        let key = GeometryKey(
            target: frame.target, cornerRadius: frame.cornerRadius, opacity: opacity,
            widthFraction: widthFraction, maxWidth: maxWidth, height: height, panelCornerRadius: panelCornerRadius
        )
        if lastGeometryKey != key {
            lastGeometryKey = key
            Motion.panes.transaction(nil) {
                tint.path = DropOverlayGeometry.roundedRect(frame.target, frame.cornerRadius)
                tint.opacity = opacity
            }
            let rect = DropOverlayGeometry.insetCard(target: frame.target, fraction: widthFraction, maxWidth: maxWidth, height: height)
            if card.frame != rect { card.frame = rect }
            let nextRadius = min(panelCornerRadius, rect.height / 2)
            if card.cornerRadius != nextRadius { card.cornerRadius = nextRadius }
            onUpdateGeometry?()
        }
        if zone != frame.zone {
            zone = frame.zone
            icon.image = DropOverlayGlyph.image(Self.icon(frame.zone))
        }
        let hideIcon = !DropOverlayTunables.cardShowsIcon.value
        if icon.isHidden != hideIcon { icon.isHidden = hideIcon }
        let bodyFont = Typography.bodyEmphasized
        if label.font != bodyFont { label.font = bodyFont }
        if label.stringValue != frame.label { label.stringValue = frame.label }
        let hideLabel = !frame.showsLabel || frame.label.isEmpty || card.frame.width < CGFloat(DropOverlayTunables.labelMinWidth.value)
        if label.isHidden != hideLabel { label.isHidden = hideLabel }
    }

    func applyTheme() {
        let material = card.material
        let isDark = view.themeTokens.isDark
        let drawsLines = Borders.drawsLines
        let scale = view.window?.backingScaleFactor ?? 2
        let opaqueOverlayLift = ChromeTunables.opaqueOverlayLift.value
        let cardOpacity = ChromeTunables.cardOpacity.value
        let glassOverlayTintStrength = ChromeTunables.glassOverlayTintStrength.value
        let shouldApply: Bool = view.performWithTheme {
            let tintColor = Palette.tunable(DropOverlayTunables.color.value)
            let textPrimary = Palette.textPrimary
            let key = ThemeKey(
                material: material, isDark: isDark, drawsLines: drawsLines, scale: scale,
                opaqueOverlayLift: opaqueOverlayLift, cardOpacity: cardOpacity, glassOverlayTintStrength: glassOverlayTintStrength,
                tintColor: ColorKey(tintColor), textPrimary: ColorKey(textPrimary),
                glassTint: ColorKey(Palette.glassTint), windowBackground: ColorKey(Palette.windowBackground),
                separator: ColorKey(Palette.separator), hoverFill: ColorKey(Palette.hoverFill)
            )
            guard appliedThemeKey != key else { return false }
            appliedThemeKey = key
            tint.fillColor = tintColor.cgColor
            label.textColor = textPrimary
            icon.contentTintColor = textPrimary
            return true
        }
        guard shouldApply else { return }
        card.applyTheme()
        onApplyTheme?()
    }

    static func icon(_ zone: DropOverlayZone) -> IconName {
        switch zone {
        case .left: .paneSplitLeft
        case .right: .paneSplitRight
        case .top: .paneSplitUp
        case .bottom: .paneSplitDown
        case .center: .workspace
        case .column: .column
        }
    }
}
