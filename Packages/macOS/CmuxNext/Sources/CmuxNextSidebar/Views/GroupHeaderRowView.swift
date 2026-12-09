import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

/// Group header (Lawrence 2026-10-11, cx-qno.22: the solid color bar is
/// back, over cx-25az's dot-only header and cx-fo2t's no-hover header): the
/// cx-rcby colored pill chip, one full-width rounded bar in the group's
/// color (Lawrence 2026-10-08), with the members' line starting under it;
/// the name starts on the ungrouped rows' leading column (an icon there, the name
/// where their text starts), one left edge for headers and ungrouped rows
/// (cg-design-judge 2026-10-14). Every glyph on the bar (name, count, icon, pin,
/// chevron, + and more) takes one ink chosen from the bar's color: white or
/// near-black, whichever reads better (`GroupTint.headerChip`, 4.5:1 also on
/// hover, drop and pressed). The + and the
/// more button show only on hover, keyboard focus or while the editor is
/// open; a hover fades them in and out (opacity only, `MotionFade.hoverReveal`,
/// u2397). Hover and a
/// drop take tonal steps over the bar's color. Type and glyphs scale with the row height
/// (the sidebar density setting). A collapsed group shows its loading spinner on the
/// chevron's column at rest and beside the + and more on hover; its member count and
/// unread total only when their settings are on (Lawrence 2026-10-20). Minimal mode keeps
/// the bar, only shorter: a hairline header read as a stray line, not a group (Lawrence
/// 2026-10-18, over #19936). The more button opens the group editor (cx-rcby); a right-click
/// shows the group's menu (cx-a9h6); a plain click anywhere else only collapses or expands
/// (Lawrence 2026-10-20).
final class GroupHeaderRowView: SidebarRowView {
    let name = SidebarRowView.label(font: SidebarStyle.headerFont)
    /// Draws ``name`` as a workspace row draws its title: a clipped end fades, a hover scrolls it (`SidebarMarqueeTitle`).
    let nameMarquee = SidebarMarqueeTitle()
    /// A collapsed group's member count, after the name.
    private let count = SidebarRowView.label(font: SidebarStyle.headerFont)
    /// The disclosure chevron: one glyph that turns as the group opens and closes (Lawrence msg 15763).
    private let chevron = DisclosureChevronView()
    /// The members' roll-up, in the sidebar's status colors (Lawrence msg 11983).
    /// It draws at its box's size whatever the scale setting, as the rows' badges do (`RowBadgeView`), so a header's
    /// mark and its rows' marks read at one size (Leo 2026-11-03: "symbol size discrepancy groups vs workspaces").
    private let activity: StatusIndicatorView = {
        let view = StatusIndicatorView()
        view.usesStatusColors = true
        view.ignoresScaleSetting = true
        return view
    }()
    /// The spinner's slot: it fades and collapses its width as loading starts and stops (u-group-header-detail).
    private lazy var activitySlot = SidebarRevealSlotView(activity) { [weak activity] in activity?.showsGlyph ?? false }
    /// Loading stopped: the spinner keeps drawing while its slot fades and collapses, then goes idle.
    private var activityEnding = false
    /// The next layout came from a status change, not a reload: the spinner's slot animates.
    private var fadesNextActivity = false
    private let badge = UnreadBadgeView()
    let pin = DecorativeImageView()
    /// The group's icon inside its chip, before the name (`workspace-group-icon-v1`).
    let glyph = SidebarIconView()
    /// The row's fill: the band (`SidebarGroupHeaderStyle.band` and `.wash`); internal so tests can
    /// read its frame and radius.
    let pill = CALayer()
    /// The glass pane's specular rim (`SurfaceRole.group`), over the pill; hidden on the solid bar, the quiet looks and
    /// under Reduce Transparency.
    let rim = GlassRimView(cornerRadius: SidebarStyle.rowCornerRadius, look: FloatingGlassStyle.group.look(isDark: true))
    /// The group's color as a dot on its line (cx-25az, Leo 2026-10-10: no full
    /// pastel fill): the line starts under it and runs to the last member.
    let dot = CALayer()
    /// The more button (the shared ⋮, `OverflowButton`): the group editor, as a click on the
    /// name (cx-rcby, Lawrence 2026-10-08); a right-click shows the group's flat menu.
    let moreButton = OverflowButton.rowControl(label: GroupEditorStrings.more)
    /// The add button (+): a new workspace at the end of the group (cmuxterm-hq#1829,
    /// the Edge group header). Shows with the more button.
    let addButton = SidebarIconButton(plus: GroupEditorStrings.newWorkspace)
    /// A pinned group's Unpin button (#27700): shows with the + and more, left of them, as a pinned
    /// workspace row's does; the bar's pin is only a mark, and a click there folds the group. An
    /// unpinned group shows none (Leo 2026-10-21: "no empty pin symbol by default"); Pin Group stays in
    /// its menu and editor.
    let pinButton = SidebarIconButton.rowControl(icon: .browserToolbarUnpin, label: GroupEditorStrings.unpin)
    private var pinned = false
    var pinToggle: SidebarPinToggle? // the bar's pin as its own Unpin (`GroupHeaderRowView+PinToggle`)
    /// A remote group's machine mark (``SidebarGroup/machine``, ``SidebarHostGroupLook``).
    let machineMark = DecorativeImageView()
    /// A remote group's status dot, in the machine header's colors (`SectionHeaderRowView.tone`).
    let machineDot = CALayer()
    /// A remote group's status in words (``SidebarHostGroupLook/markAndWords``).
    private let machineWords = SidebarRowView.label(font: SidebarStyle.headerFont)
    private var machineTone: SectionHeaderRowView.StatusTone?
    private var machine: SidebarMachine?
    private var hostLook: SidebarHostGroupLook = .trailingMarkAndDot
    /// Archived in the sidebar document: the bar and its ink draw dimmed (`SidebarStyle.archivedAlpha`).
    private var archived = false
    private var hasIcon = false
    private var tint: GroupTint = .palette(.grey)
    /// How the background draws (`sidebar.groupHeader.background`); it always shows (``GroupBackground``).
    private var backgroundStyle: SidebarGroupBackgroundStyle = .auto
    private var collapsed = false
    private var chevronFrame: CGRect = .zero
    private var chevronIcon: IconName = .disclosureExpanded
    /// The header has shown a group since it was made or recycled: its first show takes the chevron's angle at once.
    private var configuredOnce = false
    var isDropTarget = false { didSet { if isDropTarget != oldValue { needsDisplay = true } } }
    /// Arrow keys stopped here (`SidebarListView+GroupKeys`): a focus ring, not a selection.
    var isKeyboardFocused = false { didSet { if isKeyboardFocused != oldValue { needsLayout = true; needsDisplay = true } } }
    /// The group editor is open for this group. Its trigger, the more button, stays shown and lit while it is open,
    /// though the pointer leaves for the editor (Leo 2026-10-26: "you keep it on when you click ... the popover"); the
    /// bar keeps its own fill, so only that button lights (Leo 2026-10-27: "Don't ever do that.").
    var isEditing = false {
        didSet {
            guard isEditing != oldValue else { return }
            moreButton.showsMenu = isEditing
            needsLayout = true
            needsDisplay = true
        }
    }
    /// Shows the group's full menu: VoiceOver's More Group Actions (a right-click shows the same menu).
    var onMore: (() -> Void)?
    /// Opens the group editor (name, color and actions): the more button and VoiceOver's Edit action.
    var onEdit: (() -> Void)?
    var onAdd: (() -> Void)?
    /// Unpins the group: the pin button of a pinned header (nil where the group has no pin, a machine's).
    var onUnpin: (() -> Void)?

