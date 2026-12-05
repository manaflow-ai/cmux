public import CoreGraphics
public import CmuxNextDesign

/// Every size the strip uses, derived from the CmuxNextDesign density tokens
/// (`Metrics`, 2 pt grid). Plain data so layout math is testable with fixed
/// numbers; `standard` reads the tokens for the current density.
public struct TabStripMetrics: Equatable, Sendable {
    /// Widest an unpinned tab gets (the standard width).
    public var maxTabWidth: CGFloat
    /// Narrowest an inactive tab gets before the strip starts to scroll.
    public var minInactiveTabWidth: CGFloat
    /// The selected tab never gets narrower than this (nor than the inactive
    /// minimum), so it keeps room for its icon, title and close button.
    public var minActiveTabWidth: CGFloat
    /// `tabs.overflow`: with `.scroll` both minimums are `scrollTabMinWidth`.
    public var overflow: TabOverflow
    public var pinnedTabWidth: CGFloat
    /// Chrome's strip geometry (design-tokens.json `motion.tabStrip`, at the UI scale): open and
    /// close widths, the minimum widths above, the reorder threshold, closing mode.
    public var chrome: MotionTabStrip
    /// Width of every unpinned tab in `.compact` style.
    public var compactTabWidth: CGFloat
    /// Extra space between the last pinned tab and the first unpinned tab.
    public var pinnedGroupGap: CGFloat

    /// Contents width (the tab less both content insets) from which a
    /// hovered inactive tab shows its x. Chromium's
    /// `Tab::kMinimumContentsWidthForCloseButtons`, as Helium sets it (56 DIP; Chromium 68).
    public var closeMinContentsWidth: CGFloat
    /// Narrowest title fragment worth showing after the icon; below it the
    /// icon centers instead (Chromium shows any positive width, which
    /// with a fade is a smudge of a few points).
    public var titleMinVisibleWidth: CGFloat

    public var contentLeadingInset: CGFloat
    public var contentTrailingInset: CGFloat
    public var iconSize: CGFloat
    public var closeButtonSize: CGFloat
    /// Side of the close glyph (the X) inside the close button.
    public var closeGlyphSize: CGFloat
    public var iconTitleSpacing: CGFloat
    public var titleCloseSpacing: CGFloat
    /// Length of the gradient that fades a clipped title.
    public var titleFadeWidth: CGFloat
    /// Diameter of the unread / status dot.
    public var badgeSize: CGFloat
    /// How a hovered tab's x takes its status's slot.
    public var hoverCloseSwap: TabHoverCloseSwap = .crossFade
    /// The theme's close button colors (`appearance.tabClose.*`); unset is today's.
    public var closeColors = ThemeFlourishes.TabClose()
    /// How a busy tab with unread output draws; nil follows `TabTunables.busyUnreadMark`.
    public var busyUnreadMark: TabBusyUnreadMark?
    /// How a tab's color draws (a playground row's style); nil follows `ColorStyle.tunable`.
    public var colorStyle: ColorStyle?
    /// Where a titled tab's trailing status mark sits; nil follows `TabTunables.statusMarkPlacement`.
    public var statusMarkPlacement: TabStatusMarkPlacement?
    /// What gives way when a titled tab's trailing marks leave its title fewer than `titleMinCharacters` (Leo
    /// 2026-11-27: "ok why dont your tabs have any names/letters showing up? that intentional?"). The default
    /// moves the marks onto the icon, as an untitled tab draws them, so the title keeps the room.
    public var crowdedMarks: TabCrowdedMarks = .onIcon
    /// Characters of title a crowded tab must show, or it shows none (never a sliver beside the icon).
    public var titleMinCharacters: CGFloat = 3
    /// `experiments.agentBadges`: an agent chat tab's count pill and its reserved slot (TabCell+CountPill). Read
    /// with the tokens, so a change relays the strip out (`startObservingTokens`).
    public var agentBadges: AgentBadgesExperiment = .off
    /// `experiments.terminalAgentMark` (off by default): a terminal agent's tab draws its mark on the soft rounded
    /// square (`TabIcon.terminalAgentMark`); off, it draws the bare mark as a GUI agent chat does. Read with the tokens,
    /// so flipping the switch redraws the strip live.
    public var terminalAgentMarks = false

