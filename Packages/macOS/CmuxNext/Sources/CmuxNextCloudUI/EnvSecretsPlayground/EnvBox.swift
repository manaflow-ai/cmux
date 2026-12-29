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

    struct PathKey: Equatable {
        let bounds: NSRect
        let hasFill: Bool
        let hasBorder: Bool
    }

    var fill: NSColor? { didSet { if fill != oldValue { needsDisplay = true } } }
    var border: NSColor? { didSet { if border != oldValue { needsDisplay = true } } }
    private let corner: Corner
    private let dash: [CGFloat]?
    private let borderWidth: CGFloat
    private var cachedPaths: (key: PathKey, fill: CGPath?, stroke: CGPath?)?
    var onRebuildPaths: (@MainActor () -> Void)?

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

    private func paths(for key: PathKey) -> (fill: CGPath?, stroke: CGPath?) {
        if let cached = cachedPaths, cached.key == key { return (cached.fill, cached.stroke) }
        let rawRadius: CGFloat = switch corner {
        case let .radius(value): value
        case .capsule: key.bounds.height / 2
        }
        let fillPath: CGPath?
        if key.hasFill {
            let r = max(0, min(rawRadius, min(key.bounds.width, key.bounds.height) / 2))
            fillPath = CGPath(roundedRect: key.bounds, cornerWidth: r, cornerHeight: r, transform: nil)
        } else {
            fillPath = nil
        }
        let strokePath: CGPath?
        if key.hasBorder {
            let half = borderWidth / 2
            let strokeRect = key.bounds.insetBy(dx: half, dy: half)
            if strokeRect.width > 0, strokeRect.height > 0 {
                let r = max(0, min(max(rawRadius - half, 0), min(strokeRect.width, strokeRect.height) / 2))
                strokePath = CGPath(roundedRect: strokeRect, cornerWidth: r, cornerHeight: r, transform: nil)
            } else {
                strokePath = nil
            }
        } else {
            strokePath = nil
        }
        cachedPaths = (key, fillPath, strokePath)
        onRebuildPaths?()
        return (fillPath, strokePath)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 0, bounds.height > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let built = paths(for: PathKey(bounds: bounds, hasFill: fill != nil, hasBorder: border != nil))
        if let fill, let fillPath = built.fill {
            ctx.setFillColor(fill.cgColor)
            ctx.addPath(fillPath)
            ctx.fillPath()
        }
        if let border, let strokePath = built.stroke {
            ctx.saveGState()
            ctx.setStrokeColor(border.cgColor)
            ctx.setLineWidth(borderWidth)
            if let dash, !dash.isEmpty { ctx.setLineDash(phase: 0, lengths: dash) }
            ctx.addPath(strokePath)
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
