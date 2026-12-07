@testable import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextDesign
import Foundation
import Observation
import Testing

/// What a store told its `WorkspaceRowChanges`, with every key resolved to a workspace named after the key
/// (`ws:tab:<id>`, `ws:pane:<id>`, `ws:session:<id>`, `ws:terminal:<id>`), so a test reads which key a write named.
@MainActor final class BridgeRowLog {
    let rows = WorkspaceRowChanges()
    private(set) var named: [String] = []
    private(set) var alls: [String] = []
    private(set) var reports = 0

    init() {
        rows.resolvers.tab = { ["ws:tab:\($0)"] }
        rows.resolvers.pane = { ["ws:pane:\($0)"] }
        rows.resolvers.session = { ["ws:session:\($0)"] }
        rows.resolvers.terminal = { ["ws:terminal:\($0)"] }
        rows.add(self) { [unowned self] change in
            self.reports += 1
            switch change {
            case let .workspaces(ids): self.named += ids
            case let .all(cause): self.alls.append("\(cause)")
            }
        }
    }

    /// The workspaces named since the last call, sorted; the count of reports and the all-row causes start again too.
    func take() -> [String] {
        defer { (named, alls, reports) = ([], [], 0) }
        return named.sorted()
    }
}

/// Each CmuxNextBridge store a sidebar row reads names, from its own one write, exactly the workspace (or the key) a
/// write concerns, and nothing when the write changes nothing: a row maps only for a change it shows, at any number
/// of workspaces, and no caller can write without saying so.
@MainActor @Suite struct BridgeStoreRowChangesTests {
    // MARK: TabSelectionMemory

    @Test func aSelectionNamesItsPanesWorkspaceAndTheSameOneAgainNothing() {
        let log = BridgeRowLog(), memory = TabSelectionMemory(rows: log.rows)
        memory.select("t1", in: "p1")
        #expect(log.take() == ["ws:pane:p1"])
        memory.select("t1", in: "p1")
        #expect(log.take() == [])
        memory.select("t2", in: "p1")
        #expect(log.take() == ["ws:pane:p1"])
        // Another pane's selection is not this pane's row.
        memory.select("t9", in: "p2")
        #expect(log.take() == ["ws:pane:p2"])
    }

    /// A caller inside an observation passes its workspace: that id is named, and the pane is never looked up.
    @Test func aSelectionWithItsWorkspaceNamesThatWorkspace() {
        let log = BridgeRowLog(), memory = TabSelectionMemory(rows: log.rows)
        var lookups = 0
        log.rows.resolvers.pane = { _ in lookups += 1; return ["looked-up"] }
        memory.select("t1", in: "p1", workspace: "ws-a")
        #expect(log.take() == ["ws-a"])
        memory.selectMade("t2", in: "p1", inPlaceOf: nil, tabs: ["t1", "t2"], workspace: "ws-a")
        #expect(log.take() == ["ws-a"])
        memory.jump(to: "t1", in: "p1", byPerson: true, workspace: "ws-a")
        #expect(log.take() == ["ws-a"])
        memory.jump(to: "t1", in: "p1", byPerson: true, workspace: "ws-a")
        #expect(log.take() == [])
        #expect(lookups == 0)
    }

    @Test func resolveNamesOnlyAChangeOfTheSelection() {
        let log = BridgeRowLog(), memory = TabSelectionMemory(rows: log.rows)
        #expect(memory.resolve(pane: "p1", tabs: ["a", "b", "c"], defaultIndex: 1, workspace: "ws-a") == "b")
        #expect(log.take() == ["ws-a"])
        // The pane's strip maps again with the same tabs: the selection stays, no row is named.
        #expect(memory.resolve(pane: "p1", tabs: ["a", "b", "c"], defaultIndex: 1, workspace: "ws-a") == "b")
        #expect(log.take() == [])
        // The selected tab closed: the pick is a new selection.
        let pick = memory.resolve(pane: "p1", tabs: ["a", "c"], defaultIndex: 0, workspace: "ws-a")
        #expect(pick != nil && pick != "b")
        #expect(log.take() == ["ws-a"])
        // The pane emptied, then is pruned: named once (the selection went), not again.
        #expect(memory.resolve(pane: "p1", tabs: [], defaultIndex: 0) == nil)
        #expect(log.take() == ["ws:pane:p1"])
        memory.prune(livePanes: [])
        #expect(log.take() == [])
    }

    @Test func aPrunedPaneThatSelectedATabIsNamed() {
        let log = BridgeRowLog(), memory = TabSelectionMemory(rows: log.rows)
        memory.select("t1", in: "gone")
        memory.select("t2", in: "kept")
        _ = log.take()
        memory.prune(livePanes: ["kept"])
        #expect(log.take() == ["ws:pane:gone"])
    }

