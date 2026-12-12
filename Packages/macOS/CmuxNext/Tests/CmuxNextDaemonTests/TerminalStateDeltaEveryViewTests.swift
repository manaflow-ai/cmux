@testable import CmuxNextDaemon
import Foundation
import Observation
import Testing

/// A terminal can have several views: tabs in different workspaces whose records carry the same terminal id
/// (``TabModel/terminalResourceID``, cmux#49392). The terminal's state (its OSC 9;4 progress, its OSC 7501 program
/// status, since when its command runs) is one record of the terminal, and a `session.events` delta that changes it
/// names the terminal, not a tab. Every view must show it: ``SessionStateStore`` laid such a delta over ONE of the
/// terminal's tabs (the one `tabsByTerminalResource` keeps), so the other workspace's tab, and its sidebar row, kept
/// the old progress and status until the next whole snapshot.
@MainActor
struct TerminalStateDeltaEveryViewTests {
    static let terminal = ResourceID(rawValue: "term_shared")

    /// Two workspaces, each one screen with one pane of two tabs. Tab 0 of each (surfaces 10 and 20) is a view of
    /// ``terminal``; tab 1 of each (surfaces 11 and 21) shows a terminal of its own.
    static func tree() -> DaemonTree {
        DaemonTree(workspaces: (1...2).map { workspace -> WorkspaceSnapshot in
            let base = UInt64(workspace) * 10
            let tabs = (0...1).map { index -> TabSnapshot in
                TabSnapshot(surface: SurfaceID(rawValue: base + UInt64(index)),
                            tabResourceID: ResourceID(rawValue: "tab_\(workspace)_\(index)"),
                            terminalResourceID: index == 0 ? terminal : ResourceID(rawValue: "term_own_\(workspace)"),
                            title: "shell \(workspace).\(index)")
            }
            let pane = PaneSnapshot(id: PaneID(rawValue: base), resourceID: ResourceID(rawValue: "pane_\(workspace)"), tabs: tabs)
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(workspace)), resourceID: ResourceID(rawValue: "screen_\(workspace)"),
                                        layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(workspace)), key: nil,
                                     resourceID: ResourceID(rawValue: "ws_\(workspace)"), name: "w\(workspace)", screens: [screen])
        })
    }

    /// The stream's first item: the workspaces, and no terminal record yet.
    static let snapshot = #"{"type":"stream_item","item":{"kind":"snapshot","snapshot":{"#
        + #""workspaces":[{"id":"ws_1","extra":{}},{"id":"ws_2","extra":{}}],"extra":{"state":{}}}}}"#

    /// A delta that holds one change: the upsert of ``terminal`` with `extra`.
    static func delta(extra: String) -> String {
        #"{"type":"stream_item","item":{"kind":"delta","cursor":{"generation":"g1","revision":"42"},"previous_revision":"41","#
            + #""revision":"42","changes":[{"kind":"upsert","resource":"terminal","id":"term_shared","#
            + #""value":{"id":"term_shared","extra":\#(extra)}}]}}"#
    }

    /// A delta that holds one change: ``terminal`` is gone.
    static let removal = #"{"type":"stream_item","item":{"kind":"delta","cursor":{"generation":"g1","revision":"43"},"#
        + #""previous_revision":"42","revision":"43","changes":[{"kind":"delete","resource":"terminal","id":"term_shared"}]}}"#

    struct Views {
        let store: DaemonStore
        /// The two views of ``terminal``, one in each workspace.
        let views: [TabModel]
        /// The tabs that show other terminals.
        let others: [TabModel]
    }

    static func views() throws -> Views {
        let store = DaemonStore()
        store.apply(snapshot: tree())
        store.apply(.sessionState(try #require(SessionStreamItem.decode(Data(snapshot.utf8)))))
        try #require(store.workspaces.count == 2)
        let views = try ([10, 20] as [UInt64]).map { try #require(store.tab(surface: SurfaceID(rawValue: $0))) }
        let others = try ([11, 21] as [UInt64]).map { try #require(store.tab(surface: SurfaceID(rawValue: $0))) }
        try #require(views.allSatisfy { $0.terminalResourceID == terminal }, "fixture: both tabs show the one terminal")
        try #require(views[0] !== views[1] && store.index.tabs(terminalResource: terminal).count == 2,
                     "fixture: the terminal has two tab records")
        let holders = store.workspaces.map { workspace in workspace.screens.flatMap(\.panes).flatMap(\.tabs) }
        try #require(holders[0].contains { $0 === views[0] } && holders[1].contains { $0 === views[1] },
                     "fixture: the views are in two workspaces")
        try #require((views + others).allSatisfy { $0.progress == nil && $0.programStatus.isEmpty && $0.commandSinceMs == nil },
                     "fixture: no tab shows a terminal state before the delta")
        return Views(store: store, views: views, others: others)
    }

    /// Counts, by reader, the changes the tracked readers hear.
    @MainActor final class Wakes {
        var woken: [String: Int] = [:]

        func watch(_ reader: String, _ read: () -> Void) {
            withObservationTracking { read() } onChange: { MainActor.assumeIsolated { self.woken[reader, default: 0] += 1 } }
        }
    }

    private func apply(_ line: String, to store: DaemonStore) throws {
        let item = try #require(SessionStreamItem.decode(Data(line.utf8)))
        guard case .delta(let changes) = item else {
            Issue.record("the line is not a delta")
            return
        }
        try #require(changes.count == 1, "fixture: the delta holds the terminal's change alone")
        store.apply(.sessionState(item))
    }

    @Test func progressReachesBothViews() throws {
        let fixture = try Self.views()
        let wakes = Wakes()
        wakes.watch("view 1") { _ = fixture.views[0].progress }
        wakes.watch("view 2") { _ = fixture.views[1].progress }
        wakes.watch("others") { for tab in fixture.others { _ = tab.progress } }

        try apply(Self.delta(extra: #"{"progress":{"state":"normal","value":40}}"#), to: fixture.store)

        let progress = TerminalProgressReport(state: .normal, value: 40)
        #expect(fixture.views[0].progress == progress, "the first workspace's view does not show the terminal's progress")
        #expect(fixture.views[1].progress == progress, "the second workspace's view does not show the terminal's progress")
        #expect(fixture.others.allSatisfy { $0.progress == nil }, "a tab of another terminal took the progress")
        #expect(wakes.woken == ["view 1": 1, "view 2": 1], "each view's reader hears the change once, no other reader does")
    }

    @Test func programStatusReachesBothViews() throws {
        let fixture = try Self.views()

        try apply(Self.delta(extra: #"{"program_status":[{"id":"","state":"blocked","kind":"permission","app":"claude","updated_seq":"7"}]}"#),
                  to: fixture.store)

        for (index, view) in fixture.views.enumerated() {
            #expect(view.programStatus.count == 1, "view \(index + 1) does not show the terminal's program status")
            #expect(view.programStatus.first?.state == .blocked && view.programStatus.first?.kind == .permission,
                    "view \(index + 1) shows another status than the terminal's")
        }
        #expect(fixture.views[0].programStatus == fixture.views[1].programStatus, "the two views show different records")
        #expect(fixture.others.allSatisfy { $0.programStatus.isEmpty }, "a tab of another terminal took the status")
    }

    @Test func busyReachesBothViews() throws {
        let fixture = try Self.views()

        try apply(Self.delta(extra: #"{"busy":{"since_ms":"1700000000000"}}"#), to: fixture.store)

        #expect(fixture.views.map(\.commandSinceMs) == [1_700_000_000_000, 1_700_000_000_000],
                "a view does not show since when the terminal's command runs")
        #expect(fixture.others.allSatisfy { $0.commandSinceMs == nil }, "a tab of another terminal took the busy mark")
    }

    /// The state leaves every view as it came: a later delta that changes it, then the terminal's removal.
    @Test func laterDeltasAndRemovalReachBothViews() throws {
        let fixture = try Self.views()
        try apply(Self.delta(extra: #"{"progress":{"state":"normal","value":40},"busy":{"since_ms":"1700000000000"}}"#), to: fixture.store)
        try #require(fixture.views.allSatisfy { $0.progress?.value == 40 && $0.commandSinceMs != nil }, "both views show the first state")

        try apply(Self.delta(extra: #"{"progress":{"state":"error","value":90}}"#), to: fixture.store)
        #expect(fixture.views.map(\.progress) == [TerminalProgressReport(state: .error, value: 90), TerminalProgressReport(state: .error, value: 90)],
                "a view kept the progress the terminal replaced")
        #expect(fixture.views.allSatisfy { $0.commandSinceMs == nil }, "a view kept the busy mark the terminal dropped")

        try apply(Self.removal, to: fixture.store)
        #expect(fixture.views.allSatisfy { $0.progress == nil && $0.programStatus.isEmpty && $0.commandSinceMs == nil },
                "a view kept the state of a terminal that is gone")
    }
}
