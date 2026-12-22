import Foundation
import Testing
@testable import CmuxMobileModel

/// Drag to reorder through the creator (cmux-next-ios/docs/workspace-drag-reorder.md): the gap a
/// list names, the order the phone shows at once for a Mac it arranges itself, what reaches the
/// backend, and the row put back when the Mac refuses.
@MainActor
@Suite struct WorkspaceDragReorderTests {
    final class Recorder: WorkspaceCreationBackend, WorkspaceArrangementBackend, WorkspaceDropBackend {
        var drops: [(String, WorkspaceDropGap, [String]?)] = []
        var fail: String?
        var shows = false
        var droppable = true
        /// Holds each drop until the test lets it go (a Mac that has not answered yet).
        var gates: [CheckedContinuation<Void, Never>] = []
        var holds = false
        func release() {
            holds = false
            gates.forEach { $0.resume() }
            gates = []
        }
        func canCreate(on macID: String) -> Bool { true }
        func options(on macID: String) -> WorkspaceCreationOptions { .basic }
        func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace { placeholder }
        func canManage(on macID: String) -> Bool { true }
        func close(_ workspace: Workspace) async throws {}
        func canArrange(on macID: String) -> Bool { true }
        func setPinned(_ workspace: Workspace, _ pinned: Bool) async throws {}
        func setColor(_ workspace: Workspace, _ color: WorkspaceColor?) async throws {}
        func move(_ workspace: Workspace, by offset: Int, among visible: [Workspace]) async throws {}
        func setUnread(_ workspace: Workspace, _ unread: Bool) async throws {}
        func setIcon(_ workspace: Workspace, _ icon: String?) async throws {}
        func clearName(_ workspace: Workspace) async throws {}
        func place(_ workspace: Workspace, next anchor: Workspace, after: Bool) async throws {}
        func canDrop(on macID: String) -> Bool { droppable }
        func showsDrops(on macID: String) -> Bool { shows }
        func drop(_ workspace: Workspace, at gap: WorkspaceDropGap, arranged: [Workspace]?) async throws -> Bool {
            drops.append((workspace.id, gap, arranged?.map(\.id)))
            if holds { await withCheckedContinuation { gates.append($0) } }
            if let fail { throw WorkspaceDropRefusal(code: fail) }
            return true
        }
    }

    static let group = MacWorkspaceGroup(id: "GA", name: "Group A")

    /// w1, GA [a1 a2], w2, w3 on one Mac; p1 pinned.
    private func setup() -> (AppStore, WorkspaceCreator, Recorder) {
        let store = AppStore.mock(tabMemory: .inMemory())
        let mac = store.activeTeam!.macs.first { $0.isOnline }!
        var rows: [Workspace] = []
        for (index, (id, grouped)) in [("w1", false), ("a1", true), ("a2", true), ("w2", false), ("w3", false)].enumerated() {
            var ws = Workspace(id: id, macID: mac.id, title: id.uppercased(), directory: "~", tabs: [], lastActivityAt: Date())
            ws.sidebarIndex = index
            if grouped { ws.group = Self.group }
            rows.append(ws)
        }
        var pinned = Workspace(id: "p1", macID: mac.id, title: "P1", directory: "~", tabs: [], lastActivityAt: Date())
        pinned.isPinned = true
        pinned.pinIndex = 0
        rows.append(pinned)
        store.workspaces = rows
        let recorder = Recorder()
        let defaults = UserDefaults(suiteName: "drag-\(UUID().uuidString)")!
        return (store, WorkspaceCreator(store: store, backend: recorder, defaults: defaults), recorder)
    }

    private func order(_ store: AppStore) -> [String] {
        store.workspaces.filter { !$0.isPinned }.sorted { ($0.sidebarIndex ?? .max) < ($1.sidebarIndex ?? .max) }
            .map { ($0.group.map { "\($0.id)/" } ?? "") + $0.id }
    }

    private func ws(_ store: AppStore, _ id: String) -> Workspace { store.workspaces.first { $0.id == id }! }

    @Test func topToBottomShowsAtOnceAndReachesTheMac() async {
        let (store, creator, recorder) = setup()
        var answers: [Bool] = []
        creator.drop(ws(store, "w1"), at: WorkspaceDropGap(above: .workspace("w3")), answered: { answers.append($0) })
        // At once, before the Mac answers.
        #expect(order(store) == ["GA/a1", "GA/a2", "w2", "w3", "w1"])
        await creator.settle()
        #expect(recorder.drops.map(\.0) == ["w1"])
        #expect(recorder.drops.first?.2 == ["a1", "a2", "w2", "w3", "w1"])
        #expect(answers == [true])
    }