    public var stripHeight: CGFloat
    public var tabHeight: CGFloat
    /// Horizontal inset of the strip content from its bounds.
    public var stripHorizontalPadding: CGFloat
    public var newTabButtonWidth: CGFloat
    /// Length of the fade on a scrolled edge.
    public var scrollFadeWidth: CGFloat
    /// Inset of the tab background from the tab frame, so neighbors read as separate.
    public var tabBackgroundInset: CGFloat
    /// Vertical distance outside the strip that hands a dragged tab to the drag session.
    public var tearOffDistance: CGFloat

    /// Every pill's corner radius (`Metrics.tabCornerRadius`): concentric with the card
    /// corner the strip sits in; the strip's + and a tab's hover card share it.
    public var cornerRadius: CGFloat
    /// The x's hover and pressed plate's corner: Helium's 4 pt (``BrowserChromeTuning/HeliumClose``), unless the density's
    /// `closeCorner` is tuned or set.
    public var closeCornerRadius: CGFloat
    /// The side of the x's hover plate: Helium's 14 pt square on a tab under 32 pt, its 24 pt Spacious button from 32 pt
    /// (``BrowserChromeTuning/HeliumClose/plateSide(row:)``), centered on the x; never wider than the x's square when a
    /// tuned or set close size makes the square the larger.
    public var closePlateSide: CGFloat

    /// The side of the x's ink box (``closeGlyphSize``): the stroke's round caps reach to it, so the path's ends sit
    /// inside it (``closeGlyphPathInset``).
    public var closeGlyphInk: CGFloat { closeGlyphSize }

    /// The x's stroke: Helium's close_weight500_custom icon, 2.25 of its 24 unit grid on 13.42 of ink, the same share of
    /// the ink at every density.
    public var closeGlyphLineWidth: CGFloat { closeGlyphSize * 2.25 / 13.42 }

    /// How far inside the ink box the x's two lines end, so their round caps meet the box's corners.
    public var closeGlyphPathInset: CGFloat { closeGlyphLineWidth / 2 * 0.5.squareRoot() }

    /// Where a click or hover counts as on the x drawn at `drawn` (its slot): at least Apple's 20 x 20 pt target around it
    /// (Lawrence 2026-10-20), as the 16 pt square with 2 pt of slack was before the x took Helium's 14. Not the whole
    /// plate, so a click beside the x still mutes or selects (the audio badge sits ``titleCloseSpacing`` before it).
    public func closeHitRect(_ drawn: CGRect) -> CGRect {
        drawn.insetBy(dx: -max(2, (20 - drawn.width) / 2), dy: -max(2, (20 - drawn.height) / 2))
    }

    public func nestedCornerRadius(_ rect: CGRect, in pill: CGRect) -> CGFloat {
        let corners = Metrics.corners
        let inset = max(0, min(rect.minY - pill.minY, pill.maxY - rect.maxY))
        return corners.radius(fitting: rect.size, radius: corners.nested(in: cornerRadius, inset: inset))
    }

    // MARK: Groups

    /// Space between a chip's pill and its slot edges.
    public var groupChipOuterInset: CGFloat
    /// Horizontal padding inside the pill.
    public var groupChipPadding: CGFloat
    public var groupChipHeight: CGFloat
    /// Diameter of the chip of an unnamed, expanded group.
    public var groupChipDotSize: CGFloat
    /// Longer names are faded out.
    public var groupChipMaxNameWidth: CGFloat
    /// Between the name and the collapsed member count.
    public var groupChipCountSpacing: CGFloat
    public var groupUnderlineHeight: CGFloat
    /// Whether a line separates tabs (`tabs.separators`), its height and its strength.
    public var showsSeparators: Bool
    public var separatorHeight: CGFloat
    public var separatorOpacity: CGFloat
    /// Whether a line ends the pinned group (`tabs.pinnedDivider`), in ``pinnedGroupGap``.
    public var showsPinnedDivider: Bool
    /// A group chip's icon: the tab icon size, inset inside the pill's height.
    public var groupChipIconSize: CGFloat { max(0, min(iconSize, groupChipHeight - 2 * Metrics.space1)) }
    /// Between a group chip's icon and its name or count.
    public var groupChipIconSpacing: CGFloat { groupChipCountSpacing }

