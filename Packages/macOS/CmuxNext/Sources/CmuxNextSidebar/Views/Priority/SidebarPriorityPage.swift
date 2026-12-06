import AppKit
import CmuxNextDesign
import Observation

// The Priority page: every agent chat, ranked by what needs the person, as a page of its own before the first
// space. A two-finger swipe to the right over the workspace list brings it in under the fingers, and a swipe to
// the left sends it back (`SidebarSpacePaging`); the footer's tray button does the same without a trackpad. It is
// the Priority view's rows, chips and Archived fold (`SidebarPriorityPanelView`) at the list's full height, so a
// chat reads and answers the same in both places. The page moves by layer translation only: the workspace beside
// the sidebar never lays out for it.

/// One sidebar's Priority page: its tray button, and the Priority rows in a page the pager moves.
@MainActor @Observable
final class SidebarPriorityPage {
    /// Whether this sidebar has shown the page since launch. The feed that ranks the chats and reads their pending
    /// permissions runs for the page from its first swipe on, so a window that never opens it pays nothing for it.
    private(set) var inUse = false
    /// The page's views: made at its first swipe, then kept.
    @ObservationIgnored private(set) var content: (view: PageView, panel: SidebarPriorityPanelView)?
    /// What the page draws (the App's feed); nil until the page is in use.
    @ObservationIgnored var panel: SidebarPriorityPanel? { didSet { if let panel { content?.panel.show(panel) } } }
    @ObservationIgnored var onAction: ((SidebarPriorityAction) -> Void)?
    /// Shows the page, or the list again (`SidebarSpacePaging.togglePriorityPage`): the swipe's button, left of
    /// Search. A tray, not the Priority view's bell: it opens a page, the bell a panel over the list.
    let button = SidebarIconButton(symbol: "tray", pointSize: { Metrics.iconSize }, label: Strings.priorityShow)
    /// On the tray while a chat needs the person and the page is out of sight.
    private let dot = CALayer()

    /// Puts the page beside `list` (in the list's edge fade view, as a space's page), ready to move in.
    func mount(beside list: NSView, paging: SidebarSpacePaging) -> NSView {
        if !inUse { inUse = true }
        let content = content ?? make(paging)
        self.content = content
        if content.view.superview !== list.superview {
            list.superview?.addSubview(content.view, positioned: .above, relativeTo: list)
        }
        content.view.frame = list.frame
        content.view.isHidden = false
        return content.view
    }

    private func make(_ paging: SidebarSpacePaging) -> (view: PageView, panel: SidebarPriorityPanelView) {
        let view = PageView(), rows = SidebarPriorityPanelView()
        // The page fills the list's frame, so its header is a title only: nothing folds.
        rows.onAction = { [weak self] action in
            if case .setCollapsed = action { return }
            self?.onAction?(action)
        }
        rows.header.chevron.isHidden = true
        rows.scroll.onHorizontalScroll = { [weak paging] phase, dx, time in paging?.scroll(phase, deltaX: dx, time: time) }
        for page in [view, rows] { page.autoresizingMask = [.width, .height] }
        view.addSubview(rows)
        view.scroll = rows.scroll
        view.atRest = { [weak paging] in paging?.showsPriorityPage ?? false }
        // The first swipe starts the feed: until its rows come the page shows its title, not nothing.
        rows.show(panel ?? SidebarPriorityPanel(entries: []))
        return (view, rows)
    }

    // MARK: Button

