import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextDaemonService
@testable import CmuxNextTerminal
import Foundation
import Testing

/// A parked terminal (its shell starts again in the app's relaunch at connect) said "Terminal lost: the
/// session shut down", with Restart Shell Here, from its first show until the daemon's tree named the new
/// shell: the tab is dead in the tree for those frames, while the app's restart of it is in flight. Its view is
/// not told that the process ended while the app restarts the tab. A restart that failed says so, and a
/// dead tab that nothing restarts keeps its words.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct ParkedTerminalIsNotLostAtItsShowTests {
    /// AppServices reads `NSApp`; a suite run in its own process has no shared application until something makes it.
    init() { _ = NSApplication.shared }

    private static let lost = "Terminal lost: the session shut down"
    private static let couldNotRestart = "Terminal stopped: it could not restart"

    /// Tab `end`s as the daemon sends them: a session that shut down (what a parked tab carries), and a failed restart.
    private static let shutdownEnd = #"{"kind":"host_lost","reason":"session_shutdown"}"#
    private static let restartFailedEnd = #"{"kind":"host_lost","reason":"restart_failed","detail":"respawn-failed: x"}"#
    /// The keep record of a parked tab (`park-tabs`): its shell starts in the relaunch at connect (its folder is not protected).
    private static let parkedRecord = #"{"cwd":"/tmp","on_show":true}"#

    /// A daemon service that restarts kept tabs, its relaunch not answered yet (`.expected`), whose store holds one
    /// pane with the terminal tabs 1 and 2.
    private func makeDaemon() -> DaemonService {
        let daemon = DaemonService()
        let generation = DaemonGeneration(rawValue: "g1")
        let identity = DaemonIdentity(capabilities: [DaemonCapability.tabRestartKeptLayout.rawValue], generation: generation)
        daemon.store.noteHandshake(identity)
        daemon.store.connectionState = .connected(identity)
        daemon.keptTabRestarts = .expected
        let surfaces: [UInt64] = [1, 2]
        let tabs = surfaces.map { TabSnapshot(surface: SurfaceID(rawValue: $0), title: "~") }
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: tabs)])
        daemon.store.apply(snapshot: DaemonTree(generation: generation,
                                                workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        return daemon
    }

    /// The daemon's `tab-changed` push for a dead tab with `end`, and with its keep record when it has one.
    private func pushDead(_ store: DaemonStore, surface: UInt64, end: String, relaunch: String? = nil) {
        let record = relaunch.map { #","relaunch":"# + $0 } ?? ""
        let line = """
        {"event":"tab-changed","workspace":1,"screen":1,"pane":1,"surface":\(surface),"index":\(surface - 1),\
        "entity":{"surface":\(surface),"kind":"pty","title":"~","dead":true,"terminal_state":"exited","end":\(end)\(record)}}
        """
        _ = store.apply(DaemonEvent.decode(name: "tab-changed", line: Data(line.utf8)))
    }

    /// What the status label of an ended terminal says for the host loss that the tab's watch gave its
    /// session; nil when the watch gave none (the view was not told that its terminal was lost).
    private func label(_ entry: TerminalEntry) -> String? {
        entry.session.hostLoss.flatMap { TerminalStatusBanner.text(for: .exited, hostLoss: $0) }
    }

    @Test func aParkedTabInRestartIsNotSaidLost() throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let daemon = makeDaemon(), store = daemon.store
        pushDead(store, surface: 1, end: Self.shutdownEnd, relaunch: Self.parkedRecord)
        pushDead(store, surface: 2, end: Self.shutdownEnd)
        let parked = try #require(store.tab(surface: 1)), ended = try #require(store.tab(surface: 2))
        try #require(parked.dead && daemon.restartsKeptTab(parked), "SETUP: tab 1 is a parked tab that the app restarts")
        try #require(ended.dead && !daemon.restartsKeptTab(ended), "SETUP: tab 2 is a dead tab that nothing restarts")

        // Dead in the tree, its restart in flight: the view says nothing of a lost terminal.
        #expect(label(services.cache.terminal(for: parked, daemon: daemon)) == nil)
        // A dead tab that nothing restarts keeps its words.
        #expect(label(services.cache.terminal(for: ended, daemon: daemon)) == Self.lost)
        // The parked tab's view is told that the app restarts it (a refused attach then reads "Restoring…"); the other is not.
        #expect(services.cache.terminal(for: parked, daemon: daemon).session.restartInFlight)
        #expect(!services.cache.terminal(for: ended, daemon: daemon).session.restartInFlight)
    }

    @Test func aParkedTabWhoseRestartFailedSaysSo() async throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        let daemon = makeDaemon(), store = daemon.store
        pushDead(store, surface: 1, end: Self.shutdownEnd, relaunch: Self.parkedRecord)
        let entry = services.cache.terminal(for: try #require(store.tab(surface: 1)), daemon: daemon)

        // The daemon took the restart, then the new shell's launch failed: the tab is dead again, with that end.
        pushDead(store, surface: 1, end: Self.restartFailedEnd, relaunch: Self.parkedRecord)
        let tab = try #require(store.tab(surface: 1))
        try #require(tab.dead && !daemon.restartsKeptTab(tab), "SETUP: a failed restart is not a restart in flight")
        // The watch tells its view one hop after the store's change.
        for _ in 0..<1000 where entry.session.hostLoss != .restartFailed { await Task.yield() }
        #expect(label(entry) == Self.couldNotRestart)
        #expect(!entry.session.restartInFlight, "a failed restart is not in flight: its view reads the next status as it is")
    }
}