    /// Narrowest slot that holds the favicon and the close button whole, side by side (Lawrence
    /// 2026-10-20): both pill insets, the leading inset, the favicon, the favicon-to-x gap, the x and
    /// its trailing inset. The x's click target is the drawn button plus 2 pt a side
    /// (`TabStripView.isInCloseButton`), Apple's 20 x 20 pt macOS minimum, and it stays clear of the
    /// favicon and inside the pill. 50 comfortable (2 + 8 + 16 + 4 + 16 + 4), 48 compact (14 pt
    /// favicon), 46 under Compact tabs (6 pt leading inset): the default minimum tab width.
    public var faviconCloseWidth: CGFloat {
        2 * tabBackgroundInset + contentLeadingInset + iconSize + titleCloseSpacing + closeButtonSize + contentTrailingInset
    }

    /// Title room a crowded tab keeps beyond ``faviconCloseWidth``: about four characters of its title,
    /// faded, at rest (Lawrence msg 19596: 26 tabs showed "…" alone, "not very helpful"). The default
    /// minimum tab width is the sum (`MetricTunables.tabMinInactiveWidth`). 32 at Default, not 24 (Leo 2026-11-27, ask
    /// ask-3729c9c563: "why dont your tabs have any names/letters showing up?"): the x (hover) and a status mark (a working
    /// agent) each take the trailing slot, so the room left must pass ``titleFloor(fontSize:)``, which hides a sliver.
    public static let crowdedTitleRoomAtDefault: CGFloat = 32

    /// ``crowdedTitleRoomAtDefault`` at this density (Default's times its factor, as every size), and never less than the
    /// icon-to-title gap and ``titleFloor(fontSize:)``: a flat 32 left Comfortable's hovered tab 24.5 pt beside the x,
    /// under its 26 pt floor, so the title went blank on hover (Lucas 2026-12-03).
    public var crowdedTitleRoom: CGFloat

    /// The narrowest title a tab shows (`TabCell.layoutParts`): ``titleMinCharacters`` at `fontSize`, at least
    /// ``titleMinVisibleWidth``. Less room hides the title: the icon alone, never a sliver.
    public func titleFloor(fontSize: CGFloat) -> CGFloat {
        Self.titleFloor(fontSize: fontSize, minVisibleWidth: titleMinVisibleWidth, characters: titleMinCharacters)
    }

    static func titleFloor(fontSize: CGFloat, minVisibleWidth: CGFloat, characters: CGFloat) -> CGFloat {
        max(minVisibleWidth, ceil(fontSize * 0.55 * characters))
    }

    /// The default narrowest inactive tab: the favicon, the close button and ``crowdedTitleRoom``.
    public var crowdedMinimumWidth: CGFloat { faviconCloseWidth + crowdedTitleRoom }

    /// Vertical inset of tabs inside the strip.
    public var stripVerticalPadding: CGFloat { max(0, (stripHeight - tabHeight) / 2) }

    /// Space above the strip that counts toward the gap above its tabs (the
    /// pane padding): tabs sit with equal gaps above (from the pane cell's
    /// top) and below (to the content border), `PaneChromeMetrics`.
    public var stripTopOutset: CGFloat = 0

    /// The gap before the first pill and after the last one (``stripHorizontalPadding``) on `scale`'s pixel grid,
    /// snapped down as the pill's top is (`tabTop`), so the two are the same to the pixel at 1x and at 2x.
    public func endGap(scale: CGFloat) -> CGFloat {
        let pixels = max(scale, 1)
        return (stripHorizontalPadding * pixels + 0.0001).rounded(.down) / pixels
    }

