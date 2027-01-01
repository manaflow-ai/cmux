import AppKit
import CmuxNextDesign

/// Group by Status's header (`SidebarRowKey.status`): the section's name in the Priority view's words and its row
/// count, in the group header's quiet style. A click folds or unfolds a section that folds; Needs you draws no
/// chevron. No menu of its own, no drop target. A header that folds is a keyboard stop (`SidebarGroupKeys`) and draws
/// the focus ring while the keyboard is on it.
final class StatusHeaderRowView: SidebarRowView, SidebarFoldRingView {
    private struct Content: Hashable {
        let key: SidebarRowKey
        let title: String
        let accessibilityLabel: String
        let childCount: Int
        let isCollapsed: Bool
        let font: NSFont
        let iconSize: CGFloat
    }

    struct LayoutKey: Equatable {
        let bounds: NSRect
        let scale: CGFloat
        let lead: CGFloat
        let side: CGFloat
        let space1: CGFloat
        let space6: CGFloat
        let metrics: TextMetrics
        let font: NSFont?
    }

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
    private(set) var appliedLayoutKey: LayoutKey?

    required init(key: SidebarRowKey) {
        super.init(key: key)
        chevron.setAccessibilityElement(false)
        addSubview(name)
        addSubview(count)
        addSubview(chevron)
    }

    func configure(_ row: SidebarRow) {
        guard case let .status(section) = row.key else { return }
        let font = SidebarStyle.headerFont
        let title = Strings.statusSection(section)
        let axLabel = "\(title), \(Strings.groupCount(row.childCount))"
        guard needsConfigure(Content(key: row.key, title: title, accessibilityLabel: axLabel,
                                     childCount: row.childCount, isCollapsed: row.isCollapsed,
                                     font: font, iconSize: Metrics.smallIconSize)) else { return }
        name.setString(title)
        count.setString("\(row.childCount)")
        name.setFont(font)
        count.setFont(font)
        if chevron.isHidden != !section.collapses { chevron.isHidden = !section.collapses }
        let nextChevron = SidebarStyle.chevron(collapsed: row.isCollapsed)
        if chevron.image !== nextChevron { chevron.image = nextChevron }
        setAccessibilityElement(true)
        setAccessibilityRole(section.collapses ? .disclosureTriangle : .staticText)
        setAccessibilityLabel(axLabel)
        if section.collapses { setAccessibilityExpanded(!row.isCollapsed) }
        appliedLayoutKey = nil
        needsLayout = true
        needsDisplay = true
    }

    override func prepareForReuse(key: SidebarRowKey) {
        super.prepareForReuse(key: key)
        appliedLayoutKey = nil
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
        appliedLayoutKey = nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let b = layoutBounds
        let x = SidebarStyle.columns(rowWidth: b.width).lead - SidebarStyle.labelCellPadding
        let m = currentMetrics()
        let side = Metrics.smallIconSize
        let space1 = Metrics.space1, space6 = Metrics.space6
        let key = LayoutKey(bounds: b, scale: window?.backingScaleFactor ?? WindowlessScale.current ?? 2,
                            lead: x, side: side, space1: space1, space6: space6, metrics: m, font: name.font)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        let h = m.height
        // A label's frame holds its text and its padding on both sides (`naturalSize`); the
        // text alone (`intrinsicContentSize`) truncated "Running" to "Runn…" and clipped the
        // count. The count's text still starts `space1` after the name's text.
        let nameWidth = min(ceil(m.nameNaturalWidth), max(0, b.width - x - side - Metrics.space6))
        let nameFrame = NSRect(x: x, y: SidebarStyle.textY(name, centerY: b.midY), width: nameWidth, height: h)
        if name.frame != nameFrame { name.frame = nameFrame }
        let namePadding = m.nameNaturalWidth - m.nameIntrinsicWidth
        let countFrame = NSRect(x: nameFrame.maxX - namePadding + Metrics.space1, y: nameFrame.minY,
                                width: ceil(m.countNaturalWidth), height: h)
        if count.frame != countFrame { count.frame = countFrame }
        // On the trailing column every row's mark and the group header's chevron share (Leo 2026-10-28: "the alignment").
        let chevronFrame = SidebarStyle.trailingColumnFrame(rowWidth: b.width, centerY: b.midY, side: side).offsetBy(dx: b.minX, dy: 0)
        if chevron.frame != chevronFrame { chevron.frame = chevronFrame }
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