    @Test func aFocusNamesItsWorkspaceAndTheSameFocusNothing() {
        let log = BridgeRowLog(), memory = TabSelectionMemory(rows: log.rows)
        memory.focus("p1", in: "ws-a")
        #expect(log.take() == ["ws-a"])
        memory.focus("p1", in: "ws-a") // every key typed into the pane
        #expect(log.take() == [])
        memory.focus("p2", in: "ws-a")
        #expect(log.take() == ["ws-a"])
        memory.focus(nil, in: "ws-a")
        memory.focus("p2", in: nil)
        #expect(log.take() == [])
    }

    /// A restore names the workspaces whose focused pane changed, in one report, and no other.
    @Test func aRestoredFocusNamesExactlyTheWorkspacesItChanged() {
        let log = BridgeRowLog(), memory = TabSelectionMemory(rows: log.rows)
        memory.focus("p1", in: "ws-a")
        memory.focus("p5", in: "ws-c")
        _ = log.take()
        memory.restoreFocus(["ws-a": "p1", "ws-b": "p3", "ws-c": "p6"], shown: "ws-d", pane: "p9")
        #expect(log.reports == 1)
        #expect(log.alls == [])
        #expect(log.take() == ["ws-b", "ws-c", "ws-d"])
        memory.restoreFocus(["ws-a": "p1", "ws-b": "p3", "ws-c": "p6"], shown: "ws-d", pane: "p9")
        #expect(log.reports == 0)
        #expect(log.take() == [])
    }

    // MARK: TabMirrors

    /// A mirror shown and selected names its pane's workspace through the window's memory, once.
    @Test func aMirrorShownNamesItsPaneThroughTheSelection() {
        let log = BridgeRowLog(), memory = TabSelectionMemory(rows: log.rows), mirrors = TabMirrors()
        mirrors.show("far-tab", in: "p1", selecting: [memory])
        #expect(log.take() == ["ws:pane:p1"])
        #expect(memory.selection(in: "p1") == "far-tab")
        mirrors.show("far-tab", in: "p1", selecting: [memory])
        #expect(log.take() == [])
        // Listing a mirror without selecting it changes no row: a row reads the selection, not the mirrors.
        mirrors.show("other-tab", in: "p1", selecting: [])
        #expect(log.take() == [])
    }

    // MARK: SidebarStatusSeenStore

    static func report(_ state: StatusIndicatorState, label: String = "status") -> StatusReport {
        StatusReport(id: "status:entry", source: .explicit, state: state, label: label)
    }

    @Test func aStatusLookNamesItsWorkspaceAndASecondLookNothing() {
        let log = BridgeRowLog(), store = SidebarStatusSeenStore(rows: log.rows)
        #expect(store.markSeen([Self.report(.error)], workspaceID: "ws-a"))
        #expect(log.take() == ["ws-a"])
        #expect(!store.markSeen([Self.report(.error)], workspaceID: "ws-a"))
        #expect(log.take() == [])
        // A report that went away is forgotten: nothing the row shows is hidden, no row is named.
        #expect(!store.markSeen([], workspaceID: "ws-a"))
        #expect(log.take() == [])
        // A running turn is never seen away.
        #expect(!store.markSeen([Self.report(.working)], workspaceID: "ws-b"))
        #expect(log.take() == [])
    }

    nonisolated final class Woken: @unchecked Sendable { var count = 0 }

    /// A row's read observes its own workspace only: a look at another workspace wakes no reader of this one.
    @Test func aStatusLookWakesNoReaderOfAnotherWorkspace() {
        let store = SidebarStatusSeenStore(rows: WorkspaceRowChanges())
        let other = Woken(), mine = Woken()
        // Both workspaces have seen something, so both readers read the seen reports themselves.
        store.markSeen([Self.report(.error, label: "old")], workspaceID: "ws-other")
        store.markSeen([Self.report(.error, label: "old")], workspaceID: "ws-mine")
        withObservationTracking { _ = store.visible([Self.report(.error)], workspaceID: "ws-other") } onChange: { other.count += 1 }
        withObservationTracking { _ = store.visible([Self.report(.error)], workspaceID: "ws-mine") } onChange: { mine.count += 1 }
        store.markSeen([Self.report(.error, label: "old"), Self.report(.error)], workspaceID: "ws-mine")
        #expect(other.count == 0, "a look at one workspace woke another workspace's row")
        #expect(mine.count == 1)
    }

    /// The shared mapping is made before the app: the app sets its `rows`, and its seen store reports there.
    @Test func aMappingsRowsAreItsSeenStores() {
        let log = BridgeRowLog()
        let made = StatusMapping(turns: AgentTurnStateStore(), seen: ProgramStatusSeenStore(), rows: log.rows)
        #expect(made.rows === log.rows)
        made.statusSeen.markSeen([Self.report(.error)], workspaceID: "ws-a")
        #expect(log.take() == ["ws-a"])
        let later = StatusMapping(turns: AgentTurnStateStore(), seen: ProgramStatusSeenStore(), rows: WorkspaceRowChanges())
        later.rows = log.rows
        later.statusSeen.markSeen([Self.report(.error)], workspaceID: "ws-b")
        #expect(log.take() == ["ws-b"])
    }

