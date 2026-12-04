import AppKit
public import CmuxNextAgentPane
import CmuxNextBrowser
public import CmuxNextDesign
import CmuxNextLayout
import CmuxNextTerminal

/// Content a pane keeps in place, hidden, while another tab shows (browser
/// perf phase 2, cx-asb1; terminals, perf-tabs I6). Taking a browser's chrome
/// out of the window and back costs AppKit tens of ms on each tab switch (its
/// constraints and controls leave and join the window's layout engine, and a
/// Chromium page re-adds its child window). A hidden view stops drawing, takes
/// no events and is not in the accessibility tree; the content lifecycle
/// (`TabContentCache.conceal`) stops the page or surface rendering.
@MainActor
protocol PaneParkableContent: NSView {}

extension BrowserChromeView: PaneParkableContent, PaneCommitMotionPicture {} // a page's picture: its pane rides a move, its host holds it
extension TerminalHostView: PaneParkableContent {}
/// An agent page (a chat or New Tab page) too: putting a WKWebView back into a window waits
/// synchronously for its web process (170-215 ms on Cmd-W back to a New Tab page, #20516).
extension AgentPaneView: PaneParkableContent, PaneTabRowSharing, PaneCommitMotionPicture {} // a page's picture too
/// An internal page (Markdown, a file viewer, Settings) is a WKWebView too: taking it out of the window
/// and back on every switch re-attached its web process the same way (tab-switch-fast). Its view
/// lives as long as its tab (`InternalPageTabStore.close` removes it), so parking costs no memory. Its
/// page's tools share the tab row (the docked Home's Chief tools, `HomeDockSwitchView+TabRow`). Each internal page is a page's picture too, Home with them: its pane rides a move, and its host holds it.
extension InternalPageView: PaneParkableContent, PaneTabRowForwarding, PaneCommitMotionPicture { var tabRowSharer: PaneTabRowSharing? { content as? PaneTabRowSharing } }
/// Its page's rows in the pane's more menu (the docked Home's Chief Actions, `ChiefPaneTools`).
extension InternalPageView: PaneMoreMenuContributing {
    func paneMoreMenuItems() -> [NSMenuItem] { (content as? PaneMoreMenuContributing)?.paneMoreMenuItems() ?? [] }
}

/// One parked view, weak: the content cache owns it.
struct ParkedContent {
    weak var view: NSView?
}

/// What bounds the parked set is not a count: every parked view is the live content of a tab in this
/// pane (`PaneController.dropClosedParked` drops a closed, moved or replaced one on each strip update),
/// and what it costs is held by its owner anyway: an evicted terminal leaves the window with its surface
/// (`TabContentCache.evict`), a hibernated page keeps only its picture. A count cap (8) made a pane with
/// more tabs than that pay a window move on every switch of a cycle: held Ctrl-Tab over 10 or 30 tabs
/// evicted each view 8 switches before its turn came back (pane-tab-switch-fast).
extension PaneContentView {

