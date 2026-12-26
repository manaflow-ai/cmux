import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextAppCore
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextFocus
import CmuxNextLayout
import CmuxNextSettings
import CmuxNextTabs
import CmuxNextWakeups

/// Opens what the person opened from a pane where ``LinkOpenPlacement`` says
/// (`layout.linkPlacement`): every link and path a terminal, an agent chat, Home or a page opens
/// in cmux comes here (``LinkRouter/openInCmux`` for web links, ``openFile(_:from:)`` for files,
/// ``openFolder(_:from:)`` for folders), so no surface picks its own pane.
/// An agent chat that is its screen's main pane (``MainPaneLayout``, `layout.mainPane`) never holds what it opens: that is a
/// tab in the column on its right, or the lone chat docks left to make that column.
///
/// A new tab for the pane on the right opens there, selected and focused. A web link's split is made
/// with its tab in one daemon commit where served (``SplitMake``); else a new split or column is made
/// by opening the tab unselected in the source pane and moving it there in one daemon move (`TabMoves`), the way an agent's tab reaches the column beside its chat (``AgentBesidePlacement``):
/// the source keeps showing what it showed, and its strip never lists the tab (``OutboundTab``).
@MainActor
final class LinkOpener {
    /// Opens the item in `pane`. `placed` is nil for a tab that shows in `pane` now (selected and
    /// focused); else the tab must open unselected and report its surface to `placed`, which moves
    /// it. Returns false when nothing opened (the opener reported why).
    typealias Make = @MainActor (_ pane: PaneController, _ placed: (@MainActor (SurfaceID) -> Void)?) -> Bool
    /// Opens the item straight in a new split of `pane` on `direction` and calls `finished` once the daemon
    /// answered; nil when `pane`'s daemon cannot (the open falls back to ``Make`` and a move).
    typealias SplitMake = @MainActor (_ pane: PaneController, _ direction: SplitDirection,
                                      _ finished: @escaping @MainActor (SurfaceID?) -> Void) -> Bool?

    /// How long a move waits for the store to list the new tab.
    static let listLimit: Duration = .seconds(30)

    /// The app's services (they own this opener and outlive it).
    private weak var services: AppServices?
    /// A pane a link's tab gives the focus back to when its close empties its pane (``returnPane(closing:in:emptiesPane:)``).
    private struct Return { let pane: LayoutPaneID; weak var content: WorkspaceContentController? }
    /// Each focused tab a click opened outside the pane it was clicked in, by surface: where it was
    /// clicked (a link here, the chat header's Changes, Preview or Files in AgentBesidePlacement).
    private var returns: [SurfaceID: Return] = [:]
    /// The setting, read on every open (``LinkPlacement/fallback`` before settings load).
    var placement: () -> LinkPlacement
    /// Every open on the right of a pane takes its turn here, one at a time per source pane, with
    /// ``AgentTabStore/openOnRight(of:origin:open:created:finished:)``'s (``RightColumnTurns``).
    let turns = RightColumnTurns()
    /// Set by an open's `make` that showed an existing tab instead of making one, read right after it
    /// returns (``moved(from:to:background:_:done:)``): synchronous, one open at a time.
    private var shownInPlace = false

    /// Called by a `make` that was given `placed` but showed a tab already there instead of making one.
    func openedInPlace() { shownInPlace = true }

    init(services: AppServices) {
        self.services = services
        placement = { [weak services] in services?.settings?.snapshot.linkPlacement ?? .fallback }
    }

    /// The pane an open from tab `key` (a tab id or resource id) starts from (``route(tab:)``): never another workspace's focused pane.
    func source(tab key: String?) -> PaneController? { route(tab: key).pane }
    func route(tab key: String?) -> LinkSourceRoute<PaneController> {
        services.map { services in let found = key.flatMap { key in services.locateTabOnAnyMachine(key) } // one lookup answers shown: and exists:
            return LinkSourceRoute<PaneController>.resolve(key: key, shown: { key in found.flatMap { services.paneController(for: $0.1) } ?? services.paneController(showingTab: key) }, exists: { _ in found != nil }, focused: { services.windows.active?.focusedPane }) } ?? .none
    }

    /// The pane showing `view` (a Home or agent chat, a cmux page) in any window, or nil: a click
    /// in it opens from that pane, never from whichever pane has focus.
    func source(containing view: NSView) -> PaneController? {
        guard let services else { return nil }
        return source(containing: view, in: services.windows.controllers.flatMap { $0.content.map { Array($0.panes.values) } ?? [] })
    }

    /// Pure: the pane among `panes` whose view holds `view`, or nil.
    func source(containing view: NSView, in panes: [PaneController]) -> PaneController? {
        panes.first { view === $0.view || view.isDescendant(of: $0.view) }
    }

