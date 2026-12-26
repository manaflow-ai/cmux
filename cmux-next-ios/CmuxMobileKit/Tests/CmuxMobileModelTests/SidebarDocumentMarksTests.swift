import Foundation
import Testing
@testable import CmuxMobileModel

/// The Mac's archive and pin-in-group marks on the phone (verify/parity-mac
/// 2026-12-18-workspaces-archive-and-pin-in-group.md): the sidebar document's
/// `extra.archived` and `extra.pinned` reach each workspace, so the Workspaces
/// list draws an archived row dimmed at the end of its group and a member pinned in
/// its group first there with the pin mark, as the Mac's sidebar does
/// (plans/cmux-next/archiving-DESIGN.md, pinning-DESIGN.md rule 3).
@Suite struct SidebarDocumentMarksTests {
    private func workspaces(_ ids: [String]) -> [Workspace] {
        ids.map { id in
            var ws = Workspace(id: id, macID: "m", title: id, directory: "~", tabs: [], lastActivityAt: Date(timeIntervalSince1970: 0))
            ws.resourceID = "ws_\(id)"
            return ws
        }
    }

    private static func item(_ id: String, order: String, parent: String? = nil, extra: [String: Any] = [:]) -> [String: Any] {
        var row: [String: Any] = ["id": "itm_w_reg_ws_\(id)", "section": "sec_m_reg", "order": order,
                                  "body": ["type": "workspace", "ref": ["session_id": "reg", "workspace_id": "ws_\(id)"]]]
        if let parent { row["parent"] = parent }
        if !extra.isEmpty { row["extra"] = extra }
        return row
    }

    private static func group(_ id: String, order: String, parent: String? = nil, extra: [String: Any] = [:]) -> [String: Any] {
        var row: [String: Any] = ["id": id, "section": "sec_m_reg", "order": order, "body": ["type": "group", "name": id]]
        if let parent { row["parent"] = parent }
        if !extra.isEmpty { row["extra"] = extra }
        return row
    }

    /// One machine section as the Mac's reducer keeps it: in group `g1`, `p` pinned first, then `a`,
    /// then `z` archived last; group `g2` archived by hand with its member `m`; loose `l` live and
    /// `o` archived last at the top level. A Pinned band row `b` too.
    private static var document: [String: Any] { ["ok": true, "result": ["revision": 4, "items": [
        group("itm_g_g1", order: "a"),
        item("p", order: "a", parent: "itm_g_g1", extra: ["pinned": true]),
        item("a", order: "b", parent: "itm_g_g1"),
        item("z", order: "c", parent: "itm_g_g1", extra: ["archived": true, "unarchive_to": ["after": "itm_w_reg_ws_a"]]),
        item("l", order: "b"),
        group("itm_g_g2", order: "c", extra: ["archived": true]),
        item("m", order: "a", parent: "itm_g_g2"),
        item("o", order: "d", extra: ["archived": true]),
        ["id": "itm_w_reg_ws_b", "section": "sec_pinned", "order": "a",
         "body": ["type": "workspace", "ref": ["session_id": "reg", "workspace_id": "ws_b"]]],
    ]]] }

    private func arranged(_ reply: [String: Any] = Self.document) throws -> (list: [Workspace], groups: [MacWorkspaceGroup]) {
        let doc = try #require(SidebarArrangement.document(reply))
        var list = workspaces(["p", "a", "z", "l", "m", "o", "b"])
        let arrangement = SidebarArrangement(rows: [], pins: doc.pins, documentItems: doc.items, documentRows: doc.rows,
                                             documentGroups: doc.groups)
        let groups = arrangement.apply(to: &list, registryID: "reg", legacyPinned: [])
        return (list, groups)
    }