    override var interactiveSubviews: [NSView] { [addButton, moreButton, pinButton] + (pinToggle.map { [$0.button] } ?? []) }
    override var hoverPaintedControls: [NSView] { [addButton, moreButton, pinButton] }

    required init(key: SidebarRowKey) {
        super.init(key: key)
        layer?.addSublayer(pill)
        rim.isHidden = true
        addSubview(rim)
        ReduceTransparency.shared.register(repainting: self)
        layer?.addSublayer(dot)
        layer?.addSublayer(machineDot)
        machineDot.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
        pill.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
        dot.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
        [glyph, name, count, pin, chevron, activitySlot, badge, machineMark, machineWords, addButton, moreButton, pinButton].forEach(addSubview)
        nameMarquee.install(over: name, in: self)
        // Hidden until a hover first shows them; from then on a hover sets their opacity only (`setHoverPainted`).
        [addButton, moreButton, pinButton].forEach { $0.isHidden = true }
        // The header's label says the name, the count and (through AXExpanded) the chevron.
        moreButton.onPress = { [weak self] in self?.onEdit?() }
        addButton.onPress = { [weak self] in self?.onAdd?() }
        pinButton.onPress = { [weak self] in self?.onUnpin?() }
        // The + and more show only on hover; VoiceOver reaches the editor and the menu here always.
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: GroupEditorStrings.editor) { [weak self] in
                self?.onEdit?()
                return self?.onEdit != nil
            },
            NSAccessibilityCustomAction(name: GroupEditorStrings.moreActions) { [weak self] in
                self?.onMore?()
                return self?.onMore != nil
            },
            NSAccessibilityCustomAction(name: GroupEditorStrings.newWorkspace) { [weak self] in
                guard let self, let onAdd = self.onAdd else { return false }
                onAdd()
                return true
            },
        ])
    }

    /// Tracks same-group pin transitions so the group's leading pin and name glide fluidly on pin/unpin.
    private var lastPinGroupID: GroupID?
    private var drawnShowsPin: Bool?
    private var exitingGroupPin = false
    private var groupPinAnimGeneration = 0

    override func prepareForReuse(key: SidebarRowKey) {
        super.prepareForReuse(key: key)
        lookTracking = nil // its end cancels it; the next paint arms one for the new group
        isDropTarget = false
        isKeyboardFocused = false
        isEditing = false
        collapsed = false
        configuredOnce = false
        resetGroupPinTransition()
        chevron.setOpen(true, animated: false)
        activityEnding = false
        activity.configure(.idle); activity.unreadOverlay = .none
        onMore = nil
        onEdit = nil
        onAdd = nil
        onUnpin = nil
    }

    /// Live drag-card preview: animates the lifted group header's leading pin icon in/out as the
    /// dragged group crosses the Pinned ↔ Unpinned hairline divider before release.
    func setDragPinPreview(pinned isPinned: Bool) {
        guard pinned != isPinned else { return }
        pinned = isPinned
        if isPinned {
            pin.image = NSImage.icon(.statePinned, size: SidebarStyle.pinGlyphSide, style: .solid)
        }
        needsLayout = true
        needsDisplay = true
        layoutSubtreeIfNeeded()
    }

    private func resetGroupPinTransition() {
        groupPinAnimGeneration &+= 1
        lastPinGroupID = nil
        drawnShowsPin = nil
        exitingGroupPin = false
        pinToggle?.place(over: .zero, enabled: false)
        SidebarPinMotion.reset(pins: [pin], followers: [name, glyph, machineMark])
    }

    /// Shows `group`. A collapsed header shows its loading spinner on the right; `details` turns
    /// on its member count, unread total and other states (all off by default).
    ///
    /// `status` is the header's roll-up over its whole subtree (``SidebarGroup/statusRollUp(collapsed:)``
    /// of the group and its subgroups); nil rolls up `group`'s own members.
    func configure(_ group: SidebarGroup, row: SidebarRow, details: GroupHeaderDetails = GroupHeaderDetails(),
                   status rollUp: StatusIndicatorState? = nil, busyAndUnread: Bool? = nil, busyUnreadMark: SidebarBusyUnreadMark? = nil, animated: Bool) {
        let content = Content(group, row: row, details: details, rollUp: rollUp, busyAndUnread: busyAndUnread, busyUnreadMark: busyUnreadMark)
        guard needsConfigure(content) else { return }
        if lastPinGroupID != group.id {
            resetGroupPinTransition()
            lastPinGroupID = group.id
        }
        tint = group.tint
        backgroundStyle = details.background
        name.stringValue = group.name
        pinned = group.isPinned
        archived = group.isArchived
        // A plain folder (`sidebar.groupHeader.background` Folders) leads with the folder glyph where the group has no
        // icon of its own and runs on no other machine (a remote group leads with that machine's mark).
        let showsFolder = details.background.leadsWithFolder && group.icon == nil && group.machine == nil
        hasIcon = group.icon != nil || showsFolder
        glyph.configure(icon: showsFolder ? Self.folderIcon : group.icon)
        hostLook = group.hostLook
        configureMachine(group.machine)
        if pinned {
            pin.image = NSImage.icon(.statePinned, size: SidebarStyle.pinGlyphSide, style: .solid)
        } else if drawnShowsPin == nil && !exitingGroupPin {
            pin.image = nil
        }
        collapsed = row.isCollapsed
        count.stringValue = details.memberCount && collapsed && row.childCount > 0 ? "\(row.childCount)" : ""
        chevronIcon = Self.disclosureIcon(collapsed: collapsed)
        // One right-pointing glyph turned a quarter turn when open: a user's fold turns it as the rows slide.
        chevron.setImage(NSImage.icon(.disclosureCollapsed, size: SidebarStyle.rowSymbolSide)) // the + ⋮ and Unpin's size (#49583)
        chevron.setOpen(!collapsed, animated: animated && configuredOnce)
        configuredOnce = true
        if content.status.isVisible {
            activityEnding = false
            activity.configure(content.status); activity.unreadOverlay = content.unreadOverlay
        } else if activity.state.isVisible {
            activityEnding = true
        }
        fadesNextActivity = animated
        badge.configure(content.unread > 0 ? .count(content.unread) : .none)
        setAccessibilityElement(true)
        setAccessibilityRole(.disclosureTriangle)
        setAccessibilityLabel(group.machine.map { "\(group.name), \(SectionHeaderRowView.statusWords($0.status))" }
            ?? "\(group.name), \(Strings.groupCount(row.childCount))")
        setAccessibilityIdentifier("cmux.sidebar.group.\(group.id.rawValue)")
        moreButton.setAccessibilityIdentifier("cmux.sidebar.group.\(group.id.rawValue).more")
        addButton.setAccessibilityIdentifier("cmux.sidebar.group.\(group.id.rawValue).add")
        pinButton.setAccessibilityIdentifier("cmux.sidebar.group.\(group.id.rawValue).unpin")
        setAccessibilityHelp(collapsed ? GroupEditorStrings.expand : GroupEditorStrings.collapse)
        setAccessibilityExpanded(!collapsed)
        needsLayout = true
        needsDisplay = true
    }

    /// The plain folder's glyph (`SidebarGroupBackgroundStyle.folder`): the icon pack's folder, on the rows' icon column.
    static let folderIcon = WorkspaceIcon.page(.folder)

    /// The disclosure convention of Finder and Edge (cx-fo2t): open points
    /// down, collapsed points right.
    private static func disclosureIcon(collapsed: Bool) -> IconName {
        collapsed ? .disclosureCollapsed : .disclosureExpanded
    }

    /// A state fill on the bar (hover, drop); the bar itself always shows. The open editor lights its more button only.
    override var debugArchived: Bool { archived }
    override var debugFill: Bool { super.debugFill || isHovered || isDropTarget }
    override var debugDisclosure: (icon: String, frame: CGRect, shown: Bool)? { (chevronIcon.rawValue, chevron.frame, !chevron.isHidden) }

    override var titleFrame: NSRect { name.frame }
    /// The unread state the header's badge shows (nested-groups tests: a folded parent's roll-up).
    var debugBadge: UnreadState { badge.state }
    /// Whether the header shows a loading or activity mark.
    var debugActivityVisible: Bool { activity.state.isVisible }
    /// What the header draws that its labels don't say: the tint, the pin, the icon, the machine's look and the status
    /// mark it keeps (`GroupHeaderTickTests`: a header configured again shows what a fresh one shows).
    var debugDrawn: String {
        "tint \(tint) | pinned \(pinned) | icon \(hasIcon) chip \(glyph.showsChip) | look \(hostLook)"
            + " | machine \(machine?.name ?? "-") \(machineTone.map { "\($0)" } ?? "-")"
            + " | status \(activityEnding ? StatusIndicatorState.idle : activity.state) | style \(backgroundStyle)"
    }
    /// The header's status mark's frame, in the header's coordinates (`SidebarStatusGlyphParityTests`).
    var debugActivityFrame: CGRect { activitySlot.convert(activity.frame, to: self) }
    /// Whether the header's mark ignores the scale setting, as the rows' badges do (`SidebarStatusGlyphParityTests`).
    var debugActivityIgnoresScale: Bool { activity.ignoresScaleSetting }
    /// The member count a collapsed header shows, nil when it shows none.
    var countText: String? { count.isHidden || count.stringValue.isEmpty ? nil : count.stringValue }
    /// The count's label, laid out (`SidebarGroupChromeLookTests`).
    var countLabel: ChromeLabel { count }
    /// The one ink every glyph on the header takes.
    var ink: NSColor? { name.textColor }
    /// The group chip (`GroupLabelBandTests`): a click here opens the editor.
    var labelFrame: NSRect { pill.frame }
    /// The header's leading mark the members' rail lines up with: the bar, or the quiet styles' dot.
    var leadingMarkFrame: NSRect { pill.isHidden ? dot.frame : pill.frame }
    /// The width the name needs to draw whole (`GroupLabelBandTests`).
    var titleIntrinsicWidth: CGFloat { Self.drawnWidth(name) }
    /// The width a header label needs to draw its text whole: its text in the font it draws in,
    /// plus the cell's text inset on both sides. The label's bare measured width is short of it
    /// (a live capture cut "Frontend" to "Fronte…" and clipped the count's digit).
    private static func drawnWidth(_ label: ChromeLabel) -> CGFloat {
        let font = label.font ?? SidebarStyle.headerFont
        let text = ceil((label.stringValue as NSString).size(withAttributes: [.font: font]).width)
        return max(ceil(label.intrinsicContentSize.width), text + 2 * Metrics.space2)
    }
    /// The group's name and icon: the editor opened by Return or Rename lines up under it (a
    /// plain click here only collapses or expands, as on the rest of the bar).
    var nameHitFrame: NSRect {
        let start = hasIcon ? glyph.frame.minX : name.frame.minX
        return NSRect(x: start - Metrics.space2, y: 0, width: name.frame.maxX - start + 2 * Metrics.space2, height: bounds.height)
    }
    override var titleFont: NSFont { name.font ?? SidebarStyle.headerFont }
    /// The label draws its text its padding (the alignment inset) in from its frame, the first
    /// baseline `firstBaselineOffsetFromTop` below its top.
    override var titlePenOrigin: NSValue? {
        NSValue(point: NSPoint(x: name.frame.minX + name.alignmentRectInsets.left, y: name.frame.minY + name.firstBaselineOffsetFromTop))
    }
    override var titleInk: NSColor? { name.textColor }
    /// The editor ends before the unread badge and the chevron, which stay where they are.
    override var titleEditMaxX: CGFloat { (badge.isHidden ? chevronFrame.minX : badge.frame.minX) - Metrics.space2 }
    private var renaming = false
    override func setTitleHidden(_ hidden: Bool) {
        renaming = hidden
        name.isHidden = hidden
        needsLayout = true
    }

    /// The Debug Settings look (`sidebar.groupHeader`, cx-7yywz), the group palette (`sidebar.groupPalette`, and the
    /// Wallpaper palette's color) and line
    /// layout (its joined corner, `sidebar.groupLineLayout`); a change lays the header out and paints it again.
    private var look: (style: SidebarGroupHeaderStyle, palette: GroupPalette) {
        let read = {
            // The Wallpaper palette's color too: a new desktop picture repaints the header (`DesignSettings.groupWallpaperTint`).
            _ = (SidebarStyle.groupLineLayout, SidebarGroupGlass.tunable.value, DesignSettings.shared.groupWallpaperTint)
            return (SidebarGroupHeaderStyle.tunable.value, DesignSettings.shared.sidebarSections.groupPalette)
        }
        if let lookTracking, !lookTracking.registration.isEnded { return read() }
        let (look, registration) = CancellableTracking.track(read) { [weak self] in
            Task { @MainActor [weak self] in
                self?.needsLayout = true
                self?.needsDisplay = true
            }
        }
        lookTracking = registration.held
        return look
    }

    private var lookTracking: CancellableTracking.Held? // the one registration of the look; ends with the header or its reuse

    override func updateLayer() {
        performWithTheme {
            // Every paint below sets the name's ink; the marquee takes it, inside the theme's scope.
            defer { nameMarquee.syncInk(from: name) }
            // The solid bar in the group's color (Lawrence 2026-10-11); hover
            // and a drop take tonal steps over it (the open editor lights its more button only).
            let tokens = themeTokens
            let look = look
            // Every group draws a visible bar (Lawrence 2026-11-05), a group nobody colored too. Glass (Leo 2026-11-05,
            // `sidebar.groupGlass`) where `sidebar.groupHeader.background` asks for it, else the solid band. Sections, the
            // one opt-out (Leo 2026-11-05), draws a plain heading.
            if !backgroundStyle.drawsBackground {
                rim.isHidden = true
                if backgroundStyle == .chip { return paintChip(tokens, look) }
                return paintSection(tokens, folder: backgroundStyle != .sections, look: look)
            }
            if look.style != .band {
                rim.isHidden = true
                return paintQuiet(tokens, look)
            }
            let glass = SidebarGroupGlass.tunable.value
            if backgroundStyle.drawsGlass(appLooksGlassy: glass != .solid) {
                return paintGlass(tokens, look, glass == .solid ? .vivid : glass)
            }
            rim.isHidden = true
            let background = groupBackground(.band, tokens, look, glass: false)
            // One ink for every glyph on the bar (cx-qno.22): name, icon, pin,
            // chevron, + and more, chosen once on the bar's color; it holds
            // text contrast on every state above and the buttons' fills.
            let ink = background.ink.nsColor.withAlphaComponent(archived ? SidebarStyle.archivedAlpha : 1)
            name.textColor = ink
            count.textColor = ink // the name's ink on the fill, smaller: one ink per fill (Leo 2026-10-27)
            glyph.symbolInk = ink
            pin.contentTintColor = ink
            chevron.contentTintColor = ink
            pinToggle?.button.tintOverride = ink
            moreButton.tintOverride = ink
            addButton.tintOverride = ink
            pinButton.tintOverride = ink
            paintMachine(ink: ink)
            // The bar carries the group's color: no dot over it (cx-rcby).
            dot.isHidden = true
            paintBackground(background, tokens)
            paintFill(nil)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pill.opacity = archived ? Float(SidebarStyle.archivedAlpha) : 1 // dimmed with no fade (archiving-DESIGN.md)
            layer?.borderColor = Palette.focusRing.cgColor
            layer?.borderWidth = isKeyboardFocused ? Metrics.dividerThickness * 1.5 : 0
            layer?.cornerRadius = SidebarStyle.rowCornerRadius
            CATransaction.commit()
        }
    }

    /// The band as tinted glass (Leo 2026-11-05: "Why is it just one solid opaque block? Why does it not have any sort
    /// of rim at all?"): the shared `group` surface role (`SurfaceRole.group`), its veil over the sidebar's own glass
    /// tinted by the group's color raised in chroma (`GroupTint.glassRGB`, `sidebar.groupGlass` sets how much), and its
    /// specular rim (`GlassRimView`). The name is the theme's ink, held readable over the pane. Under Reduce
    /// Transparency the role's opaque fallback: the same pane composited over the sidebar's opaque background, a hairline.
    /// Hover and a drop step over the pane, as on the solid bar.
    private func paintGlass(_ tokens: ThemeTokens, _ look: (style: SidebarGroupHeaderStyle, palette: GroupPalette), _ glass: SidebarGroupGlass) {
        let opaque = ReduceTransparency.shared.isEnabled
        let role = FloatingGlassStyle.group.look(isDark: tokens.isDark)
        var steps: [ThemeRGB] = []
        if isHovered { steps.append(tokens.hoverFill) }
        if isDropTarget { steps.append(tokens.pressedFill) }
        // Leo's pane, held visible (Lawrence 2026-11-05), the one paint its members' line takes too.
        let paint = GroupGlassPaint(tint: tint, palette: look.palette, glass: glass, tokens: tokens, steps: steps, opaque: opaque)
        let fill = paint.fill
        let ink = paint.ink.nsColor.withAlphaComponent(archived ? SidebarStyle.archivedAlpha : 1)
        name.textColor = ink
        count.textColor = ink
        glyph.symbolInk = ink
        pin.contentTintColor = ink
        chevron.contentTintColor = ink
        moreButton.tintOverride = ink
        addButton.tintOverride = ink
        pinButton.tintOverride = ink
        paintMachine(ink: ink)
        dot.isHidden = true
        ChromeHover.paint(pill, fill.nsColor, animated: fadesNextFill)
        paintFill(nil)
        rim.look = role
        rim.isHidden = opaque
        rim.alphaValue = archived ? SidebarStyle.archivedAlpha : 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pill.borderWidth = opaque ? Metrics.lineWidth(1) : 0
        pill.borderColor = tokens.separator.nsColor.cgColor
        pill.opacity = archived ? Float(SidebarStyle.archivedAlpha) : 1
        layer?.borderColor = Palette.focusRing.cgColor
        layer?.borderWidth = isKeyboardFocused ? Metrics.dividerThickness * 1.5 : 0
        layer?.cornerRadius = SidebarStyle.rowCornerRadius
        CATransaction.commit()
    }

    /// `sidebar.groupHeader.background` Sections (Leo 2026-11-05, of chat apps' sidebars: "they have these sections ...
    /// maybe we can also have an option to have that"): a plain section heading, the name and every glyph in the
    /// theme's quiet ink, no fill, no rim and no dot (its members draw no line, `GroupLineView`). Hover and a drop take
    /// the row's own fill, as a workspace row's do; the open editor lights its more button only.
    ///
    /// `folder` (David Beyer 2026-11-20, "groups as plain folders"): the same plain row, its name in
    /// the theme's primary ink as a workspace title's, and its folder glyph in the quiet ink, or in the group's color
    /// where it has one, held readable on the sidebar: the color stays the group's mark with no band to carry it.
    private func paintSection(_ tokens: ThemeTokens, folder: Bool = false,
                              look: (style: SidebarGroupHeaderStyle, palette: GroupPalette)? = nil) {
        let alpha: CGFloat = archived ? SidebarStyle.archivedAlpha : 1
        let quiet = tokens.textSecondary.nsColor.withAlphaComponent(alpha)
        // Text in the sidebar's three inks (`SidebarStyle.TextInk`): a folder's name as a workspace title's, a
        // section's in the secondary, the count in the tertiary; an archived name drops to the tertiary.
        name.textColor = SidebarStyle.nameInk(folder ? .title : .secondary, archived: archived)
        count.textColor = SidebarStyle.TextInk.tertiary.color
        if folder, !tint.isNone, let look {
            let line = tint.lineRGB(palette: look.palette).withAlpha(1)
            glyph.symbolInk = ThemeTokens.readable(line, over: tokens.sidebarBackground.withAlpha(1), minimum: ThemeTokens.minimumMarkContrast)
                .nsColor.withAlphaComponent(alpha)
        } else {
            glyph.symbolInk = quiet
        }
        pin.contentTintColor = quiet
        chevron.contentTintColor = quiet
        moreButton.tintOverride = quiet
        addButton.tintOverride = quiet
        pinButton.tintOverride = quiet
        paintMachine(ink: quiet, words: SidebarStyle.TextInk.tertiary.color)
        ChromeHover.paint(pill, nil, animated: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.isHidden = true
        pill.borderWidth = 0
        layer?.borderColor = tokens.focusRing.nsColor.cgColor
        layer?.borderWidth = isKeyboardFocused ? Metrics.dividerThickness * 1.5 : 0
        layer?.cornerRadius = SidebarStyle.rowCornerRadius
        CATransaction.commit()
        // A workspace row's fills (`WorkspaceRowView+Rendering`): the selection fill under a drop, the hover fill only
        // where hover fills are on.
        paintFill(isDropTarget ? Palette.selectionFill : isHovered && DesignSettings.shared.showsHoverFills ? Palette.hoverFill : nil)
    }

    /// `sidebar.groupHeader.background` Chips (Leo 2026-11-22, of Chromium's tab groups: "a colored group
    /// chip/border/rail around member tabs with NO indent"): the name, its icon and its pin sit on a slim chip in the
    /// group's color, the solid band's fill and ink (`GroupBackground`, so a group with no color draws a neutral chip
    /// and every ink holds its contrast on the chip); the chevron, the count, the + and more sit on the sidebar in the
    /// quiet ink. A hover steps the chip's fill; a drop takes the row's selection fill. The chip starts at the header's
    /// left edge, its members' own (`SidebarListView.frame(for:)`), and ends after the name (`layout`).
    private func paintChip(_ tokens: ThemeTokens, _ look: (style: SidebarGroupHeaderStyle, palette: GroupPalette)) {
        let alpha: CGFloat = archived ? SidebarStyle.archivedAlpha : 1
        let quiet = tokens.textSecondary.nsColor.withAlphaComponent(alpha)
        let background = groupBackground(.band, tokens, look, glass: false)
        let ink = background.ink.nsColor.withAlphaComponent(alpha)
        name.textColor = ink
        glyph.symbolInk = ink
        pin.contentTintColor = ink
        count.textColor = SidebarStyle.TextInk.tertiary.color // the count off the chip, in the sidebar's tertiary ink
        chevron.contentTintColor = quiet
        moreButton.tintOverride = quiet
        addButton.tintOverride = quiet
        pinButton.tintOverride = quiet
        paintMachine(ink: quiet)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.isHidden = true
        pill.opacity = archived ? Float(SidebarStyle.archivedAlpha) : 1
        layer?.borderColor = tokens.focusRing.nsColor.cgColor
        layer?.borderWidth = isKeyboardFocused ? Metrics.dividerThickness * 1.5 : 0
        layer?.cornerRadius = SidebarStyle.rowCornerRadius
        CATransaction.commit()
        paintBackground(background, tokens)
        paintFill(isDropTarget ? Palette.selectionFill : nil)
    }

    /// The quieter headers (cx-7yywz): the name in primary ink (`tinted`: in the group's color) with
    /// the group's color as the dot where its line starts; `wash` adds a faint tint behind the name.
    /// Hover and a drop take the row's own fill; the open editor lights its more button only.
    private func paintQuiet(_ tokens: ThemeTokens, _ look: (style: SidebarGroupHeaderStyle, palette: GroupPalette)) {
        let line = tint.lineRGB(palette: look.palette)
        // Every look keeps a visible background (Lawrence 2026-11-05): a faint wash of the group's color, neutral
        // for a group with no color; the name reads on it.
        let background = groupBackground(.wash, tokens, look)
        let ink = (look.style == .tinted
            ? ThemeTokens.readable(line.withAlpha(1), over: background.shown, minimum: ThemeTokens.minimumTextContrast)
            : background.ink).nsColor.withAlphaComponent(archived ? SidebarStyle.archivedAlpha : 1)
        name.textColor = ink
        count.textColor = ink
        glyph.symbolInk = ink
        let quiet = tokens.textSecondary.nsColor
        pin.contentTintColor = quiet
        chevron.contentTintColor = quiet
        moreButton.tintOverride = quiet
        addButton.tintOverride = quiet
        pinButton.tintOverride = quiet
        paintMachine(ink: quiet, words: SidebarStyle.TextInk.tertiary.color)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.isHidden = tint.isNone
        dot.backgroundColor = line.nsColor.cgColor
        pill.opacity = archived ? Float(SidebarStyle.archivedAlpha) : 1
        dot.opacity = pill.opacity
        layer?.borderColor = tokens.focusRing.nsColor.cgColor
        layer?.borderWidth = isKeyboardFocused ? Metrics.dividerThickness * 1.5 : 0
        layer?.cornerRadius = SidebarStyle.rowCornerRadius
        CATransaction.commit()
        // The wash covers the row, so its states step over the wash, as the band's do.
        paintBackground(background, tokens)
        paintFill(nil)
    }

    /// The header's background in `look`. The quieter looks (`wash`, `line`, `tinted`) stay a solid wash unless
    /// `sidebar.groupHeader.background` is Glass: Leo's glass (#36225) is the band's.
    private func groupBackground(_ strength: GroupBackground.Strength, _ tokens: ThemeTokens,
                                 _ look: (style: SidebarGroupHeaderStyle, palette: GroupPalette), glass: Bool? = nil) -> GroupBackground {
        GroupBackground(tint: tint, strength: strength, glass: glass ?? (backgroundStyle == .glass),
                        palette: look.palette, wallpaper: DesignSettings.shared.groupWallpaperTint, tokens: tokens)
    }

    /// Paints `background` on the bar, with its hover and drop steps over it and glass's rim.
    private func paintBackground(_ background: GroupBackground, _ tokens: ThemeTokens) {
        var steps: [ThemeRGB] = []
        if isHovered { steps.append(tokens.hoverFill) }
        if isDropTarget { steps.append(tokens.pressedFill) }
        ChromeHover.paint(pill, background.painted(over: steps).nsColor, animated: fadesNextFill)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pill.borderColor = background.rim?.nsColor.cgColor
        pill.borderWidth = background.rim == nil ? 0 : Metrics.lineWidth(Metrics.dividerThickness)
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        activity.dotDiameter = SidebarStyle.statusDotSize // a roll-up's dot, as every row's (Lawrence msg 19696)
        let b = layoutBounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { (fadesNextHover, fadesNextActivity) = (false, false); CATransaction.commit() }

        // One full-width rounded bar (the Chrome tab group header) whose
        // radius, padding, type and glyphs scale with the row height
        // (the sidebar density: compact 24, comfortable 32 pt).
        // The bar fills the row (as tall as a workspace row); the type and glyphs keep their scale.
        // Type and glyphs follow a one-line row: an Expanded header is two lines tall, its name is not bigger.
        let barHeight = SidebarStyle.groupHeaderContentHeight(rowHeight: min(b.height, SidebarLayoutMetrics.standard.rowHeight))
        let columns = SidebarStyle.columns(rowWidth: b.width)
        // The name starts where ungrouped rows start (`SidebarStyle.contentInset`): an icon
        // on their icon column with the name on their text column, or the name alone on it.
        let lead = columns.lead
        name.isHidden = renaming
        name.font = SidebarStyle.groupHeaderFont(barHeight: barHeight)
        count.font = SidebarStyle.groupHeaderCountFont(name: name.font ?? SidebarStyle.headerFont)
        // The chevron takes a trailing control's size (cx-fo2t), centered
        // on the trailing column every row's dot and spinner share (SidebarStyle+TrailingColumn).
        let chevronSide = min(b.height, SidebarStyle.trailingSlotSide)
        chevronFrame = SidebarStyle.trailingColumnFrame(rowWidth: b.width, centerY: b.height / 2, side: chevronSide)
        chevron.frame = chevronFrame
        let control = SidebarStyle.controlSize
        // The more button sits left of the chevron.
        moreButton.frame = columns.trailingFrame(index: 1, centerY: b.midY, side: control)
        // Lawrence 2026-10-11: the + and more show only on hover, keyboard
        // focus or while the editor is open. Cleared by paint (HOVER COMMIT 2: a
        // crossing changes no view tree): a clear one takes no click (a click
        // there collapses the group), leaves the accessibility tree (VoiceOver
        // uses the header's custom actions) and shows no tooltip. Lawrence
        // 2026-10-20: no empty slots; the trailing items close up, so the
        // spinner sits by the chevron at rest and moves aside for the buttons.
        let showsActions = (isHovered || isKeyboardFocused || isEditing) && !renaming
        // A loading spinner takes the column back when the hover ends: the controls clear at once, so it never draws
        // beside them as they fade (Leo 2026-10-28: "just don't show the spinner" while hovering).
        let loading = activity.showsGlyph && !activityEnding && !renaming
        let onColumn = loading && !showsActions
        // Lawrence 2026-10-19 (u2397): a hover fades them in and out (opacity
        // only); focus, the editor and Reduce Motion show them at once.
        let fades = fadesNextHover && !onColumn
        setHoverPainted(moreButton, showsActions, fades: fades, token: .hoverReveal)
        moreButton.setAccessibilityElement(showsActions)
        addButton.frame = columns.trailingFrame(index: 2, centerY: b.midY, side: control)
        // An empty group offers its + too (user 17912, "empty workspace needs plus button"): New Workspace in Group
        // keeps a new group the editor would drop when it closes (`SidebarGroupFlow.performEditorItem`).
        let offersAdd = onAdd != nil
        setHoverPainted(addButton, offersAdd && showsActions, fades: fades, token: .hoverReveal)
        addButton.setAccessibilityElement(offersAdd && showsActions)
        // A pinned group's Unpin sits left of the + (of the more when there is no +).
        let offersUnpin = pinned && onUnpin != nil
        pinButton.frame = columns.trailingFrame(index: offersAdd ? 3 : 2, centerY: b.midY, side: control)
        setHoverPainted(pinButton, offersUnpin && showsActions, fades: fades, token: .hoverReveal)
        pinButton.setAccessibilityElement(offersUnpin && showsActions)
        // Lawrence 2026-10-20: at rest a loading spinner takes the chevron's place, on the trailing
        // column every row's dot and spinner share (a296). Leo 2026-10-28: "If you're hovering over a
        // workspace or whatever, just don't show the spinner": a hover hides it at once and brings the
        // chevron back on the column, with the + and more left of it; never the spinner beside them.
        setHoverShown(chevron, !onColumn, fades: !onColumn && (fades || fadesNextActivity), token: .hoverReveal)
        let leadingAction = offersUnpin ? pinButton.frame : offersAdd ? addButton.frame : moreButton.frame
        var trailing = columns.trailingEdge(before: showsActions ? leadingAction : chevronFrame)
        trailing = layoutMachineTrailing(trailing, height: b.height, showsActions: showsActions)
        if badge.state.isUnread {
            badge.isHidden = false
            badge.alphaValue = 1 // `clearMarksMeetingIcons` below clears it again while it meets a control
            // A dot is round, the status dot's diameter; a count is the badge's height.
            let w = badge.preferredWidth, h = badge.state == .dot ? SidebarStyle.statusDotSize : SidebarStyle.badgeHeight
            badge.frame = columns.trailingFrame(before: trailing, centerY: b.midY, size: CGSize(width: w, height: h))
            trailing = columns.trailingEdge(before: badge.frame)
        } else {
            badge.isHidden = true
        }
        // The spinner fades and its slot collapses as loading stops (grows as it starts): the
        // items around it close up with no hole (`setHoverSlotShown`, instant under Reduce Motion).
        // The mark's box is a workspace row's for the same state (`SidebarStyle.statusMarkSide(for:)`): the warning's
        // 14 pt, the spinner's status glyph size, on the column every row's mark centers on.
        let markSide = SidebarStyle.statusMarkSide(for: activity.state)
        let slotFrame = SidebarStyle.trailingColumnFrame(rowWidth: b.width, centerY: b.height / 2, side: markSide)
        setHoverSlotShown(activitySlot, onColumn, frame: slotFrame, fades: (fadesNextActivity || fades) && !showsActions) { [weak self] in
            guard let self, self.activityEnding else { return }
            self.activityEnding = false
            self.activity.configure(.idle); self.activity.unreadOverlay = .none
        }
        // A pinned group's icon is a pinned workspace row's size, the optical glyph square, in either look, so the two
        // kinds of pinned row draw their icons at one size on one center line (#42431).
        let glyphBox = pinned ? SidebarStyle.rowGlyphOpticalSide : SidebarStyle.iconColumnBox
        let glyphSide = min(glyphBox, barHeight)
        glyph.isHidden = !hasIcon || leadsWithMachineMark
        // A pinned group's pin leads the bar, its ink centered on the rows' icon column, and its icon and name take the
        // one text column after it, as a pinned workspace row's do (Lawrence 2026-10-28, "home and pinned are not
        // aligned"; Leo 2026-10-28, "the alignment").
        let pinSide = SidebarStyle.pinGlyphSide // Home's glyph square, as a pinned workspace row's pin (#38061)
        // A pinned group keeps its pin, and its own icon (or a machine mark) takes the next column, as a pinned workspace
        // row's does (`SidebarPinnedRowLeading.pinThenIcon`, #42431, #63247). The Debug `ownIcon` look draws it in the pin's place.
        let showsPin = pinned && (!(hasIcon || leadsWithMachineMark) || !SidebarStyle.pinnedRowLeadsWithOwnIcon)
        let previousShowsPin = drawnShowsPin
        drawnShowsPin = showsPin
        let animateGroupPin = previousShowsPin != nil && previousShowsPin != showsPin && Motion.sidebar.animatesMovement(in: window)
        if !animateGroupPin {
            if exitingGroupPin && showsPin {
                groupPinAnimGeneration &+= 1
                exitingGroupPin = false
                SidebarPinMotion.reset(pins: [pin], followers: [name, glyph, machineMark], restOpacity: Float(pinToggle?.markAlpha ?? 1))
            }
            if !exitingGroupPin {
                pin.isHidden = !showsPin
                if !showsPin { pin.image = nil }
            }
        }
        // `configure` sets the image; a density or type scale change since then moves `pinGlyphSide`.
        if showsPin, pin.image?.size.width != pinSide { pin.image = NSImage.icon(.statePinned, size: pinSide, style: .solid) }
        let pinInk = pin.image.flatMap { SidebarGlyphInk.shared.box(of: $0, glyph: SidebarItemRowView.pinGlyph) }
        let scale = window?.backingScaleFactor ?? 2
        // The pin draws as a pinned workspace row's does (`SidebarStyle.rowGlyphOptics`): its ink sized to the rows' one
        // optical square, centered in that square from the icon column's edge, on the line Home's house and the pinned
        // rows' pins share. The column's own middle sits 1 to 2 pt right of it: the tuned glyph size is under the
        // column's width.
        if let image = pin.image, let pinInk,
           let frame = SidebarStyle.rowGlyphOptics.frame(imageSize: image.size, ink: pinInk, leading: lead, centerY: b.height / 2,
                                                         flipped: isFlipped, scale: scale) {
            pin.frame = frame
        } else {
            let pinX = SidebarStyle.iconColumnCenterX(leading: lead) - (pinInk?.midX ?? pinSide / 2)
            pin.frame = NSRect(x: (pinX * scale).rounded() / scale, y: (b.height - pinSide) / 2, width: pinSide, height: pinSide)
        }
        if !(showsPin && !renaming) && (exitingGroupPin || (animateGroupPin && !showsPin)) {
            pinToggle?.button.isHidden = true
        } else {
            layoutPinToggle(shows: showsPin && !renaming)
        }
        // After a pin, the header's own icon and name move one icon column in, as a pinned row's do.
        let inner = showsPin ? SidebarStyle.columns(rowWidth: b.width, leadingOffset: columns.text - columns.lead) : columns
        glyph.frame = NSRect(x: inner.lead, y: (b.height - glyphSide) / 2, width: glyphSide, height: glyphSide)
        // A remote group's machine mark leads in the icon's place, on the same icon column (its image centers in the box).
        if leadsWithMachineMark {
            machineMark.frame = glyph.frame
        }
        // The label's frame sits its text inset left of the column, as a workspace title's does.
        let nx = inner.text(hasLeadingMark: hasIcon || leadsWithMachineMark) - SidebarStyle.labelCellPadding
        var countWidth = count.stringValue.isEmpty || renaming ? 0 : Self.drawnWidth(count)
        // A sidebar too narrow for the count drops it rather than drawing it over the trailing controls.
        if nx + countWidth + Metrics.space2 > trailing { countWidth = 0 }
        let nh = ceil(name.intrinsicContentSize.height)
        count.isHidden = countWidth == 0
        if countWidth > 0 {
            count.frame = columns.trailingFrame(before: trailing, centerY: b.midY, size: CGSize(width: countWidth, height: nh))
            count.frame.origin.y = SidebarStyle.textY(count, centerY: b.midY)
            trailing = count.frame.minX - LayoutGrid.base
        }
        let nameWidth = min(titleIntrinsicWidth, max(0, trailing - nx))
        name.frame = NSRect(x: nx, y: SidebarStyle.textY(name, centerY: b.midY), width: nameWidth, height: nh)
        if animateGroupPin {
            groupPinAnimGeneration &+= 1
            let generation = groupPinAnimGeneration
            let columnShift = columns.text - columns.lead
            let followers: [NSView] = [name, glyph, machineMark]
            if showsPin {
                exitingGroupPin = false
                pin.isHidden = false
                let targetOpacity = Float(pinToggle?.markAlpha ?? 1)
                SidebarPinMotion.enterPin(pin, targetOpacity: targetOpacity)
                SidebarPinMotion.slideFollowers(followers, fromDeltaX: -columnShift, entering: true)
            } else {
                exitingGroupPin = true
                pin.isHidden = false
                SidebarPinMotion.exitPin(pin) { [weak self] in
                    guard let self, self.groupPinAnimGeneration == generation else { return }
                    self.exitingGroupPin = false
                    self.pin.isHidden = true
                    if !self.pinned { self.pin.image = nil }
                    SidebarPinMotion.reset(pins: [self.pin], followers: [])
                }
                SidebarPinMotion.slideFollowers(followers, fromDeltaX: columnShift, entering: false)
            }
        }
        // Every look draws its background (Lawrence 2026-11-05: groups always have a visible background).
        pill.isHidden = false
        // The cx-rcby chip: one full-width rounded bar, the row's full height like a workspace row's fill.
        // Chips: the bar shrinks to a chip from the header's left edge (the rail's) to just after the name.
        if backgroundStyle == .chip, !renaming {
            pill.frame = CGRect(x: b.minX, y: b.minY, width: min(b.width, max(0, name.frame.maxX + Metrics.space2 - b.minX)), height: b.height)
        } else {
            pill.frame = b
        }
        rim.frame = b
        rim.cornerRadius = SidebarStyle.rowCornerRadius
        pill.cornerRadius = SidebarStyle.rowCornerRadius // one radius with the pinned and workspace rows
        pill.cornerCurve = Metrics.tabCornerCurve // and one curve with the tabs
        pill.maskedCorners = SidebarGroupLine.barCorners(open: !collapsed, flipped: pill.contentsAreFlipped()) // joined: an L
        // The quiet styles' dot sits where the members' line starts (`SidebarStyle.groupRailOffset`).
        let dotSide = SidebarStyle.groupDotSize
        dot.frame = CGRect(x: SidebarStyle.groupRailOffset(), y: (b.height - dotSide) / 2, width: dotSide, height: dotSide)
        dot.cornerRadius = dotSide / 2
        // No two icons share a box (Leo 2026-11-22: "overlapping icons"): the unread count clears while it
        // meets the chevron or a hover control, at any width.
        clearMarksMeetingIcons(keep: [chevron, moreButton, addButton, pinButton], marks: [badge], fades: false)
        // The fade runs after the last leading mark shown (a trailing machine mark is not one).
        let leadingMarks: [NSView] = [glyph, pin] + (leadsWithMachineMark ? [machineMark] : [])
        let fadeStart = leadingMarks.filter { !$0.isHidden && $0.frame.width > 0 && $0.frame.maxX <= name.frame.minX }
            .map(\.frame.maxX).max()
        nameMarquee.sync(to: name, fadeStart: fadeStart ?? lead)
        // The members' line starts under this bar: one layer per group
        // under the rows (SidebarListView+GroupLines, cx-qno.17).
        needsDisplay = true
    }

    override func hoverChanged() {
        super.hoverChanged()
        // The fill still shows at once on entry; the + and more fade both ways (u2397).
        fadesNextHover = true
        // A clipped name scrolls, as a workspace title does; not for rows passing under a still pointer in a scroll.
        let list = superview as? SidebarListView
        let scrolling = list?.hoverFollowsScroll == true || list?.suppressHoverEffects == true
        nameMarquee.hoverChanged(isHovered && !renaming && !scrolling)
        needsLayout = true
    }
}

