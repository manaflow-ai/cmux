import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The "Done (N)", "Archived (N)" and "Show N more" rows at the end of a list (`SidebarLayout+DoneFold`): a chevron and the count in
/// the folder header's quiet style. A click opens or folds the rows it holds; it is no drop target and has no menu of
/// its own (its list's menu shows).
/// A disclosure row that draws the keyboard focus ring (`SidebarGroupKeys.focusFold`): the Done, Archived and Show more
/// rows, and Group by Status's headers.
@MainActor protocol SidebarFoldRingView: AnyObject {
    var isKeyboardFocused: Bool { get set }
}

final class SidebarDoneFoldRowView: SidebarRowView, SidebarFoldRingView {
    private struct Content: Hashable {
        let key: SidebarRowKey
        let childCount: Int
        let isCollapsed: Bool
        let font: NSFont
        let iconSide: CGFloat
    }

    struct LayoutKey: Equatable {
        let bounds: NSRect
        let scale: CGFloat
        let controlSize: CGFloat
        let textX: CGFloat
        let textEnd: CGFloat
        let font: NSFont?
        let text: String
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
    let chevron = DecorativeImageView()
    private let name = SidebarRowView.label(font: SidebarStyle.headerFont)
    private var chevronImages: (side: CGFloat, collapsed: NSImage, expanded: NSImage)?
    private(set) var appliedLayoutKey: LayoutKey?
    var onToggle: (() -> Bool)?

    private func chevronImage(collapsed: Bool) -> NSImage {
        let side = CGFloat.iconRowSize(forLabelPointSize: Metrics.smallIconSize - Metrics.space2)
        if let cached = chevronImages, cached.side == side {
            return collapsed ? cached.collapsed : cached.expanded
        }
        let pair = (side: side,
                    collapsed: NSImage.icon(.disclosureCollapsed, size: side),
                    expanded: NSImage.icon(.disclosureExpanded, size: side))
        chevronImages = pair
        return collapsed ? pair.collapsed : pair.expanded
    }

    required init(key: SidebarRowKey) {
        super.init(key: key)
        addSubview(chevron)
        addSubview(name)
    }

    func configure(_ row: SidebarRow) {
        let font = SidebarStyle.headerFont
        let iconSide = CGFloat.iconRowSize(forLabelPointSize: Metrics.smallIconSize - Metrics.space2)
        guard needsConfigure(Content(key: row.key, childCount: row.childCount, isCollapsed: row.isCollapsed,
                                     font: font, iconSide: iconSide)) else { return }
        switch row.key {
        case .showMore:
            name.setString(row.isCollapsed ? Strings.showMore(row.childCount) : Strings.showFewer)
        case let .doneFold(fold) where fold.kind == .settled:
            name.setString(Strings.settledFold(row.childCount))
        case let .doneFold(fold) where fold.kind == .archived:
            name.setString(Strings.archivedFold(row.childCount))
        default:
            name.setString(Strings.doneFold(row.childCount))
        }
        name.setFont(font)
        let nextChevron = chevronImage(collapsed: row.isCollapsed)
        if chevron.image !== nextChevron { chevron.image = nextChevron }
        setAccessibilityElement(true)
        setAccessibilityRole(.disclosureTriangle)
        setAccessibilityLabel(name.stringValue)
        setAccessibilityExpanded(!row.isCollapsed)
        appliedLayoutKey = nil
        needsLayout = true
        needsDisplay = true
    }

    /// Whether the row draws its disclosure chevron (every fold row does; tests read it).
    var showsChevron: Bool { chevron.image != nil && !chevron.isHidden }

    override func accessibilityPerformPress() -> Bool {
        guard !isHiddenOrHasHiddenAncestor else { return false }
        return onToggle?() ?? false
    }

    override func prepareForReuse(key: SidebarRowKey) {
        super.prepareForReuse(key: key)
        onToggle = nil
        appliedLayoutKey = nil
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let b = layoutBounds
        let columns = SidebarStyle.columns(rowWidth: b.width)
        let controlSize = SidebarStyle.controlSize
        let x = columns.text(hasLeadingMark: false) - SidebarStyle.labelCellPadding
        let textEnd = columns.textEnd(trailingMarks: 1)
        let key = LayoutKey(
            bounds: b,
            scale: window?.backingScaleFactor ?? 2,
            controlSize: controlSize,
            textX: x,
            textEnd: textEnd,
            font: name.font,
            text: name.stringValue
        )
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        let h = ceil(name.intrinsicContentSize.height)
        // Done and Show N more use the shared trailing fold column; their label uses the common text line.
        let chevronFrame = columns.trailingFrame(centerY: b.midY, side: controlSize)
        if chevron.frame != chevronFrame { chevron.frame = chevronFrame }
        let nameFrame = NSRect(x: x, y: columns.textOriginY(centerY: b.midY, baseline: name.firstBaselineOffsetFromTop,
                                                            capHeight: name.font?.capHeight ?? SidebarStyle.headerFont.capHeight),
                               width: max(0, textEnd - x), height: h)
        if name.frame != nameFrame { name.frame = nameFrame }
    }

    override func updateLayer() {
        performWithTheme {
            layer?.borderColor = Palette.focusRing.cgColor
            layer?.borderWidth = isKeyboardFocused ? Metrics.dividerThickness * 1.5 : 0
            name.setColor(Palette.textSecondary)
            chevron.contentTintColor = Palette.textSecondary
        }
    }
}
