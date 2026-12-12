import AppKit
import Foundation
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// A document drop holds its look (the card in its slot, the dragged row hidden under it) until the model shows the
/// move: a change of the list's rows or blocks ends that settle, and so do a refusal and a reply with no change. A
/// drop whose echo changes nothing the list shows (the document kept the row where it was, or wrote a change no row
/// draws) ended none of them: the card stayed over the list and the row stayed missing until some other change came,
/// minutes later on a quiet session (a pinned member dropped just above its own group's header). The echo of the
/// drop's own key ends it too: with nothing changed the card goes back to the row, and the row draws.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarDropSettlesOnEchoTests {
    @Test func aDropWhoseEchoChangesNothingShownGivesTheRowBack() async throws {
        let store = SidebarDocStore(remote: SidebarGroupDragRailTests.Remote(document: SidebarDropUnderCardTests.document))
        store.refresh()
        await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { store.isActive }
        try #require(store.isActive, "the store did not load the document")
        _ = NSApplication.shared
        // The list's model is not fed by this store: what the echo changes in the document, the list does not show,
        // as for a drop the document keeps in place.
        let model = SidebarModel(sections: SidebarDropUnderCardTests.sections(grouped: true), activeWorkspaceID: WorkspaceID("workspace-347"))
        model.docDrag = Self.docDrag(store)
        let (list, window) = SidebarDropUnderCardTests.window(model)
        defer { window.close() }
        let dragged = SidebarRowKey.workspace(WorkspaceID("claude-sr2-coord"))
        let drag = try SidebarDropUnderCardTests.dragToHeadersSlot(list)
        list.finishDrag()
        let settling = try #require(list.settling, "the drop did not settle on the document's move")
        let key = try #require(settling.key, "the drop sent no change")
        let revision = list.model.sectionsRevision

        // The echo of the drop's own change: the document moves on a revision, and nothing the list shows changes.
        store.receive(batch: Self.echo(key: key))
        await RapidWorkspaceCreateTests.wait(within: .seconds(5)) { list.settling == nil }
        #expect(list.model.sectionsRevision == revision, "fixture: the list's rows changed")
        #expect(list.settling == nil, "the drop still settles after its echo changed nothing the list shows")
        // The card's flight ends (its spring's completion, run here) and the row is drawn where it is.
        if let landing = list.landing { list.finishLand(landing, then: nil) }
        #expect(drag.lift.superview == nil, "the dropped card is still over the list")
        #expect(!list.suppressed.contains(dragged), "the dropped row is still held out of the list")
        let row = try #require(list.rowViews[dragged], "the dropped row has no view")
        #expect(row.alphaValue == 1 && !row.isHidden, "the dropped row is not drawn (alpha \(row.alphaValue), hidden \(row.isHidden))")
    }

    /// An echo of another change leaves a drop's settle alone.
    @Test func anEchoOfAnotherChangeLeavesTheSettle() async throws {
        let store = SidebarDocStore(remote: SidebarGroupDragRailTests.Remote(document: SidebarDropUnderCardTests.document))
        store.refresh()
        await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { store.isActive }
        try #require(store.isActive, "the store did not load the document")
        _ = NSApplication.shared
        let model = SidebarModel(sections: SidebarDropUnderCardTests.sections(grouped: true), activeWorkspaceID: WorkspaceID("workspace-347"))
        model.docDrag = Self.docDrag(store)
        let (list, window) = SidebarDropUnderCardTests.window(model)
        defer { window.close() }
        _ = try SidebarDropUnderCardTests.dragToHeadersSlot(list)
        list.finishDrag()
        try #require(list.settling != nil, "the drop did not settle on the document's move")
        store.receive(batch: Self.echo(key: "sidebar-not-this-drop"))
        try? await Task.sleep(for: .milliseconds(300))
        #expect(list.settling != nil, "an echo of another change ended the drop's settle")
        list.abandonSettle()
        if let landing = list.landing { list.finishLand(landing, then: nil) }
    }

    /// The fixture's drop: the document's move of the dragged rows (its table as `SidebarDropUnderCardTests` has it).
    static func docDrag(_ store: SidebarDocStore) -> SidebarDocDrag {
        SidebarDocDrag(document: store, item: { key in
            switch key {
            case let .workspace(id): "w_\(id.rawValue)"
            case let .group(group): "g_\(group.rawValue)"
            default: nil
            }
        }, section: { _ in SidebarDropUnderCardTests.section }, begin: { items in
            var table: [String: SidebarDocAcceptance] = [SidebarDropUnderCardTests.section: SidebarDocAcceptance(before: false, into: true, after: false)]
            for id in ["w_workspace-347", "w_workspace-330", "w_workspace-331", "w_claude-sr2-coord"] where !items.contains(id) {
                table[id] = SidebarDocAcceptance(before: true, into: false, after: true)
            }
            table["g_Coordinators"] = SidebarDocAcceptance(before: true, into: true, after: true, refusal: nil)
            return table
        }, drop: { items, target in store.move(items, to: target, title: "Move") })
    }

    /// A batch that echoes the change `key`: the document's next revision, no item changed.
    static func echo(key: String) -> Data {
        Data("""
        {"idempotency_key": "\(key)",
         "changes": [{"kind": "state_upsert", "resource": "sidebar_doc", "id": "doc", "value": {"revision": "2", "previous_revision": "1"}}]}
        """.utf8)
    }
}
