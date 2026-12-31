import AppKit
import CmuxNextDesign

extension GroupHeaderRowView {
    /// What the header shows of its group, its row and the settings: a change to nothing here (a member's progress
    /// tick, a member's title) configures nothing. It held the whole group, members included, so each status tick of a
    /// member configured its group's header in full (the chevron's raster, the member count's localized words,
    /// VoiceOver's label): in the fleet's 400-workspace sidebar with 15 agents ticking, 441 samples across the
    /// workspace switch matrix and 127 while ticking, for headers that showed nothing new.
    struct Content: Hashable {
        var id: GroupID
        var name: String
        var color: GroupColor
        var custom: String?
        var isPinned: Bool
        var isArchived: Bool
        var icon: WorkspaceIcon?
        var machine: SidebarMachine?
        var look: SidebarHostGroupLook
        var childCount: Int
        var collapsed: Bool
        var fontSize: CGFloat
        var details: GroupHeaderDetails
        /// The status mark the header shows.
        var status: StatusIndicatorState
        /// Combined unread overlay when a collapsed group has both active work and unread members.
        var unreadOverlay: StatusIndicatorUnreadOverlay
        /// The unread total its badge shows; 0 shows none.
        var unread: Int

        /// What a header configured for `group` and `row` shows; `rollUp`, `busyAndUnread` and `spinner` as
        /// ``configure(_:row:details:status:busyAndUnread:spinner:busyUnreadMark:animated:)``.
        init(_ group: SidebarGroup, row: SidebarRow, details: GroupHeaderDetails, rollUp: StatusIndicatorState?,
             busyAndUnread: Bool? = nil, spinner: StatusIndicatorState? = nil, busyUnreadMark: SidebarBusyUnreadMark? = nil) {
            let folded = row.isCollapsed
            id = group.id
            name = group.name
            color = group.color
            custom = group.custom
            isPinned = group.isPinned
            isArchived = group.isArchived
            icon = group.icon
            machine = group.machine
            look = group.hostLook
            childCount = row.childCount
            collapsed = folded
            fontSize = SidebarStyle.headerFont.pointSize
            self.details = details
            (status, unreadOverlay) = SidebarBusyUnreadMark.resolveGroupHeader(
                group, folded: folded, details: details, rollUp: rollUp, busyAndUnread: busyAndUnread, spinner: spinner,
                mark: busyUnreadMark ?? SidebarBusyUnreadMark.tunable.value)
            unread = details.unreadCount && folded ? group.unreadTotal : 0
        }
    }

    static func defaultMeasureLabelTextWidth(_ text: String, font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    /// The width the header's name label needs to draw its text whole, caching the CoreText text
    /// measurement per `(text, font)` while reading `Metrics.space2` live.
    func drawnNameWidth() -> CGFloat {
        drawnWidth(name, cache: &cachedNameTextWidth)
    }

    /// The width the header's collapsed count label needs to draw its text whole.
    func drawnCountWidth() -> CGFloat {
        drawnWidth(countLabel, cache: &cachedCountTextWidth)
    }

    /// The width a header label needs to draw its text whole: its text in the font it draws in,
    /// plus the cell's text inset on both sides. The label's bare measured width is short of it
    /// (a live capture cut "Frontend" to "Fronte…" and clipped the count's digit).
    private func drawnWidth(_ label: ChromeLabel, cache: inout (text: String, font: NSFont, width: CGFloat)?) -> CGFloat {
        let font = label.font ?? SidebarStyle.headerFont
        let textValue = label.stringValue
        let text: CGFloat
        if let cached = cache, cached.text == textValue, cached.font == font {
            text = cached.width
        } else {
            let measured = measureLabelTextWidth(textValue, font)
            cache = (textValue, font, measured)
            text = measured
        }
        return max(ceil(label.intrinsicContentSize.width), text + 2 * Metrics.space2)
    }

    override func revealScrollHoverControls() {
        guard isHovered else { return }
        fadesNextHover = true
        nameMarquee.hoverChanged(true)
        needsLayout = true
    }
}
