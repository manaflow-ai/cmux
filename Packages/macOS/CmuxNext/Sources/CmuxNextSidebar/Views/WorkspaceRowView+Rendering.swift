import AppKit
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

extension WorkspaceRowView {
    /// Where an NSTextField label with this text would sit (inline rename
    /// aligns its field to it): the glyphs start one cell inset inside it.
    override var titleFrame: NSRect { title.frame.insetBy(dx: -Self.labelInset, dy: 0) }
    override var titleFont: NSFont { title.font }
    /// The marquee label draws its text at its frame's edge, the baseline one ascender (on a whole
    /// pixel) below its top (`ChromeTextLayer`).
    override var titlePenOrigin: NSValue? {
        let scale = window?.backingScaleFactor ?? 2
        return NSValue(point: NSPoint(x: title.frame.minX, y: title.frame.minY + (title.font.ascender * scale).rounded() / scale))
    }
    override var titleInk: NSColor? { title.textColor }
    /// The editor runs to the trailing column's end, where a title with no trailing mark ends: while it is open the
    /// row clears every trailing mark and control (`clearTrailingForRename`), so nothing draws under the typed name
    /// (Lucas 2026-12-02: a working row's spinner drew over the end of the name).
    override var titleEditMaxX: CGFloat { SidebarStyle.columns(rowWidth: layoutBounds.width, depth: treeDepth).trailingEdge }
    override func setTitleHidden(_ hidden: Bool) {
        (renaming, title.isHidden, needsLayout, needsDisplay) = (hidden, hidden, true, true)
        if hidden { title.stopMarquee() }
    }

    /// An AppKit label cell draws its text this far inside its frame; the
    /// marquee label draws at its edge, so it sits this much further in.
    static let labelInset = LayoutGrid.halfStep
    /// Room for a two-digit count, so 9 to 10 tabs moves nothing else.
    static let countWidth: CGFloat = LayoutGrid.iconBox
    /// The PR badge never takes more than this from the title.
    static let badgeMaxWidth: CGFloat = 72

    override func hoverChanged() {
        super.hoverChanged()
        // The x, the more button and the chevron show or hide only in
        // `layout()`, so every hover change asks for one; AppKit coalesces it
        // into the next pass. Skipping it during a scroll or a list apply left
        // a row's controls up after hover cleared (no pointer event follows).
        needsLayout = true
        // During a scroll the pointer is stationary while rows pass under it.
        // A synchronous layout and a marquee for every crossing turn
        // realization into a main-thread hitch, so those wait for real hover.
        let list = superview as? SidebarListView
        let suppressEffects = list?.hoverFollowsScroll == true || list?.suppressHoverEffects == true
        guard isHovered, !renaming, !isPlaceholderRow, !suppressEffects else {
            marqueeOnLayout = false
            title.stopMarquee()
            return
        }
        // The x and the more button draw over the title's end behind a fade,
        // so the title keeps its width; a clipped title scrolls. Under Reduce
        // Motion no marquee runs: the workspace hover card shows the whole
        // name (wrapped), so no second popover (a tooltip) shows with it.
        // The marquee reads the laid-out title, so it starts in the row's next layout: the frame's own pass,
        // before the commit that shows the hover. The hover turn itself lays nothing out (contract item 3 of
        // hover-preload-DESIGN.md; a sweep across rows paid one synchronous layout per row it crossed).
        marqueeOnLayout = true
    }

    /// An inline rename owns the title line to the trailing column's end (`titleEditMaxX`): every trailing mark and
    /// control clears while the editor is open, and the next layout after it ends shows them again by their own rules
    /// (the drive button, which no other rule clears, here). Marks before the title (a leading status, an agent mark
    /// beside the title) keep their place.
    private func clearTrailingForRename(markReplacesStatus: Bool) {
        fadeOpacity(driveIndicator, to: renaming ? 0 : 1, fades: false)
        guard renaming else { return }
        // The leading status mark (`statusPlacement` `leading`) stands in the icon's slot, before the title.
        let leading = leadingStatusMark
        let marks: [NSView?] = [activity, agentMarkVariant == .replacesStatus ? agentMark : nil, rowBadge, badge, keycap,
                                pullRequests, rollUp, pinMark, mutedMark, audioSlot.made, presenceDots, tabCount, prBadge,
                                timeLabel, agentPillView]
        for mark in marks.compactMap(\.self) where mark !== leading { fadeOpacity(mark, to: 0, fades: false) }
        // Controls clear as a hover end clears them, so VoiceOver and clicks drop them too.
        for control in [treeFoldSlot.made, closeSlot.made, moreSlot.made, pinSlot.made].compactMap(\.self) {
            setHoverPainted(control, false, fades: false)
        }
    }

