import CmuxMobileTerminal
import Foundation
import QuartzCore

/// Keeps terminal cards current while the grid shows.
///
/// A tab not opened in this launch shows the Mac's screen as text: asked for when its card is
/// prepared (at most every 3 s per tab), whenever the grid opens, and again after a read that
/// brought nothing. While the grid is visible, a card follows its terminal: the page on screen is
/// captured again after it draws, and any other terminal the Mac says drew output is read again,
/// about once a second. A grid whose terminals are quiet asks the Mac nothing and runs no timer,
/// and no card changes while the grid scrolls.
@MainActor
final class TerminalCardRefresh {
    private let source: any TerminalSource
    private let hosts: TerminalHosts
    /// When each card's screen text is asked for.
    private var reads = TerminalCardScreenRefresh()
    private var live = TerminalCardLiveRefresh()
    private var ticking: Task<Void, Never>?
    /// The workspace's terminal tabs the grid shows, by id.
    private var gridTabs: [String: (tab: WorkspaceTab, workspace: Workspace)] = [:]
    /// Screen reads that came back while the grid scrolled, newest per tab.
    private var held: [String: (model: TerminalModel, text: String, live: Bool)] = [:]

    init(source: any TerminalSource, hosts: TerminalHosts) {
        self.source = source
        self.hosts = hosts
        source.observeOutput { [weak self] tabID, macID in self?.macOutput(tabID: tabID, macID: macID) }
    }

    // MARK: The grid's life

    /// The grid is about to open over `active`: every terminal tab gets its card's terminal and
    /// asks the Mac for its screen now, so none shows an old saved frame; the page on screen
    /// becomes a picture.
    func gridWillAppear(active: WorkspaceTab?, tabs: [WorkspaceTab], in workspace: Workspace) {
        let terminals = tabs.filter { $0.kind == .terminal }
        gridTabs = Dictionary(terminals.map { ($0.id, ($0, workspace)) }, uniquingKeysWith: { first, _ in first })
        hosts.settle(workspace: workspace, open: Set(tabs.map(\.id)))
        for tab in terminals {
            let slot = hosts.cardSlot(for: tab, in: workspace)
            if tab.id == active?.id, hosts.hasPage(tab.id) {
                // The still is composed off the main thread, never in the zoom's first frame.
                slot.host.prepareCard()
            } else {
                readScreen(of: tab, in: workspace, model: slot.host.model, gridOpening: true)
            }
        }
    }

    /// A card is being drawn for a tab the grid was not opened with (a tab made while it shows).
    func noteCard(_ tab: WorkspaceTab, in workspace: Workspace, model: TerminalModel) {
        guard gridTabs[tab.id] == nil else { return }
        gridTabs[tab.id] = (tab, workspace)
        // After this view update: a card's body starts nothing.
        Task { @MainActor [weak self, weak model] in
            guard let self, let model else { return }
            self.readScreen(of: tab, in: workspace, model: model)
        }
    }

    /// The grid became visible in the foreground app (true), or a page covered it or the app left
    /// the foreground (false).
    func gridVisibilityChanged(_ visible: Bool) {
        guard visible != live.isVisible else { return }
        live.setVisible(visible, now: CACurrentMediaTime())
        ticking?.cancel()
        ticking = nil
        // A grid that hid mid-scroll never reports its stop: nothing shows the cards now, so what
        // was held lands here instead of staying held.
        if !visible {
            live.setScrolling(false, now: CACurrentMediaTime())
            applyHeld()
        }
        wake()
    }

    /// The grid started or stopped scrolling: no card changes in a scroll frame.
    func gridScrollingChanged(_ scrolling: Bool) {
        live.setScrolling(scrolling, now: CACurrentMediaTime())
        if !scrolling { applyHeld() }
        wake()
    }

    func forget(_ tabID: String) {
        gridTabs[tabID] = nil
        held[tabID] = nil
    }

    // MARK: The Mac's screen as text