    @Test func readsTheDocumentsArchiveAndPinMarks() throws {
        let doc = try #require(SidebarArrangement.document(Self.document))
        #expect(doc.rows["reg"] == [
            .init(value: "reg:ws_p", group: "g1", isPinnedInGroup: true),
            .init(value: "reg:ws_a", group: "g1"),
            .init(value: "reg:ws_z", group: "g1", isArchived: true),
            .init(value: "reg:ws_l"),
            .init(value: "reg:ws_m", group: "g2", isArchived: true),
            .init(value: "reg:ws_o", isArchived: true),
        ])
        #expect(doc.groups["g1"]?.isArchived == false)
        #expect(doc.groups["g2"]?.isArchived == true)
    }

    /// Each workspace carries its mark; the order is the document's (pinned first in its group,
    /// archived last), the band row stays a band pin and is not pinned "in a group".
    @Test func eachWorkspaceTakesItsMarksInTheMacsOrder() throws {
        let (list, groups) = try arranged()
        let byID = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        #expect(byID["p"]?.isPinnedInGroup == true && byID["p"]?.isPinned == false && byID["p"]?.isPinnedAnywhere == true)
        #expect(byID["z"]?.isArchived == true && byID["o"]?.isArchived == true && byID["m"]?.isArchived == true)
        #expect(byID["a"]?.isArchived == false && byID["l"]?.isArchived == false)
        #expect(byID["b"]?.isPinned == true && byID["b"]?.isPinnedInGroup == false)
        let ordered = list.filter { !$0.isPinned }.sorted { ($0.sidebarIndex ?? .max) < ($1.sidebarIndex ?? .max) }
        #expect(ordered.map(\.id) == ["p", "a", "z", "l", "m", "o"])
        #expect(groups.first { $0.id == "g2" }?.isArchived == true)
        // A live group stays nil, as the Mac sends it (SidebarArrangementTests.theDocumentPlacesItsGroups).
        #expect(groups.first { $0.id == "g1" }?.isArchived == nil)
        #expect(byID["m"]?.group?.isArchived == true)
    }

    /// The Mac unarchives and unpins: the next document clears both marks on the phone (the live
    /// update path applies each new document the same way).
    @Test func aChangeOnTheMacClearsTheMarks() throws {
        var (list, _) = try arranged()
        let cleared: [String: Any] = ["ok": true, "result": ["revision": 5, "items": [
            Self.group("itm_g_g1", order: "a"),
            Self.item("p", order: "b", parent: "itm_g_g1"),
            Self.item("z", order: "a", parent: "itm_g_g1"),
        ]]]
        let doc = try #require(SidebarArrangement.document(cleared))
        SidebarArrangement(rows: [], pins: doc.pins, documentItems: doc.items, documentRows: doc.rows, documentGroups: doc.groups)
            .apply(to: &list, registryID: "reg", legacyPinned: [])
        #expect(list.allSatisfy { !$0.isArchived && !$0.isPinnedInGroup })
    }

    /// A Mac without the document has neither mark.
    @Test func anOlderMacMarksNothing() {
        var list = workspaces(["a", "b"])
        list[0].isArchived = true
        list[1].isPinnedInGroup = true
        SidebarArrangement().apply(to: &list, registryID: "reg", legacyPinned: [])
        #expect(list.allSatisfy { !$0.isArchived && !$0.isPinnedInGroup })
    }

    /// A nested group under an archived one is archived too (its rows draw dimmed on the Mac).
    @Test func anArchivedParentGroupArchivesItsNestedGroups() throws {
        let reply: [String: Any] = ["ok": true, "result": ["revision": 1, "items": [
            Self.group("itm_g_outer", order: "a", extra: ["archived": true]),
            Self.group("itm_g_inner", order: "a", parent: "itm_g_outer"),
        ]]]
        let doc = try #require(SidebarArrangement.document(reply))
        #expect(doc.groups["inner"]?.isArchived == true)
    }

    /// The marks survive the phone's saved copy (a relaunch draws them before the Mac answers).
    @Test func theMarksAreSaved() throws {
        var ws = workspaces(["a"])[0]
        ws.isArchived = true
        ws.isPinnedInGroup = true
        let back = try JSONDecoder().decode(Workspace.self, from: JSONEncoder().encode(ws))
        #expect(back.isArchived && back.isPinnedInGroup)
        let plain = try JSONDecoder().decode(Workspace.self, from: JSONEncoder().encode(workspaces(["b"])[0]))
        #expect(!plain.isArchived && !plain.isPinnedInGroup)
    }
}

/// Archive and Pin from the phone go back to the Mac the way its own row menu sends them, and the
/// row changes at once: Pin on a member of a group pins it inside the group (it does not jump to
/// Pinned), Archive dims it and unpins a member pinned in its group, a refusal undoes either.
@MainActor
@Suite struct WorkspaceArchiveCreatorTests {
    final class Recorder: WorkspaceCreationBackend, WorkspaceArrangementBackend {
        var calls: [String] = []
        var fail: String?
        var document = true
        func canCreate(on macID: String) -> Bool { true }
        func options(on macID: String) -> WorkspaceCreationOptions { .basic }
        func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace { placeholder }
        func canManage(on macID: String) -> Bool { true }
        func close(_ workspace: Workspace) async throws {}
        func canArrange(on macID: String) -> Bool { true }
        private func record(_ call: String) throws {
            calls.append(call)
            if let fail { throw WorkspaceCreationError(fail) }
        }
        func setPinned(_ workspace: Workspace, _ pinned: Bool) async throws { try record("pin \(workspace.id) \(pinned)") }
        func setColor(_ workspace: Workspace, _ color: WorkspaceColor?) async throws {}
        func move(_ workspace: Workspace, by offset: Int, among visible: [Workspace]) async throws {}
        func setUnread(_ workspace: Workspace, _ unread: Bool) async throws {}
        func setIcon(_ workspace: Workspace, _ icon: String?) async throws {}
        func clearName(_ workspace: Workspace) async throws {}
        func place(_ workspace: Workspace, next anchor: Workspace, after: Bool) async throws {}
        func pinsInGroup(on macID: String) -> Bool { document }
        func canArchive(_ workspace: Workspace) -> Bool { document }
        func setArchived(_ workspace: Workspace, _ archived: Bool) async throws { try record("archive \(workspace.id) \(archived)") }
    }