    /// The end of `layout()`: the marquee a hover asked for starts on the title just laid out.
    private func startMarqueeAfterLayout() {
        guard marqueeOnLayout else { return }
        marqueeOnLayout = false
        guard isHovered, !renaming else { return }
        title.startMarquee()
    }

    /// Calm mode (`ui.calm`) runs no marquee and opens no hover card, so a clipped name shows as
    /// the row's themed tooltip instead (the title view takes no hits). Layout sets it too: a
    /// themed tracker added while the pointer is already inside gets no mouseEntered, so it has
    /// to exist before the pointer arrives.
    func updateCalmTitleTip() {
        let calm = DesignSettings.shared.calmMode != .off
        let tip = !calm ? nil : hiddenWorkspaceName.map { $0 + SidebarRowTitleMode.crumb + title.stringValue }
            ?? (title.isTruncated ? title.stringValue : nil)
        if themedToolTip != tip { themedToolTip = tip }
    }

    override func updateLayer() {
        performWithTheme {
            // Every row's title, named or not ("workspace-1", "~"), reads in the same ink (Lucas 2026-11-12).
            title.textColor = SidebarStyle.nameInk(.title, archived: isArchived)
            icon.alphaValue = (isArchived ? SidebarStyle.archivedAlpha : 1) * SidebarStyle.glyphOpacity
            // A detail line is the Codex sidebar's `text-tertiary` (#39956): quieter than the title by a full step.
            // Archived (archiving-DESIGN.md): the title drops to the detail ink, no opacity of its own (Leo 2026-10-27).
            [subtitle, timeLabel, metaLabel, tabCount].forEach { $0.setColor(SidebarStyle.TextInk.tertiary.color) }
            mutedMark.setTint(Palette.textTertiary)
            pinMark.setTint(Palette.textSecondary)
            // Match `SidebarItemRowView`: clear secondary ink at standard glyph opacity so pinned rows read immediately.
            leadingPin.setTint(Palette.textSecondary)
            let restPinAlpha = (isArchived ? SidebarStyle.archivedAlpha : 1) * SidebarStyle.glyphOpacity
            leadingPinToggle?.markRestAlpha = restPinAlpha
            if !exitingLeadingPin { leadingPin.alphaValue = leadingPinToggle?.markAlpha ?? restPinAlpha }
            if !exitingTrailingPin { pinMark.alphaValue = restPinAlpha }
            prBadge.setColor(Palette.textSecondary)
            tintSessionTree()
            let waits = if case .waiting = activityState { true } else { false }
            agentMark.setTint(waits ? Palette.statusAttention : agentMarkFallbackColor.map(SidebarStyle.color) ?? Palette.textSecondary)
            // Fills, no borders but the focus ring below: drop target, selection, multi-selection or on screen, hover.
            let fill = isDropTarget || isSelected ? Palette.selectionFill : isSecondarySelected || isOnScreen ? Palette.secondarySelectionFill
                : (renaming || (isHovered && !isPlaceholderRow && DesignSettings.shared.showsHoverFills)) ? Palette.hoverFill : nil
            let painted = colorFill() ?? fill // `workspaceColors.indicatorStyle` (#25653): fill or rail
            paintFill(painted)
            // The one border: the focus ring of the group this row stands for, as its header draws it.
            layer?.borderColor = Palette.focusRing.cgColor
            layer?.borderWidth = isKeyboardFocused ? Metrics.dividerThickness * 1.5 : 0
            (rowBadge.ringColor, rowBadge.chipColor) = (badgeBackdropColor(painted), Palette.sidebarStep.cgColor)
            updateNeedsYouGlow()
            // The sidebar's own tonal step, once more: a bar a step apart.
            placeholderBar.layer?.backgroundColor = Palette.sidebarStep.cgColor
        }
    }