    /// The tabs' top in a strip `height` points tall, on `scale`'s pixel grid.
    public func tabTop(stripHeight height: CGFloat, scale: CGFloat) -> CGFloat {
        PaneChromeMetrics(stripHeight: height, tabHeight: min(tabHeight, height), panePadding: stripTopOutset).pillTop(scale: scale)
    }

    /// A tab pill (its rounded background) inside a slot `width` wide: the
    /// gap to the next pill is all on the trailing side, so the first pill
    /// starts on the strip's leading edge.
    public func pillFrame(slotWidth width: CGFloat, height: CGFloat) -> CGRect {
        CGRect(x: 0, y: 0, width: max(0, width - 2 * tabBackgroundInset), height: height)
    }

    /// Reads the design tokens for the current density.
    public init() {
        maxTabWidth = Metrics.tabMaxWidth
        chrome = MotionTabStrip(comfortable: Metrics.density == .comfortable).scaled(by: Metrics.scale(1))
        // Chrome crowding: every tab shrinks evenly to the active minimum, then the inactive ones to theirs.
        // The minimums and the pinned width are settings (defaults: the shared tokens); min <= max.
        pinnedTabWidth = Metrics.tabPinnedWidth
        compactTabWidth = TabTunables.compactTabWidth.value
        pinnedGroupGap = TabTunables.pinnedGroupGap.value
        contentLeadingInset = Metrics.tabContentLeadingInset
        contentTrailingInset = TabTunables.contentTrailingInset.value
        iconSize = Metrics.tabIconSize
        closeButtonSize = TabTunables.closeButtonSize.value
        closeGlyphSize = TabTunables.closeGlyphSize.value
        iconTitleSpacing = TabTunables.iconTitleSpacing.value
        titleCloseSpacing = TabTunables.titleCloseSpacing.value
        titleFadeWidth = TabTunables.titleFadeWidth.value
        badgeSize = TabTunables.badgeSize.value
        // Never narrower than the active tab's icon and close button need (`faviconCloseWidth`; self is
        // not usable before every property is set), never wider than the max; the inactive minimum never
        // passes the active one.
        let activeFloor = 2 * Metrics.tabBackgroundInset + contentLeadingInset + iconSize + titleCloseSpacing + closeButtonSize
            + contentTrailingInset
        titleMinVisibleWidth = TabTunables.titleMinVisibleWidth.value
        let densityRoom = Self.crowdedTitleRoomAtDefault * (Metrics.densityToken("densityScale") ?? Metrics.scale(1))
        // A point over the floor: the cell snaps the icon and the x to pixels, which can take up to a point from the title.
        let floorRoom = iconTitleSpacing + Self.titleFloor(fontSize: Typography.tabTitle.pointSize, minVisibleWidth: titleMinVisibleWidth,
                                                           characters: titleMinCharacters) + 1
        crowdedTitleRoom = max(densityRoom, floorRoom).rounded(.up)
        overflow = DesignSettings.shared.tabOverflow
        switch overflow {
        case .shrink:
            // Unset, the inactive minimum is `crowdedMinimumWidth` at this density's parts, not the tunable's
            // compact/comfortable pair: Default (level 0.5, #37274) draws Comfortable's 16 pt favicon, where the
            // pair's 73 left 23 of the crowded title room's 24. A larger inactive minimum (a user's) raises the active
            // one, never the other way round.
            let inactiveMinimum = MetricTunables.tabMinInactiveWidth.explicitValue ?? activeFloor + crowdedTitleRoom
            minInactiveTabWidth = min(inactiveMinimum, maxTabWidth)
            minActiveTabWidth = min(max(Metrics.tabMinActiveWidth, activeFloor, minInactiveTabWidth), maxTabWidth)
        case .scroll:
            // Scrolling tabs: every unpinned tab stays this wide, then the strip scrolls.
            minActiveTabWidth = min(max(TabTunables.scrollTabMinWidth.value, activeFloor), maxTabWidth)
            minInactiveTabWidth = minActiveTabWidth
        }
        closeMinContentsWidth = TabTunables.closeMinContentsWidth.value
        stripHeight = Metrics.tabStripHeight
        tabHeight = Metrics.tabHeight
        // The first and last pills keep one gap to the strip's ends at every density (`Metrics.tabStripEndGap`).
        stripHorizontalPadding = Metrics.tabStripEndGap
        stripTopOutset = Metrics.stripTopOutset
        // The tab bar controls' one square, a tab tall (`Metrics.tabBarControlSide`), as the pane's ⋮ and tools beside it.
        newTabButtonWidth = Metrics.tabBarControlSide
        scrollFadeWidth = TabTunables.scrollFadeWidth.value
        tabBackgroundInset = Metrics.tabBackgroundInset
        tearOffDistance = TabTunables.tearOffDistance.value
        // `appearance.tabShape` rounded: a capsule, half the tab's height (block keeps the tab's corner).
        cornerRadius = DesignSettings.shared.tabShape.fillCornerRadius(Metrics.tabCornerRadius, height: Metrics.tabHeight,
                                                                       tabHeight: Metrics.tabHeight)
        // Helium's plate around the x's square; a tuned or set square larger than it is its own plate.
        closePlateSide = max(closeButtonSize, BrowserChromeTuning.HeliumClose.plateSide(row: tabHeight))
        closeCornerRadius = BrowserChromeTuning.value(.closeCorner)
        groupChipOuterInset = Metrics.space1
        groupChipPadding = TabTunables.groupChipPadding.value
        groupChipHeight = max(Metrics.space6, Metrics.tabHeight - 2 * Metrics.space2)
        groupChipDotSize = Metrics.space5 - Metrics.space1
        groupChipMaxNameWidth = (Metrics.tabMaxWidth / 2).rounded()
        groupChipCountSpacing = Metrics.space2
        groupUnderlineHeight = TabTunables.groupUnderlineHeight.value
        showsSeparators = TabTunables.separators.value
        separatorHeight = TabTunables.separatorHeight.value
        separatorOpacity = TabTunables.separatorOpacity.value
        showsPinnedDivider = TabTunables.pinnedDivider.value
        closeColors = DesignSettings.shared.flourishes.tabClose
        agentBadges = DesignSettings.shared.agentBadges
        terminalAgentMarks = DesignSettings.shared.terminalAgentMarks
    }