    /// Where an item opened from `source` lands now, by ``LinkOpenPlacement``.
    /// A source that takes no tabs (Home's pinned dock) finds the pane on its right by the layout's
    /// column order (``LinkOpenPlacement/paneRight(of:columns:takesTabs:recency:)``), not by drawn
    /// frames, which miss a strip column that is scrolled or not laid out yet.
    /// `kind`: what opens, a terminal or a browser, which goes to a right-column pane already holding
    /// that kind (``RightColumnPlacement``); nil for anything else. `opening`: a link or a new tool (``LinkOpenPlacement/Opening``).
    func target(from source: PaneController, mainPane: Bool = true, besideChat: Bool = false, kind: RightColumnPlacement.Kind? = nil, opening: LinkOpenPlacement<LayoutPaneID>.Opening = .link) -> LinkOpenPlacement<LayoutPaneID>.Target {
        let content = source.workspace
        let width: (LayoutPaneID) -> CGFloat? = { content?.panes[$0].flatMap(Self.width(of:)) }
        let holds: (LayoutPaneID, RightColumnPlacement.Kind) -> Bool = { id, kind in content?.panes[id].map { Self.holds($0, kind) } ?? false }
        // A terminal or browser joins the nearest pane on the right already holding its kind, whichever pane the person or a link focused last.
        let holder = kind.flatMap { kind in content.flatMap { Self.nearestHolder(of: kind, beside: source.layoutPaneID, in: $0) } }
        if let services, let side = besideChat ? ChatColumnPlacement.resolve(from: source, services: services)
            : (mainPane ? MainPaneLayout.side(from: source, services: services) : nil) {
            switch side {
            case .tab(let pane):
                if let holder, holder != source.layoutPaneID { return .pane(holder) }
                // The strip column right of the docked chat is its right side: the same lower split (ux-owner 2026-10-30).
                let column = content.map { Self.rightPanes(beside: source.layoutPaneID, in: $0) } ?? []
                return LinkOpenPlacement<LayoutPaneID>.inColumn(right: pane, column: column, sourceWidth: Self.width(of: source), width: width,
                                                                kind: kind, holds: holds, opening: opening)
            case .dockChat: return .dockChat(source.layoutPaneID)
            case .here, .besideDock: break
            }
        }
        let takesTabs = source.stripModel.showsNewTabButton
        var column: [LayoutPaneID] = []
        let right = source.workspace.flatMap { content -> LayoutPaneID? in
            let takes: (LayoutPaneID) -> Bool = { content.panes[$0]?.stripModel.showsNewTabButton == true }
            if !takesTabs, let screen = content.layoutModel.screen(containing: source.layoutPaneID),
               let found = LinkOpenPlacement<LayoutPaneID>.paneRight(of: source.layoutPaneID,
                                                                     columns: screen.layout.visualColumns.map(\.root.panes),
                                                                     takesTabs: takes, recency: content.recentPanes) {
                return found
            }
            // The right column beside the source (RightColumnPlacement): a split below its one pane, else its lower pane.
            column = Self.rightPanes(beside: source.layoutPaneID, in: content)
            // `right` and `column` read the same screen's frames; should the neighbour rule still find none
            // (recency, a pane that takes no tabs), the measured column's top pane is the right side, so an
            // occupied column never reads as empty and splits right again (review of #28044 at 1cfd9d14).
            return PaneHandlers.neighbor(of: source.layoutPaneID, direction: .right, in: content).flatMap { takes($0) ? $0 : nil } ?? column.first
        }
        return LinkOpenPlacement(setting: besideChat ? .splitRight : placement()).target(source: source.layoutPaneID, takesTabs: takesTabs, right: right, column: column,
            sourceWidth: Self.width(of: source), width: width, kind: kind, holds: holds, left: besideChat || source.selectedTab?.showsPage != true ? nil : source.workspace.flatMap { PaneHandlers.neighbor(of: source.layoutPaneID, direction: .left, in: $0) }, holder: holder, opening: opening)
    }

    /// Whether the chat header's Terminal from `source` is one Split Right (one `split`, its stand-in pane at the press; ``AgentChatTabActions/run(_:cwd:on:)``), not a tab made in the chat's pane and moved: nothing is on its right, no open beside it is on its way, its pane has room, and its daemon shows a split at the press (`split-client-keys`).
    func terminalSplitsAtOnce(from source: PaneController) -> Bool { if case .splitRight = target(from: source, besideChat: true, kind: .terminal, opening: .tool), !turns.isBusy(beside: source.layoutPaneID), source.daemon.supports(DaemonCapability.splitClientKeys.rawValue), case .split = source.services.toolSplit(from: source.pane, edge: .right, byPerson: true) { true } else { false } }

    /// Opens through `make` where the rule puts it. `background`: the opened tab takes no focus.
    /// `mainPane` false: main pane layout does not apply (a chat, which belongs in the dock, not
    /// the column on its right). False with no source pane (no window) or when `make` refused.
    /// Opens beside one source run one at a time (``turns``): one asked for
    /// while another is still moving into place waits, answers true, and decides its place once that
    /// one has landed, from the column it made.
    @discardableResult
    func open(from source: PaneController?, background: Bool = false, mainPane: Bool = true, besideChat: Bool = false, kind: RightColumnPlacement.Kind? = nil,
              opening: LinkOpenPlacement<LayoutPaneID>.Opening = .link, focusing focus: FocusState.Target = .content, split: SplitMake? = nil, _ make: @escaping Make) -> Bool {
        guard let source = source ?? services?.windows.active?.focusedPane else { return false }
        var opened = true
        let now = turns.serially(beside: source.layoutPaneID) { [weak self, weak source] done in
            guard let self, let source else { return done() }
            opened = self.place(from: source, background: background, mainPane: mainPane, besideChat: besideChat, kind: kind, opening: opening, focusing: focus,
                                split: split, make, done: done)
        }
        return now ? opened : true
    }

