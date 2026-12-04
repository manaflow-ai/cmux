@testable import CmuxNextDaemon
import Foundation
import Observation
import Testing

/// `DaemonStore.workspace(id:)` makes the id's wait cell on every lookup, tracked or not (most callers are actions and
/// control verbs). A lookup of an id the store never holds (a closed workspace, another machine's workspace) kept its
/// cell for the life of the app: the map grew with the session's history. It is bounded now: past its bound, the next
/// main-thread turn drops the cells of the ids the store does not hold, each after one wake of its readers. A reader of
/// a workspace the store holds is never woken by a clear, however many there are. A tracked reader of a missing id still
/// wakes when the id comes, also when a clear came between its read and the insert.
@MainActor @Suite(.serialized)
struct WorkspaceIDWaitCellsBoundTests {
    /// Counts the wakes of one-shot trackings, on the main actor after the write that fired them.
    @MainActor final class Wakes {
        var count = 0

        func watch(_ read: () -> Void) {
            withObservationTracking { read() } onChange: { Task { @MainActor in self.count += 1 } }
        }
    }

    static func workspace(_ id: UInt64) -> WorkspaceSnapshot {
        let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [TabSnapshot(surface: SurfaceID(rawValue: id))])
        return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: WorkspaceKey(rawValue: "key-\(id)"), name: "w\(id)",
                                 screens: [ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])])
    }

    static func tree(_ ids: [UInt64]) -> DaemonTree { DaemonTree(workspaces: ids.map(workspace)) }

    static func turns() async {
        for _ in 0..<8 { await Task.yield() }
    }

    @Test func lookupsOfMissingIdsOutsideAnyTrackingKeepTheCellsBounded() async {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [Self.workspace(1)]))
        let waits = store.index.workspaceIDWaits
        for batch in 0..<10 {
            for index in 0..<1_000 { _ = store.workspace(id: "closed-\(batch)-\(index)") }
            await Self.turns()
            #expect(waits.count <= 2 * (waits.bound + 1_000), "\(waits.count) cells after \((batch + 1) * 1_000) lookups (bound \(waits.bound))")
        }
        #expect(waits.count < 10_000, "every missing id kept its cell: \(waits.count)")
        #expect(store.workspace(id: "key-1")?.name == "w1")
    }

    @Test(arguments: [false, true])
    func aTrackedReaderOfAMissingIdWakesWhenItComes(clearedBetween: Bool) async throws {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [Self.workspace(1)]))
        let waits = store.index.workspaceIDWaits
        let wakes = Wakes()
        wakes.watch { _ = store.workspace(id: "key-9") }
        if clearedBetween {
            for index in 0..<(waits.bound + 1) { _ = store.workspace(id: "closed-\(index)") }
            await Self.turns()
            #expect(wakes.count == 1, "the clear did not wake the waiting reader once: \(wakes.count)")
            // The reader runs again, as a woken wait does, and reads its cell again.
            wakes.watch { _ = store.workspace(id: "key-9") }
        }
        let before = wakes.count
        store.apply(snapshot: DaemonTree(workspaces: [Self.workspace(1), Self.workspace(9)]))
        await Self.turns()
        #expect(wakes.count == before + 1, "the reader woke \(wakes.count - before) times when its id came (want 1)")
        #expect(store.workspace(id: "key-9")?.name == "w9")
    }

    /// One tracked computation that reads more ids than the bound (a sidebar pass over many machines): the clear its
    /// reads ask for runs after it, so every cell it read still wakes it, the id it waits for included.
    @Test func aComputationThatPassesTheBoundStillWakesForItsIds() async throws {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [Self.workspace(1)]))
        let waits = store.index.workspaceIDWaits
        let wakes = Wakes()
        let read = {
            _ = store.workspace(id: "key-9")
            for index in 0..<(2 * waits.bound + 10) { _ = store.workspace(id: "remote-\(index)") }
        }
        wakes.watch(read)
        await Self.turns()
        #expect(wakes.count == 1, "the clear after the pass did not wake it once: \(wakes.count)")
        // Each wake runs the pass again, as a woken observer does. The bound takes in the readers that read again, so
        // the clear they ask for drops nothing: the pass does not wake itself on every turn.
        var arms = 1
        while wakes.count == arms, arms < 5 {
            wakes.watch(read)
            arms += 1
            await Self.turns()
        }
        #expect(arms <= 2, "the pass woke itself \(wakes.count) times with nothing changed")
        let before = wakes.count
        store.apply(snapshot: DaemonTree(workspaces: [Self.workspace(1), Self.workspace(9)]))
        await Self.turns()
        #expect(wakes.count == before + 1, "the pass did not wake when its id came: \(wakes.count - before) wakes")
    }

    /// N workspaces, each read by its own tracked reader (a sidebar row, a title), and many more lookups of missing ids
    /// than the bound: the clears drop the missing ids' cells and wake none of the N readers, for a small and a large
    /// N. Each reader still wakes when its own workspace goes.
    @Test(arguments: [10, 3_000])
    func aClearWakesNoReaderOfAWorkspaceTheStoreHolds(live: Int) async throws {
        let store = DaemonStore()
        let ids = (1...UInt64(live)).map { $0 }
        store.apply(snapshot: Self.tree(ids))
        let waits = store.index.workspaceIDWaits
        let wakes = Wakes()
        for id in ids { wakes.watch { _ = store.workspace(id: "key-\(id)") } }
        await Self.turns()
        var missing = 0
        for batch in 0..<3 {
            for index in 0..<(waits.bound + 10) { _ = store.workspace(id: "closed-\(batch)-\(index)") }
            missing += waits.bound + 10
            await Self.turns()
        }
        #expect(wakes.count == 0, "a clear woke \(wakes.count) of \(live) readers of held workspaces (want 0)")
        #expect(waits.count < live + missing, "no clear dropped a missing id's cell: \(waits.count) cells")
        store.apply(snapshot: Self.tree(Array(ids.dropFirst())))
        await Self.turns()
        #expect(wakes.count == 1, "the reader of the closed workspace woke \(wakes.count) times (want 1)")
    }

    /// An id that comes, and one that goes, after the read that asks for a clear and before the clear: each reader
    /// wakes once for the change, and once again for the next change of its id.
    @Test func anIdThatComesOrGoesBeforeTheClearLosesNoWake() async throws {
        let store = DaemonStore()
        store.apply(snapshot: Self.tree([1]))
        let waits = store.index.workspaceIDWaits
        let comes = Wakes(), goes = Wakes()
        let readComing = { _ = store.workspace(id: "key-9") }, readGoing = { _ = store.workspace(id: "key-1") }
        comes.watch(readComing)
        goes.watch(readGoing)
        for index in 0..<(waits.bound + 1) { _ = store.workspace(id: "closed-\(index)") }
        store.apply(snapshot: Self.tree([9])) // before the clear's turn
        await Self.turns()
        #expect(comes.count == 1 && goes.count == 1, "wakes for the change: \(comes.count) (came), \(goes.count) (went); want 1 each")
        comes.watch(readComing)
        goes.watch(readGoing)
        await Self.turns()
        store.apply(snapshot: Self.tree([1]))
        await Self.turns()
        #expect(comes.count == 2 && goes.count == 2, "wakes for the next change: \(comes.count) (went), \(goes.count) (came); want 2 each")
    }
}
