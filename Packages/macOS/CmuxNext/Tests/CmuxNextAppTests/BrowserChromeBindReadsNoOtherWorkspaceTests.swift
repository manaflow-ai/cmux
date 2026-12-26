import AppKit
@testable import CmuxNextApp
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextTestSupport
import Foundation
import Observation
import Testing

/// NEW BROWSER TAB, the pane chrome's bind (2026-12-07): a pane shows a browser tab by binding its one chrome to
/// the tab (`PaneController.showSelected`, the `switch.bindChrome` span: `BrowserPaneChrome.bind(_:state:)`) and then
/// putting the chrome in the pane (`switch.view`). On a Mac mini the bind took 1.7 to 2.5 ms in a session of 30
/// workspaces and 9 to 10 ms in one of 1,500: its cost grew with the session.
///
/// The bind renders the chrome once, and the render asks the app for the tab's omnibar machine chip
/// (`BrowserChromeView.updateMachineBadge` -> `BrowserChromeTabState.machineBadge` ->
/// `CloudFrontedChats.browserOmnibarBadge` -> `RemoteLocalhostService.omnibarBadge`). That asked
/// `RemoteLocalhostService.tab(id:)`, which walked every workspace's screens, panes and tab lists up to the tab (all
/// of them for a tab no store lists yet: a new tab's stand-in, also through `TabContentCache.tabModel`'s fallback).
/// The walk ran inside the chrome's observation, so the bind also registered on every tab list it passed, and the
/// next bind cancelled all of those registrations.
///
/// The count: the app's services over a session of the given size, three pages wired as the app wires a page
/// (`TabContentCache.install`: two tabs of the last workspace and one the store does not list), and one pane chrome.
/// Each switch binds the chrome to the next page and puts it in a window, each under its own observation tracking;
/// then the tab list of ONE other workspace is written. A tracking that fires read that workspace. The number of
/// switches that read another workspace must be 0, and every count must be the same at 200 and at 2,000 workspaces.
/// A tracking of the walk is armed beside them, to show that the fixture sees a read of another workspace.
@MainActor @Suite(.serialized, .closesItsWindows)
struct BrowserChromeBindReadsNoOtherWorkspaceTests {
    nonisolated final class Counter: @unchecked Sendable { var value = 0 }

    /// What the switches of one session read.
    nonisolated struct Cost: Equatable, CustomStringConvertible {
        /// The switches made: one write of another workspace's tab list follows each.
        var switches = 0
        /// The switches whose bind asked the app for the omnibar chip (the fixture: the bind renders the app's hook).
        var chipAsks = 0
        /// The switches after which the walk before (every workspace's tab lists) saw the write (the fixture).
        var walks = 0
        /// The switches whose bind (`switch.bindChrome`) read the other workspace's tab list.
        var farBinds = 0
        /// The switches whose install in a window (`switch.view`: add, frame, layout) read it.
        var farInstalls = 0
        /// The chrome's and its toolbar's own observation loops that the writes woke.
        var loopWakes = 0

        var description: String {
            "\(switches) switches: the bind asked the chip in \(chipAsks), the walk before read another workspace in \(walks); "
                + "the bind read another workspace in \(farBinds), the install in \(farInstalls), chrome loops woken \(loopWakes)"
        }
    }

    private static func key(_ workspace: Int) -> String { "bind-chrome-ws-\(workspace)" }