    /// ``open(from:background:mainPane:_:)`` in its turn: `done` runs once the open has landed or
    /// failed, so the next open beside `source` reads the column it left.
    private func place(from source: PaneController, background: Bool, mainPane: Bool, besideChat: Bool, kind: RightColumnPlacement.Kind?, opening: LinkOpenPlacement<LayoutPaneID>.Opening, focusing focus: FocusState.Target,
                       split: SplitMake?, _ make: Make, done: @escaping @MainActor () -> Void) -> Bool {
        switch target(from: source, mainPane: mainPane, besideChat: besideChat, kind: kind, opening: opening) {
        case .pane(let id):
            defer { done() }
            return make(id == source.layoutPaneID ? source : source.workspace?.panes[id] ?? source, nil)
        case .splitRight:
            if let opened = split?(source, .right, { _ in done() }) { if !opened { done() }; return opened }
            return moved(from: source, to: .split(.right), background: background, focusing: focus, make, done: done)
        case .splitBelow(let id):
            // Made unselected in the pane on the right, which keeps showing what it shows, then moved below it.
            guard let right = source.workspace?.panes[id] else { defer { done() }; return make(source, nil) }
            if let opened = split?(right, .down, { _ in done() }) { if !opened { done() }; return opened }
            return moved(from: right, to: .split(.bottom), background: background, focusing: focus, make, done: done)
        case .newColumn:
            return moved(from: source, to: .besideColumn, background: background, focusing: focus, make, done: done)
        case .besideDock:
            // A lone pinned dock closed to tabs: the daemon makes a tab aimed at it in a new column
            // right of it. Home's dock takes tabs, so the tab is made there and moves to the right,
            // left out of the dock's strip on the way (``OutboundTab``): it first shows on the right. Split-first: one create.
            if let opened = split?(source, .right, { _ in done() }) { if !opened { done() }; return opened }
            guard source.isOpenPinnedDockPane else { defer { done() }; return make(source, nil) }
            let outbound = OutboundTab.begin(in: source)
            shownInPlace = false
            let made = outbound.started(make(source) { [weak self, weak source] surface in
                guard let self, let source else { done(); return outbound.finish(moved: false) }
                self.moveBeside(surface, from: source, focus: !background, outbound: outbound, then: done)
            })
            return ended(made, outbound, done)
        case .dockChat:
            let outbound = OutboundTab.begin(in: source)
            shownInPlace = false
            let made = outbound.started(make(source) { [weak source] surface in
                guard let source else { done(); return outbound.finish(moved: false) }
                outbound.made(surface)
                MainPaneLayout.dockChat(of: source, keeping: surface, focus: !background, services: source.services, outbound: outbound) { _ in done() }
            })
            return ended(made, outbound, done)
        }
    }

    /// After an open's `make`: a refusal, or a tab shown where it already was (``shownInPlace``), moves
    /// nothing, so its turn ends now; else the move ends it.
    private func ended(_ made: Bool, _ outbound: OutboundTab, _ done: @MainActor () -> Void) -> Bool {
        if made, shownInPlace {
            shownInPlace = false
            outbound.finish(moved: false)
        } else if made {
            return true
        }
        done()
        return made
    }

    /// `make`'s tab in a new split of `pane` on `edge`, focused there: made unselected in `pane` and kept out of
    /// its strip on the way (``OutboundTab``), so it first shows in its split. A Cloud v2 chat's machine terminal
    /// or browser split off a machine tab (Cmd-D, Cmd-Shift-D): its tab is made by the chat's page, not by a split
    /// command, and showed in the pane it was split from for the round trip (the person, 2026-12-06: "it creates a
    /// terminal in the same pane and then migrates to the split").
    func openInSplit(of pane: PaneController, edge: PaneEdge, focusing focus: FocusState.Target = .content, _ make: Make) -> Bool {
        moved(from: pane, to: .split(edge), background: false, focusing: focus, make, done: {})
    }

    /// `make`'s tab, made unselected in `pane` and kept out of its strip (``OutboundTab``), moved to
    /// `destination`; `done` once the move has landed or failed.
    private func moved(from pane: PaneController, to destination: Destination, background: Bool, focusing focus: FocusState.Target = .content, _ make: Make,
                       done: @escaping @MainActor () -> Void) -> Bool {
        let outbound = OutboundTab.begin(in: pane)
        shownInPlace = false
        let made = outbound.started(make(pane) { [weak self, weak pane] surface in
            guard let self, let pane else { done(); return outbound.finish(moved: false) }
            self.move(surface, from: pane, to: destination, focus: !background, target: focus, outbound: outbound, then: done)
        })
        return ended(made, outbound, done)
    }