    /// Places the tray button on the footer line (`row`; the footer's own line without one), left of the Search
    /// button (at the line's right end without one). Returns its minX, where the line's other trailing pieces now
    /// end, or `searchMinX` when `sidebar.noFade` hides the footer row.
    func placeButton(before searchMinX: CGFloat?, in host: SidebarView, row: NSRect?, side: CGFloat) -> CGFloat? {
        if button.superview == nil {
            button.setAccessibilityIdentifier("cmux.sidebar.priorityPage")
            button.onPress = { [weak host] in host?.spacePaging.togglePriorityPage() }
            button.wantsLayer = true
            dot.isHidden = true
            dot.backgroundColor = Palette.notificationBlue.cgColor
            button.layer?.addSublayer(dot)
            host.addSubview(button)
        }
        button.isHidden = host.design.sidebarSections.noFade
        guard !button.isHidden else { return searchMinX }
        let footer = host.footer.frame, scale = host.window?.backingScaleFactor ?? 2
        let midY = row?.midY ?? (footer.height > 0 ? footer.midY : host.bounds.maxY - SidebarStyle.bottomInset - side / 2)
        let end = searchMinX.map { $0 - Metrics.space1 }
            ?? SidebarStyle.trailingColumnFrame(sidebarWidth: host.bounds.width, centerY: 0, side: side).maxX
        button.frame = NSRect(x: ((end - side) * scale).rounded() / scale, y: ((midY - side / 2) * scale).rounded() / scale,
                              width: side, height: side)
        let size = SidebarStyle.dotSize
        Motion.sidebar.transaction(nil) {
            dot.frame = CGRect(x: side * 0.62, y: side * 0.62 - size, width: size, height: size)
            dot.cornerRadius = size / 2
        }
        return button.frame.minX
    }

    /// The button is on while the page shows, with the dot while a chat needs the person and the page is out of sight.
    func updateButton(shown: Bool) {
        let attention = shown ? 0 : panel?.attentionCount ?? 0
        let label = shown ? Strings.priorityHide : Strings.priorityShow
        button.label = attention > 0 ? label + ", " + Strings.priorityAttentionCount(attention) : label
        button.tintOverride = shown ? Palette.notificationBlue : nil
        dot.isHidden = attention == 0
    }

    /// The page's own view: it moves by its layer's shift (`SpacePageLayer`, which AppKit's geometry pass cannot
    /// reset), and a swipe over its header or chips pages as one over its rows does.
    final class PageView: NSView {
        weak var scroll: SidebarScrollView?
        /// The page is the one at rest in the list's place.
        var atRest: () -> Bool = { false }
        private var forwards = false

        /// On its way in the page is drawn only, as a space's page: it lies over the list before its layer's shift,
        /// and every event of the swipe that brings it in stays with the list the swipe began on.
        override func hitTest(_ point: NSPoint) -> NSView? { atRest() ? super.hitTest(point) : nil }

        nonisolated override var isFlipped: Bool { true }
        override func makeBackingLayer() -> CALayer { SpacePageLayer() }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        /// A scroll no row took (the header, the chips) goes to the rows' scroll view. One it hands back up the
        /// responder chain ends here.
        override func scrollWheel(with event: NSEvent) {
            guard !forwards, let scroll else { return }
            forwards = true
            defer { forwards = false }
            scroll.scrollWheel(with: event)
        }
    }
}

extension SidebarViewComponents {
    /// What the Priority page draws; nil until this sidebar has shown the page (`priorityPageInUse`). The App
    /// ranks the rows, as it does the Priority view's.
    public func showPriorityPage(_ panel: SidebarPriorityPanel?) {
        let page = spacePaging.priorityPage
        guard panel != page.panel else { return }
        page.panel = panel
        page.updateButton(shown: showsPriorityPage)
    }

    /// This sidebar has shown the Priority page since launch: its feed runs. Observable.
    public var priorityPageInUse: Bool { spacePaging.priorityPage.inUse }

    /// The Priority page is the page at rest in the list's place.
    public var showsPriorityPage: Bool { spacePaging.showsPriorityPage }

    /// Shows the Priority page, or the workspace list again, as the footer button does.
    public func setPriorityPageShown(_ shown: Bool) { spacePaging.showPriorityPage(shown) }

    /// The page at rest changed: the button says so, and the list's edge fade leaves the page's own to it.
    func priorityPageDidChange() {
        spacePaging.priorityPage.updateButton(shown: showsPriorityPage)
        needsLayout = true
    }
}
