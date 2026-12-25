#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive
@testable import CmuxMobileWorkspaces

/// I20: opening a workspace whose focused tab is a terminal flashed "The shell ended." (the Mac's
/// dead-tab overlay with Restart Shell Here) before the live terminal showed. The Mac's lazy start
/// parks a plain shell of a workspace nobody shows: the tree lists that tab `dead`, with
/// `relaunch.on_show`, until its first need (the phone's attach) starts it. The phone read `dead`
/// alone as an ended shell. Each test feeds the trees the Mac sends while the workspace opens,
/// frame by frame, through the real mapping (`DaemonTree`) into the real page source
/// (`WorkspaceTabsSource.showsEndedShell`, what the overlay and the menu row read).
@MainActor @Suite struct ShellEndedWhileOpeningTests {
    static let mac = "mac-i20"

    /// The focused terminal `s1` of workspace `ws-a` as the Mac lists it.
    enum Terminal {
        /// Parked by lazy start: no shell yet, it starts on its first need.
        case parked
        /// Its start is under way (`restart-tab`'s pending marker: not dead).
        case starting
        case running
        /// Its shell exited on the Mac.
        case ended
        /// End Sessions, Keep Layout kept it (a `relaunch` without `on_show`): ended, Restart Shell Here.
        case kept

        var json: String {
            switch self {
            case .parked:
                #"{"surface":1,"kind":"pty","title":"zsh","dead":true,"terminal_state":"exited","relaunch":{"cwd":"/Users/me","on_show":true}}"#
            case .starting:
                #"{"surface":1,"kind":"pty","title":"zsh","dead":false,"terminal_state":"respawning"}"#
            case .running:
                #"{"surface":1,"kind":"pty","title":"zsh","dead":false,"terminal_state":"running"}"#
            case .ended:
                #"{"surface":1,"kind":"pty","title":"zsh","dead":true,"terminal_state":"exited","end":{"kind":"exit","code":0}}"#
            case .kept:
                #"{"surface":1,"kind":"pty","title":"zsh","dead":true,"terminal_state":"exited","relaunch":{"cwd":"/Users/me"}}"#
            }
        }
    }

    /// A `list-workspaces` reply: `ws-a` focused on `s1`, and `ws-b` with a live terminal.
    static func reply(_ terminal: Terminal) -> Data {
        Data("""
        {"ok":true,"data":{"workspace_revision":1,"workspaces":[
          {"id":4,"key":"ws-a","name":"a","active":false,"screens":[{"id":3,"active":true,"active_pane":2,"panes":[
            {"id":2,"active_tab":0,"tabs":[\(terminal.json)]}]}]},
          {"id":5,"key":"ws-b","name":"b","active":true,"screens":[{"id":6,"active":true,"active_pane":7,"panes":[
            {"id":7,"active_tab":0,"tabs":[{"surface":9,"kind":"pty","title":"zsh","dead":false}]}]}]}
        ]}}
        """.utf8)
    }

    static func workspaces(_ terminal: Terminal) throws -> [Workspace] {
        try DaemonTree(reply: reply(terminal), macID: mac).workspaces
    }

    /// A live-tracking store (the real app's), with the Mac's data in `phase`.
    static func store() -> AppStore {
        let store = AppStore(teams: [Team(id: "t1", name: "Team", macs: [MacDevice(id: mac, name: "Studio", isOnline: true)])],
                             activeTeamID: "t1", workspaces: [], feed: [], tabMemory: .inMemory([:]))
        store.tracksMacData = true
        return store
    }

    /// The Mac's tree arrives on the live link.
    static func receive(_ terminal: Terminal, into store: AppStore) throws {
        let rows = try workspaces(terminal)
        store.replaceWorkspaces(macID: mac, with: rows)
        store.handleMacData(.received(count: rows.count), macID: mac)
    }

    /// Whether the workspace's page shows `s1` with the dead-tab overlay now.
    static func overlay(_ source: WorkspaceTabsSource) throws -> Bool {
        let tab = try #require(source.workspace?.tabs.first { $0.id == "s1" })
        return source.showsEndedShell(tab)
    }

    @Test func aParkedTerminalIsNotAnEndedShell() throws {
        let tabs = { (t: Terminal) in try Self.workspaces(t).first { $0.id == "ws-a" }?.tabs.first }
        #expect(try tabs(.parked)?.hasEndedShell == false)
        #expect(try tabs(.starting)?.hasEndedShell == false)
        #expect(try tabs(.running)?.hasEndedShell == false)
        // The real ends still read ended.
        #expect(try tabs(.ended)?.hasEndedShell == true)
        #expect(try tabs(.kept)?.hasEndedShell == true)
    }