    /// A web link in a cmux browser tab (``LinkRouter/openInCmux``), as Chrome opens a clicked
    /// link (Leo 2026-10-21). In the source's own pane the clicked tab is its opener: the new tab
    /// goes right after it and its close selects it again (``BrowserTabOpeners``). A focused tab
    /// anywhere else gives the focus back to the source when its close empties its pane (``returnPane(closing:in:emptiesPane:)``).
    /// `reusesTab` (an agent chat's links and cards): a page the pane on the right already shows is
    /// selected there instead of opened again; a terminal's Cmd-click stays a new, fresh tab.
    /// `revealing` (a terminal program's link, ``LinkRouter/openProgramLink``): a `background` tab still shows where it lands, selected in the pane on the right or made in its new split, and the keyboard stays in `source`. `shownHere` (a sign-in page, ``openSignInPage(_:beside:)``): a tab that lands in `source`'s own pane is selected and focused there, never hidden, and `shownHere` hears its surface.
    @discardableResult
    func openWeb(_ url: URL, from source: PaneController?, background: Bool, reusesTab: Bool = false, revealing: Bool = false,
                 adopting page: (any BrowserTab)? = nil, profile: String? = nil, prepare: (@MainActor () -> Bool)? = nil, shownHere: (@MainActor (SurfaceID) -> Void)? = nil) -> Bool {
        let from = source ?? services?.windows.active?.focusedPane
        // The person's intent: an agent's open in flight (AgentBesidePlacement) yields to it.
        if !background { _ = from?.workspace?.beginFocusIntent() }
        // The same link clicked again (a chat's PR link or card): the pane on the right selects the
        // tab it already has for that page instead of piling up another (Austin 2026-10-25, eleven
        // tabs of one PR). Any pane of the right column counts, not only the one this open would use
        // (LinkOpenPlacement.reusePanes). A tab in the source's own pane stays Chrome's: each click is a new tab.
        if reusesTab, !background, let from, let content = from.workspace,
           let found = LinkOpenPlacement<LayoutPaneID>.reusePanes(target: target(from: from, kind: .browser), column: Self.rightPanes(beside: from.layoutPaneID, in: content),
                                                                  source: from.layoutPaneID)
               .lazy.compactMap({ id in content.panes[id].flatMap { pane in self.browserTab(showing: url, in: pane).map { (pane: pane, tab: $0) } } }).first {
            let (pane, shown) = (found.pane, found.tab)
            // As for a new tab clicked open there: its close, emptying that pane, gives the focus back.
            returnFocus(of: shown.surface, to: from.layoutPaneID, in: content)
            pane.select(StripTabID(shown.id)); pane.focusContent()
            return true
        }
        if CloudChatFocus.openWebLinkIfCloud(url, from: from, background: background, revealing: revealing, adopting: page, prepare: prepare, profile: profile, shownHere: shownHere, services: services) { return true }
        let split = page == nil && (!background || revealing) ? browserSplit(url, returningTo: from, keepsFocus: background) : nil
        return open(from: from, background: background, kind: .browser, split: split) { [weak self, weak from] pane, placed in
            guard prepare?() != false else { page?.close(); return false }
            let here = pane === from && placed == nil, quiet = background && !(here && shownHere != nil)
            // A pane-local tab keeps Chrome's opener relationship. When placement moves the new
            // tab into another pane, the source pane must not claim it as a child; the placement
            // callback owns focus and insertion for that destination.
            let opener = here ? pane.selectedTab?.surface : nil
            let back = background || here ? nil : from
            var then = here ? shownHere : placed
            if revealing, background, placed == nil, !here { then = { @MainActor [weak pane] surface in pane?.selectWhenReportedKeepingFocus(surface: surface) } }
            if back != nil {
                then = { @MainActor [weak self, weak back] surface in
                    if let back, let content = back.workspace { self?.returnFocus(of: surface, to: back.layoutPaneID, in: content) }
                    placed?(surface)
                }
            }
            // A tab no command can move shows here, where it is made: waiting for its move left it unselected for good.
            let moves = placed != nil && !PaneBrowserTabOpener(controller: pane).makesUnmovableTab
            if placed != nil, !moves { self?.openedInPlace() }
            let opened = pane.newBrowserTab(url: page == nil ? url : nil, engine: page?.engineKind.rawValue, adopting: page,
                                           background: quiet || moves, profile: profile, opener: opener,
                                           placementOwner: moves, then: then)
            if !opened { page?.close() }
            return opened
        }
    }

    /// A provider's sign-in page (Settings > Accounts, onboarding) beside the pane showing `view` and its code (none: the front window's focused pane), as a program's link opens; where nothing beside it takes the page, selected in that pane with the keyboard, so the copied code pastes. The answer, once the sign-in ended (finished, cancelled or expired), selects the code's tab again while that page is still the one shown there, then closes the page it opened while it is on the page's host or one of `hosts` (``SignInPageTab``). `landed` hears, once the open's turn ended, the pane showing the page (a pane of the source's workspace whose tabs hold it, else the source).
    func openSignInPage(_ url: URL, beside view: NSView?, stillOn hosts: [String] = [], landed: (@MainActor (PaneController) -> Void)? = nil) -> @MainActor () -> Void { let source = view.flatMap { self.source(containing: $0) } ?? services?.windows.active?.focusedPane, shown = source?.selectedTab?.id, content = source?.workspace, before = Set(content?.panes.values.flatMap { $0.pane.tabs.map(\.id) } ?? []); var page: SurfaceID?; openWeb(url, from: source, background: true, revealing: true, shownHere: { page = $0 })
        if let landed, let source { turns.serially(beside: source.layoutPaneID) { [weak source] done in defer { done() }; guard let source else { return }; landed(source.workspace?.panes.values.first { $0 !== source && $0.pane.tabs.contains { tab in tab.kind == .browser && tab.url.flatMap(URL.init(string:)).map { BrowserTabMatch.samePage($0, url) } == true } } ?? source) } }; return { [weak self, weak source, weak content] in if let source, let page, let shown, source.selectedTab?.surface == page { source.select(StripTabID(shown)) }; let made = (content.map { Array($0.panes.values) } ?? []).flatMap { pane in pane.pane.tabs.filter { $0.kind == .browser && !before.contains($0.id) && !ProvisionalTab.isProvisional($0.id) }.map { tab in (id: tab.id, shown: [self?.services?.cache.existingBrowser(tab.id)?.tab.state.url, tab.url.flatMap(URL.init(string:))], pane: pane) } }; if let id = SignInPageTab.toClose(made.map { (id: $0.id, shown: $0.shown) }, of: url, hosts: hosts) { made.first { $0.id == id }?.pane.close([StripTabID(id)]) } } }

