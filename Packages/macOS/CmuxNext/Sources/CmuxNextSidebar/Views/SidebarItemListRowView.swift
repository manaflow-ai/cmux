import AppKit
import CmuxNextDesign

/// A sidebar document item listed as a row (a link, a tab or an app in a
/// machine list; `SidebarRowKey.item`). It draws as a workspace row in the
/// compact density: the favicon when known, then the title in the regular
/// weight; no kind glyph, no close or more control. A built-in carries its
/// band look (`SidebarModel.itemInfo`): the Chief's picture, its status and
/// its unread badge or dot, wherever it is listed. Hover and the one
/// selection paint the same fills; the list owns its mouse, menu and drag.
final class SidebarItemListRowView: SidebarRowView {
    private let icon = SidebarIconView()
    private let title = SidebarRowView.label(font: SidebarStyle.titleFont)
    private let badge = UnreadBadgeView()
    private let activity: StatusIndicatorView = {
        let view = StatusIndicatorView()
        (view.tracksWindowOcclusion, view.usesStatusColors) = (true, true) // the band's status colors (`SidebarItemRowView`)
        return view
    }()
    private var hasIcon = false
    /// Archived in the sidebar document: the row draws dimmed (`SidebarStyle.archivedAlpha`).
    private var archived = false
    /// Runs the item from an accessibility AXPress.
    var onSelect: (() -> Void)?

    private struct Content: Hashable {
        var item: SidebarListItem
        var favicon: SidebarFavicon?
        var info: SidebarItemInfo?
        var font: NSFont
    }

    struct LayoutKey: Equatable {
        let bounds: NSRect
        let scale: CGFloat
        let lead: CGFloat
        let textX: CGFloat
        let hasIcon: Bool
        let leadsWithInk: Bool
        let iconColumnBox: CGFloat
        let badgeHidden: Bool
        let badgeWidth: CGFloat
        let badgeState: UnreadState
        let badgeHeight: CGFloat
        let showsGlyph: Bool
        let indicatorSize: CGFloat
        let horizontalInset: CGFloat
        let font: NSFont?
        let title: String
    }

    private(set) var appliedLayoutKey: LayoutKey?

    required init(key: SidebarRowKey) {
        super.init(key: key)
        [icon, title, badge, activity].forEach(addSubview)
    }

    override var debugIcon: String? { hasIcon ? "favicon" : nil }
    override var debugArchived: Bool { archived }
    override var debugIconAddress: String? { hasIcon ? iconAddress : nil }
    private var iconAddress: String?
    override var titleFrame: NSRect { title.frame }
    override var titleFont: NSFont { title.font ?? SidebarStyle.titleFont }

    override func prepareForReuse(key: SidebarRowKey) {
        super.prepareForReuse(key: key)
        onSelect = nil
        appliedLayoutKey = nil
    }

    /// `info`: a built-in's band look (its picture, status and badge), nil for a link, a tab or an app.
    func configure(_ item: SidebarListItem, favicon: SidebarFavicon?, info: SidebarItemInfo? = nil, row: SidebarRow) {
        let font = SidebarStyle.titleFont
        guard needsConfigure(Content(item: item, favicon: favicon, info: info, font: font)) else { return }
        title.stringValue = item.title
        title.font = font
        let picture = info?.favicon ?? favicon
        hasIcon = picture != nil
        iconAddress = item.iconAddress
        icon.configure(icon: picture.map(WorkspaceIcon.favicon))
        icon.isHidden = !hasIcon
        badge.notificationDot = info?.unreadDot == true // Home's blue unread dot, as the band draws it
        badge.configure(Self.unread(info))
        activity.configure(info?.activity ?? .idle, style: info?.activityStyle)
        setAccessibilityValue(info.flatMap { $0.unreadDot ? Strings.unreadDot : $0.badge.map { String($0) } })
        archived = item.isArchived
        icon.alphaValue = archived ? SidebarStyle.archivedAlpha : 1
        setAccessibilityElement(true)
        setAccessibilityRole(.row)
        setAccessibilityIdentifier("cmux.sidebar.item.\(item.id)")
        setAccessibilityLabel(item.title)
        appliedLayoutKey = nil
        needsLayout = true
        needsDisplay = true
    }