    private func setup() -> (AppStore, WorkspaceCreator, Recorder) {
        let store = AppStore.mock(tabMemory: .inMemory())
        let mac = store.activeTeam!.macs.first { $0.isOnline }!
        let group = MacWorkspaceGroup(id: "g1", name: "Cloud")
        store.workspaces = ["a", "b"].enumerated().map { index, id in
            var ws = Workspace(id: id, macID: mac.id, title: id.uppercased(), directory: "~", tabs: [], lastActivityAt: Date())
            ws.sidebarIndex = index
            ws.group = id == "a" ? group : nil
            return ws
        }
        let recorder = Recorder()
        let defaults = UserDefaults(suiteName: "archive-\(UUID().uuidString)")!
        return (store, WorkspaceCreator(store: store, backend: recorder, defaults: defaults), recorder)
    }

    @Test func pinningAGroupMemberPinsItInsideItsGroup() async {
        let (store, creator, recorder) = setup()
        creator.setPinned(store.workspaces[0], true)
        #expect(store.workspaces[0].isPinnedInGroup && !store.workspaces[0].isPinned)
        #expect(store.workspaces[0].group?.id == "g1")
        await creator.settle()
        // Unpin reads the in-group pin (the menu says Unpin Workspace).
        creator.setPinned(store.workspaces[0], false)
        #expect(!store.workspaces[0].isPinnedAnywhere)
        // A loose workspace still pins to the Pinned band.
        creator.setPinned(store.workspaces[1], true)
        #expect(store.workspaces[1].isPinned && !store.workspaces[1].isPinnedInGroup)
        await creator.settle()
        #expect(recorder.calls == ["pin a true", "pin a false", "pin b true"])
    }

    @Test func archiveDimsAtOnceUnpinsInGroupAndSyncsBack() async {
        let (store, creator, recorder) = setup()
        store.workspaces[0].isPinnedInGroup = true
        #expect(creator.canArchive(store.workspaces[0]))
        creator.setArchived(store.workspaces[0], true)
        #expect(store.workspaces[0].isArchived && !store.workspaces[0].isPinnedInGroup)
        await creator.settle()
        creator.setArchived(store.workspaces[0], false)
        #expect(!store.workspaces[0].isArchived)
        await creator.settle()
        #expect(recorder.calls == ["archive a true", "archive a false"])
    }

    @Test func pinningAnArchivedWorkspaceUnarchivesIt() async {
        let (store, creator, _) = setup()
        store.workspaces[0].isArchived = true
        creator.setPinned(store.workspaces[0], true)
        #expect(!store.workspaces[0].isArchived && store.workspaces[0].isPinnedInGroup)
        await creator.settle()
    }

    @Test func aRefusedArchiveComesBack() async {
        let (store, creator, recorder) = setup()
        recorder.fail = "no"
        var failures: [String] = []
        creator.onManageFailure = { _, what, why in failures.append("\(what): \(why)") }
        creator.setArchived(store.workspaces[1], true)
        #expect(store.workspaces[1].isArchived)
        await creator.settle()
        #expect(!store.workspaces[1].isArchived)
        #expect(failures == ["Couldn't archive B: no"])
    }

    /// A Mac without the sidebar document offers no Archive, and Pin keeps its old meaning.
    @Test func aMacWithoutTheDocumentOffersNoArchive() async {
        let (store, creator, recorder) = setup()
        recorder.document = false
        #expect(!creator.canArchive(store.workspaces[0]))
        creator.setArchived(store.workspaces[0], true)
        #expect(!store.workspaces[0].isArchived)
        creator.setPinned(store.workspaces[0], true)
        #expect(store.workspaces[0].isPinned && !store.workspaces[0].isPinnedInGroup)
        await creator.settle()
        #expect(recorder.calls == ["pin a true"])
    }
}