// MARK: - Remote group (user 2026-10-31, Chief msg 19277: "it needs to look like a group in the sidebar")

extension GroupHeaderRowView {
    /// The remote group's machine mark leads the name, in the icon's place (``SidebarHostGroupLook/leadingMark``).
    var leadsWithMachineMark: Bool { machineIsShown && hostLook == .leadingMark }
    private var machineIsShown: Bool { !machineMark.isHidden || !machineDot.isHidden || !machineWords.isHidden }

    /// Whether this header is a remote group's (tests, the gallery).
    var showsMachine: Bool { machineIsShown }
    /// The status the remote group's dot shows (tests).
    var debugMachineTone: SectionHeaderRowView.StatusTone? { machineDot.isHidden ? nil : machineTone }

    /// The machine mark's side: a status mark's in the trailing column, as every row's trailing marks; the leading
    /// glyph's in the icon column.
    func machineMarkSide(_ look: SidebarHostGroupLook) -> CGFloat {
        look == .leadingMark ? SidebarStyle.leadingGlyphSide : SidebarStyle.statusGlyphSize
    }

    /// The machine's emoji or symbol, else its kind's glyph (a Cloud machine, another computer), `side` square.
    fileprivate static func machineImage(_ mark: SidebarMachineMark, side: CGFloat) -> NSImage {
        if let emoji = mark.emoji { return SidebarItemRowView.emojiImage(emoji, side: side) }
        return mark.symbol.map { NSImage.icon(symbol: $0, size: side) } ?? NSImage.icon(mark.kindIcon, size: side)
    }