    override func layout() {
        super.layout()
        activity.dotDiameter = SidebarStyle.statusDotSize // one diameter for every status dot (Lawrence msg 19696)
        let full = layoutBounds
        layoutNeedsYouGlow()
        // The name lines and the trailing cluster center in the head; the
        // status block, when shown, fills the rest below it.
        let b = NSRect(x: full.minX, y: full.minY, width: full.width, height: full.height - statusHeight)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Entering a row should reveal its controls immediately. Keep the
        // short fade only for clearing them as the pointer leaves.
        let fades = fadesNextHover && !isHovered
        defer { fadesNextHover = false; CATransaction.commit() }

        // A group member's content starts where an ungrouped row's does: no indent for the group
        // (Leo 2026-10-21); the members' line is one layer per group beside the rows
        // (SidebarListView+GroupLines).
        let (th, sh, top, cy) = textMetrics(head: b)
        layoutColorRail(in: full, centerY: cy)
        let columns = SidebarStyle.columns(rowWidth: b.width, depth: treeDepth)
        // A custom workspace icon or favicon takes the leading slot; without one the title starts
        // at the leading inset (no default kind glyph).
        let leading = columns.lead
        if agentMarkVariant == .replacesStatus { agentMark.isHidden = agentMark.image == nil }
        let leadingMark = leadingStatusMark
        if statusLeads, agentMarkVariant == .replacesStatus, leadingMark !== agentMark { agentMark.isHidden = true }

        // Exhaustive pin slot typestate: leading column by default for every pinned workspace (standalone,
        // pinned inside a pinned or unpinned group, or sole-member pinned group stand-in), falling back to
        // the trailing cluster when `.ownIcon` mode or a leading status spinner claims the leading slot.
        let targetPinSlot = pinPresentation.iconSlot(
            hasOwnIcon: iconKind != nil,
            leadsWithOwnIcon: SidebarStyle.pinnedRowLeadsWithOwnIcon,
            hasLeadingStatus: leadingMark != nil,
            isPlaceholder: isShowingPlaceholder
        )
        let previousPinSlot = drawnPinSlot
        drawnPinSlot = targetPinSlot
        let showsLeadingPin = targetPinSlot == .leading
        let showsTrailingPin = targetPinSlot == .trailing
        let pinSide = SidebarStyle.pinGlyphSide
        if showsLeadingPin, leadingPin.image?.size.width != pinSide {
            leadingPin.image = NSImage.icon(.statePinned, size: pinSide, style: .solid)
        }
        if showsTrailingPin, pinMark.image == nil {
            pinMark.image = NSImage.icon(.statePinned, size: SidebarStyle.indicatorSize, style: .solid)
        }
        let pinShift = showsLeadingPin ? (columns.text - columns.lead) : 0
        // A `leftRail` row's bar sits in the row's leading inset, left of the one title edge, so it takes no slot
        // (Lawrence 2026-11-09, "red dot on left feels weird": the dot's slot pushed that one title right).
        let side: CGFloat
        switch iconKind {
        case nil: side = 0 // text only: no kind glyph (WORKSPACE-ROWS-NO-DEFAULT-ICON)
        case .swatch?: side = SidebarStyle.dotSize + Metrics.space1
        case .symbol?, .emoji?, .favicon?, .pagePlaceholder?, .page?: side = SidebarStyle.iconColumnBox
        }
        // The icon's box starts on lead (where an iconless title would start) and its glyph's ink starts there too, as
        // the pins' and Home's do (`SidebarStyle.iconColumnGlyphX`, Lawrence msg 19643); the text column is the
        // grid's, one gap after the box.
        icon.leadsWithInk = SidebarStyle.leadingColumnLook != .centered
        icon.frame = NSRect(x: leading + pinShift, y: cy - side / 2, width: side, height: side)
        let scale = window?.backingScaleFactor ?? 2
        let leadingPinRect: NSRect = {
            if let image = leadingPin.image,
               let pinInk = SidebarGlyphInk.shared.box(of: image, glyph: SidebarItemRowView.pinGlyph),
               let optical = SidebarStyle.rowGlyphOptics.frame(imageSize: image.size, ink: pinInk, leading: leading, centerY: cy,
                                                               flipped: isFlipped, scale: scale) {
                return optical
            }
            return NSRect(x: SidebarStyle.iconColumnGlyphX(leading: leading, ink: CGRect(x: 0, y: 0, width: pinSide, height: pinSide)),
                          y: cy - pinSide / 2, width: pinSide, height: pinSide)
        }()
        let animatePinTransition = previousPinSlot != nil && previousPinSlot != targetPinSlot && Motion.sidebar.animatesMovement(in: window)
        let willExitLeading = exitingLeadingPin || (animatePinTransition && previousPinSlot == .leading && !showsLeadingPin)
        if showsLeadingPin || willExitLeading {
            leadingPin.frame = leadingPinRect
        } else {
            leadingPin.frame = .zero
        }
        let restPinAlpha = (isArchived ? SidebarStyle.archivedAlpha : 1) * SidebarStyle.glyphOpacity
        if !animatePinTransition {
            if exitingLeadingPin && showsLeadingPin {
                pinAnimGeneration &+= 1
                exitingLeadingPin = false
                SidebarPinMotion.reset(pins: [leadingPin], followers: [title, icon, subtitle, metaLabel], restOpacity: Float(leadingPinToggle?.markAlpha ?? restPinAlpha))
            }
            if !exitingLeadingPin {
                leadingPin.isHidden = !showsLeadingPin
                if !showsLeadingPin { leadingPin.image = nil }
            }
            if exitingTrailingPin && showsTrailingPin {
                pinAnimGeneration &+= 1
                exitingTrailingPin = false
                SidebarPinMotion.reset(pins: [pinMark], followers: [], restOpacity: Float(restPinAlpha))
            }
            if !exitingTrailingPin {
                pinMark.isHidden = !showsTrailingPin
                if !showsTrailingPin { pinMark.image = nil }
            }
        }
        if !showsLeadingPin && willExitLeading {
            leadingPinToggle?.button.isHidden = true
        } else {
            layoutLeadingPinToggle(over: leadingPinRect, shows: showsLeadingPin)
        }
        icon.isHidden = !SidebarIconView.showsIcon(iconKind) || leadingMark != nil
        if let leadingMark { layoutLeadingStatus(leadingMark, leading: leading, slot: columns.iconBox, centerY: cy) }
        layoutTreeLine(leading: SidebarStyle.columns(rowWidth: b.width).lead)

        // Trailing cluster, right to left: the dot or spinner on the trailing column, the tab
        // count (a fixed slot, the same with or without hover), close-or-badge, then the other marks.
        var trailing = columns.trailingEdge
        let control = SidebarStyle.controlSize
        // Lawrence msg 11914: the row's dot or spinner owns the trailing column (the x the group
        // header chevron and every band item's dot share) whatever else the row shows; the
        // counts, the keycap and the hover close and more sit left of it.
        let markReplacesStatus = !agentMark.isHidden && agentMarkVariant == .replacesStatus
        activity.isHidden = markReplacesStatus
        // `experiments.agentBadges`: the status pill owns the column in the status mark's place, and every row keeps
        // the widest pill's slot while the pills are on, so no title moves as a pill comes, changes or goes.
        let pillEdge = layoutAgentBadges(rowWidth: b.width, cy: cy, full: full)
        let showsPill = pillEdge != nil && agentPill != nil
        let columnMark = showsPill ? nil : layoutColumnMark(cy: cy, rowWidth: b.width, markReplacesStatus: markReplacesStatus)
        if let columnMark { trailing = columnMark.trailing }
        if let pillEdge { trailing = min(trailing, pillEdge) }
        // The hover controls give way at once as the pointer leaves to a column mark, or to the unread count the close
        // covers (the `trailing` badge style), so a mark fading back never draws beside a control fading out (Leo
        // 2026-10-28: "just don't show the spinner" while hovering).
        let controlFades = fades && columnMark == nil && !showsPill && !badge.state.isUnread
        tabCount.isHidden = count == nil || isShowingPlaceholder
        if count != nil {
            let h = ceil(tabCount.intrinsicContentSize.height)
            tabCount.frame = columns.trailingFrame(before: trailing, centerY: cy, size: CGSize(width: Self.countWidth, height: h))
            tabCount.frame.origin.y = SidebarStyle.textY(tabCount, centerY: cy)
            trailing = columns.trailingEdge(before: tabCount.frame)
        }
        prBadge.isHidden = badgeText == nil || isShowingPlaceholder
        if badgeText != nil {
            let size = prBadge.intrinsicContentSize
            let w = min(ceil(size.width), Self.badgeMaxWidth), h = ceil(size.height)
            let textFrame = columns.trailingFrame(before: trailing, centerY: cy, size: CGSize(width: w, height: h))
            prBadge.frame = prBadge.frame(forAlignmentRect: textFrame)
            prBadge.frame.origin.y = SidebarStyle.textY(prBadge, centerY: cy)
            trailing = columns.trailingEdge(before: prBadge.frame)
        }
        let hoverCloses = isClosable
        let showClose = revealsHoverControls && !isShowingPlaceholder && hoverCloses && !renaming
        let showMore = !isPlaceholderRow && onMore != nil && revealsHoverControls && !renaming
        // An end action owns the column. Tree controls and chips remain visible and clickable
        // to its left, even when an idle row has no status mark reserving that slot. A row with none
        // of them keeps its rest layout: the title keeps its full width on hover and the controls
        // draw over its faded end (Lawrence 2026-10-11, "Overlay with fade"), so nothing moves.
        let restTrailing = trailing
        if SidebarTunables.rowCloseSpot.value.atEnd, showClose || showMore {
            trailing = min(trailing, SidebarStyle.trailingColumnStart(rowWidth: b.width) - Metrics.space1)
        }
        let reserved = trailing
        trailing = layoutTreeFold(trailing: trailing, cy: cy, control: control, fades: fades)
        trailing = layoutRollUp(trailing: trailing, cy: cy)
        trailing = layoutPullRequests(trailing: trailing, cy: cy)
        if trailing == reserved { trailing = restTrailing }
        // Lawrence 2026-10-11 ("Overlay with fade"): the title keeps its full
        // width at rest and on hover. The x and the more button draw over the
        // end of the title, which fades out before them (an alpha mask), so
        // nothing moves. Marks under them hide while they show. An unread
        // badge keeps its slot at rest, and the action that lands there on
        // hover hides it.
        // A pinned workspace's row keeps its x on hover, as every row does, so its ⋮ and Unpin stay where an unpinned
        // row's ⋮ and Pin are (Leo 2026-11-23, ask c-b5d3e0efb6: "you cant close a pinned tab? no good reason for
        // these limitations"). Only a row that cannot close puts its ⋮ in the x's place.
        setHoverShown(closeSlot, showClose, fades: controlFades)
        setHoverPainted(badge, !(showClose || (showMore && !hoverCloses) || !badge.state.isUnread), fades: fades)
        // The keycap of one of the first rows takes the unread mark's slot when there is no mark.
        setHoverPainted(keycap, keycap.number != nil && !badge.state.isUnread && !(showClose || (showMore && !hoverCloses)), fades: fades)
        var badgeEdge: CGFloat?
        if !badge.state.isUnread, keycap.number != nil {
            _ = layoutKeycap(trailing: trailing, cy: cy, control: control)
            badgeEdge = columns.trailingEdge(before: keycap.frame)
        }
        // An unread dot with the column free is the column's mark (`layoutColumnMark`). Otherwise the dot (8 pt) or
        // the count takes the next slot, a small glyph centered in it.
        if badge.state.isUnread, columnMark?.view !== badge {
            let w = badge.preferredWidth
            let h = badge.state == .dot ? SidebarStyle.statusDotSize : SidebarStyle.badgeHeight
            // On the pixel grid as the status glyph is (`statusGlyphFrame`): both share one center, and the count's
            // edges stay sharp, not on a half pixel.
            let scale = window?.backingScaleFactor ?? 2
            var frame = columns.trailingFrame(before: trailing, centerY: cy, size: CGSize(width: w, height: h))
            frame.origin = NSPoint(x: SidebarStyle.pixelSnapped(frame.minX, scale: scale), y: SidebarStyle.pixelSnapped(frame.minY, scale: scale))
            badge.frame = frame
            badgeEdge = columns.trailingEdge(before: badge.frame)
        }
        var closeFrame = columns.trailingFrame(before: trailing, centerY: cy, size: CGSize(width: control, height: control))
        if let badgeEdge { trailing = badgeEdge }
        trailing = layoutTime(trailing: trailing, cy: cy, height: sh)
        // The menu button, on hover only, left of the x (or in its place on a
        // row that cannot close). Hidden (not only clear) when it does not
        // show; VoiceOver uses the row's custom action.
        setHoverShown(moreSlot, showMore, fades: controlFades)
        var moreFrame = closeFrame.offsetBy(dx: hoverCloses && !isShowingPlaceholder ? -SidebarStyle.trailingSlotPitch : 0, dy: 0)
        let markGivesWay = placeCloseSpot(columnMark: columnMark?.view, rowWidth: b.width, cy: cy, control: control,
                                          showClose: showClose, showMore: showMore, close: &closeFrame, more: &moreFrame)
        (closeSlot.frame, moreSlot.frame) = (closeFrame, moreFrame)
        // The pill gives way to the hover controls as the column's mark does; they keep their slots.
        if let pillView = agentPillView { fadeOpacity(pillView, to: showsPill && (showClose || showMore) ? 0 : 1, fades: fades) }
        let pinStart = layoutPin(rowWidth: b.width, showMore: showMore, moreFrame: moreFrame, control: control, fades: controlFades)
        let overlayStart = [showClose ? closeFrame.minX : nil, showMore ? moreFrame.minX : nil, pinStart].compactMap { $0 }.min()
        let shownControls = [showClose ? closeFrame : nil, showMore ? moreFrame : nil, pinStart.map { _ in pinSlot.frame }].compactMap { $0 }
        let ind = SidebarStyle.indicatorSize
        if !statusLeads, markReplacesStatus, columnMark?.view !== agentMark {
            agentMark.frame = columns.trailingFrame(before: trailing, centerY: cy, size: CGSize(width: SidebarStyle.statusGlyphSize, height: SidebarStyle.statusGlyphSize))
            trailing = columns.trailingEdge(before: agentMark.frame)
        } else if !statusLeads, activity.showsGlyph, columnMark?.view !== activity {
            activity.frame = columns.trailingFrame(before: trailing, centerY: cy, size: CGSize(width: SidebarStyle.statusGlyphSize, height: SidebarStyle.statusGlyphSize))
            trailing = columns.trailingEdge(before: activity.frame)
        }
        if !pinMark.isHidden || showsTrailingPin || exitingTrailingPin {
            pinMark.frame = columns.trailingFrame(before: trailing, centerY: cy, size: CGSize(width: ind, height: ind))
            if showsTrailingPin { trailing = columns.trailingEdge(before: pinMark.frame) }
        }
        if !mutedMark.isHidden {
            mutedMark.frame = columns.trailingFrame(before: trailing, centerY: cy, size: CGSize(width: ind, height: ind))
            trailing = columns.trailingEdge(before: mutedMark.frame)
        }
        if audioSlot.made?.isHidden == false {
            audioSlot.frame = columns.trailingFrame(before: trailing, centerY: cy, size: CGSize(width: control, height: control))
            trailing = columns.trailingEdge(before: audioSlot.frame)
        }
        if !driveIndicator.isHidden {
            let size = CGSize(width: driveIndicator.preferredWidth, height: driveIndicator.preferredHeight)
            driveIndicator.frame = columns.trailingFrame(before: trailing, centerY: cy, size: size)
            trailing = columns.trailingEdge(before: driveIndicator.frame)
        }
        if !presenceDots.isHidden {
            let w = presenceDots.preferredWidth
            presenceDots.frame = columns.trailingFrame(before: trailing, centerY: cy, size: CGSize(width: w, height: isExpanded ? th : b.height))
            trailing = columns.trailingEdge(before: presenceDots.frame)
        }

        // Without an icon the title starts on lead; with one (or a left rail's kept dot slot), on the text column
        // (`workspaceTitleX`). A pinned row with a leading pin shifts past the pin column unless `workspaceTitleX`
        // already reserved that single leading icon column (e.g. `statusLeads` or `textOnlyKeepsIconSlot` with no own icon).
        let pinShiftsTitle = iconKind != nil || (!statusLeads && !SidebarStyle.textOnlyKeepsIconSlot)
        let titlePinShift = (showsLeadingPin && pinShiftsTitle) ? pinShift : 0
        var textX = SidebarStyle.workspaceTitleX(icon: iconKind, treeDepth: treeDepth, reservesIconSlot: statusLeads) + titlePinShift
        if !agentMark.isHidden && agentMarkVariant == .besideTitle {
            agentMark.frame = NSRect(x: textX + Self.labelInset, y: cy - ind / 2, width: ind, height: ind)
            textX = SidebarStyle.titleXAfterLeadingMark(textX)
        }
        textX = layoutSignature(textX: textX, cy: cy)
        let textW = max(0, trailing - textX)
        let titleArrival = titleArrivalPending || titleArrivalActive
        title.isHidden = renaming || (isShowingPlaceholder && !titleArrival)
        placeholderBar.isHidden = !isShowingPlaceholder && !titleArrival
        let barHeight = SidebarStyle.placeholderBarHeight
        placeholderBar.frame = NSRect(x: textX + Self.labelInset, y: cy - barHeight / 2,
                                      width: max(0, textW - 2 * Self.labelInset) * placeholderFraction, height: barHeight)
        // The marquee fades glyphs out across the padding left of them.
        let inset = Self.labelInset
        let fadeStart = side > 0 ? icon.frame.maxX : (showsLeadingPin ? leadingPin.frame.maxX : columns.lead)
        // A leading status mark owns its slot: the marquee fades out after it, never across it.
        title.leadingPadding = textX + inset - (statusLeads ? max(fadeStart, leading + columns.iconBox) : fadeStart)
        title.fadeWidth = SidebarStyle.titleFadeWidth
        let titleWidth = max(0, textW - inset) // draws at its edge, so it runs to `trailing`
        layoutTextLines(x: textX, inset: inset, titleWidth: titleWidth, width: textW, head: b, top: top, title: th, line: sh)
        // The hover actions draw over the text's end: the title and second
        // line fade out before them (alpha masks, every backdrop), and the
        // marks they cover hide while they show.
        let fade = SidebarStyle.titleFadeWidth
        // The drive indicator never gives way to the hover controls (it is a button the person came to press):
        // while they show it sits just left of them.
        if !driveIndicator.isHidden, let overlayStart, driveIndicator.frame.maxX > overlayStart - Metrics.space1 {
            driveIndicator.frame.origin.x = overlayStart - Metrics.space1 - driveIndicator.frame.width
        }
        let driveStart = driveIndicator.isHidden ? nil : driveIndicator.frame.minX
        // The text and marks give way to the controls and to the drive button beside them.
        let coverStart = overlayStart.map { min($0, driveStart ?? $0) }
        title.setTrailingOcclusion(coverStart.map { max(0, title.frame.maxX - ($0 - Metrics.space1)) } ?? 0, animated: fades)
        updateCalmTitleTip()
        startMarqueeAfterLayout()
        subtitle.wantsLayer = true
        subtitle.setTrailingFade(occlusion: coverStart.map { max(0, subtitle.frame.maxX - ($0 - Metrics.space1)) } ?? 0, fade: fade, animated: fades)
        // The hovered controls replace every trailing mark, in every case (Leo 2026-11-22: "in all cases, the hovered
        // buttons should just replace the other ones"): while the ✕, the ⋮ or the pin shows, the dot, the spinner, the
        // status stack, the counts and the time hide in place (no layout shift). Only what a person
        // points at keeps its place: the audio button.
        let controlsShow = !shownControls.isEmpty
        var trailingPinOccluded = false
        for mark in ([activity, rowBadge, agentMark, exitingTrailingPin ? nil : pinMark, mutedMark, audioSlot.made, presenceDots, timeLabel, tabCount, prBadge] as [NSView?]).compactMap(\.self) {
            // The column's mark gives way while the hover controls show; so does a status spinner left of it.
            // A leading status mark sits before the title, clear of the hover controls: it never gives way.
            let statusMark = mark === activity || (mark === agentMark && markReplacesStatus)
            let status = !statusLeads && statusMark
            let keepsPlace = (statusLeads && statusMark) || mark === audioSlot.made
                || (mark === agentMark && agentMarkVariant == .besideTitle)
            let covered = mark === columnMark?.view ? markGivesWay || controlsShow
                : (controlsShow && !keepsPlace) || (status && coverStart != nil) || coverStart.map { mark.frame.maxX > $0 - Metrics.space1 } == true
            let underControl = Self.covers(shownControls, mark)
            if mark === pinMark {
                trailingPinOccluded = covered || underControl
                fadeOpacity(mark, to: trailingPinOccluded ? 0 : restPinAlpha, fades: fades)
            } else {
                fadeOpacity(mark, to: covered || underControl ? 0 : 1, fades: fades)
            }
        }
        giveWayToControls(shownControls, fades: fades)
        // Whatever the rules above left drawn, no two icons share a box: the ✕, the ⋮, the pin, the tree chevron, the
        // speaker and the drive button keep theirs; a dot, spinner, chip or count meeting one of them, or an icon kept
        // before it, clears (Leo 2026-11-22: "this too. overlapping icons. over 24 hours ago.": the blue dot
        // drew on a tree parent's ⋮ beside its chevron).
        clearMarksMeetingIcons(keep: [closeSlot.made, moreSlot.made, pinSlot.made, treeFoldSlot.made, audioSlot.made, driveIndicator],
                               marks: [rowBadge, badge, activity, agentMark, keycap, pullRequests, rollUp, pinMark, mutedMark,
                                       presenceDots, tabCount, prBadge, timeLabel],
                               fades: fades)
        if showsNeedsYouGlow { hideMarksForNeedsYouGlow() } else { marksHiddenForGlow = false } // the mark pass showed them
        clearTrailingForRename(markReplacesStatus: markReplacesStatus)
        layoutStatus(x: textX, width: max(0, b.width - Metrics.space3 - textX), head: b.maxY, bottom: full.maxY)
        if animatePinTransition, let previousPinSlot {
            pinAnimGeneration &+= 1
            let generation = pinAnimGeneration
            let restOpacity = Float(restPinAlpha)
            let columnShift = pinShiftsTitle ? (columns.text - columns.lead) : 0
            let followers: [NSView] = [title, icon, subtitle, metaLabel]
            if targetPinSlot == .leading && previousPinSlot != .leading {
                exitingLeadingPin = false
                leadingPin.frame = leadingPinRect
                leadingPin.isHidden = false
                SidebarPinMotion.enterPin(leadingPin, targetOpacity: Float(leadingPinToggle?.markAlpha ?? restPinAlpha))
                SidebarPinMotion.slideFollowers(followers, fromDeltaX: -columnShift, entering: true)
            } else if previousPinSlot == .leading && targetPinSlot != .leading {
                exitingLeadingPin = true
                leadingPin.frame = leadingPinRect
                leadingPin.isHidden = false
                SidebarPinMotion.exitPin(leadingPin) { [weak self] in
                    guard let self, self.pinAnimGeneration == generation else { return }
                    self.exitingLeadingPin = false
                    self.leadingPin.isHidden = true
                    self.leadingPin.frame = .zero
                    if !self.pinPresentation.isPinned { self.leadingPin.image = nil }
                    let currentRest = Float((self.isArchived ? SidebarStyle.archivedAlpha : 1) * SidebarStyle.glyphOpacity)
                    SidebarPinMotion.reset(pins: [self.leadingPin], followers: [], restOpacity: currentRest)
                }
                SidebarPinMotion.slideFollowers(followers, fromDeltaX: columnShift, entering: false)
            }
            if targetPinSlot == .trailing && previousPinSlot != .trailing {
                exitingTrailingPin = false
                pinMark.isHidden = false
                if !trailingPinOccluded && !showsNeedsYouGlow {
                    SidebarPinMotion.enterPin(pinMark, targetOpacity: restOpacity)
                }
            } else if previousPinSlot == .trailing && targetPinSlot != .trailing {
                exitingTrailingPin = true
                pinMark.isHidden = false
                SidebarPinMotion.exitPin(pinMark) { [weak self] in
                    guard let self, self.pinAnimGeneration == generation else { return }
                    self.exitingTrailingPin = false
                    self.pinMark.isHidden = true
                    if !self.pinPresentation.isPinned { self.pinMark.image = nil }
                    let currentRest = Float((self.isArchived ? SidebarStyle.archivedAlpha : 1) * SidebarStyle.glyphOpacity)
                    SidebarPinMotion.reset(pins: [self.pinMark], followers: [], restOpacity: currentRest)
                }
            }
        }
        if titleArrivalPending && !titleArrivalScheduled {
            titleArrivalScheduled = true
            CATransaction.begin(); CATransaction.setCompletionBlock { [weak self] in self?.startTitleArrival() }; CATransaction.commit()
        }
        // No needsDisplay here: `updateLayer` reads no layout value, and configure, hover, selection,
        // drop target and appearance changes mark display themselves. Each display costs AppKit a
        // contents-scale walk to the window (perf round 4: the top display frames while scrolling).
    }
}
