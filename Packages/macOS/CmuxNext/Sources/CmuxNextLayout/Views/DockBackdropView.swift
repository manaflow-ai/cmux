import AppKit
import CmuxNextDesign
import QuartzCore

/// The layer under an overlay docked column (dock-column.md, V2): a
/// Liquid Glass rim (`OverlaySurfaceView`, so Reduce Transparency gets the
/// opaque fill) around the column, a subtle shadow on the strip below,
/// and an opaque Ghostty-background fill behind the panes so glass never
/// sits behind terminal text and strip content never shows through a
/// translucent pane. Takes no mouse.
final class DockBackdropView: NSView {
    private let shadowView = NSView()
    private let surface = OverlaySurfaceView()
    private let fill = CALayer()
    private let rimMask = CAShapeLayer()
    var fillLayer: CALayer { fill }
    var rimMaskLayer: CAShapeLayer { rimMask }
    private var column: CGRect = .zero
    private var lastPlaced: (cover: CGRect, column: CGRect, radius: CGFloat)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        shadowView.wantsLayer = true
        addSubview(shadowView)
        addSubview(surface)
        rimMask.actions = ["bounds": NSNull(), "position": NSNull(), "path": NSNull()]
        fill.actions = ["bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull(), "backgroundColor": NSNull()]
        surface.layer?.mask = rimMask
        rimMask.fillRule = .evenOdd
        layer?.addSublayer(fill)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// `cover` is the backdrop's frame in the superview; `column` the
    /// docked column inside it (superview coordinates).
    func place(cover: CGRect, column: CGRect, paneCornerRadius: CGFloat) {
        if let last = lastPlaced, last.cover == cover, last.column == column, last.radius == paneCornerRadius,
           frame == cover, shadowView.layer?.shadowPath != nil { return }
        lastPlaced = (cover, column, paneCornerRadius)
        if frame != cover { frame = cover }
        let inner = column.offsetBy(dx: -cover.minX, dy: -cover.minY)
        let rim = max(0, (cover.width - column.width) / 2)
        // The rim is the dock's padding outside the column: its corner is concentric with the column's.
        let outerRadius = Metrics.corners.nested(in: paneCornerRadius, inset: -rim)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowView.frame = bounds
        surface.frame = bounds
        surface.cornerRadius = outerRadius
        let outer = CGPath(roundedRect: bounds, cornerWidth: outerRadius, cornerHeight: outerRadius, transform: nil)
        let path = CGMutablePath()
        path.addPath(outer)
        path.addPath(CGPath(roundedRect: inner, cornerWidth: paneCornerRadius, cornerHeight: paneCornerRadius, transform: nil))
        rimMask.frame = bounds
        rimMask.path = path
        fill.frame = inner
        fill.cornerRadius = paneCornerRadius
        if let layer = shadowView.layer {
            layer.shadowPath = outer
            // The raised elevation step (PopupStyle.elevation2), not an opaque halo.
            layer.shadowOpacity = Float(PopupStyle.elevation2.alpha)
            layer.shadowRadius = PopupStyle.elevation2.layerRadius
            layer.shadowOffset = PopupStyle.elevation2.layerOffset()
        }
        CATransaction.commit()
        self.column = column
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    private func applyColors() {
        performWithTheme {
            // Opaque: the user's docks background laid over it (R55).
            fill.backgroundColor = Palette.opaqueFill(for: .docks, base: Palette.windowBackground.withAlphaComponent(1)).cgColor
            shadowView.layer?.shadowColor = Palette.shadow.cgColor
        }
        surface.applyTheme()
    }
}
