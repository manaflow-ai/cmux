import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// A sidebar document item listed as a row (a link, a tab, an app, or an expandable tree child such as a thread or
/// linked shared workspace; `SidebarRowKey.item`). Draws with cmux's exact compact row typography, leading icon
/// column, optional quiet presence dots, unread badge, and hover/selection fill.
final class SidebarItemListRowView: SidebarRowView {
    private let icon = SidebarIconView()
    private let symbolIcon = DecorativeImageView()
    private let title = SidebarRowView.label(font: SidebarStyle.titleFont)
    private let presenceDots = PresenceDotsView()
    private let badge = UnreadBadgeView()
    private let activity: StatusIndicatorView = {
        let view = StatusIndicatorView()
        (view.tracksWindowOcclusion, view.usesStatusColors) = (true, true)
        return view
    }()
    private var hasFavicon = false
    private var hasSymbol = false
    /// Archived in the sidebar document: the row draws dimmed (`SidebarStyle.archivedAlpha`).
    private var archived = false
    /// Runs the item from an accessibility AXPress.
    var onSelect: (() -> Void)?

    private struct Content: Hashable {
        var item: SidebarListItem
        var favicon: SidebarFavicon?
        var info: SidebarItemInfo?
        var fontSize: CGFloat
    }

    required init(key: SidebarRowKey) {
        super.init(key: key)
        symbolIcon.imageScaling = .scaleProportionallyDown
        symbolIcon.isHidden = true
        [icon, symbolIcon, title, presenceDots, badge, activity].forEach(addSubview)
    }

    override var debugIcon: String? { hasFavicon ? "favicon" : (hasSymbol ? "symbol" : nil) }
    override var debugArchived: Bool { archived }
    override var debugIconAddress: String? { hasFavicon ? iconAddress : nil }
    private var iconAddress: String?
    override var titleFrame: NSRect { title.frame }
    override var titleFont: NSFont { title.font ?? SidebarStyle.titleFont }

    override func prepareForReuse(key: SidebarRowKey) {
        super.prepareForReuse(key: key)
        onSelect = nil
        presenceDots.configure([])
        symbolIcon.image = nil
        symbolIcon.isHidden = true
        hasSymbol = false
    }

    /// `info`: band or tree-item look (picture/symbol, presence, status, and unread badge).
    func configure(_ item: SidebarListItem, favicon: SidebarFavicon?, info: SidebarItemInfo? = nil, row: SidebarRow) {
        guard needsConfigure(Content(item: item, favicon: favicon, info: info, fontSize: SidebarStyle.titleFont.pointSize)) else { return }
        title.stringValue = info?.title ?? item.title
        title.font = SidebarStyle.titleFont
        let picture = info?.favicon ?? favicon
        hasFavicon = picture != nil
        iconAddress = item.iconAddress
        icon.configure(icon: picture.map(WorkspaceIcon.favicon))
        icon.isHidden = !hasFavicon
        if !hasFavicon, let info, info.showsSymbol {
            let side = SidebarStyle.leadingGlyphSide
            symbolIcon.image = info.icon.map { NSImage.icon($0, size: side) }
                ?? (info.symbol.isEmpty ? nil : NSImage.icon(symbol: info.symbol, size: side))
            hasSymbol = symbolIcon.image != nil
        } else {
            symbolIcon.image = nil
            hasSymbol = false
        }
        symbolIcon.isHidden = !hasSymbol
        presenceDots.configure(info?.presence ?? [])
        badge.notificationDot = info?.unreadDot == true
        badge.configure(Self.unread(info))
        activity.configure(info?.activity ?? .idle, style: info?.activityStyle)
        setAccessibilityValue(info.flatMap { $0.unreadDot ? Strings.unreadDot : $0.badge.map { String($0) } })
        archived = item.isArchived
        let alpha: CGFloat = archived ? SidebarStyle.archivedAlpha : 1
        icon.alphaValue = alpha
        symbolIcon.alphaValue = alpha
        setAccessibilityElement(true)
        setAccessibilityRole(.row)
        setAccessibilityIdentifier("cmux.sidebar.item.\(item.id)")
        setAccessibilityLabel(info?.accessibilityTitle ?? info?.title ?? item.title)
        applySymbolTint()
        needsLayout = true
        needsDisplay = true
    }

    private func applySymbolTint() {
        guard hasSymbol else { return }
        performWithTheme {
            let alpha: CGFloat = archived ? SidebarStyle.archivedAlpha : 1
            symbolIcon.contentTintColor = (isSelected ? Palette.textPrimary : Palette.textSecondary).withAlphaComponent(alpha)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applySymbolTint()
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

    override func layout() {
        super.layout()
        applySymbolTint()
        let b = layoutBounds
        let columns = SidebarStyle.columns(rowWidth: b.width)
        let leading = columns.lead
        let hasMark = hasFavicon || hasSymbol
        let side: CGFloat = hasMark ? SidebarStyle.iconColumnBox : 0
        icon.leadsWithInk = SidebarStyle.leadingColumnLook != .centered
        icon.frame = NSRect(x: leading, y: (b.height - side) / 2, width: side, height: side)
        let symbolSide = min(SidebarStyle.leadingGlyphSide, side)
        symbolIcon.frame = hasSymbol
            ? NSRect(x: leading + (side - symbolSide) / 2, y: (b.height - symbolSide) / 2, width: symbolSide, height: symbolSide)
            : .zero
        let textX = columns.text(hasLeadingMark: hasMark || SidebarStyle.textOnlyKeepsIconSlot) - WorkspaceRowView.labelInset
        let badgeWidth = badge.isHidden ? 0 : badge.preferredWidth
        let badgeHeight = badge.state == .dot ? badgeWidth : SidebarStyle.badgeHeight
        let badgeX = b.width - SidebarStyle.horizontalInset - badgeWidth
        badge.frame = NSRect(x: badgeX, y: (b.height - badgeHeight) / 2, width: badgeWidth, height: badgeHeight)
        let indicator = SidebarStyle.indicatorSize
        let activityX = badgeX - (activity.showsGlyph ? indicator + (badge.isHidden ? 0 : Metrics.space2) : 0)
        activity.frame = activity.showsGlyph ? NSRect(x: activityX, y: (b.height - indicator) / 2, width: indicator, height: indicator) : .zero
        var trailing = activity.showsGlyph || !badge.isHidden ? activityX - Metrics.space2 : b.width - SidebarStyle.horizontalInset
        if !presenceDots.presence.isEmpty {
            let dotsW = presenceDots.preferredWidth
            let dotsX = trailing - dotsW
            if dotsX - textX >= 68 {
                presenceDots.isHidden = false
                presenceDots.frame = NSRect(x: dotsX, y: (b.height - SidebarStyle.dotSize) / 2, width: dotsW, height: SidebarStyle.dotSize)
                trailing = dotsX - Metrics.space2
            } else {
                presenceDots.isHidden = true
            }
        } else {
            presenceDots.isHidden = true
        }
        let height = ceil(title.intrinsicContentSize.height)
        title.frame = NSRect(x: textX, y: SidebarStyle.textY(title, centerY: b.midY), width: max(0, trailing - textX), height: height)
    }
}