    fileprivate func configureMachine(_ machine: SidebarMachine?) {
        guard let machine else {
            self.machine = nil
            machineTone = nil
            machineMark.isHidden = true
            machineDot.isHidden = true
            machineWords.isHidden = true
            return
        }
        self.machine = machine
        // A link down for less than the grace draws as connected (`SectionHeaderRowView.drawn`); the tooltip says the truth.
        let tone = SectionHeaderRowView.tone(SectionHeaderRowView.drawn(machine), hostGroup: true)
        machineTone = tone
        let look = hostLook
        // The machine's own icon at a status mark's size, the size of every row's trailing mark: drawn at the leading
        // glyph's side it read larger than the rows' under it (Leo 2026-11-02: "the sizes of the icons for groups and
        // workspaces aren't the same size anymore they should be"). Leading, it takes the icon column's glyph size, as a
        // group's own icon does.
        machineMark.image = Self.machineImage(SidebarMachineMark(machine), side: machineMarkSide(look))
        machineMark.isHidden = look == .dotOnly
        // The quiet look keeps the dot for a machine that needs the person (or is on its way).
        let quiet = look == .markQuietWhenConnected && (tone == .success || tone == nil)
        machineDot.isHidden = tone == nil || look == .markAndWords || quiet
        machineWords.stringValue = SectionHeaderRowView.statusWords(SectionHeaderRowView.drawn(machine).status)
        machineWords.isHidden = look != .markAndWords
        machineMark.setAccessibilityElement(false)
        let tipWords = SectionHeaderRowView.statusWords(SectionHeaderRowView.drawn(machine).status)
        themedToolTip = machine.detail.map { "\(tipWords): \($0)" } ?? tipWords
    }