    /// The same placement for a sign-in page with a machine-specific callback route.
    func openSignInPage(_ url: URL, from source: PaneController?, adopting page: (any BrowserTab)? = nil,
                        profile: String? = nil, prepare: (@MainActor () -> Bool)? = nil) -> (@MainActor () -> Void)? {
        let shown = source?.selectedTab?.id
        var selectedPage: SurfaceID?
        guard openWeb(url, from: source, background: true, revealing: true, adopting: page, profile: profile, prepare: prepare,
                      shownHere: { selectedPage = $0 }) else { return nil }
        return { [weak source] in
            if let source, let selectedPage, let shown, source.selectedTab?.surface == selectedPage {
                source.select(StripTabID(shown))
            }
        }
    }

    /// A web page at `url` (nil: the New Tab page) made straight in a new split, never in the source first (Leo 2026-11-03); its close gives the focus back to `from`. Nil, so the open makes and moves (which refuses or opens a column), from a chat dock or a pane with no room (#23032 review); Home's dock alone needs no room. `keepsFocus`: the new split's tab takes no focus (a terminal program's background link).
    func browserSplit(_ url: URL?, profile: String? = nil, returningTo from: PaneController? = nil, keepsFocus: Bool = false) -> SplitMake {
        { [weak self, weak from] (pane: PaneController, direction: SplitDirection, finished: @escaping @MainActor (SurfaceID?) -> Void) -> Bool? in
            let opener = PaneBrowserTabOpener(controller: pane), room = pane.services.splitRoom(for: pane.pane, edge: direction == .right ? .right : .bottom)
            guard direction == .right && opener.opensBesideDockInSplit || opener.opensInSplit && { if case .split = room { true } else { false } }() else { return nil }
            return pane.newBrowserTab(url: url, profile: profile, split: BrowserTabSplitRequest(direction: direction, keepsFocus: keepsFocus) { [weak self, weak from] surface in
                if let surface, let from, let content = from.workspace { self?.returnFocus(of: surface, to: from.layoutPaneID, in: content) }; finished(surface)
            })
        }
    }

    /// A browser tab of `pane` showing `url`'s page (``BrowserTabMatch/samePage(_:_:)``) at the same
    /// fragment, so a link to a comment still opens at it: the live page first, else the daemon's record.
    func browserTab(showing url: URL, in pane: PaneController) -> TabModel? {
        pane.pane.tabs.first { tab in
            guard tab.kind == .browser, !ProvisionalTab.isProvisional(tab.id),
                  let shown = services?.cache.existingBrowser(tab.id)?.tab.state.url ?? tab.url.flatMap(URL.init(string:)) else { return false }
            return BrowserTabMatch.samePage(shown, url) && shown.fragment == url.fragment
        }
    }

    /// Selects the tab of `window` that shows `url` already, in any pane; false when none does.
    func reveal(_ url: URL, in window: WindowController?) -> Bool {
        for pane in window?.content.map({ Array($0.panes.values) }) ?? [] {
            let own = pane.state?.localBrowserTabs[pane.paneKey].first { tab in
                services?.cache.existingBrowser(tab.id)?.tab.state.url.map { BrowserTabMatch.samePage($0, url) } ?? false
            }
            guard let id = own?.id ?? browserTab(showing: url, in: pane)?.id else { continue }
            pane.select(StripTabID(id)); pane.focusContent()
            return true
        }
        return false
    }

    /// Records that closing `surface`'s tab gives the focus back to pane `pane` of `content`.
    func returnFocus(of surface: SurfaceID, to pane: LayoutPaneID, in content: WorkspaceContentController) {
        returns = returns.filter { $0.value.content != nil }
        returns[surface] = Return(pane: pane, content: content)
    }