    /// Puts `view` on screen as the pane's content: unhides it when it is parked here, else adds it (also from another
    /// pane, a moved tab). `leaving`, retired right after, does not count as content above it.
    func install(_ view: NSView, replacing leaving: NSView? = nil) {
        let parkedAt = parkedFrame(of: view), fill = contentHost.contentBounds(for: view)
        if AgentPageDrawnParking.install(content: view, in: contentHost, at: parkedAt ?? fill, fills: parkedAt == nil, cover: self) { needsLayout = true; return refreshNativeToolOwner() } // waited drawn: shows its last frame as it is
        guard view.superview === contentHost else {
            // Its final frame before the add (the add resizes nothing); an equal one is not set again (a Chromium page's resize is synchronous).
            if view.frame != fill { view.frame = fill }
            view.autoresizingMask = [.width, .height]
            contentHost.addSubview(view)
            refreshNativeToolOwner()
            if view is PaneParkableContent { view.isHidden = false } // parked in the pane it came from
            return
        }
        parked.removeAll { $0.view == nil || $0.view === view }
        if let frame = parkedFrame(of: view), frame != contentHost.bounds || contentHost.keepsOutOfTabRowInHold(view) {
            // A chat parked at the size it shows at (`layoutParked`) keeps it: the pane's next layout moves the host under the
            // tab row and puts the chat at its origin, same size (sized to the host first, its page jumped as it showed). The Home shown inside a key hold (`keepsOutOfTabRowInHold`) goes this way also when its parked frame IS the host's (the tab before was a chat in the tab row): with the fill mask it was held at the whole pane's size with its row while the host went under the strip.
            if view.frame != frame { view.frame = frame } // parked through a key hold or a layout motion (`layoutParked` waits for its end): one size, the one it shows at
            view.autoresizingMask = []
            needsLayout = true
        } else {
            if view.frame != fill { view.frame = fill }
            view.autoresizingMask = [.width, .height]
        }
        // Above what still shows (a backdrop or a held page); hidden parked
        // views stay where they are, so a switch moves no view.
        let subviews = contentHost.subviews
        if let mine = subviews.firstIndex(of: view),
           let above = subviews.lastIndex(where: { !$0.isHidden && $0 !== view && $0 !== leaving }), above > mine {
            contentHost.addSubview(view, positioned: .above, relativeTo: subviews[above])
        }
        if view is PaneParkableContent { view.isHidden = false }
    }

    /// The pane stops showing `view`: a terminal, browser, agent or internal page stays here, hidden; other
    /// content leaves the pane. A view another pane took is not touched.
    func retire(_ view: NSView) {
        guard view.superview === contentHost else { return }
        (view as? AgentPaneView)?.onNativeToolOwnerChange = nil
        (view as? AgentPaneView)?.onNativeToolMenuRequested = nil
        guard view is PaneParkableContent else {
            view.removeFromSuperview()
            refreshNativeToolOwner()
            return
        }
        // The keyboard never stays in a view that does not show: the window
        // takes it, and the focus model re-applies its target (the content
        // shown now), as when a view leaves the window.
        view.handKeyboardToWindow()
        (view as? PaneContentChrome)?.onPaneHeaderHeightChange = nil
        if !AgentPageDrawnParking.park(content: view) { view.isHidden = true } // a Chromium chat or internal page waits drawn
        // A hidden agent or internal page stays sized with the pane, so showing it again needs no redraw at a new
        // size (`AgentPageRedraw.awaits`). Terminals and browsers do no work while hidden: `install`
        // sets their frame. A page that shares the tab row is sized by `layoutParked` instead.
        if !(view is AgentPaneView || view is InternalPageView) || parkedFrame(of: view) != nil { view.autoresizingMask = [] }
        parked.removeAll { $0.view == nil || $0.view === view }
        parked.append(ParkedContent(view: view))
        prunePark()
    }

    /// Drops parked views that are gone, moved to another pane, or not
    /// `live` (a closed tab, a replaced view).
    func prunePark(live: ((NSView) -> Bool)? = nil, keeps: ((NSView) -> Bool)? = nil) {
        parked.removeAll { entry in
            guard let view = entry.view else { return true }
            guard view.superview === contentHost else {
                if view.superview == nil {
                    (view as? AgentPaneView)?.onNativeToolOwnerChange = nil
                    (view as? AgentPaneView)?.onNativeToolMenuRequested = nil
                }
                return true
            }
            guard view !== content else { return true }
            guard live?(view) ?? true else {
                (view as? AgentPaneView)?.onNativeToolOwnerChange = nil
                (view as? AgentPaneView)?.onNativeToolMenuRequested = nil
                if keeps?(view) != true { view.removeFromSuperview() } // kept: its owner moved it inside the window
                refreshNativeToolOwner()
                return true
            }
            return false
        }
    }