    // MARK: ProgramStatusSeenStore

    static func done(_ id: String, seq: UInt64 = 1) -> ProgramStatusRecord {
        ProgramStatusRecord(id: id, state: .done, updatedSeq: seq)
    }

    @Test func aProgramStatusLookNamesItsTerminalAndASecondLookNothing() {
        let log = BridgeRowLog(), store = ProgramStatusSeenStore(rows: log.rows)
        // A terminal with a public id: every workspace with a view of it, by that id.
        store.markSeen([Self.done("r")], terminal: "terminal:term_a")
        #expect(log.take() == ["ws:terminal:term_a"])
        store.markSeen([Self.done("r")], terminal: "terminal:term_a")
        #expect(log.take() == [])
        // A tab with no terminal id: by its tab.
        store.markSeen([Self.done("r")], terminal: "tab:t7")
        #expect(log.take() == ["ws:tab:t7"])
        // A new report of the same record is a new look.
        store.markSeen([Self.done("r", seq: 2)], terminal: "terminal:term_a")
        #expect(log.take() == ["ws:terminal:term_a"])
        #expect(log.alls == [])
    }

    /// A full set pushes the oldest keys out: their terminal shows its record again, so it is named too, and no other.
    @Test func aKeyTheLimitPushesOutNamesItsTerminal() {
        let log = BridgeRowLog(), store = ProgramStatusSeenStore(rows: log.rows)
        store.markSeen([Self.done("r")], terminal: "terminal:oldest")
        for index in 0..<(ProgramStatusSeen.limit - 1) { store.markSeen([Self.done("r")], terminal: "terminal:t\(index)") }
        _ = log.take()
        store.markSeen([Self.done("r")], terminal: "terminal:newest")
        #expect(log.reports == 1)
        #expect(log.alls == [])
        #expect(log.take() == ["ws:terminal:newest", "ws:terminal:oldest"])
    }

    /// A loaded set names the terminals whose seen keys differ from the ones held, not every row.
    @Test func aLoadedSetNamesTheTerminalsThatDiffer() throws {
        let suite = "bridge-row-changes-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saver = ProgramStatusSeenStore(rows: WorkspaceRowChanges())
        saver.persist(to: defaults)
        saver.markSeen([Self.done("r")], terminal: "terminal:both")
        saver.markSeen([Self.done("r")], terminal: "terminal:saved-only")

        let log = BridgeRowLog(), store = ProgramStatusSeenStore(rows: log.rows)
        store.markSeen([Self.done("r")], terminal: "terminal:both")
        store.markSeen([Self.done("r")], terminal: "tab:held-only")
        _ = log.take()
        store.persist(to: defaults)
        #expect(log.alls == [])
        #expect(log.take() == ["ws:tab:held-only", "ws:terminal:saved-only"])
        #expect(store.visible([Self.done("r")], terminal: "terminal:saved-only").isEmpty)
        // The same set loaded again changes nothing.
        store.persist(to: defaults)
        #expect(log.reports == 0)
        #expect(log.take() == [])
    }

    // MARK: NewTabPageIDs

    @Test func aNewTabPageNamesItsTabAndTheSameSetNothing() {
        let log = BridgeRowLog(), pages = NewTabPageIDs(rows: log.rows)
        pages.set([(machine: "local", key: "t1"), (machine: "vm", key: "t2")])
        #expect(log.reports == 1)
        #expect(log.take() == ["ws:tab:t1", "ws:tab:t2"])
        pages.set([(machine: "local", key: "t1"), (machine: "vm", key: "t2")])
        #expect(log.take() == [])
        // One page closed, one opened: those two tabs, not the one that stays.
        pages.set([(machine: "local", key: "t1"), (machine: "local", key: "t3")])
        #expect(log.take() == ["ws:tab:t2", "ws:tab:t3"])
        // By the one tab that changed.
        pages.set("t4", machine: "local", page: true)
        #expect(log.take() == ["ws:tab:t4"])
        pages.set("t4", machine: "local", page: true)
        #expect(log.take() == [])
        pages.set("t4", machine: "local", page: false)
        #expect(log.take() == ["ws:tab:t4"])
        #expect(pages.ids == ["t1", "t3"])
        // The form without a machine.
        pages.set(["t1"] as Set<String>)
        #expect(Set(log.take()) == ["ws:tab:t1", "ws:tab:t3"])
        #expect(log.alls == [])
    }
}