    /// The pane tab `id` of `pane` gives the focus back to as it closes: the pane it was clicked
    /// open from (``returnFocus(of:to:in:)``), when the close empties `pane` (`emptiesPane`, so the
    /// pane goes away with it), `pane` has the focus and that pane still shows in the same
    /// workspace. Nil otherwise. The record is spent either way.
    /// While `pane` has other tabs the focus stays in it, on the tab the close selects: Leo
    /// 2026-10-21, "when i close a tab in the browser then it refocuses immediately back to the
    /// agent pane", so his next Cmd-W closed the agent chat instead of the next browser tab.
    func returnPane(closing id: StripTabID, in pane: PaneController, emptiesPane: Bool) -> PaneController? {
        returns = returns.filter { $0.value.content != nil }
        guard let surface = pane.tab(id)?.surface, let back = returns.removeValue(forKey: surface), emptiesPane,
              let content = pane.workspace, back.content === content, back.pane != pane.layoutPaneID,
              content.focusedPane === pane else { return nil }
        return content.panes[back.pane]
    }

    /// A file: the Markdown page, the code editor or the browser tab's preview (``FilePageOpener``).
    /// A tab that already shows the file is selected where it is. False when it did not open (the
    /// refusal shows). `position` (a Find result): the code editor opens with the cursor there.
    /// `machine`: the file lives on that machine; nil or the local daemon opens this Mac’s file.
    @discardableResult
    /// `asText` (Open as Text, u9489): a page cmux renders (Markdown, HTML, SVG) opens as its source
    /// in the code editor, placed as any open is. `besideChat`: on the chat's right whatever `layout.linkPlacement` says (a viewer opened on a chat).
    func openFile(_ file: URL, on machine: DaemonService? = nil, from source: PaneController?, markdown: Bool = false, asText: Bool = false,
                  at position: FilePosition? = nil, besideChat: Bool = false, noFollow: Bool = false) -> Bool {
        open(from: source, besideChat: besideChat) { [weak self] pane, placed in
            // A tab that already shows the file is selected where it is and never reports to `placed`:
            // it says so, so its turn ends now (review of the #28044 carry at 1eb458cf).
            var inPlace: (@MainActor () -> Void)?
            if placed != nil { inPlace = { self?.openedInPlace() } }
            if let machine, !machine.isLocal {
                return pane.services.viewers.openFile(file, on: machine, in: pane, asText: asText, at: position, noFollow: noFollow,
                                                      placed: placed, shownInPlace: inPlace)
            }
            return pane.services.viewers.openFile(file, in: pane, markdown: markdown, asText: asText, at: position, placed: placed,
                                                  shownInPlace: inPlace)
        }
    }

    /// An action's file open beside the chat `source` shows (``ViewerService/openFile(_:on:from:userChose:asText:)``). An open
    /// that waits its turn behind another beside the chat runs later: in this run's scope (a script's open never takes the
    /// focus), and a refusal then goes to `late`, as the action already answered. Returns the refusal of an open made now.
    func openViewerFile(_ file: URL, on machine: DaemonService?, from source: PaneController, opener: FilePageOpener, userChose: Bool,
                        asText: Bool, late: @escaping @MainActor (String) -> Void) -> String? {
        let scope = ActionRunScope.current, answer = ViewerOpenAnswer()
        let make: Make = { [weak self] target, placed in
            ActionRunScope.carrying(scope) { () -> Bool in
                var inPlace: (@MainActor () -> Void)?
                if placed != nil { inPlace = { self?.openedInPlace() } }
                let reason: String?
                if let machine {
                    reason = opener.open(file, on: machine, in: target, userChose: userChose, asText: asText, placed: placed, shownInPlace: inPlace)
                } else {
                    reason = opener.open(file, in: target, userChose: userChose, asText: asText, placed: placed, shownInPlace: inPlace)
                }
                if answer.answered, let reason { late(reason) } else { answer.refusal = reason }
                return reason == nil
            }
        }
        open(from: source, background: !ActionRunScope.viewChangeAllowed(), besideChat: true, make)
        answer.answered = true
        return answer.refusal
    }

    /// What ``openViewerFile(_:on:from:opener:userChose:asText:late:)``'s open answered, and whether the action had.
    @MainActor private final class ViewerOpenAnswer {
        var refusal: String?
        var answered = false
    }

    /// A folder: a terminal there. In a new split it is the split's own terminal (Split Right with
    /// that folder); a column or the pane on the right gets a terminal tab.
    func openFolder(_ path: String, from source: PaneController?) {
        guard let source = source ?? services?.windows.active?.focusedPane else { return }
        // In its turn beside `source`, like every open on the right (RightColumnTurns). A split's
        // terminal is made in the pane it splits and moved there, as a New Tab page's terminal is.
        turns.serially(beside: source.layoutPaneID) { [weak self, weak source] done in
            guard let self, let source else { return done() }
            let terminal: Make = { pane, placed in
                // The move owns selection, so the terminal never shows in the source first (as a link's browser tab).
                pane.newTerminalTab(cwd: path, placementOwner: placed != nil, then: placed)
                return true
            }
            switch self.target(from: source, kind: .terminal) {
            case .pane(let id):
                (source.workspace?.panes[id] ?? source).newTerminalTab(cwd: path)
                done()
            case .besideDock:
                source.workspace?.newColumn(after: source.layoutPaneID, options: SpawnOptions(cwd: path, size: source.workspace.flatMap { workspaceProjectedNewColumnTerminalSize($0, after: source.layoutPaneID) }, workspace: source.workspace?.workspace.key))
                done()
            case .dockChat:
                // The chat docks and leaves the folder's terminal in its pane, in one daemon commit.
                let spawn = SpawnOptions(cwd: path, size: source.newTerminalSize, workspace: source.workspace?.workspace.key)
                ChatColumnPlacement.route(from: source, respawn: .terminal(spawn), services: source.services)?.newTerminalTab(cwd: path)
                done()
            case .splitRight, .newColumn:
                // A split on the source's right, for New Column too, as Split Right with that folder made it.
                _ = self.moved(from: source, to: .split(.right), background: false, terminal, done: done)
            case .splitBelow(let id):
                // The pane on the right keeps what it shows: the folder's terminal is a split below it.
                _ = self.moved(from: source.workspace?.panes[id] ?? source, to: .split(.bottom), background: false, terminal, done: done)
            }
        }
    }

