import AppKit
import CmuxNextDesign

/// The quiet section heading ("Pinned", or foldable "Earlier" with trailing disclosure chevron).
@MainActor
final class SidebarChatHistoryHeaderView: NSView {
    var onFold: (() -> Void)?
    private let titleLabel = ChromeLabel(labelWithString: "")
    private let chevronView = NSImageView()
    private var foldable = false
    private var folded = false
    private var pressInside = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        chevronView.imageScaling = .scaleProportionallyDown
        [titleLabel, chevronView].forEach(addSubview)
        setAccessibilityElement(true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(title: String, foldable: Bool, folded: Bool) {
        self.foldable = foldable
        self.folded = folded
        titleLabel.stringValue = title
        chevronView.isHidden = !foldable
        if foldable {
            chevronView.image = SidebarStyle.chevron(collapsed: folded)
            setAccessibilityRole(.button)
            setAccessibilityValue(folded ? 0 : 1)
        } else {
            setAccessibilityRole(.staticText)
            setAccessibilityValue(nil)
        }
        setAccessibilityLabel(title)
        applyColors()
        needsLayout = true
    }

    private func applyColors() {
        performWithTheme {
            titleLabel.font = Typography.system(.default, size: SidebarStyle.headerFont.pointSize, weight: .semibold)
            titleLabel.textColor = Palette.textTertiary
            chevronView.contentTintColor = Palette.textTertiary
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        let x = SidebarStyle.columns(rowWidth: w).lead
        let titleH = ceil(titleLabel.font?.boundingRectForFont.height ?? 14)
        let trailingEnd = foldable ? SidebarStyle.trailingColumnStart(rowWidth: w) - Metrics.space2 : w - Metrics.space2
        titleLabel.frame = NSRect(x: x, y: floor((h - titleH) / 2), width: max(0, trailingEnd - x), height: titleH)
        if foldable {
            chevronView.frame = SidebarStyle.trailingColumnFrame(rowWidth: w, centerY: h / 2, side: Metrics.smallIconSize)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard superview != nil, frame.contains(point) else { return nil }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        pressInside = foldable
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressInside = false }
        guard pressInside, foldable, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onFold?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard foldable else { return false }
        onFold?()
        return true
    }
}
