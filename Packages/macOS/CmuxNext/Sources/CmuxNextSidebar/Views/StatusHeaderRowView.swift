import AppKit
import CmuxNextDesign

/// Group by Status's header (`SidebarRowKey.status`): the section's name in the Priority view's words and its row
/// count, in the group header's quiet style. A click folds or unfolds a section that folds; Needs you draws no
/// chevron. No menu of its own, no drop target. A header that folds is a keyboard stop (`SidebarGroupKeys`) and draws
/// the focus ring while the keyboard is on it.
final class StatusHeaderRowView: SidebarRowView, SidebarFoldRingView {
    var isKeyboardFocused = false {
        didSet {
            guard isKeyboardFocused != oldValue else { return }
            performWithTheme {
                layer?.borderColor = Palette.focusRing.cgColor
                layer?.borderWidth = isKeyboardFocused ? Metrics.dividerThickness * 1.5 : 0
            }
            needsDisplay = true
        }
    }
    struct MetricsKey: Equatable {
        let nameText: String
        let countText: String
        let font: NSFont?
        let scale: CGFloat
    }

    struct TextMetrics: Equatable {
        let height: CGFloat
        let nameNaturalWidth: CGFloat
        let nameIntrinsicWidth: CGFloat
        let countNaturalWidth: CGFloat
    }

    private let name = SidebarRowView.label(font: SidebarStyle.headerFont)
    private let count = SidebarRowView.label(font: SidebarStyle.headerFont)
    private let chevron = NSImageView()
    private(set) var cachedMetrics: (key: MetricsKey, metrics: TextMetrics)?

    required init(key: SidebarRowKey) {
        super.init(key: key)
        chevron.setAccessibilityElement(false)
        addSubview(name)
        addSubview(count)
        addSubview(chevron)
    }

    func configure(_ row: SidebarRow) {
        guard case let .status(section) = row.key else { return }
        name.setString(Strings.statusSection(section))
        count.setString("\(row.childCount)")
        name.setFont(SidebarStyle.headerFont)
        count.setFont(SidebarStyle.headerFont)
        chevron.isHidden = !section.collapses
        chevron.image = SidebarStyle.chevron(collapsed: row.isCollapsed)
        setAccessibilityElement(true)
        setAccessibilityRole(section.collapses ? .disclosureTriangle : .staticText)
        setAccessibilityLabel("\(name.stringValue), \(Strings.groupCount(row.childCount))")
        if section.collapses { setAccessibilityExpanded(!row.isCollapsed) }
        needsLayout = true
    }

    private func currentMetrics() -> TextMetrics {
        let key = MetricsKey(nameText: name.stringValue, countText: count.stringValue, font: name.font,
                             scale: window?.backingScaleFactor ?? WindowlessScale.current ?? 2)
        if let cached = cachedMetrics, cached.key == key { return cached.metrics }
        let nameIntrinsic = name.intrinsicContentSize
        let metrics = TextMetrics(height: ceil(nameIntrinsic.height),
                                  nameNaturalWidth: name.naturalSize.width,
                                  nameIntrinsicWidth: nameIntrinsic.width,
                                  countNaturalWidth: count.naturalSize.width)
        cachedMetrics = (key, metrics)
        return metrics
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedMetrics = nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let b = layoutBounds
        let x = SidebarStyle.columns(rowWidth: b.width).lead - SidebarStyle.labelCellPadding
        let m = currentMetrics()
        let h = m.height
        let side = Metrics.smallIconSize
        // A label's frame holds its text and its padding on both sides (`naturalSize`); the
        // text alone (`intrinsicContentSize`) truncated "Running" to "Runn…" and clipped the
        // count. The count's text still starts `space1` after the name's text.
        let nameWidth = min(ceil(m.nameNaturalWidth), max(0, b.width - x - side - Metrics.space6))
        name.frame = NSRect(x: x, y: SidebarStyle.textY(name, centerY: b.midY), width: nameWidth, height: h)
        let namePadding = m.nameNaturalWidth - m.nameIntrinsicWidth
        count.frame = NSRect(x: name.frame.maxX - namePadding + Metrics.space1, y: name.frame.minY,
                             width: ceil(m.countNaturalWidth), height: h)
        // On the trailing column every row's mark and the group header's chevron share (Leo 2026-10-28: "the alignment").
        chevron.frame = SidebarStyle.trailingColumnFrame(rowWidth: b.width, centerY: b.midY, side: side).offsetBy(dx: b.minX, dy: 0)
        needsDisplay = true
    }

    override func updateLayer() {
        performWithTheme {
            layer?.borderColor = Palette.focusRing.cgColor
            layer?.borderWidth = isKeyboardFocused ? Metrics.dividerThickness * 1.5 : 0
            name.setColor(Palette.textSecondary)
            count.setColor(Palette.textTertiary)
            chevron.contentTintColor = Palette.textTertiary
        }
    }
}
