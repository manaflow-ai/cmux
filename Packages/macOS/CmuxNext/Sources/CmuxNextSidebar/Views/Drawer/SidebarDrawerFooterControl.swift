import AppKit
import CmuxNextDesign
import QuartzCore

/// Owns the footer toggle button, attention dot, and drawer gesture callbacks attached to ``SidebarView``.
@MainActor
final class SidebarDrawerFooterControl {
    let button = SidebarIconButton(symbol: "sidebar.squares.left", pointSize: { Metrics.iconSize }, label: Strings.drawerOpen)
    private let badgeDot = DrawerBadgeDotView()
    var onHorizontalScroll: ((ProfileSwipeTracker.Phase, CGFloat, TimeInterval) -> Void)?
    var onToggle: (() -> Void)?

    func install(in host: SidebarView) {
        button.setAccessibilityIdentifier("cmux.sidebar.drawer.toggle")
        button.onPress = { [weak self] in self?.onToggle?() }
        badgeDot.isHidden = true
        button.addSubview(badgeDot)
        host.addSubview(button)
    }

    func updateBadge(count: Int, in host: NSView) {
        badgeDot.isHidden = count <= 0
        badgeDot.needsDisplay = true
        layoutDot(side: button.bounds.width)
    }

    @discardableResult
    func place(in host: SidebarView, before searchMinX: CGFloat?, after liveMaxX: CGFloat?,
               row: (frame: NSRect, itemsMaxX: CGFloat)?, side: CGFloat) -> CGFloat? {
        guard !host.design.sidebarSections.noFade else {
            button.isHidden = true
            return nil
        }
        var x: CGFloat
        let midY: CGFloat
        if let row {
            (x, midY) = (row.itemsMaxX + Metrics.space2, row.frame.midY)
        } else {
            let footer = host.footer.frame
            (x, midY) = (Metrics.space4, footer.height > 0 ? footer.midY
                : host.bounds.maxY - SidebarStyle.bottomInset - side / 2)
        }
        if let liveMaxX { x = liveMaxX + Metrics.space1 }
        let end = (searchMinX ?? host.bounds.width - Metrics.space4) - Metrics.space1
        guard x + side <= end else {
            button.isHidden = true
            button.frame = .zero
            return nil
        }
        button.isHidden = false
        let scale = host.window?.backingScaleFactor ?? 2
        button.frame = NSRect(x: (x * scale).rounded() / scale, y: ((midY - side / 2) * scale).rounded() / scale,
                              width: side, height: side)
        layoutDot(side: side)
        return button.frame.maxX
    }

    private func layoutDot(side: CGFloat) {
        let dot: CGFloat = 5
        badgeDot.frame = NSRect(x: max(0, side - dot - 3), y: 3, width: dot, height: dot)
    }
}

private final class DrawerBadgeDotView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        performWithTheme {
            layer?.backgroundColor = Palette.attention.cgColor
            layer?.cornerRadius = bounds.width / 2
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }
}
