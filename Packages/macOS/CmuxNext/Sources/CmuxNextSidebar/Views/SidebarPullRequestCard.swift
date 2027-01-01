import AppKit
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextWakeups

/// The pull requests' hover card (Leo 2026-10-19, Claude desktop's session sidebar): hovering a
/// row's pull request badge (`SidebarPullRequestBadgeView`, `sidebar.sessionTree`) lists the
/// pull requests its sessions opened or work on, newest first, one line each: the title, a state
/// pill, `owner/repo #N` and the lines added and removed. A click opens the pull request in a
/// browser tab of the focused pane. It scrolls past ``SidebarPullRequestCardView/visibleRows``.
///
/// It shows in the app's one hover card window as an owned card (`HoverCardCoordinator.presentOwned`),
/// as the update card's highlights do: it takes clicks and scrolls, a workspace card that shows
/// morphs into it, and a row the pointer reaches next takes the card back. Its only hook into a
/// row is the badge view, which calls ``badgeEntered(_:items:cards:open:)`` and ``badgeExited()``;
/// the workspace hover card leaves the badge to it (`WorkspaceHoverCardController.hoverCardHit`).
@MainActor
final class SidebarPullRequestCardController {
    static let shared = SidebarPullRequestCardController()

    /// The card in the app's one hover card window.
    static let cardID = HoverTargetID("sidebar:pull-requests")

    /// How long the card stays after the pointer leaves the badge or the card, so it can cross
    /// the gap between them: the hover card grace (`HoverIntentTiming.cardGrace`).
    static var grace: Duration { HoverIntentTiming.current.cardGrace }
    /// How long the pointer rests on the badge before a cold card opens: the delay every hover card
    /// waits (`sidebar.hoverCards.delay`, Chrome's 1300 ms). While a card shows, or just went (Chrome's
    /// `kShowWithoutDelayTimeBuffer`, the coordinator's grace phase), it opens at once, as Chrome
    /// moves its card to the next tab.
    static var openDelay: Duration { DesignSettings.shared.hoverCardDelay }

    private let host = SidebarPopoverIslandHost(width: SidebarPullRequestCardView.width)
    private let content = SidebarPullRequestCardView()
    private let closer = DemandTimer(owner: "sidebar.pull-request-card.close")
    private let opener = DemandTimer(owner: "sidebar.pull-request-card.open")
    private weak var badge: SidebarPullRequestBadgeView?
    private weak var cards: HoverCardCoordinator?
    private var open: ((URL) -> Void)?

    init() {
        content.onOpen = { [weak self] item in self?.activate(item) }
        content.frame = host.bounds
        content.autoresizingMask = [.width, .height]
        host.addSubview(content)
        host.onPointerExit = { [weak self] in self?.scheduleClose() }
        host.onPointerEnter = { [weak self] in self?.closer.cancel() }
    }

    /// The card is on screen (or opening).
    var isPresented: Bool { cards?.isShowingOwned(Self.cardID) ?? false }

    /// The card shows `badge`'s pull requests now.
    func isShowing(for badge: SidebarPullRequestBadgeView) -> Bool { isPresented && self.badge === badge }

    /// The pointer reached `badge`: shows `items` beside it in `cards`' window; `open` opens a
    /// clicked one.
    func badgeEntered(_ badge: SidebarPullRequestBadgeView, items: [SidebarPullRequestItem], cards: HoverCardCoordinator,
                      open: @escaping (URL) -> Void) {
        guard !items.isEmpty, badge.window != nil else { return }
        closer.cancel()
        opener.cancel()
        let machine = cards.machine
        if isPresented || machine.ownedCardShown || machine.shownTarget != nil || machine.phase.isGrace {
            present(badge, items: items, cards: cards, open: open)
            return
        }
        opener.schedule(after: Self.openDelay) { @MainActor [weak self, weak badge, weak cards] in
            // The row may have been reused, its pull requests changed or its badge hidden during the
            // wait: open with what the badge under the pointer lists now, or not at all.
            guard let self, let badge, let cards, let items = badge.pointedItems, !items.isEmpty else { return }
            self.present(badge, items: items, cards: cards, open: open)
        }
    }

