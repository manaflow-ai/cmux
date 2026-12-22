#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// SwiftUI compares the Workspaces list model each time it runs a view that holds it; over the Metal list's whole
/// model a full comparison walked every item, about 1 ms a time, five times a pinned row at 5000 rows (the iPhone
/// list bench, 2026-12-22: 100 comparisons, 99.8 ms, in a 20-pin phase). A numbered model is itself, and a patched
/// model is compared with the one it came from on its patched items alone.
@MainActor
@Suite struct WorkspacesListModelEqualityTests {
    private func model(_ count: Int) -> WorkspacesListModel {
        var model = WorkspacesListModel()
        var ids: [String] = []
        for index in 0..<count {
            let id = "title.\(index)"
            ids.append(id)
            model.items[id] = .title("Title \(index)")
        }
        model.sections = [ListSectionIDs(id: "recent", items: ids)]
        model.serial = WorkspacesListModel.nextSerial()
        return model
    }

    /// The patch closure's steps: a copy of the last model, its changed items, a new serial.
    private func patched(_ base: WorkspacesListModel, _ changes: [String: WorkspacesListItem]) -> WorkspacesListModel {
        var next = base
        for (key, item) in changes { next.items[key] = item }
        next.patchedItems = Set(changes.keys)
        next.derivedFrom = base.serial
        next.serial = WorkspacesListModel.nextSerial()
        return next
    }

    @Test func aPatchedModelIsEqualOnlyWhenItsPatchedItemsAre() {
        let base = model(5_000)
        let retitled = patched(base, ["title.7": .title("Renamed")])
        #expect(base != retitled)
        #expect(retitled != base)
        let same = patched(base, ["title.7": .title("Title 7")])
        #expect(base == same)
        #expect(same == base)
        // Two steps: each compared with the one it came from.
        let again = patched(retitled, ["title.9": .title("Title 9")])
        #expect(retitled == again)
        #expect(base == base)
    }

    /// The fast path takes the patch's word for the rest of the items: an item changed outside `patchedItems`
    /// is not seen. That is what keeps the comparison off the 5000 rows; the owner's patch names every item it
    /// changes (`WorkspacesList.memoizedListModel`).
    @Test func aPatchedModelComparesItsPatchedItemsAlone() {
        let base = model(5_000)
        var next = patched(base, [:])
        next.items["title.4000"] = .title("Not named by the patch")
        #expect(base == next)
    }

    /// Models with no patch between them, or none numbered, are compared whole.
    @Test func unrelatedModelsAreComparedWhole() {
        let a = model(50)
        var b = model(50)
        #expect(a == b)
        b.items["title.3"] = .title("Other")
        #expect(a != b)
        var unnumbered = a
        unnumbered.serial = 0
        #expect(unnumbered == a)
        let moved = patched(a, [:])
        var reordered = moved
        reordered.sections[0].items.swapAt(0, 1)
        #expect(a != reordered)
    }
}
#endif