    /// Token-derived metrics for the current density.
    public static var standard: TabStripMetrics { TabStripMetrics() }
}

extension TabStripMetrics {
    /// Where a titled tab's status mark sits: ``statusMarkPlacement``, else the Debug tunable.
    var resolvedStatusMarkPlacement: TabStatusMarkPlacement { statusMarkPlacement ?? TabTunables.statusMarkPlacement.value }

    /// The status slot's center in a pill `pillWidth` wide (ask-a8b97f1201, "the spacing is off"): the x's own
    /// center, or the icon's center mirrored at the trailing end, never nearer the end than the x's.
    func statusSlotMidX(pillWidth: CGFloat, placement: TabStatusMarkPlacement) -> CGFloat {
        let closeMidX = pillWidth - contentTrailingInset - closeButtonSize / 2
        guard placement != .closeSlot else { return closeMidX }
        return min(closeMidX, pillWidth - contentLeadingInset - iconSize / 2)
    }
}

/// What gives way when a crowded titled tab's trailing marks (its status, machine, profile, presence, audio and count
/// marks) leave its title less than ``TabStripMetrics/titleMinCharacters``.
public enum TabCrowdedMarks: String, CaseIterable, Sendable {
    /// The marks keep the trailing cluster and the title hides (the icon and its marks only).
    case trailing
    /// The marks draw on the icon, as an untitled tab's do, and the title takes their room.
    case onIcon
    /// The badges beside the status hide; the status keeps its trailing slot.
    case dropBadges
}
