import CmuxNextDaemon
@testable import CmuxNextWorkspaceRepair
import Testing

/// The explicit first-tab paths of the repair: one create per claim, a
/// failure kept with its reason, and a workspace emptied on purpose.
@MainActor struct EmptyWorkspaceRepairTests {
    struct Refused: Error {}
    final class Count { var value = 0 }
    final class Holder { var repair: EmptyWorkspaceRepair? }

    let key = WorkspaceKey(rawValue: "w1")

    func repair(create: @escaping @MainActor (WorkspaceKey) async throws -> SurfaceID? = { _ in nil }) -> EmptyWorkspaceRepair {
        EmptyWorkspaceRepair(store: DaemonStore(), create: create, close: { _ in }, cause: { _ in .tabClosed },
                             canCreate: { true }, epoch: { 1 }, isLive: { true })
    }

    @Test func aRepeatedNewSendsOneCreate() async {
        let creates = Count()
        let repair = repair(create: { _ in creates.value += 1; return nil })
        repair.createFirstTab(key)
        repair.createFirstTab(key)
        #expect(repair.isSettling(key))
        for _ in 0..<20 where creates.value == 0 { await Task.yield() }
        #expect(creates.value == 1)
    }

    @Test func aFailedFirstTabKeepsItsReasonAndReleasesTheWorkspace() async {
        let repair = repair()
        await #expect(throws: Refused.self) {
            try await repair.fillFirstTab(key) { throw Refused() }
        }
        #expect(!repair.isSettling(key))
        #expect(repair.failure(key) == String(describing: Refused()))
    }

    @Test func aWorkspaceEmptiedOnPurposeSettlesUntilTheMoveEnds() {
        let repair = repair()
        repair.beginClosing(key)
        #expect(repair.states[key] == .closing)
        repair.endClosing(key)
        #expect(repair.states[key] == nil)
    }

    @Test func nestedPopulatesHoldUntilTheOutermostEnds() async {
        let repair = repair()
        await repair.populating(key) {
            await repair.populating(key) { #expect(repair.states[key] == .populating(2)) }
            #expect(repair.states[key] == .populating(1))
        }
        #expect(repair.states[key] == .awaitingPane)
    }

    /// `opensFirstTab` gives only a new empty workspace its first tab (the composer, `createFirst`): never one whose
    /// last tab closed (it closes), one whose first tab failed (also after a reconnect), or any before the live tree.
    @Test func opensFirstTabFillsOnlyANewEmptyWorkspace() async throws {
        typealias Fixture = EmptyWorkspaceRepairCostTests
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaceRevision: 10, workspaces: [Fixture.workspace(1), Fixture.workspace(2, panes: false),
                                                                              Fixture.workspace(3, panes: false)]))
        let live = Count(), epoch = Count(), pages = Count(), terminals = Count(), closes = Count()
        (live.value, epoch.value) = (1, 1)
        let repair = EmptyWorkspaceRepair(store: store, create: { _ in terminals.value += 1; return nil }, close: { _ in closes.value += 1 },
                                          cause: { _ in .tabClosed }, canCreate: { true }, epoch: { epoch.value }, isLive: { live.value == 1 })
        repair.createFirst = { key in
            pages.value += 1
            if key.rawValue == "ws-3" { throw Refused() }
            return nil
        }
        await Fixture.settle { repair.visited >= 3 }
        let workspace = { (n: Int) in store.workspaces.first { $0.key?.rawValue == "ws-\(n)" } }
        let used = try #require(workspace(1)), new = try #require(workspace(2)), failing = try #require(workspace(3))

        repair.check(new) { _ in }
        live.value = 0
        repair.check(new, opensFirstTab: true) { _ in }
        #expect(pages.value == 0, "no first tab without opensFirstTab, or before the live tree")
        live.value = 1
        repair.check(new, opensFirstTab: true) { _ in }
        repair.check(new, opensFirstTab: true) { _ in }
        await Fixture.settle { pages.value >= 1 }
        #expect(pages.value == 1, "one composer for a new empty workspace")

        repair.check(failing, opensFirstTab: true) { _ in }
        await Fixture.settle { repair.failure(WorkspaceKey(rawValue: "ws-3")) != nil }
        epoch.value = 2
        repair.check(failing, opensFirstTab: true) { _ in }
        #expect(pages.value == 2, "a failed first tab waits for Return, also after a reconnect")
        #expect(repair.failure(WorkspaceKey(rawValue: "ws-3")) != nil)
        epoch.value = 1

        store.apply(try Fixture.paneClosed(workspace: 1))
        await Fixture.settle { closes.value == 1 }
        repair.check(used, opensFirstTab: true) { _ in }
        await Fixture.settle()
        #expect(closes.value == 1 && pages.value == 2 && terminals.value == 0, "its last tab closed: it closes, no composer")
    }

    /// An old workspace this app never saw with a pane (its terminals did not survive the update, and no launch snapshot
    /// showed them) is not a new one: the daemon lost its terminals, so it gets a terminal back, never the New Tab page (a
    /// text box with a location bar) in its place. A workspace the daemon lost no terminal of still opens the page.
    @Test func anOldWorkspaceWhoseTerminalsWereLostGetsATerminalNotTheNewTabPage() async throws {
        typealias Fixture = EmptyWorkspaceRepairCostTests
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaceRevision: 10, workspaces: [Fixture.workspace(1, panes: false), Fixture.workspace(2, panes: false)]))
        let pages = Count(), terminals = Count()
        let old = WorkspaceKey(rawValue: "ws-1")
        let repair = EmptyWorkspaceRepair(store: store, create: { _ in terminals.value += 1; return nil }, close: { _ in },
                                          cause: { $0 == old ? .terminalLost : .tabClosed }, canCreate: { true }, epoch: { 1 }, isLive: { true })
        repair.createFirst = { _ in pages.value += 1; return nil }
        await Fixture.settle { repair.visited >= 2 }
        let workspace = { (n: Int) in store.workspaces.first { $0.key?.rawValue == "ws-\(n)" } }
        let lost = try #require(workspace(1)), new = try #require(workspace(2))

        repair.check(lost, opensFirstTab: true) { _ in }
        await Fixture.settle { terminals.value + pages.value >= 1 }
        #expect(terminals.value == 1 && pages.value == 0, "the old workspace got the New Tab page instead of its terminal")

        repair.check(new, opensFirstTab: true) { _ in }
        await Fixture.settle { terminals.value + pages.value >= 2 }
        #expect(terminals.value == 1 && pages.value == 1, "a new empty workspace still opens the New Tab page")
    }

    /// #17632: a workspace whose last tab closed stays in the sidebar when the
    /// daemon refuses the close once; the next change this repair sees closes
    /// it again instead of leaving it (or refilling it with a terminal).
    @Test func aRefusedCloseIsRetriedOnTheNextChange() async throws {
        typealias Fixture = EmptyWorkspaceRepairCostTests
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaceRevision: 10, workspaces: [Fixture.workspace(1), Fixture.workspace(2)]))
        let closes = Count(), creates = Count()
        let first = WorkspaceKey(rawValue: "ws-1")
        let repair = EmptyWorkspaceRepair(store: store, create: { _ in creates.value += 1; return nil },
                                          close: { key in
                                              guard key == first else { return }
                                              closes.value += 1
                                              if closes.value == 1 { throw Refused() }
                                          },
                                          cause: { _ in .tabClosed }, canCreate: { true }, epoch: { 1 }, isLive: { true })
        await Fixture.settle { repair.visited >= 2 }

        store.apply(try Fixture.paneClosed(workspace: 1))
        await Fixture.settle { closes.value == 1 && repair.states[first] == nil }
        #expect(closes.value == 1)

        // Any later change (here another workspace's last tab) retries it.
        store.apply(try Fixture.paneClosed(workspace: 2))
        await Fixture.settle { closes.value == 2 }
        #expect(closes.value == 2, "the refused close of ws-1 was never retried")
        #expect(creates.value == 0, "the emptied workspace was refilled instead of closed")
    }

    /// A refused close that spans a reconnect keeps the new connection's evidence: the workspace,
    /// shown with a pane again on the new connection, still closes when its last tab closes there.
    @Test func aRefusedCloseAcrossAReconnectKeepsTheNewConnectionsEvidence() async throws {
        typealias Fixture = EmptyWorkspaceRepairCostTests
        let store = DaemonStore()
        let tree = { (revision: UInt64) in DaemonTree(workspaceRevision: revision, workspaces: [Fixture.workspace(1)]) }
        store.apply(snapshot: tree(10))
        let closes = Count(), epoch = Count()
        epoch.value = 1
        let first = WorkspaceKey(rawValue: "ws-1")
        let holder = Holder()
        let repair = EmptyWorkspaceRepair(store: store, create: { _ in nil },
                                          close: { key in
                                              guard key == first else { return }
                                              closes.value += 1
                                              guard closes.value == 1 else { return }
                                              // The connection drops while the close is in flight; the
                                              // new one shows ws-1 with its pane, then the close fails.
                                              epoch.value = 2
                                              store.apply(snapshot: tree(11))
                                              // Wait for the reconnect snapshot to reach the repair before
                                              // returning the refused close. A fixed yield count can let the
                                              // close task clear its claim first, losing the new epoch's
                                              // evidence as a test scheduling artifact.
                                              await Fixture.settle { (holder.repair?.visited ?? 0) >= 3 }
                                              throw Refused()
                                          },
                                          cause: { _ in .tabClosed }, canCreate: { true }, epoch: { epoch.value },
                                          isLive: { true })
        holder.repair = repair
        await Fixture.settle { repair.visited >= 1 }

        store.apply(try Fixture.paneClosed(workspace: 1))
        await Fixture.settle { closes.value == 1 && repair.states[first] == nil }
        #expect(closes.value == 1)

        // Its last tab closes on the new connection: closed, not ignored on the old epoch.
        store.apply(try Fixture.paneClosed(workspace: 1))
        await Fixture.settle { closes.value == 2 }
        #expect(closes.value == 2, "the refused close restored the old connection's epoch over the new one's")
    }

    /// The workspace, repopulated on a new connection while its close is in flight, loses its last
    /// tab again before that close fails: the pane close was ignored (the close owned it), so the
    /// failed close queues it, and the next change closes it instead of leaving it empty.
    @Test func aWorkspaceEmptiedAgainDuringARefusedCloseIsClosedOnTheNextChange() async throws {
        typealias Fixture = EmptyWorkspaceRepairCostTests
        let store = DaemonStore()
        let tree = { (revision: UInt64) in
            DaemonTree(workspaceRevision: revision, workspaces: [Fixture.workspace(1), Fixture.workspace(2)])
        }
        store.apply(snapshot: tree(10))
        let closes = Count(), epoch = Count()
        epoch.value = 1
        let first = WorkspaceKey(rawValue: "ws-1")
        let holder = Holder()
        let repair = EmptyWorkspaceRepair(store: store, create: { _ in nil },
                                          close: { key in
                                              guard key == first else { return }
                                              closes.value += 1
                                              guard closes.value == 1 else { return }
                                              // A reconnect shows ws-1 with its pane, the pane closes
                                              // again, then the first close fails.
                                              epoch.value = 2
                                              store.apply(snapshot: tree(11))
                                              await Fixture.settle { (holder.repair?.visited ?? 0) >= 4 }
                                              store.apply(try Fixture.paneClosed(workspace: 1))
                                              await Fixture.settle { (holder.repair?.visited ?? 0) >= 5 }
                                              throw Refused()
                                          },
                                          cause: { _ in .tabClosed }, canCreate: { true }, epoch: { epoch.value },
                                          isLive: { true })
        holder.repair = repair
        await Fixture.settle { repair.visited >= 2 }

        store.apply(try Fixture.paneClosed(workspace: 1))
        await Fixture.settle { closes.value == 1 && repair.states[first] == nil }
        #expect(closes.value == 1)

        // Any later change (here ws-2's last tab) closes the stranded ws-1.
        store.apply(try Fixture.paneClosed(workspace: 2))
        await Fixture.settle { closes.value == 2 }
        #expect(closes.value == 2, "ws-1, emptied again during its refused close, was left open")
    }

    @Test func theCauseIsTheLastEndedTerminals() {
        #expect(EmptiedWorkspaceCause.from([], workspace: key) == .tabClosed)
    }
}
