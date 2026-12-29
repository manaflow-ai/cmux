#if DEBUG
import AppKit

/// DEBUG ONLY (Environment Secrets Playground): one view inside a rounded fill and an optional border,
/// with padding. Drawn in `draw(_:)`, so dynamic colours follow the window's look and a bitmap of the view
/// (the rendered tests) holds the same pixels as the window.
final class EnvBox: NSView {
    /// The corner shape: a fixed radius, or a capsule (half the height).
    enum Corner {
        case radius(CGFloat)
        case capsule
    }

    var fill: NSColor? { didSet { if fill != oldValue { needsDisplay = true } } }
    var border: NSColor? { didSet { if border != oldValue { needsDisplay = true } } }
    private let corner: Corner
    private let dash: [CGFloat]?
    private let borderWidth: CGFloat

    /// - Parameters:
    ///   - content: the view inside, or nil for a plain shape (a divider line, a dot).
    ///   - padding: the room between the shape's edge and `content`.
    ///   - fill: the shape's fill; nil draws none.
    ///   - border: an inside border; nil draws none.
    ///   - borderWidth: the border's width in points.
    ///   - corner: the corner radius, or a capsule.
    ///   - dash: a dash pattern for the border.
    init(_ content: NSView?, padding: NSEdgeInsets = NSEdgeInsetsZero, fill: NSColor? = nil, border: NSColor? = nil,
         borderWidth: CGFloat = 1, corner: Corner = .radius(0), dash: [CGFloat]? = nil) {
        self.fill = fill
        self.border = border
        self.corner = corner
        self.dash = dash
        self.borderWidth = borderWidth
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        guard let content else { return }
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: padding.top),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding.left),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding.right),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -padding.bottom),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 0, bounds.height > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rawRadius: CGFloat = switch corner {
        case let .radius(value): value
        case .capsule: bounds.height / 2
        }
        if let fill {
            let r = max(0, min(rawRadius, min(bounds.width, bounds.height) / 2))
            ctx.setFillColor(fill.cgColor)
            ctx.addPath(CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil))
            ctx.fillPath()
        }
        if let border {
            let half = borderWidth / 2
            let strokeRect = bounds.insetBy(dx: half, dy: half)
            guard strokeRect.width > 0, strokeRect.height > 0 else { return }
            let r = max(0, min(max(rawRadius - half, 0), min(strokeRect.width, strokeRect.height) / 2))
            ctx.saveGState()
            ctx.setStrokeColor(border.cgColor)
            ctx.setLineWidth(borderWidth)
            if let dash, !dash.isEmpty { ctx.setLineDash(phase: 0, lengths: dash) }
            ctx.addPath(CGPath(roundedRect: strokeRect, cornerWidth: r, cornerHeight: r, transform: nil))
            ctx.strokePath()
            ctx.restoreGState()
        }
    }
}

/// Uniform padding: `all` on every side.
func envPad(_ all: CGFloat) -> NSEdgeInsets { NSEdgeInsets(top: all, left: all, bottom: all, right: all) }

/// Padding by axis: `h` left and right, `v` top and bottom.
func envPad(h: CGFloat, v: CGFloat) -> NSEdgeInsets { NSEdgeInsets(top: v, left: h, bottom: v, right: h) }
#endif
