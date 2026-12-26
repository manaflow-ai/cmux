import AppKit
import CmuxNextDesign
import CmuxNextWakeups
import QuartzCore

/// A staged update above the sidebar footer. Major upgrades explain workflow changes inline.
/// The full build and changelog open on hover. Hide and the reminder menu snooze the offer.
final class SidebarUpdateCardView: NSView {
    var onInstall: (() -> Void)?
    var onAutomaticUpdates: ((Bool) -> Void)?
    /// "See all changes" (the button's accessibility action): the What's New page.
    var onOpenChanges: (() -> Void)?
    /// The Hide button or a menu item: the card's id and the action's id.
    var onCloseAction: ((String, String) -> Void)?
    private(set) var card: SidebarUpdateCard?
    /// The cards' surface, under everything else, its veil in the theme's glass tint (as the
    /// Updated and notice cards'; Leo 2026-11-03: "will this be themeed properly?").
    let surface = CardSurfaceView() // concentric-allow: `layout()` rounds it by `cardCornerRadius`, from `buttonContainer`
    let titleLabel = ChromeLabel(labelWithString: "")
    /// The short version and build date.
    let detailLabel = ChromeLabel(labelWithString: "")
    let workflowLabel = ChromeLabel(wrappingLabelWithString: "")
    let toggle = SidebarUpdateToggle()
    /// A fixed layout (the Restart to Update gallery); nil follows `sidebar.updateCard.layout`.
    var layoutOverride: SidebarUpdateCardLayout? { didSet { if layoutOverride != oldValue { needsLayout = true } } }
    let button = SidebarUpdateButton()
    /// "Hide": one click hides this version's card (``SidebarUpdateCard/closeAction``).
    let closeButton = SidebarCardTextButton()
    /// The staged update's highlights (the React ready surface; set by the sidebar).
    var highlights: (any SidebarSurfaceIsland)? {
        didSet {
            // A new page closes the popup that held the old one.
            pendingNotesShow = false
            cancelNotesClose()
            if notesAreShown { hoverCards()?.endOwned(Self.notesID) }
            oldValue?.onHeightChange = nil
            oldValue?.view.removeFromSuperview()
            highlights?.onAction = { [weak self] in self?.hideNotes() }
            highlights?.onHeightChange = { [weak self] in self?.highlightsResized() }
            parkHighlights()
        }
    }

    /// Makes ``highlights`` lazily on hover or open: each is a web page, and
    /// building it eagerly at launch when a staged card shows blocks the first frame.
    var surfaces: (any SidebarUpdateSurfaces)? {
        didSet {
            highlights?.close()
            highlights = (card != nil && (isHovered || notesAreShown || notesPinned)) ? surfaces?.island(.ready) : nil
        }
    }

    /// Materializes ``highlights`` on first hover or explicit open.
    @discardableResult
    func ensureHighlights() -> (any SidebarSurfaceIsland)? {
        if let highlights { return highlights }
        guard card != nil, let made = surfaces?.island(.ready) else { return nil }
        highlights = made
        return made
    }