    /// A built-in's unread dot, else its count, as its band row shows them.
    private static func unread(_ info: SidebarItemInfo?) -> UnreadState {
        guard let info else { return UnreadState.none }
        if info.unreadDot { return .dot }
        return info.badge.map(UnreadState.count) ?? UnreadState.none
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onSelect else { return false }
        onSelect()
        return true
    }

    override func updateLayer() {
        performWithTheme {
            title.textColor = SidebarStyle.nameInk(.title, archived: archived)
            paintFill(isSelected ? Palette.selectionFill : isHovered ? Palette.hoverFill : nil)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let b = layoutBounds
        // The workspace row's geometry: the icon in the leading slot, else the title at the leading inset.
        let columns = SidebarStyle.columns(rowWidth: b.width)
        let leading = columns.lead
        let leadsWithInk = SidebarStyle.leadingColumnLook != .centered
        let iconColumnBox = SidebarStyle.iconColumnBox
        let textX = columns.text(hasLeadingMark: hasIcon || SidebarStyle.textOnlyKeepsIconSlot) - WorkspaceRowView.labelInset
        let badgeHidden = badge.isHidden
        let badgeWidth = badgeHidden ? 0 : badge.preferredWidth
        let badgeState = badge.state
        let badgeHeight = badgeState == .dot ? badgeWidth : SidebarStyle.badgeHeight
        let showsGlyph = activity.showsGlyph
        let indicator = SidebarStyle.indicatorSize
        let horizontalInset = SidebarStyle.horizontalInset
        let key = LayoutKey(
            bounds: b,
            scale: window?.backingScaleFactor ?? 2,
            lead: leading,
            textX: textX,
            hasIcon: hasIcon,
            leadsWithInk: leadsWithInk,
            iconColumnBox: iconColumnBox,
            badgeHidden: badgeHidden,
            badgeWidth: badgeWidth,
            badgeState: badgeState,
            badgeHeight: badgeHeight,
            showsGlyph: showsGlyph,
            indicatorSize: indicator,
            horizontalInset: horizontalInset,
            font: title.font,
            title: title.stringValue
        )
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        let side: CGFloat = hasIcon ? iconColumnBox : 0
        if icon.leadsWithInk != leadsWithInk { icon.leadsWithInk = leadsWithInk }
        let iconFrame = NSRect(x: leading, y: (b.height - side) / 2, width: side, height: side)
        if icon.frame != iconFrame { icon.frame = iconFrame }
        // The badge and the status trail it, as on the item's band row.
        let badgeX = b.width - horizontalInset - badgeWidth
        let badgeFrame = NSRect(x: badgeX, y: (b.height - badgeHeight) / 2, width: badgeWidth, height: badgeHeight)
        if badge.frame != badgeFrame { badge.frame = badgeFrame }
        let activityX = badgeX - (showsGlyph ? indicator + (badgeHidden ? 0 : Metrics.space2) : 0)
        let activityFrame = showsGlyph ? NSRect(x: activityX, y: (b.height - indicator) / 2, width: indicator, height: indicator) : .zero
        if activity.frame != activityFrame { activity.frame = activityFrame }
        let height = ceil(title.intrinsicContentSize.height)
        let textEnd = showsGlyph || !badgeHidden ? activityX - Metrics.space2 : b.width - horizontalInset
        let titleFrame = NSRect(x: textX, y: SidebarStyle.textY(title, centerY: b.midY), width: max(0, textEnd - textX), height: height)
        if title.frame != titleFrame { title.frame = titleFrame }
    }
}