    /// Where ``move(_:from:to:focus:outbound:)`` takes a new tab.
    enum Destination {
        /// A new split of the tab's pane on this side.
        case split(PaneEdge)
        /// A new column right of the tab's pane, sized and placed like an agent's beside its chat.
        case besideColumn
        /// A new column after the daemon column (nil: after the tab's own column).
        case column(after: DaemonColumnID?)
        /// A new dock band on this edge of the tab's screen.
        case dock(CmuxNextLayout.DockEdge)
    }

    /// Opens a link dragged out of a chat (``LinkDragItem``) where it was dropped (``LinkDropPlan``)
    /// in `content`: a tab in the pane, or a tab opened there unselected and moved in one daemon
    /// move into the new split, column or dock. False when the target pane is gone or nothing opened.
    @discardableResult
    func drop(_ item: LinkDragItem, plan: LinkDropPlan, in content: WorkspaceContentController) -> Bool {
        let anchor: LayoutPaneID?, destination: Destination?
        switch plan {
        case .tab(let pane):
            anchor = pane; destination = nil
        case .split(let pane, let edge):
            anchor = pane; destination = .split(edge)
        case .column(let screen, let after):
            let columns = content.layoutModel.screens.first { $0.id == screen }?.layout.columns ?? []
            let column = after.flatMap { id in columns.first { $0.id == id } } ?? columns.last { $0.dock == nil }
            anchor = column?.root.panes.last
            destination = .column(after: column.flatMap { content.handles.columns[$0.id] })
        case .dock(let screen, let edge):
            anchor = content.layoutModel.screens.first { $0.id == screen }?.layout.panes.first
            destination = .dock(edge)
        }
        guard let anchor, let pane = content.panes[anchor] else { return false }
        let make: Make = { pane, placed in
            switch item {
            case .web(let url): return pane.newBrowserTab(url: url, background: placed != nil,
                                                          placementOwner: placed != nil, then: placed)
            case .file(let url): return pane.services.viewers.openDropped(url, in: pane, placed: placed)
            }
        }
        guard let destination else { return make(pane, nil) }
        let outbound = OutboundTab.begin(in: pane)
        return outbound.started(make(pane) { [weak self, weak pane] surface in
            guard let self, let pane else { return outbound.finish(moved: false) }
            self.move(surface, from: pane, to: destination, focus: true, outbound: outbound)
        })
    }

    /// Moves new tab `surface`, made in `source`, to a new column right of it, focusing `target` in
    /// it when `focus` (Home's dock, which takes tabs, opens its tools beside itself this way).
    /// `outbound`, begun before the tab was made, keeps it out of `source`'s strip until it has moved.
    /// `then` runs once the move has landed or failed.
    func moveBeside(_ surface: SurfaceID, from source: PaneController, focus: Bool, target: FocusState.Target = .content,
                    outbound: OutboundTab? = nil, then: (@MainActor () -> Void)? = nil) {
        move(surface, from: source, to: .besideColumn, focus: focus, target: target, outbound: outbound, then: then)
    }