    private func present(_ badge: SidebarPullRequestBadgeView, items: [SidebarPullRequestItem], cards: HoverCardCoordinator,
                         open: @escaping (URL) -> Void) {
        guard let window = badge.window else { return }
        self.badge = badge
        self.cards = cards
        self.open = open
        content.configure(items)
        host.fit(height: content.preferredHeight)
        let body = HoverCardBody(view: host, placement: .beside, themeAnchor: badge) { [weak self] in self?.content.applyColors() }
        cards.presentOwned(Self.cardID, body: body, anchor: Self.screenFrame(of: badge, in: window), parent: window,
                           interactive: true) { [weak self] in self?.ended() }
        content.applyColors()
    }

    /// The pointer left the badge: the card closes unless it reaches the card in time.
    func badgeExited() {
        opener.cancel()
        scheduleClose()
    }

    func dismiss() {
        opener.cancel()
        closer.cancel()
        open = nil
        cards?.endOwned(Self.cardID)
    }

    /// The card left the window: closed by ``dismiss()``, or taken by a workspace or tab card.
    private func ended() {
        closer.cancel()
        open = nil
    }

    private func scheduleClose() {
        closer.schedule(after: Self.grace) { @MainActor [weak self] in self?.closeUnlessPointed() }
    }

    private func closeUnlessPointed() {
        let pointer = NSEvent.mouseLocation
        if let frame = cards?.ownedCardFrame(Self.cardID), frame.contains(pointer) { return }
        if let badge, let window = badge.window, !badge.isHidden, Self.screenFrame(of: badge, in: window).contains(pointer) { return }
        dismiss()
    }

    private func activate(_ item: SidebarPullRequestItem) {
        guard item.isOpenable(), let url = URL(string: item.url) else { return }
        let open = open
        dismiss()
        open?(url)
    }

    private static func screenFrame(of view: NSView, in window: NSWindow) -> CGRect {
        window.convertToScreen(view.convert(view.bounds, to: nil))
    }
}

/// The card's content: one ``SidebarPullRequestCardRow`` per pull request in a scroll view that
/// shows ``visibleRows`` at most.
final class SidebarPullRequestCardView: NSView, HoverCardTextReporting {
    static let width: CGFloat = 440
    /// The most lines shown before the list scrolls.
    static let visibleRows = 8

    var onOpen: ((SidebarPullRequestItem) -> Void)?
    private let scroll = OverlayScrollView()
    private let list = FlippedView()
    private(set) var rows: [SidebarPullRequestCardRow] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.documentView = list
        SystemScrollers.follow(scroll)
        addSubview(scroll)
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
        setAccessibilityLabel(Strings.pullRequestCardTitle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ items: [SidebarPullRequestItem]) {
        while rows.count < items.count {
            let row = SidebarPullRequestCardRow()
            row.onClick = { [weak self, weak row] in
                guard let self, let item = row?.item else { return }
                self.onOpen?(item)
            }
            rows.append(row)
            list.addSubview(row)
        }
        for (index, row) in rows.enumerated() {
            row.isHidden = index >= items.count
            if index < items.count { row.configure(items[index]) }
        }
        needsLayout = true
    }

    var shownCount: Int { rows.lazy.filter { !$0.isHidden }.count }

    /// Tall enough for every line up to ``visibleRows``.
    var preferredHeight: CGFloat {
        CGFloat(min(shownCount, Self.visibleRows)) * SidebarPullRequestCardRow.height + 2 * Metrics.space1
    }

    var reportedLines: [String] { rows.filter { !$0.isHidden }.map(\.reportedLine) }

    func applyColors() {
        performWithTheme { rows.forEach { $0.applyColors() } }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func place(_ view: NSView, _ rect: NSRect) { if view.frame != rect { view.frame = rect } }

    override func layout() {
        super.layout()
        place(scroll, bounds.insetBy(dx: 0, dy: Metrics.space1))
        let height = SidebarPullRequestCardRow.height
        var visible = 0
        for row in rows where !row.isHidden { visible += 1 }
        place(list, NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: CGFloat(visible) * height))
        let listWidth = list.bounds.width
        var index = 0
        for row in rows where !row.isHidden {
            place(row, NSRect(x: 0, y: CGFloat(index) * height, width: listWidth, height: height))
            index += 1
        }
    }