    /// A parked terminal says so (`isParked`): a grid card never reads its screen, which would
    /// start its shell on the Mac for a preview. No other state reads parked.
    @Test func onlyAParkedTerminalReadsParked() throws {
        let tabs = { (t: Terminal) in try Self.workspaces(t).first { $0.id == "ws-a" }?.tabs.first }
        #expect(try tabs(.parked)?.isParked == true)
        #expect(try tabs(.starting)?.isParked == false)
        #expect(try tabs(.running)?.isParked == false)
        #expect(try tabs(.ended)?.isParked == false)
        #expect(try tabs(.kept)?.isParked == false)
    }

    /// Warm switch: the list is live (the phone shows `ws-b`), the person opens `ws-a`, whose
    /// focused terminal the Mac parked; the page's attach starts it.
    @Test func warmSwitchToAParkedTerminalNeverShowsTheOverlay() throws {
        let store = Self.store()
        store.handleMacData(.connecting, macID: Self.mac)
        try Self.receive(.parked, into: store)
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-a")
        var frames: [Bool] = []
        for terminal in [Terminal.parked, .parked, .starting, .running, .running] {
            try Self.receive(terminal, into: store)
            frames.append(try Self.overlay(source))
        }
        #expect(frames == [false, false, false, false, false])
    }

    /// Cold launch: the snapshot an older build saved lists `s1` ended (it read the parked tab
    /// as dead); the screens show it while the link dials, then the Mac's trees come.
    @Test func coldLaunchNeverShowsTheOverlayFromTheSnapshot() throws {
        let store = Self.store()
        var cached = try Self.workspaces(.running)
        for index in cached.indices where cached[index].id == "ws-a" {
            cached[index].tabs[0].shellEnded = true
        }
        store.replaceWorkspaces(macID: Self.mac, with: cached)
        store.handleMacData(.restored(count: cached.count, savedAt: Date(timeIntervalSince1970: 1)), macID: Self.mac)
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-a")
        var frames = [try Self.overlay(source)]
        store.handleMacData(.connecting, macID: Self.mac)
        frames.append(try Self.overlay(source))
        for terminal in [Terminal.parked, .starting, .running] {
            try Self.receive(terminal, into: store)
            frames.append(try Self.overlay(source))
        }
        #expect(frames == [false, false, false, false, false])
    }

    /// Slow attach: the Mac re-lists the tab parked many times while its start waits (up to the
    /// daemon's 10 s wake), and a start that failed leaves it parked for the next need.
    @Test func slowAttachNeverShowsTheOverlay() throws {
        let store = Self.store()
        store.handleMacData(.connecting, macID: Self.mac)
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-a")
        var shown = 0
        for _ in 0..<60 {
            try Self.receive(.parked, into: store)
            if try Self.overlay(source) { shown += 1 }
        }
        try Self.receive(.starting, into: store)
        if try Self.overlay(source) { shown += 1 }
        try Self.receive(.running, into: store)
        if try Self.overlay(source) { shown += 1 }
        #expect(shown == 0)
    }

    /// The real dead path: a shell that ended, and a kept tab, read ended ("Process exited" by the
    /// composer, never a card) with the Restart Shell Here row once the Mac's live list says so.
    @Test(arguments: [Terminal.ended, .kept])
    func aTrulyEndedShellShowsTheOverlay(_ terminal: Terminal) throws {
        let store = Self.store()
        store.handleMacData(.connecting, macID: Self.mac)
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-a",
                                         creator: WorkspaceCreator(store: store, backend: backend))
        try Self.receive(.running, into: store)
        #expect(try !Self.overlay(source))
        try Self.receive(terminal, into: store)
        #expect(try Self.overlay(source))
        let tab = try #require(source.tabs.first { $0.id == "s1" })
        #expect(source.pageMenu(for: tab).flatMap { $0 }.map(\.title).first == WorkspaceTabsSource.restartShellTitle)
        // The link drops: the last-known list keeps the page as it was, never flips it ended or
        // live on its own; a new link's tree decides again.
        store.handleMacData(.disconnected(at: Date()), macID: Self.mac)
        store.handleMacData(.connecting, macID: Self.mac)
        #expect(try !Self.overlay(source))
        try Self.receive(terminal, into: store)
        #expect(try Self.overlay(source))
    }
}
#endif