    /// The highlights page waits in the card's view tree, transparent,
    /// click-through and outside the card's bounds, so it loads and reports
    /// its height while the card shows; the popover takes it while open and
    /// gives it back when it closes.
    func parkHighlights() {
        guard let highlights, highlights.view.superview !== parking else { return }
        if parking.superview == nil { addSubview(parking, positioned: .below, relativeTo: nil) }
        parking.frame = NSRect(x: SidebarIslandParking.offscreenX, y: 0, width: Self.popoverWidth, height: max(1, highlights.contentHeight))
        highlights.view.removeFromSuperview()
        highlights.view.frame = parking.bounds
        highlights.view.autoresizingMask = [.width, .height]
        parking.addSubview(highlights.view)
    }
    /// The highlights page's host in the app's one hover card (menu-wide, page-tall).
    let notesHost = SidebarPopoverIslandHost(width: SidebarUpdateCardView.popoverWidth)
    /// The app's one hover card coordinator (the sidebar's list's); the popup shows in its window.
    var hoverCards: @MainActor () -> HoverCardCoordinator? = { nil }
    /// The highlights page's place while the popover is closed.
    let parking = SidebarIslandParking()
    /// Set by the hover owner (`PointerHover`, cx-3wu5).
    private(set) var isHovered = false
    private var pointerHover: PointerHover?
    /// The card's own move tracking: every move over the card asks the hover owner again, so the
    /// whole card opens the popup even when no enter reached it (a still pointer the card
    /// appeared under, an enter that a child window covering the card at that moment took).
    private var moveTracking: NSTrackingArea?
    /// The mouse went down on the card's body (not one of its controls).
    private var clickStartedOnCard = false
    /// The popup's delayed close after the pointer left the card or the popup
    /// (``scheduleNotesClose()``): one-shot, re-armed while the pointer is on its way.
    /// Tests swap in one on a manual clock.
    var notesCloseTimer = DemandTimer(owner: "sidebar.update-card.notes-close")
    /// The popup's delayed open after the pointer came onto the card (``scheduleNotesOpen()``):
    /// one-shot, cancelled when the pointer leaves first, so a pass over the card opens nothing.
    /// Tests swap in one on a manual clock.
    var notesOpenTimer = DemandTimer(owner: "sidebar.update-card.notes-open")
    /// How long the pending close has already waited (capped at ``notesCorridorLimit``).
    var notesCloseWaited: Duration = .zero
    /// How many close checks ran (tests wait on it instead of a fixed number of yields).
    var notesCloseChecks = 0
    /// How many open checks ran (tests wait on it).
    var notesOpenChecks = 0
    /// A hover open arrived before the lazy highlights page reported its height.
    var pendingNotesShow = false
    /// The popup closed while the pointer was still on the card (Hide, an
    /// action, the app resigning active): moves over the card do not reopen it
    /// until the pointer leaves and comes back.
    var notesDismissedWhileHovered = false
    /// A click on the card pinned the preview open (Leo 2026-10-20: hover previews, a click
    /// expands it to read and scroll): the pointer leaving no longer closes it, and it grows
    /// to ``SidebarUpdateCardView/pinnedMaxHeightFraction`` of the window. Another click on the
    /// card, Hide, an action in it or another hover card taking the window unpins it.
    var notesPinned = false
    /// The pointer on screen, read by every popup check (tests place it).
    var screenPointer: () -> CGPoint = { NSEvent.mouseLocation }
    /// Shows and hides the card with its entrance and exit (``SidebarCardTransition``).
    private(set) lazy var presence = SidebarCardPresence(self, policy: motionPolicy)
    /// The motion settings the card's transitions follow (`Motion.policy`; tests set their own before the first card).
    var motionPolicy: @MainActor () -> MotionPolicy = { Motion.overlays.policy }
    /// The card plays its exit: the slot keeps it in place until it has gone.
    var isLeaving: Bool { presence.isLeaving }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        surface.takesThemeTint = true
        addSubview(surface)
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.maximumNumberOfLines = 1
        workflowLabel.maximumNumberOfLines = 0
        workflowLabel.lineBreakMode = .byWordWrapping
        workflowLabel.truncatesLastVisibleLine = false
        workflowLabel.isSelectable = false
        [titleLabel, detailLabel, workflowLabel, toggle, button, closeButton].forEach(addSubview)
        toggle.setAccessibilityIdentifier("cmux.sidebar.update.automatic")
        button.setAccessibilityIdentifier("cmux.sidebar.update.install")
        closeButton.setAccessibilityIdentifier("cmux.sidebar.update.hide")
        button.onPress = { [weak self] in self?.onInstall?() }
        closeButton.onPress = { [weak self] in self?.closePressed() }
        toggle.onToggle = { [weak self] on in self?.onAutomaticUpdates?(on) }
        setAccessibilityElement(false)
        isHidden = true
        pointerHover = PointerHover(self) { [weak self] hovering in self?.setHovered(hovering) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// Shows `card`, or hides the view (and its popover) for nil. The
    /// highlights page is made when a card first shows, so it has loaded
    /// and measured before the first hover, and closed when the card goes.
    func configure(_ card: SidebarUpdateCard?) {
        guard card != self.card else { return }
        let previous = self.card, wasShowing = !isHidden && !isLeaving
        self.card = card
        presence.setShown(card != nil)
        guard let card else {
            // The card went away: its page goes too (a web page per window
            // kept loaded with no staged update, cx-asynu).
            hideNotes()
            highlights?.close()
            highlights = nil
            return
        }
        // The card just took the slot (the download's notice card turns into it in place, the
        // Restart button where the Download or Cancel button was): a click meant for the card it
        // replaced must not restart cmux (Leo 2026-11-04: "i only clicked the "download" button
        // and it allegedly "updated" but i didnt restart the app/get a prompt to?").
        if previous == nil || !wasShowing || previous?.detail != card.detail { button.ignorePointer() }
        // Restart to Update becoming Installing… crossfades instead of popping.
        if let previous, wasShowing, previous.title != card.title || previous.detail != card.detail
            || previous.buttonTitle != card.buttonTitle || previous.isEnabled != card.isEnabled {
            presence.transition.crossfade(layer)
        }
        titleLabel.lineBreakMode = card.workflowNotice == nil ? .byTruncatingTail : .byWordWrapping
        titleLabel.maximumNumberOfLines = card.workflowNotice == nil ? 1 : 0
        titleLabel.stringValue = card.title
        detailLabel.stringValue = card.detail ?? ""
        detailLabel.isHidden = card.detail == nil
        workflowLabel.stringValue = card.workflowNotice ?? ""
        workflowLabel.isHidden = card.workflowNotice == nil
        closeButton.isHidden = card.closeTitle == nil || card.closeAction == nil
        closeButton.configure(title: card.closeTitle ?? "", help: card.closeLabel)
        toggle.configure(title: card.automaticUpdatesTitle, isOn: card.automaticUpdates, animated: wasShowing)
        button.configure(title: card.buttonTitle, enabled: card.isEnabled,
                         help: [card.workflowNotice, card.notes.headline, card.notes.keepsRunning].compactMap { $0 }.joined(separator: " "))
        // The popup with "See all changes" opens on hover only: VoiceOver reaches it here.
        button.setAccessibilityCustomActions(card.seeAllTitle.map { title in
            [NSAccessibilityCustomAction(name: title) { [weak self] in
                self?.onOpenChanges?()
                return true
            }]
        } ?? [])
        applyColors()
        needsLayout = true
    }

    // MARK: Geometry

    private static var padding: CGFloat { Metrics.cardPadding }
    static var cardCornerRadius: CGFloat { Metrics.cardCornerRadius }
    private static var rowGap: CGFloat { Metrics.cardRowGap }
    private static var titleFont: NSFont { Typography.cardTitle }
    private static var captionHeight: CGFloat { ceil(Typography.cardBody.boundingRectForFont.height) }

    var layoutStyle: SidebarUpdateCardLayout { layoutOverride ?? SidebarTunables.updateCardLayout.value }

    /// A translated major upgrade title can need a second line next to Hide.
    private func titleSize(width: CGFloat) -> NSSize {
        titleLabel.font = Self.titleFont
        let room = closeButton.isHidden ? 0 : closeButton.fittingWidth + Metrics.space1
        let available = max(0, width - room)
        let line = ceil(Self.titleFont.boundingRectForFont.height)
        let wrapped = card?.workflowNotice == nil ? line : ceil(titleLabel.size(forWidth: available).height)
        return NSSize(width: available, height: max(line, wrapped))
    }

    /// The slot and layout measure the same wrapped label, including when the sidebar or type size changes.
    private func workflowHeight(width: CGFloat) -> CGFloat {
        guard card?.workflowNotice != nil else { return 0 }
        workflowLabel.font = Typography.cardBody
        return ceil(workflowLabel.size(forWidth: width).height)
    }

    func height(width: CGFloat) -> CGFloat {
        guard let card else { return 0 }
        let contentWidth = max(0, width - 2 * Self.padding)
        let extra = workflowHeight(width: contentWidth)
        let rows = Self.height(for: card, layout: layoutStyle, measuredTitle: titleSize(width: contentWidth).height)
        return rows + (extra > 0 ? Self.rowGap + extra : 0)
    }

    static func height(for card: SidebarUpdateCard) -> CGFloat {
        height(for: card, layout: SidebarTunables.updateCardLayout.value)
    }

    /// Fixed rows. In either small layout a major upgrade still needs a title and a full-width version.
    static func height(for card: SidebarUpdateCard, layout: SidebarUpdateCardLayout, measuredTitle: CGFloat? = nil) -> CGFloat {
        let titleHeight = measuredTitle ?? ceil(titleFont.boundingRectForFont.height)
        let title = card.closeTitle != nil && card.closeAction != nil ? max(titleHeight, SidebarCardTextButton.height) : titleHeight
        let detail = card.detail == nil ? 0 : Metrics.cardTextGap + captionHeight
        let base = padding * 2 + SidebarUpdateButton.height
        if layout == .button, card.workflowNotice == nil { return ceil(base + detail) }
        if layout == .compact, card.workflowNotice == nil { return ceil(base + title + rowGap) }
        let controls = layout == .card ? SidebarUpdateToggle.height + rowGap : 0
        return ceil(base + title + detail + rowGap + controls)
    }

    override func layout() {
        super.layout()
        let pad = Self.padding, width = max(0, bounds.width - 2 * pad)
        surface.frame = bounds
        surface.cornerRadius = Self.cardCornerRadius
        detailLabel.font = Typography.cardBody
        let style = layoutStyle, buttonOnly = style == .button && card?.workflowNotice == nil
        titleLabel.isHidden = buttonOnly
        toggle.isHidden = style != .card
        closeButton.isHidden = buttonOnly || card?.closeTitle == nil || card?.closeAction == nil
        detailLabel.alignment = buttonOnly ? .center : .natural
        defer { presence.didLayout() }
        let h = SidebarUpdateButton.height
        if buttonOnly {
            button.frame = NSRect(x: pad, y: pad, width: width, height: h)
            detailLabel.frame = NSRect(x: pad, y: button.frame.maxY + Metrics.cardTextGap, width: width, height: Self.captionHeight)
            return
        }
        let title = titleSize(width: width)
        let closeWidth = closeButton.fittingWidth, closeHeight = SidebarCardTextButton.height
        closeButton.frame = NSRect(x: bounds.width - pad + Metrics.space1 - closeWidth, y: pad, width: closeWidth, height: closeHeight) // concentric-allow: Hide sits at the card padding
        let titleY = closeButton.isHidden ? pad : pad + max(0, (closeHeight - title.height) / 2)
        titleLabel.frame = NSRect(origin: NSPoint(x: pad, y: titleY), size: title)
        var y = max(titleLabel.frame.maxY, closeButton.isHidden ? 0 : closeButton.frame.maxY)
        if style == .compact, card?.workflowNotice == nil {
            let buttonWidth = min(width, button.fittingWidth)
            button.frame = NSRect(x: pad + width - buttonWidth, y: y + Self.rowGap, width: buttonWidth, height: h)
            detailLabel.frame = NSRect(x: pad, y: button.frame.midY - Self.captionHeight / 2,
                                       width: max(0, width - buttonWidth - Metrics.space2), height: Self.captionHeight)
            return
        }
        if !detailLabel.isHidden {
            detailLabel.frame = NSRect(x: pad, y: y + Metrics.cardTextGap, width: width, height: Self.captionHeight)
            y = detailLabel.frame.maxY
        }
        if !workflowLabel.isHidden {
            workflowLabel.frame = NSRect(x: pad, y: y + Self.rowGap, width: width, height: workflowHeight(width: width))
            y = workflowLabel.frame.maxY
        }
        if !toggle.isHidden {
            toggle.frame = NSRect(x: pad, y: y + Self.rowGap, width: width, height: SidebarUpdateToggle.height)
            y = toggle.frame.maxY
        }
        button.frame = NSRect(x: pad, y: y + Self.rowGap, width: width, height: h)
    }

    private func applyColors() {
        performWithTheme {
            titleLabel.textColor = Palette.textPrimary
            workflowLabel.textColor = Palette.textSecondary
            // The version line is quiet: the card's title and its action carry it.
            detailLabel.textColor = Palette.textTertiary
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { hideNotes() }
    }

    // MARK: Close

    /// The card's right-click menu (hide, remind me later); nil while installing.
    var closeMenu: NSMenu? {
        guard let card, card.closeTitle != nil, !card.closeMenu.isEmpty else { return nil }
        let menu = NSMenu()
        for action in card.closeMenu {
            let item = menu.addItem(withTitle: action.title, action: #selector(closeItem(_:)), keyEquivalent: "")
            (item.target, item.representedObject) = (self, action.id)
        }
        return menu
    }

    override func menu(for event: NSEvent) -> NSMenu? { NSMenu.withoutSystemItems(closeMenu) }

    /// Hide: one click hides this version's card (no menu). It fades out; under Reduce Motion it
    /// goes in one frame (Lawrence 2026-10-20).
    private func closePressed() {
        hideNotes()
        presence.hidesNextAtOnce = motionPolicy().reduceMotion
        if let id = card?.id, let action = card?.closeAction { onCloseAction?(id, action) }
    }

    @objc private func closeItem(_ item: NSMenuItem) {
        presence.hidesNextAtOnce = motionPolicy().reduceMotion
        if let id = card?.id, let action = item.representedObject as? String { onCloseAction?(id, action) }
    }

    // MARK: Hover

    /// The pointer came onto the card: the notes show once it rests there for
    /// ``notesOpenDelay`` (a popup still closing stays at once). It left (or the card
    /// moved or hid under it): a pending open is dropped, and the popover stays while
    /// the pointer went into it (to click a link), else it closes.
    private func setHovered(_ hovering: Bool) {
        isHovered = hovering
        if hovering {
            _ = ensureHighlights()
            return notesAreShown ? showNotes() : scheduleNotesOpen()
        }
        pendingNotesShow = false
        cancelNotesOpen()
        notesDismissedWhileHovered = false
        guard !pointerIsOverNotes() else { return }
        // Not at once: the pointer may be on its way to the popup (``scheduleNotesClose()``).
        scheduleNotesClose()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&moveTracking, options: [.mouseMoved, .activeAlways])
    }

    /// Not passed up the responder chain: the sidebar has nothing to do with it.
    override func mouseMoved(with event: NSEvent) {
        guard !isHovered || !notesAreShown else { return }
        pointerHover?.refresh()
        if isHovered, !notesAreShown, !notesDismissedWhileHovered { scheduleNotesOpen() }
    }

    // MARK: Click

    override func mouseDown(with event: NSEvent) {
        // Control-click is a right click: AppKit's default opens the card's context menu.
        if event.modifierFlags.contains(.control) {
            super.mouseDown(with: event)
            return
        }
        // The card's own body (labels pass their clicks here); its controls take their own.
        clickStartedOnCard = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { clickStartedOnCard = false }
        guard clickStartedOnCard, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        toggleNotesPinned()
    }

    override func viewDidHide() {
        super.viewDidHide()
        hideNotes()
        pointerHover?.refresh()
    }
}