    // theme-scoped: called only inside performWithTheme
    fileprivate func paintMachine(ink: NSColor, words: NSColor? = nil) {
        machineMark.contentTintColor = ink
        machineWords.textColor = words ?? ink
        let color: NSColor? = switch machineTone {
        case .success: Palette.success
        case .attention: Palette.attention
        case .danger: Palette.danger
        case .quiet, .working, nil: ink.withAlphaComponent(0.55)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        machineDot.backgroundColor = color?.cgColor
        // A ring in the bar's ink keeps the dot apart from any bar color (green on green, red on red).
        machineDot.borderColor = ink.withAlphaComponent(0.35).cgColor
        machineDot.borderWidth = 1
        CATransaction.commit()
    }

    /// Lays out the trailing machine mark, words and dot right to left from `trailing`, before the badge and
    /// the name; returns the x left of them. They stay while the + and more show (a remote group says where it
    /// runs also under the pointer).
    fileprivate func layoutMachineTrailing(_ trailing: CGFloat, height: CGFloat, showsActions: Bool) -> CGFloat {
        guard machine != nil else { return trailing }
        var x = trailing
        let dotSide = SidebarStyle.dotSize
        if !machineDot.isHidden {
            machineDot.frame = CGRect(x: x - dotSide, y: (height - dotSide) / 2, width: dotSide, height: dotSide)
            machineDot.cornerRadius = dotSide / 2
            x = machineDot.frame.minX - Metrics.space2
        }
        if !machineWords.isHidden {
            let w = ceil(machineWords.intrinsicContentSize.width), h = ceil(machineWords.intrinsicContentSize.height)
            machineWords.font = SidebarStyle.groupHeaderCountFont(name: name.font ?? SidebarStyle.headerFont)
            machineWords.frame = NSRect(x: x - w, y: (height - h) / 2, width: w, height: h)
            x = machineWords.frame.minX - Metrics.space1
        }
        if !machineMark.isHidden, !leadsWithMachineMark {
            let side = machineMarkSide(hostLook)
            machineMark.frame = NSRect(x: x - side, y: (height - side) / 2, width: side, height: side)
            x = machineMark.frame.minX - Metrics.space2
        }
        return x
    }
}
