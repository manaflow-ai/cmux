import AppKit
import CmuxNextDesign

/// One port in the workspace hover card ("localhost:5173", `WorkspaceHoverCardContent.ports`): the shared fact row
/// on the card's icon and text columns, a button drawn like the card's tab rows and its Show details control. A click
/// opens the port in a browser tab of the workspace (`onPress`, the controller's `SidebarIntent.openPort`). Its hover
/// and pressed fill is the tab rows' small-radius rect, reaching `WorkspaceTabHoverCardRow.fillOutset` past both
/// edges so the icon stays on the column.
@MainActor
final class WorkspaceHoverCardPortRow: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct LayoutKey: Equatable {
        let bounds: CGRect
        let cornerRadius: CGFloat
        let cornerCurve: CALayerCornerCurve
        let fillOutset: CGFloat
    }

    private struct PaintKey: Equatable {
        let fill: ColorKey?
        let scale: CGFloat
    }

    let row = HoverCardRowView()
    var onPress: (() -> Void)?
    /// The hover and pressed fill, wider than the view by the rows' outset.
    private let fillLayer = CALayer()
    private var tracking: NSTrackingArea?
    /// Set by the pointer (and by the gallery, to show the hover fill).
    var isHovered = false { didSet { if isHovered != oldValue { paint() } } }
    private var pressed = false { didSet { if pressed != oldValue { paint() } } }
    private var appliedLayoutKey: LayoutKey?
    private var appliedPaintKey: PaintKey?
    var onLayoutPass: (@MainActor () -> Void)?
    var onPaint: (@MainActor () -> Void)?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        fillLayer.actions = [
            "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            "cornerRadius": NSNull(), "cornerCurve": NSNull(), "backgroundColor": NSNull(),
        ]
        fillLayer.cornerRadius = SidebarDensityTokens.rowCornerRadius
        fillLayer.cornerCurve = Metrics.tabCornerCurve // one curve with the rows and tabs (`TabCornerCurve`)
        layer?.masksToBounds = false
        layer?.addSublayer(fillLayer)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space1),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Metrics.space1),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        keepVisibleRectTrackingArea(&tracking, options: [.activeAlways, .mouseEnteredAndExited])
        setAccessibilityElement(true)
        setAccessibilityRole(.link)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows `fact` (its label in the message ink, a step above the metadata facts) beside `image`.
    func configure(_ fact: WorkspaceHoverCardContent.Fact, image: NSImage?, font: NSFont, iconSide: CGFloat) {
        var shown = fact.row
        shown.ink = .primary
        row.iconSide = iconSide
        row.configure(shown, image: image, font: font)
        setAccessibilityLabel(fact.text)
    }

    /// A click from code (tests, the gallery, VoiceOver).
    func performClick(_: Any?) { onPress?() }

    override func layout() {
        super.layout()
        let cornerRadius = SidebarDensityTokens.rowCornerRadius
        let cornerCurve = Metrics.tabCornerCurve
        let outset = WorkspaceTabHoverCardRow.fillOutset
        let key = LayoutKey(bounds: bounds, cornerRadius: cornerRadius, cornerCurve: cornerCurve, fillOutset: outset)
        if appliedLayoutKey == key { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if fillLayer.cornerRadius != cornerRadius { fillLayer.cornerRadius = cornerRadius }
        if fillLayer.cornerCurve != cornerCurve { fillLayer.cornerCurve = cornerCurve }
        let frame = bounds.insetBy(dx: -outset, dy: 0)
        if fillLayer.frame != frame { fillLayer.frame = frame }
        CATransaction.commit()
        appliedLayoutKey = key
        onLayoutPass?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyColors()
    }

    func applyColors() {
        row.applyColors()
        paint()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.activeAlways, .mouseEnteredAndExited])
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        isHovered = false
        pressed = false
    }

    override func mouseEntered(with _: NSEvent) { isHovered = true }
    override func mouseExited(with _: NSEvent) { isHovered = false }
    override func mouseDown(with _: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        guard pressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?()
    }
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func accessibilityPerformPress() -> Bool { onPress?(); return onPress != nil }

    private func paint() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let fill = pressed ? Palette.pressedFill : (isHovered ? Palette.hoverFill : .clear)
            let fillKey = fill == .clear ? nil : ColorKey(fill)
            let key: PaintKey? = (fill == .clear || fillKey != nil) ? PaintKey(fill: fillKey, scale: scale) : nil
            if let key, appliedPaintKey == key { return }
            ChromeHover.paint(fillLayer, fill, animated: false)
            appliedPaintKey = key
            onPaint?()
        }
    }
}
