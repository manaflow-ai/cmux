import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import Foundation
import Testing

/// A new terminal tab (Ctrl-`) shows a stand-in tab (`pending_tab_…`) whose terminal host id the client chose, and its
/// view is up before the daemon answers. The daemon's tab has another tab id and the view cache is keyed by tab id, so
/// the reply threw the stand-in's view away and made a second one: on a built app `debug.surfaces` `live_terminals`
/// read 3 for a moment where 2 tabs existed, and the pane's terminal went from shown to hidden and back over about 6
/// refreshes. The stand-in's view now moves to the daemon's tab (`TabContentCache.moveTerminal`), as a browser
/// stand-in's page does (`moveBrowser`), and attaches there by the same confirm as a split's stand-in.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct NewTerminalTabKeepsItsViewTests {
    /// AppServices reads `NSApp`; a suite run in its own process has no shared application until something makes it.
    init() { _ = NSApplication.shared }

    private struct Tabs {
        let snapshot: TabSnapshot
        let standIn: TabModel
        let daemon: TabModel
    }

    private static func daemon() -> DaemonService {
        let daemon = DaemonService()
        daemon.store.connectionState = .connected(DaemonIdentity(generation: DaemonGeneration(rawValue: "g1")))
        return daemon
    }

    /// The stand-in of one new terminal tab and the daemon's tab of the same terminal host id.
    private static func tabs() -> Tabs {
        let terminal = TerminalID(rawValue: "0123456789abcdef0123456789abcdef")
        let snapshot = ProvisionalTab().terminal(terminal, cwd: nil)
        let daemon = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 44), tabResourceID: ResourceID(rawValue: "tab_44"),
                                          terminalID: terminal, kind: .pty))
        return Tabs(snapshot: snapshot, standIn: TabModel(snapshot), daemon: daemon)
    }

    /// Gives the main actor away until `done` (the confirm runs in its own turn), a bounded number of times.
    private static func turns(until done: () -> Bool) async {
        for _ in 0..<2000 where !done() { await Task.yield() }
    }

    @Test func theDaemonsTabTakesTheStandInsView() async throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let cache = services.cache, daemon = Self.daemon(), tabs = Self.tabs()
        defer { cache.release(tabs.daemon.id); cache.release(tabs.standIn.id) }
        let first = cache.terminal(for: tabs.standIn, daemon: daemon)
        try #require(first.gate != nil, "the premise: a stand-in's view waits for its daemon surface")
        #expect(cache.liveTerminalCount == 1)

        #expect(cache.moveTerminal(tabs.standIn.id, to: tabs.daemon, daemon: daemon))
        #expect(cache.existingTerminal(tabs.standIn.id) == nil, "the stand-in's key still holds a view")
        #expect(cache.liveTerminalCount == 1, "the move made or kept a second terminal view")
        let second = cache.terminal(for: tabs.daemon, daemon: daemon)
        #expect(second === first, "the daemon's tab got a second terminal view")
        #expect(cache.liveTerminalCount == 1, "asking for the daemon's tab made a second terminal view")
        #expect(cache.tabKey(for: first.session) == tabs.daemon.id, "what the session saves by its tab (its font scale) still names the stand-in")

        await Self.turns { first.gate == nil }
        #expect(first.gate == nil, "the moved view never attached to its daemon tab")
        #expect(first.validity == daemon.terminalViewValidity(of: tabs.daemon), "the moved view is not valid for its daemon tab: the next ask replaces it")
        #expect(cache.terminal(for: tabs.daemon, daemon: daemon) === first, "the attached view was replaced")
        #expect(cache.liveTerminalCount == 1)
    }

    /// The order on a built app: the store names the stand-in the daemon's tab replaced, and the pane just asks for the
    /// daemon's tab. No attach is started ahead for that tab either: its stand-in's view is the one that attaches.
    @Test func theDaemonsTabAsksFirstAndGetsTheStandInsView() async throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let cache = services.cache, daemon = Self.daemon(), tabs = Self.tabs()
        defer { cache.release(tabs.daemon.id); cache.release(tabs.standIn.id) }
        let transaction = ClientTransactionID(rawValue: "tx-new-terminal-tab")
        // Outside the macro: `append` changes the log (a mutating call).
        let logged = daemon.store.intentLog.append(.createTab(pane: .init(rawValue: 1), provisional: tabs.snapshot), transaction: transaction)
        try #require(logged, "the premise: the create is in the intent log")
        let first = cache.terminal(for: tabs.standIn, daemon: daemon)
        try #require(first.gate != nil, "the premise: a stand-in's view waits for its daemon surface")

        daemon.store.intentLog.noteCreated(transaction, surface: tabs.daemon.surface)
        try #require(daemon.store.creations.standIn(replacedBy: tabs.daemon.surface) == tabs.standIn.id, "the premise: the reply names the stand-in")
        #expect(!cache.attachAhead(tabs.daemon, daemon: daemon), "the daemon's tab attached ahead while its stand-in's view waits: two attachments of one terminal")
        let second = cache.terminal(for: tabs.daemon, daemon: daemon)
        #expect(second === first, "the reply made a second terminal view")
        #expect(cache.liveTerminalCount == 1, "two terminal views for one new tab")
        #expect(cache.existingTerminal(tabs.standIn.id) == nil)
        await Self.turns { first.gate == nil }
        #expect(first.gate == nil, "the stand-in's view never attached to its daemon tab")
    }

    /// One new terminal tab whose stand-in has its view, in a store that lists the daemon's tab and names it as the
    /// stand-in's replacement: the state at the reply. `services` keeps the cache alive.
    private struct Answered {
        let services: AppServices
        let daemon: DaemonService
        let standIn: TabModel
        let listed: TabModel
        let first: TerminalEntry
        var cache: TabContentCache { services.cache }
    }

    private static func answered(_ transaction: String) throws -> Answered {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let cache = services.cache, tabs = Self.tabs()
        let daemon = cache.browserTabs.daemon(for: tabs.daemon) // the daemon the cache finds for a tab: a release has no other
        let store = daemon.store
        store.connectionState = .connected(DaemonIdentity(generation: DaemonGeneration(rawValue: "g1")))
        let pane = PaneSnapshot(id: 1, tabs: [tabs.daemon.snapshot])
        store.apply(snapshot: DaemonTree(generation: DaemonGeneration(rawValue: "g1"),
                                         workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])])]))
        let listed = try #require(store.tab(surface: tabs.daemon.surface), "the premise: the store lists the daemon's tab")
        let id = ClientTransactionID(rawValue: transaction)
        let logged = store.intentLog.append(.createTab(pane: .init(rawValue: 1), provisional: tabs.snapshot), transaction: id)
        try #require(logged, "the premise: the create is in the intent log")
        let first = cache.terminal(for: tabs.standIn, daemon: daemon)
        try #require(first.gate != nil, "the premise: a stand-in's view waits for its daemon surface")
        store.intentLog.noteCreated(id, surface: listed.surface)
        try #require(store.creations.replacement(ofStandIn: tabs.standIn.id) === listed, "the premise: the store names the daemon tab that took the stand-in's place")
        return Answered(services: services, daemon: daemon, standIn: tabs.standIn, listed: listed, first: first)
    }

    /// The stand-in is not the tab its pane shows when the daemon answers (the person opened a newer tab meanwhile): nobody
    /// asks for the daemon tab's view, and the tree drops the stand-in. Its view was closed then; it goes to the daemon's
    /// tab instead, as the tree's drop of the stand-in releases its key, and the daemon's tab shows that view later.
    @Test func aStandInThatLeavesTheTreeUnshownGivesItsViewToTheDaemonsTab() async throws {
        let state = try Self.answered("tx-new-terminal-tab-unshown"), cache = state.cache
        defer { cache.release(state.listed.id); cache.release(state.standIn.id) }
        cache.release(state.standIn.id) // what the tree's drop of the stand-in calls (`GoneTabWatch`)
        #expect(cache.existingTerminal(state.listed.id) === state.first, "the stand-in's view was closed")
        #expect(cache.existingTerminal(state.standIn.id) == nil, "the stand-in's key still names a view: a hold that ends reads that key first")
        #expect(cache.liveTerminalCount == 1)
        await Self.turns { state.first.gate == nil }
        #expect(state.first.gate == nil, "the stand-in's view never attached to its daemon tab")
        #expect(cache.terminal(for: state.listed, daemon: state.daemon) === state.first, "the daemon's tab got a second terminal view when it was shown")
    }

    /// The letters this keeps, and only these: keys already typed into the stand-in's VIEW (they wait in its attach queue,
    /// `TerminalTargetGate`) when the tree drops the unshown stand-in. They went with the closed view. Letters still in the
    /// creation hold when a Close Tab key ends it are another state and another fix (the hold's own rule, its own tests).
    @Test func keysWaitingInAnUnshownStandInsViewGoToTheDaemonsTabWithIt() throws {
        let state = try Self.answered("tx-new-terminal-tab-keys"), cache = state.cache
        defer { cache.release(state.listed.id); cache.release(state.standIn.id) }
        let typed = [Data("l".utf8), Data("s".utf8)]
        state.first.io.carry(typed)
        cache.release(state.standIn.id)
        let kept = try #require(cache.existingTerminal(state.listed.id), "the stand-in's view was closed, and the keys that waited in it went with it")
        #expect(kept === state.first)
        let handed = kept.io.close(handingOffInput: true).reduce(into: Data()) { $0.append($1) }
        #expect(handed == Data("ls".utf8), "the keys that waited in the stand-in's view are not in the daemon tab's view, in order")
    }

    /// A stand-in whose view is not up yet (it waits for its key's frame) has nothing to move, and a tab that has its
    /// view keeps it: the daemon's tab makes its own, once.
    @Test func nothingMovesWithoutAWaitingStandInView() throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let cache = services.cache, daemon = Self.daemon(), tabs = Self.tabs()
        defer { cache.release(tabs.daemon.id); cache.release(tabs.standIn.id) }
        #expect(!cache.moveTerminal(tabs.standIn.id, to: tabs.daemon, daemon: daemon), "a stand-in with no view moved one")
        let own = cache.terminal(for: tabs.daemon, daemon: daemon)
        #expect(own.gate == nil, "a daemon tab's own view waits for a surface it already has")
        let late = cache.terminal(for: tabs.standIn, daemon: daemon)
        #expect(!cache.moveTerminal(tabs.standIn.id, to: tabs.daemon, daemon: daemon), "the move replaced the view the daemon's tab already had")
        #expect(cache.terminal(for: tabs.daemon, daemon: daemon) === own)
        #expect(cache.existingTerminal(tabs.standIn.id) === late)
    }
}