    /// `live`: the grid's own refresh, which also asks for a started tab whose page is off
    /// screen, at the grid's shorter interval.
    private func readScreen(of tab: WorkspaceTab, in workspace: Workspace, model: TerminalModel, gridOpening: Bool = false, live isLive: Bool = false) {
        guard source.servesMacs, isLive || !model.pageStarted else { return }
        let interval = isLive ? TerminalCardLiveRefresh.screenTextInterval : TerminalCardScreenRefresh.interval
        guard let request = reads.begin(tab.id, now: Date(), gridOpening: gridOpening, interval: interval) else {
            // One is still out: output after it began waits for the next read.
            if isLive { live.readAgain(tab.id, now: CACurrentMediaTime()) }
            return
        }
        live.reading(tab.id)
        let ref = source.ref(tab, in: workspace)
        Task { @MainActor [weak self, weak model, source] in
            let text = await source.screenText(ref)
            guard let self else { return }
            guard let text else {
                self.reads.failed(tab.id, request: request)
                if isLive {
                    self.live.readAgain(tab.id, now: CACurrentMediaTime())
                    self.wake()
                }
                return
            }
            // A slower older reply never replaces a newer card text.
            guard self.reads.finished(tab.id, request: request) else { return }
            guard let model, isLive || !model.pageStarted else { return }
            // The grid is scrolling: the card keeps what it shows, and the text lands once it stops.
            if self.live.isScrolling {
                self.held[tab.id] = (model, text, isLive)
                return
            }
            Self.apply(text, to: model, live: isLive)
        }
    }

    /// Unchanged text is only re-dated (still the Mac's screen now), so an unchanged card is not
    /// drawn again every second.
    private static func apply(_ text: String, to model: TerminalModel, live: Bool) {
        if model.cardScreenText != text { model.cardScreenText = text } else if live { model.confirmCardScreenText() }
    }

    private func applyHeld() {
        guard !held.isEmpty else { return }
        let landed = held
        held = [:]
        for (id, entry) in landed where hosts.model(id) === entry.model {
            guard entry.live || !entry.model.pageStarted else { continue }
            Self.apply(entry.text, to: entry.model, live: entry.live)
        }
    }

    // MARK: Following the Mac's output

    /// The Mac said terminal `tabID` on `macID` drew output, or (nil) that any of its terminals
    /// may have: its event stream started again, so output in between was not heard.
    private func macOutput(tabID: String?, macID: String) {
        let now = CACurrentMediaTime()
        if let tabID {
            if hosts.model(tabID) != nil, hosts.macID(tabID).map({ $0 == macID }) ?? true { live.macOutput(tabID, now: now) }
        } else {
            for id in hosts.tabs(onMac: macID) { live.macOutput(id, now: now) }
        }
        wake()
    }

    /// Ticks while cards may be due: only after the Mac's output, until it has been quiet for
    /// `TerminalCardLiveRefresh.quietAfter`. A quiet grid has no timer at all.
    private func wake() {
        guard ticking == nil, live.wantsTicks(now: CACurrentMediaTime()) else { return }
        // A refresh cadence for what is on screen, not a wait on anything: each tick asks only
        // for the cards that are due.
        ticking = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await ContinuousClock().sleep(for: TerminalCardLiveRefresh.tick)
                guard !Task.isCancelled, let self else { return }
                self.refreshDue()
                if !self.live.wantsTicks(now: CACurrentMediaTime()) {
                    self.ticking = nil
                    return
                }
            }
        }
    }

    private func refreshDue() {
        // Only tabs whose card has a terminal: the grid makes the rest.
        let known = gridTabs.values.filter { hosts.model($0.tab.id) != nil }
        let states = known.compactMap { entry -> TerminalCardLiveRefresh.Tab? in
            guard let model = hosts.model(entry.tab.id), !source.shellEnded(entry.tab, in: entry.workspace) else { return nil }
            // A page whose output stream stopped (off screen past its grace) shows its cache: its
            // card reads the Mac's screen instead of copying the page.
            return TerminalCardLiveRefresh.Tab(
                id: entry.tab.id, pageStarted: model.pageStarted,
                capturable: model.pageStarted && model.canCaptureCard && model.outputStreaming,
                behind: model.cardIsBehind
            )
        }
        for action in live.due(states, now: CACurrentMediaTime()) {
            switch action {
            case let .snapshot(id):
                hosts.model(id)?.refreshCardSnapshot()
            case let .screenText(id):
                guard let entry = gridTabs[id], let model = hosts.model(id) else { continue }
                // A live tab not attached yet shows its connecting card.
                if model.pageStarted, !model.connectionState.isAttached {
                    live.readAgain(id, now: CACurrentMediaTime())
                    continue
                }
                readScreen(of: entry.tab, in: entry.workspace, model: model, live: true)
            }
        }
    }
}