    /// `workspaces` workspaces, each one screen with one pane of one terminal; the last one (the pane whose chrome
    /// the test binds) also has two browser tabs.
    private static func tree(workspaces: Int) -> DaemonTree {
        let snapshots = (1...workspaces).map { workspace -> WorkspaceSnapshot in
            let first = UInt64((workspace - 1) * 3)
            var tabs = [TabSnapshot(surface: SurfaceID(rawValue: first + 1), title: "zsh")]
            if workspace == workspaces {
                for offset: UInt64 in [2, 3] {
                    tabs.append(TabSnapshot(surface: SurfaceID(rawValue: first + offset), kind: .browser,
                                            url: "http://127.0.0.1:9/\(offset)", browserRenderer: "frontend", browserEngine: "webkit"))
                }
            }
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(workspace)), tabs: tabs)
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(workspace)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(workspace)), key: WorkspaceKey(rawValue: key(workspace)),
                                     name: "workspace \(workspace)", screens: [screen])
        }
        var tree = DaemonTree(registryID: "s-local", workspaces: snapshots)
        tree.personal = PersonalState(workspaces: (1...workspaces).map {
            PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: key($0)), index: $0 - 1)
        })
        return tree
    }

    /// The counts of four tab switches of one pane chrome in a session of `count` workspaces. No turn of the main
    /// actor ends inside: each tracking is read right after the write that follows it.
    private static func cost(workspaces count: Int) throws -> Cost {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: tree(workspaces: count))
        try #require(store.workspaces.count == count, "fixture: \(store.workspaces.count) workspaces, not \(count)")
        var panes: [Int: PaneModel] = [:]
        for number in [1, 2, count / 2, count - 1, count] {
            panes[number] = try #require(store.workspaces.first { $0.key?.rawValue == key(number) }?.screens.first?.panes.first,
                                         "fixture: workspace \(number) has no pane")
        }
        let shown = try #require(panes[count])
        let far = [1, 2, count / 2, count - 1].compactMap { panes[$0] }
        try #require(far.count == 4 && Set(far.map(\.handle)).count == 4, "fixture: \(far.count) other workspaces, not 4 different ones")
        let records = shown.tabs.filter { $0.kind == .browser }
        try #require(records.count == 2, "fixture: the shown pane lists \(records.count) browser tabs, not 2")

        // Three pages, each wired as the app wires a page: a loopback page and a public page that the store lists,
        // and one that no store lists (a new tab's stand-in before its record).
        let cache: TabContentCache = services.cache
        let engine = MockBrowserEngine()
        let entries = [
            cache.install(engine.makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "http://127.0.0.1:9/listed"))), for: records[0].id),
            cache.install(engine.makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/listed"))), for: records[1].id),
            cache.install(engine.makeMockTab(BrowserTabConfiguration()), for: "bind-chrome-stand-in-\(count)"),
        ]
        let asked = Counter()
        for entry in entries {
            let chip = entry.state.machineBadge
            try #require(chip != nil, "fixture: the app gave page \(entry.key) no omnibar chip hook")
            entry.state.machineBadge = { url in
                asked.value += 1
                return chip?(url)
            }
        }
        let pane = BrowserPaneChrome()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        window.contentView = host
        defer {
            window.close()
            pane.drop()
            for entry in entries { cache.release(entry.key) }
        }
        // The pane shows the stand-in first, so each switch below is to another tab.
        let chrome = pane.bind(entries[2].tab, state: entries[2].state)

        var cost = Cost()
        let wakes = ObservationWakes()
        for (turn, other) in far.enumerated() {
            let next = entries[turn % entries.count]
            let key = next.key
            let bound = Counter(), installed = Counter(), walked = Counter()
            let asksBefore = asked.value
            // `switch.bindChrome`: the pane's chrome takes the tab.
            withObservationTracking { _ = pane.bind(next.tab, state: next.state) } onChange: { bound.value += 1 }
            // `switch.view`: the chrome goes into the pane's window and lays out.
            withObservationTracking {
                chrome.frame = host.bounds
                host.addSubview(chrome)
                chrome.layoutSubtreeIfNeeded()
            } onChange: { installed.value += 1 }
            // The read before: every workspace's screens, panes and tab lists, up to the tab.
            withObservationTracking {
                _ = store.workspaces.lazy.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).first { $0.id == key }
            } onChange: { walked.value += 1 }
            // One other workspace's tab list is written (a new tab there, a closed one, a move).
            ObservationWakes.$current.withValue(wakes) { other.tabs = other.tabs }
            chrome.removeFromSuperview()
            cost.switches += 1
            cost.chipAsks += asked.value > asksBefore ? 1 : 0
            cost.walks += walked.value
            cost.farBinds += bound.value
            cost.farInstalls += installed.value
        }
        cost.loopWakes = wakes.bySite.filter { $0.key.hasPrefix("CmuxNextBrowser/") }.values.reduce(0, +)
        let sites = wakes.bySite.sorted { $0.key < $1.key }.map { "\($0.key) x\($0.value)" }.joined(separator: ", ")
        print("bind chrome, \(count) workspaces, \(cost); the store's workspace list was read \(store.workspaceListReads) times in all; "
            + "observers the writes woke: \(sites.isEmpty ? "none" : sites)")
        return cost
    }

    @Test(.timeLimit(.minutes(10)))
    func aTabSwitchOfThePaneChromeReadsNoOtherWorkspaceAtAnySessionSize() async throws {
        let small = try Self.cost(workspaces: 200)
        for _ in 0..<80 { await Task.yield() } // what the first session queued runs before the second one starts
        let large = try Self.cost(workspaces: 2_000)
        for (workspaces, cost) in [(200, small), (2_000, large)] {
            #expect(cost.chipAsks == cost.switches, "fixture, \(workspaces) workspaces: the bind asked the app's omnibar chip in \(cost.chipAsks) of \(cost.switches) switches")
            #expect(cost.walks == cost.switches, "fixture, \(workspaces) workspaces: the walk of every tab list saw \(cost.walks) of \(cost.switches) writes")
            #expect(cost.farBinds == 0, "\(workspaces) workspaces: the chrome's bind read another workspace's tab list in \(cost.farBinds) of \(cost.switches) tab switches")
            #expect(cost.farInstalls == 0, "\(workspaces) workspaces: the chrome's install in its window read another workspace's tab list in \(cost.farInstalls) of \(cost.switches) tab switches")
            #expect(cost.loopWakes == 0, "\(workspaces) workspaces: a write of another workspace's tab list woke \(cost.loopWakes) observation loops of the chrome")
        }
        #expect(small == large, "the counts differ with the session's size: 200 workspaces: \(small); 2,000 workspaces: \(large)")
    }
}
