public import AppKit

/// A menu's separator: one hairline in a row (`MenuMetrics/separatorHeight` by default, inset
/// ``MenuMetrics/separatorInset`` from the menu's edges; or full-bleed edge-to-edge for browser
/// menus), in the menu look's share of the separator ink (none draws only the gap). A ``GlassMenu``'s
/// rows use it, and a cmux-drawn popover's on the menu grid, such as Page Info.
@MainActor
public final class GlassMenuSeparatorView: NSView {
    /// The row inset the separator's frame starts at (the menu look's highlight inset).
    private let rowInset: CGFloat
    private let inkShare: CGFloat
    private let fullBleed: Bool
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

    private let bandHeight: CGFloat
    private let explicitLineWidth: CGFloat?
    private var cachedFillColor: (key: ColorKey, color: NSColor)?
    var onResolveFillColor: (@MainActor () -> Void)?

    public init(inset: CGFloat = MenuMetrics.highlightInset, inkShare: CGFloat = 1,
                fullBleed: Bool = false, height: CGFloat = MenuMetrics.separatorHeight,
                lineWidth: CGFloat? = nil) {
        rowInset = inset
        self.inkShare = inkShare
        self.fullBleed = fullBleed
        bandHeight = height
        explicitLineWidth = lineWidth
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override var isFlipped: Bool { true }

    public override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: bandHeight) }

    public override func draw(_ dirtyRect: NSRect) {
        let inset = fullBleed ? 0 : (MenuMetrics.separatorInset - rowInset)
        let line = Metrics.lineWidth(explicitLineWidth ?? (1 / max(window?.backingScaleFactor ?? 2, 1)))
        guard line > 0, inkShare > 0 else { return }
        performWithTheme {
            let ink = Palette.separator
            resolvedFillColor(for: ink).setFill()
            NSRect(x: inset, y: (bounds.midY - line / 2), width: max(0, bounds.width - inset * 2), height: line).fill()
        }
    }

    private func resolvedFillColor(for ink: NSColor) -> NSColor {
        if let key = ColorKey(ink) {
            if let cached = cachedFillColor, cached.key == key { return cached.color }
            let resolved = ink.withAlphaComponent(ink.alphaComponent * inkShare)
            cachedFillColor = (key, resolved)
            onResolveFillColor?()
            return resolved
        }
        onResolveFillColor?()
        return ink.withAlphaComponent(ink.alphaComponent * inkShare)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