    @Test func boundaryIntoGroupAndOut() async {
        let (store, creator, _) = setup()
        // Upper half of the gap under a2: into GA.
        creator.drop(ws(store, "w3"), at: WorkspaceDropGap(above: .workspace("a2"), below: .workspace("w2"), inner: true))
        #expect(order(store) == ["w1", "GA/a1", "GA/a2", "GA/w3", "w2"])
        await creator.settle()
        // Lower half: out of it, before w2.
        creator.drop(ws(store, "a1"), at: WorkspaceDropGap(above: .workspace("w3"), below: .workspace("w2")))
        #expect(order(store) == ["w1", "GA/a2", "GA/w3", "a1", "w2"])
    }

    @Test func refusalPutsTheRowBackAndSaysWhy() async {
        let (store, creator, recorder) = setup()
        recorder.fail = "cross_machine"
        var failures: [String] = []
        var answers: [Bool] = []
        creator.onManageFailure = { _, what, why in failures.append("\(what): \(why)") }
        creator.drop(ws(store, "w1"), at: WorkspaceDropGap(above: .workspace("w3")), answered: { answers.append($0) })
        #expect(order(store).last == "w1")
        await creator.settle()
        #expect(order(store) == ["w1", "GA/a1", "GA/a2", "w2", "w3"])
        #expect(failures == ["Couldn't move W1: A workspace stays with its own Mac."])
        #expect(answers == [false])
    }

    @Test func rapidDropsEachSettleOnTheirOwn() async {
        let (store, creator, recorder) = setup()
        recorder.holds = true
        creator.drop(ws(store, "w1"), at: WorkspaceDropGap(above: .workspace("w3")))
        await Task.yield()
        // The second drop is made on the list that shows the first, before the Mac answers it.
        creator.drop(ws(store, "w2"), at: WorkspaceDropGap(above: .workspace("w1")))
        #expect(order(store) == ["GA/a1", "GA/a2", "w3", "w1", "w2"])
        while recorder.gates.count < 2 { await Task.yield() }
        recorder.release()
        await creator.settle()
        #expect(recorder.drops.map(\.0) == ["w1", "w2"])
    }

    @Test func aDocumentMacShowsTheDropItself() async {
        let (store, creator, recorder) = setup()
        recorder.shows = true
        let before = order(store)
        creator.drop(ws(store, "w1"), at: WorkspaceDropGap(above: .workspace("w3")))
        // The backend draws the Mac's predicted document: the phone does not arrange it itself.
        #expect(order(store) == before)
        await creator.settle()
        #expect(recorder.drops.first?.2 == nil)
    }

    @Test func noDragWhereTheMacTakesNoMoves() async {
        let (store, creator, recorder) = setup()
        recorder.droppable = false
        #expect(!creator.canDrag(ws(store, "w1")))
        var answers: [Bool] = []
        creator.drop(ws(store, "w1"), at: WorkspaceDropGap(above: .workspace("w3")), answered: { answers.append($0) })
        await creator.settle()
        #expect(recorder.drops.isEmpty)
        #expect(answers == [false])
        recorder.droppable = true
        var home = ws(store, "w2")
        home.isHome = true
        #expect(!creator.canDrag(home))
    }

    @Test func dropInPlaceSendsNothing() async {
        let (store, creator, recorder) = setup()
        creator.drop(ws(store, "w2"), at: WorkspaceDropGap(above: .workspace("w2"), below: .workspace("w3")))
        creator.drop(ws(store, "w2"), at: WorkspaceDropGap(above: .workspace("a2"), below: .workspace("w2")))
        await creator.settle()
        #expect(recorder.drops.isEmpty)
    }

    @Test func gapsNameTheMacsPlaces() {
        let (store, _, _) = setup()
        let rows = store.workspaces.filter { !$0.isPinned }.sorted { ($0.sidebarIndex ?? 0) < ($1.sidebarIndex ?? 0) }
        func arranged(_ id: String, _ gap: WorkspaceDropGap) -> [String]? {
            gap.arranged(ws(store, id), in: rows, groups: [Self.group])?.map { ($0.group.map { "\($0.id)/" } ?? "") + $0.id }
        }
        // Under an open header: first in the group. Under a collapsed one: after it.
        #expect(arranged("w3", WorkspaceDropGap(above: .group("GA", open: true), below: .workspace("a1"))) == ["w1", "GA/w3", "GA/a1", "GA/a2", "w2"])
        #expect(arranged("w1", WorkspaceDropGap(above: .group("GA", open: false), below: .workspace("w2"))) == ["GA/a1", "GA/a2", "w1", "w2", "w3"])
        // Into a header: the group's end.
        #expect(arranged("w3", WorkspaceDropGap(into: "GA")) == ["w1", "GA/a1", "GA/a2", "GA/w3", "w2"])
        // Bottom to top.
        #expect(arranged("w3", WorkspaceDropGap(below: .workspace("w1"))) == ["w3", "w1", "GA/a1", "GA/a2", "w2"])
        // Nothing around the gap.
        #expect(arranged("w3", WorkspaceDropGap()) == nil)
    }
}
