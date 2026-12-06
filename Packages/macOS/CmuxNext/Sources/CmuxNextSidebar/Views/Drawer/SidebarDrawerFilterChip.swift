import AppKit
import CmuxNextDesign

/// Compact filter chip in ``SidebarDrawerDetailView`` showing a filter title and live count.
final class SidebarDrawerFilterChip: NSView {
    let filter: SidebarDrawerFilter
    var onPress: ((SidebarDrawerFilter) -> Void)?
    private let titleLabel = ChromeLabel(labelWithString: "")
    private let countLabel = ChromeLabel(labelWithString: "")
    private var selected = false
    private var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }
    private var pointerHover: PointerHover?

    init(filter: SidebarDrawerFilter) {
        self.filter = filter
        super.init(frame: .zero)
        wantsLayer = true
        titleLabel.stringValue = filter.title
        [titleLabel, countLabel].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        pointerHover = PointerHover(self) { [weak self] hovering in self?.isHovered = hovering }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var naturalWidth: CGFloat {
        titleLabel.font = NSFont.systemFont(ofSize: TypeScale.detail, weight: TypeScale.emphasis)
        countLabel.font = NSFont.monospacedDigitSystemFont(ofSize: TypeScale.detail, weight: TypeScale.regular)
        let cW = countLabel.isHidden ? 0 : ceil(countLabel.naturalSize.width) + 4
        return ceil(titleLabel.naturalSize.width) + cW + Metrics.space2 * 2
    }

    func configure(count: Int, selected: Bool) {
        self.selected = selected
        countLabel.stringValue = count > 0 ? String(count) : ""
        countLabel.isHidden = count <= 0
        setAccessibilityLabel(count > 0 ? "\(filter.title), \(count)" : filter.title)
        setAccessibilityValue(selected ? 1 : 0)
        needsLayout = true
        needsDisplay = true
    }

    override func updateLayer() {
        performWithTheme {
            layer?.cornerRadius = SidebarStyle.rowCornerRadius
            layer?.cornerCurve = .continuous
            if selected {
                layer?.backgroundColor = Palette.selectionFill.cgColor
            } else if isHovered {
                layer?.backgroundColor = Palette.hoverFill.cgColor
            } else {
                layer?.backgroundColor = nil
            }
            titleLabel.textColor = selected ? Palette.textPrimary : Palette.textSecondary
            countLabel.textColor = selected ? Palette.textSecondary : Palette.textTertiary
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

    override func layout() {
        super.layout()
        let h = ceil(SidebarStyle.subtitleFont.boundingRectForFont.height)
        let y = ((bounds.height - h) / 2).rounded()
        let titleW = ceil(titleLabel.naturalSize.width)
        titleLabel.frame = NSRect(x: Metrics.space2, y: y, width: titleW, height: h)
        if !countLabel.isHidden {
            countLabel.frame = NSRect(x: titleLabel.frame.maxX + 4, y: y, width: ceil(countLabel.naturalSize.width), height: h)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?(filter)
    }
}