    /// Top-down rows.
    final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }
}

/// One pull request in the card: title, state pill, `owner/repo #N`, `+adds −dels`. Highlights
/// under the pointer; a click opens it.
final class SidebarPullRequestCardRow: NSView {
    struct ColorKey: Equatable {
        let r, g, b, a: CGFloat
        @MainActor init?(_ color: NSColor, in appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.extendedSRGB) }
            guard let resolved else { return nil }
            r = resolved.redComponent; g = resolved.greenComponent; b = resolved.blueComponent; a = resolved.alphaComponent
        }
    }
    struct InkKey: Equatable { let primary, secondary, success, danger: ColorKey; let pill: ColorKey?; let scale: CGFloat }
    struct PaintKey: Equatable { let hovered: Bool; let hoverFill: ColorKey; let ink: InkKey }
    struct LayoutKey: Equatable {
        let bounds: CGRect; let item: SidebarPullRequestItem?; let pillText: String
        let space1, space2: CGFloat; let titleFont, pillFont, placeFont: NSFont?
    }
    static var height: CGFloat { ceil(SidebarStyle.titleFont.boundingRectForFont.height) + 2 * Metrics.space2 }

    var onClick: (() -> Void)?
    private(set) var item: SidebarPullRequestItem?
    private let title = ChromeLabel(font: SidebarStyle.titleFont)
    private let pill = NSView()
    private let pillLabel = ChromeLabel(font: SidebarStyle.badgeFont)
    private let place = ChromeLabel(font: SidebarStyle.subtitleFont)
    private let additions = ChromeLabel(font: SidebarStyle.badgeFont)
    private let deletions = ChromeLabel(font: SidebarStyle.badgeFont)
    private var hovered = false { didSet { if hovered != oldValue { applyColors() } } }
    private var tracking: NSTrackingArea?
    private(set) var appliedPaintKey: PaintKey?
    private(set) var appliedLayoutKey: LayoutKey?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Metrics.controlCornerRadius
        pill.wantsLayer = true
        pill.addSubview(pillLabel)
        [title, pill, place, additions, deletions].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ item: SidebarPullRequestItem) {
        self.item = item
        let nextTitle = item.title.isEmpty ? "#\(item.number)" : item.title
        let nextPill = Strings.pullRequestState(item.state)
        let nextPlace = item.repository.isEmpty ? "#\(item.number)" : "\(item.repository) #\(item.number)"
        let nextAdds = "+\(item.additions)", nextDels = "\u{2212}\(item.deletions)"
        if title.stringValue != nextTitle { title.stringValue = nextTitle }
        if pillLabel.stringValue != nextPill { pillLabel.stringValue = nextPill }
        if place.stringValue != nextPlace { place.stringValue = nextPlace }
        if additions.stringValue != nextAdds { additions.stringValue = nextAdds }
        if deletions.stringValue != nextDels { deletions.stringValue = nextDels }
        setAccessibilityLabel(Strings.pullRequestCardRow(item))
        applyColors()
        needsLayout = true
    }

    /// The line as the card reports it (`debug.hover_cards`).
    var reportedLine: String {
        [title.stringValue, pillLabel.stringValue, place.stringValue, additions.stringValue, deletions.stringValue].joined(separator: " ")
    }

    /// The pill's color for each state, from the theme, as the row badge colors them.
    static func color(_ state: SidebarPullRequestItem.State) -> NSColor {
        switch state {
        case .conflict, .draft: Palette.attention
        case .failing: Palette.danger
        case .passing: Palette.success
        case .merged: GroupColor.purple.markColor
        case .closed: Palette.textTertiary
        }
    }

    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); applyColors() }

    func applyColors() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let hoverFill = Palette.hoverFill, pColor = Palette.textPrimary, sColor = Palette.textSecondary
            let sucColor = Palette.success, danColor = Palette.danger, pillColor = item.map { Self.color($0.state) }
            let pillKey = pillColor.flatMap { ColorKey($0, in: effectiveAppearance) }
            let paintKey: PaintKey? = if let hk = ColorKey(hoverFill, in: effectiveAppearance),
                                         let pk = ColorKey(pColor, in: effectiveAppearance),
                                         let sk = ColorKey(sColor, in: effectiveAppearance),
                                         let su = ColorKey(sucColor, in: effectiveAppearance),
                                         let da = ColorKey(danColor, in: effectiveAppearance),
                                         (pillColor == nil || pillKey != nil) {
                PaintKey(hovered: hovered, hoverFill: hk, ink: InkKey(primary: pk, secondary: sk, success: su, danger: da, pill: pillKey, scale: scale))
            } else { nil }
            if let paintKey, appliedPaintKey == paintKey { return }
            let inkChanged = paintKey == nil || appliedPaintKey?.ink != paintKey?.ink
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = hovered ? Palette.hoverFill.cgColor : NSColor.clear.cgColor
                guard inkChanged else { return }
                title.textColor = pColor; place.textColor = sColor; additions.textColor = sucColor; deletions.textColor = danColor
                if let pillColor {
                    pillLabel.textColor = pillColor
                    pill.layer?.backgroundColor = pillColor.withAlphaComponent(0.14).cgColor
                }
            }
            appliedPaintKey = paintKey
        }
    }

    private func placeView(_ view: NSView, _ rect: NSRect) { if view.frame != rect { view.frame = rect } }

    override func layout() {
        super.layout()
        let space1 = Metrics.space1, space2 = Metrics.space2
        let key = LayoutKey(bounds: bounds, item: item, pillText: pillLabel.stringValue, space1: space1, space2: space2,
                            titleFont: title.font, pillFont: pillLabel.font, placeFont: place.font)
        if appliedLayoutKey == key {
            let pillRadius = Metrics.chipCornerRadius(height: pill.frame.height)
            if pill.layer?.cornerRadius != pillRadius { pill.layer?.cornerRadius = pillRadius }
            return
        }
        let inset = space2, gap = space2, cy = bounds.midY
        // Right to left: deletions, additions, place, pill; the title takes what is left.
        var trailing = bounds.width - inset
        let delSize = deletions.naturalSize, delW = ceil(delSize.width)
        placeView(deletions, NSRect(x: trailing - delW, y: cy - delSize.height / 2, width: delW, height: ceil(delSize.height)))
        trailing = deletions.frame.minX - space1
        let addSize = additions.naturalSize, addW = ceil(addSize.width)
        placeView(additions, NSRect(x: trailing - addW, y: cy - addSize.height / 2, width: addW, height: ceil(addSize.height)))
        trailing = additions.frame.minX - gap
        let placeSize = place.naturalSize
        let placeWidth = min(ceil(placeSize.width), bounds.width * 0.3)
        placeView(place, NSRect(x: trailing - placeWidth, y: cy - placeSize.height / 2, width: placeWidth, height: ceil(placeSize.height)))
        trailing = place.frame.minX - gap
        let label = pillLabel.naturalSize, padX = space2, padY = space1 / 2
        let pillSize = NSSize(width: ceil(label.width) + 2 * padX, height: ceil(label.height) + 2 * padY)
        placeView(pill, NSRect(x: trailing - pillSize.width, y: cy - pillSize.height / 2, width: pillSize.width, height: pillSize.height))
        let pillRadius = Metrics.chipCornerRadius(height: pillSize.height)
        if pill.layer?.cornerRadius != pillRadius { pill.layer?.cornerRadius = pillRadius }
        placeView(pillLabel, NSRect(x: padX, y: padY, width: ceil(label.width), height: ceil(label.height)))
        trailing = pill.frame.minX - gap
        let titleSize = title.naturalSize
        placeView(title, NSRect(x: inset, y: cy - titleSize.height / 2, width: max(0, trailing - inset), height: ceil(titleSize.height)))
        appliedLayoutKey = key
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeAlways])
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?()
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }
}
