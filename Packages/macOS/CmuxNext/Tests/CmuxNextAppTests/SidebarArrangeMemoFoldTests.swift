import CmuxNextCompat
import Foundation
@testable import CmuxNextSidebar
import Testing

/// A Pinned group with no open workspace in the window draws as its header alone, with the document's confirmed fold
/// (`SidebarDocStore.groupFolds`). A fold-only batch moves no projection, so the list keeps its last arrangement for the
/// same rows (`SidebarArrangeMemo`) only while the folds have not changed either: a settings reload after a fold
/// opened the folded header again, until the next structural change.
@MainActor @Suite(.serialized)
struct SidebarArrangeMemoFoldTests {
    static let document = Data(#"""
    {"revision":"1","sections":[{"id":"sec_pinned","kind":{"type":"pinned"},"order":"a","region":"top"},
                                {"id":"sec_m_s-local","kind":{"type":"machine","session_id":"s-local"},"order":"b"}],
     "items":[{"id":"itm_gp","section":"sec_pinned","order":"a","body":{"type":"group","name":"Kept","collapsed":false}},
              {"id":"itm_1","section":"sec_m_s-local","order":"a",
               "body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"ws-1"}}}]}
    """#.utf8)

    /// The daemon's echo of a fold of `itm_gp`: the group's record with only `collapsed` changed.
    static let fold = Data(#"""
    {"changes":[{"kind":"state_upsert","resource":"sidebar_doc","id":"doc","value":{"revision":"2","previous_revision":"1"}},
                {"kind":"state_upsert","resource":"sidebar_item","id":"itm_gp",
                 "value":{"id":"itm_gp","section":"sec_pinned","order":"a","body":{"type":"group","name":"Kept","collapsed":true}}}]}
    """#.utf8)

    private final class Remote: SidebarDocRemote {
        var isAvailable: Bool { true }
        func get() async throws -> Data { SidebarArrangeMemoFoldTests.document }
        func move(_ items: [String], to target: SidebarDocTarget, key: String) async throws -> SidebarDocReply { throw CancellationError() }
        func pin(_ items: [String], key: String) async throws -> SidebarDocReply { throw CancellationError() }
        func unpin(_ items: [String], key: String) async throws -> SidebarDocReply { throw CancellationError() }
        func adopt(_ refs: [SidebarDocWorkspaceRef], key: String) async throws -> SidebarDocReply { throw CancellationError() }
        func apply(ops: Data, key: String) async throws -> SidebarDocReply { throw CancellationError() }
    }

    /// Group `itm_gp` as the list shows it.
    static func keptGroup(_ model: SidebarModel) -> SidebarGroup? {
        for section in model.sections {
            for case let .group(group) in section.nodes where group.id == GroupID("itm_gp") { return group }
        }
        return nil
    }

    @Test func aSettingsReloadAfterAFoldShowsTheDocumentsFold() async throws {
        let store = SidebarDocStore(remote: Remote())
        store.refresh()
        await store.settled()
        try #require(store.isActive)
        store.reshow(live: [SidebarDocWorkspaceRef(sessionID: "s-local", workspaceID: "ws-1")])
        let model = SidebarModel()
        model.docDrag = SidebarDocDrag(document: store, item: { key in
            if case let .workspace(id) = key { return id == WorkspaceID("ws-1") ? "itm_1" : nil }
            return nil
        }, section: { id in id == .machine(.local) ? "sec_m_s-local" : nil }, begin: { _ in [:] }, drop: { _, _ in })
        model.setSections([SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)),
                                          nodes: [.workspace(SidebarWorkspace(id: WorkspaceID("ws-1"), title: "ws-1"))])])
        let open = try #require(Self.keptGroup(model), "fixture: the Pinned group draws as a header")
        #expect(!open.isCollapsed)

        // A fold-only batch: the folds change, the projection does not.
        let shownChanges = store.shownChanges
        store.receive(batch: Self.fold)
        try #require(store.groupFolds["itm_gp"] == true, "fixture: the batch folded the group")
        #expect(store.shownChanges == shownChanges, "fixture: a fold-only batch moved the projection")

        // A settings reload reprojects the same rows: the header shows the document's fold.
        model.sectionCustomization = SidebarProjectionCustomization(hiddenSections: ["sec_none"])
        #expect(Self.keptGroup(model)?.isCollapsed == store.groupFolds["itm_gp"], "the header kept the fold from before the batch")

        // With nothing changed since, another reload arranges nothing again.
        let made = model.arrangeMemo.made
        model.sectionCustomization = SidebarProjectionCustomization(hiddenSections: ["sec_none", "sec_other"])
        #expect(model.arrangeMemo.made == made, "a reload with the same rows, projection and folds arranged again")
        #expect(Self.keptGroup(model)?.isCollapsed == true)
    }
}