    /// The frame, in the content host, a parked page that shares the tab row (a chat) shows at:
    /// the whole pane when its tools fit the row, as `layout()` places it, else the area under the
    /// strip. Nil for any other view. The host itself is the area under the strip while a terminal
    /// or browser shows, so a chat sized with it shrank by the strip's height on every switch away
    /// and grew back on the switch to it: its page laid out twice and the transcript jumped.
    func parkedFrame(of view: NSView) -> NSRect? {
        guard view is PaneParkableContent, let row = view as? PaneTabRowSharing else { return nil }
        let strip = stripHeight
        let room = bounds.width - (strip > 0 ? toolbar?.view.paneWidthBesideChat(in: bounds.width) ?? 0 : 0)
        let shares = barPosition == .top && !hidesStrip && strip > 0 && row.drawsInTabRow(room: room)
        let shown = shares ? bounds : NSRect(x: 0, y: barPosition == .top ? strip : 0, width: bounds.width,
                                             height: max(0, bounds.height - strip))
        return contentHost.convert(shown, from: self)
    }

    /// Sizes the hidden pages that share the tab row to the frame they show at (`parkedFrame`), from `layout()` after the
    /// host's frame: a window resize still reaches them, a tab switch does not. Not in a live resize of the window or a
    /// layout motion (a divider drag, a spring; `held`, nil: read now): a Chromium page's resize is synchronous, and one
    /// per frame of each hidden page cost every frame of the drag. Its end sizes them once (``parkedLayoutRests()``); a
    /// show before it sizes the page it shows (`install`).
    func layoutParked(held: Bool? = nil) {
        if held ?? (window?.inLiveResize == true || sequence(first: self as NSView, next: \.superview).lazy.compactMap({ $0 as? LayoutRootView }).first?.isInLayoutMotion == true) { return }
        for entry in parked {
            guard let view = entry.view, view.superview === contentHost, view !== content, view.isHidden,
                  let frame = parkedFrame(of: view) else { continue }
            view.autoresizingMask = []
            if view.frame != frame { view.frame = frame }
        }
    }

    /// A live resize ended or a layout motion landed: the hidden pages take the size they show at, once.
    func parkedLayoutRests() { if !contentHost.isHolding { layoutParked(held: false) } }
    override func viewDidEndLiveResize() { super.viewDidEndLiveResize(); parkedLayoutRests() }

    /// Parked content whose tab closed, moved away or got a new view leaves the window. `liveContent`: the pane's tabs' content
    /// now (every kind: a page tab that parks is never dropped as closed); a browser tab keeps the pane's one browser chrome.
    func dropClosedParked(liveContent: () -> [TabContent]) {
        guard !parked.isEmpty else { return }
        let live = Set(liveContent().map { if case .browser = $0, let chrome = browserChrome.chrome { ObjectIdentifier(chrome) } else { ObjectIdentifier($0.view) } })
        prunePark(live: { live.contains(ObjectIdentifier($0)) }, keeps: keepsClosedPage) // only a closed tab's page is kept
    }

    /// Takes every parked view out of the pane (the pane goes away). When `keepsClosed` is true,
    /// untouched New Tab pages stay in the window's spare parking so the pool can recycle them.
    func dropParked(keepsClosed: Bool = false) {
        prunePark(live: { _ in false }, keeps: keepsClosed ? keepsClosedPage : nil)
    }
}

/// A divider or edge drag of the pane holds its hidden chats' sizes too (`layoutParked`), and a release that springs nothing
/// starts and ends no layout motion: the drag's end (`active` false: the pane's frame is final) sizes them once.
extension PaneContentView: PaneResizeGestureFollowing {
    func paneResizeGestureDidChange(active: Bool) { if !active { parkedLayoutRests() } }
    override func viewWillMove(toWindow newWindow: NSWindow?) { super.viewWillMove(toWindow: newWindow); paneResizeGestureFollowerWillMove(toWindow: newWindow) }
}