    /// Moves the new tab on `surface` out of `source` to `destination` (a new split, column or dock)
    /// once the store lists it, then focuses it unless not `focus`. Until then `source`'s strip leaves it
    /// out when `outbound` is supplied. A failed move selects it where it is, so it never stays hidden.
    /// `then` runs once the move has landed or failed.
    private func move(_ surface: SurfaceID, from source: PaneController, to destination: Destination, focus: Bool,
                      target: FocusState.Target = .content, outbound: OutboundTab? = nil, then: (@MainActor () -> Void)? = nil) {
        outbound?.made(surface)
        let services = source.services, store = source.daemon.store
        let intent = focus ? source.workspace?.beginFocusIntent() : nil
        let window = source.view.window
        let input = services.keyRouter.creationInputCoordinator
        let keys = focus ? input.continueCreation(in: window, generation: intent) : nil
        if keys != nil, let intent {
            // The source still holds the tab: only the destination may satisfy this focus request.
            source.workspace?.expectFocus(on: surface, target: target, awayFrom: source.paneKey, generation: intent)
        }
        services.registry.track(Task { @MainActor [weak source] () -> ActionWorkFailure? in
            var landed = false
            defer { input.resolve(keys, landed: landed, in: window); then?() }
            let listed = Task { @MainActor () -> TabModel? in
                if let tab = store.tab(surface: surface) { return tab }
                // `tabListRevision`: the tracked read hears the tab appear (AppServices.locateTab).
                for await found in ObservationStream({ _ = store.tabListRevision; return store.tab(surface: surface) != nil }) where found {
                    return store.tab(surface: surface)
                }
                return nil
            }
            let bound = DemandTimer(owner: "LinkOpener.tabListed")
            bound.schedule(after: Self.listLimit) { @MainActor in listed.cancel() }
            let found = await listed.value
            bound.cancel()
            guard let tab = found, let source, let anchor = store.pane(holding: tab) else {
                outbound?.finish(moved: false)
                return "link open: the new tab did not open"
            }
            // An open in the background keeps the focus where it is: the daemon's move would focus the tab.
            let keepFocus = !focus
            let moved = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                switch destination {
                case .besideColumn:
                    let after = store.scrollingColumn(holding: anchor)
                    TabMoves.toNewColumn(tab, anchor: anchor, afterColumn: after, services: services, keepFocus: keepFocus) { done.resume(returning: $0) }
                case .column(let after):
                    TabMoves.toNewColumn(tab, anchor: anchor, afterColumn: after, services: services, keepFocus: keepFocus) { done.resume(returning: $0) }
                case .split(let edge):
                    TabMoves.toNewSplit(tab, pane: anchor, edge: edge, services: services, keepFocus: keepFocus) { done.resume(returning: $0) }
                case .dock(let edge):
                    TabMoves.toNewDockColumn(tab, anchor: anchor, edge: edge, services: services) { done.resume(returning: $0) }
                }
            }
            let column = if case .besideColumn = destination { true } else { false }
            outbound?.finish(moved: moved)
            if moved {
                if let intent { source.workspace?.expectFocus(on: surface, target: target, awayFrom: source.paneKey, generation: intent) }
                if column { await AgentBesidePlacement.revealMoved(tab.id, from: anchor, services: services) }
                landed = true
                return nil
            }
            source.select(StripTabID(tab.id))
            if focus { source.focusContent() }
            landed = focus
            return "link open: the move to the right failed (see the app log)"
        })
    }
}

/// The right column beside a pane as the window shows it, for ``RightColumnPlacement``: the panes
/// that start at its right edge and overlap its height, top to bottom. Only panes that take new
/// tabs count. Every open on the right of a pane takes its turn in ``LinkOpener/turns``.
extension LinkOpener {
    static func holds(_ pane: PaneController, _ kind: RightColumnPlacement.Kind) -> Bool { holds(tabs: pane.pane.tabs, kind) }
    static func holds(tabs: [TabModel], _ kind: RightColumnPlacement.Kind) -> Bool { tabs.contains { kind.isHeld(by: $0, document: $0.page == InternalPageID.diff.rawValue) || (kind == .browser && $0.page == InternalPageID.github.rawValue) } }
    static func nearestHolder(of kind: RightColumnPlacement.Kind, beside source: LayoutPaneID, in content: WorkspaceContentController) -> LayoutPaneID? { guard let screen = content.layoutModel.screen(containing: source) else { return nil }; let columns = screen.layout.visualColumns.map(\.root.panes); let ordered = columns.isEmpty ? [screen.layout.panes] : columns; return LinkOpenPlacement<LayoutPaneID>.nearestHolder(of: kind, source: source, columns: ordered, frames: content.layoutView.navigationFrames(ofScreenContaining: source), holds: { id, kind in content.panes[id].map { $0.stripModel.showsNewTabButton && holds($0, kind) } ?? false }) }
    static func rightPanes(beside source: LayoutPaneID, in content: WorkspaceContentController) -> [LayoutPaneID] { RightColumnPlacement.column(beside: source, frames: content.layoutView.navigationFrames(ofScreenContaining: source)).filter { content.panes[$0]?.stripModel.showsNewTabButton == true } }

    /// The right column beside `source`, measured: its panes (layout pane ids) and their widths.
    static func rightColumn(beside source: PaneController) -> RightColumnPlacement.Column {
        guard let content = source.workspace else { return .init(sourceWidth: width(of: source)) }
        let panes = rightPanes(beside: source.layoutPaneID, in: content)
        var widths: [String: CGFloat] = [:], kinds: [String: Set<RightColumnPlacement.Kind>] = [:]
        for pane in panes {
            widths[pane.rawValue] = content.panes[pane].flatMap(width(of:))
            kinds[pane.rawValue] = content.panes[pane].map { pane in Set([.terminal, .browser, .document].filter { holds(pane, $0) }) }
        }
        return .init(sourceWidth: width(of: source), panes: panes.map(\.rawValue), widths: widths, kinds: kinds)
    }

    /// `pane`'s width once its layout lands (``LayoutRootView/restingContentWidth(of:)``), what every open on the
    /// right reads (links, and agent opens through ``rightColumn(beside:)``). Not its view's bounds: right after a
    /// split the source still shows its old width and the new pane a sliver, so a link opened at once in a narrow
    /// window split below the pane on the right instead of a tab in it (review of #29787 at 29861047). Nil for a
    /// pane its workspace has not laid out (its view's 400 pt placeholder is no measure, so it sets no floor:
    /// fleet runs of #28044 at 8e520360 and caf8e69e, SideOpenStripTests' windowless pane opened links in place).
    static func width(of pane: PaneController) -> CGFloat? {
        pane.workspace?.layoutView.restingContentWidth(of: pane.layoutPaneID)
    }
}
