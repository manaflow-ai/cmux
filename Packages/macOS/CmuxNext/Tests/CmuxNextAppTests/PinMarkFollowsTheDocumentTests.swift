@testable import CmuxNextSidebar
import Testing

/// Unpin of a workspace pinned inside its group moves no row: the document keeps the member where it is and only
/// drops its stored pin. The rows' pass (`SidebarRows.show(unlessShown:)`) skips a set while the live rows are what the
/// list shows and the model's arrangement is current, and the arrangement's key held the document's sorts, archived
/// set, sections and band groups, not its pins inside groups. So the list kept the pin mark, and the row its place
/// among the pinned members, until something else changed the group (read in a running app: the daemon's flag and the
/// document unpinned at once, the row still pinned a minute later). The same for Pin on a member that is already
/// first in its group: no row moves, so no mark was drawn.
@MainActor @Suite struct PinMarkFollowsTheDocumentTests {
    typealias Rows = GroupedPinnedRowShowsPinTests

    /// A list arranged from the document of `Rows.projection(pinned:)`: group `gm` of `ws-1` and `ws-2`, loose `ws-3`.
    static func arranged(pinned: Bool) -> (model: SidebarModel, store: SidebarDocStore) {
        let store = SidebarDocStore(remote: nil)
        store.shown = Rows.projection(pinned: pinned)
        let model = SidebarModel()
        model.docDrag = SidebarDocDrag(document: store, item: { key in
            if case let .workspace(id) = key { return "itm_" + id.rawValue.dropFirst(3) }
            return nil
        }, section: { id in id == .machine(.local) ? Rows.machine : nil }, begin: { _ in [:] }, drop: { _, _ in })
        model.setSections(Rows.raw())
        return (model, store)
    }

    @Test func unpinThatMovesNoRowMakesTheArrangementStale() {
        let (model, store) = Self.arranged(pinned: true)
        #expect(Rows.marks(model.sections)["ws-1"] == true, "fixture: the member pinned in its group is marked")
        #expect(model.arrangementIsCurrent)
        store.shown = Rows.projection(pinned: false) // Unpin in place: the same rows in the same order, no stored pin
        #expect(!model.arrangementIsCurrent, "the list still shows the document's old pins inside groups")
        model.setSections(Rows.raw())
        #expect(model.arrangementIsCurrent)
        #expect(Rows.marks(model.sections)["ws-1"] == false, "the unpinned member keeps its pin mark")
    }

    @Test func pinThatMovesNoRowMakesTheArrangementStale() {
        let (model, store) = Self.arranged(pinned: false)
        #expect(Rows.marks(model.sections)["ws-1"] == false, "fixture: no member is pinned")
        #expect(model.arrangementIsCurrent)
        store.shown = Rows.projection(pinned: true) // Pin on the group's first member: no row moves
        #expect(!model.arrangementIsCurrent, "the list still shows the document without the new pin")
        model.setSections(Rows.raw())
        #expect(model.arrangementIsCurrent)
        #expect(Rows.marks(model.sections)["ws-1"] == true, "the pinned member draws no pin mark")
    }
}
