import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import CmuxNextCompat
import CmuxNextWakeups
import Foundation
import Observation
import Testing

/// Another of the person's Macs lists here as its own sidebar does: its groups with their names and colors,
/// its order and its pins, live, and it is only read.
@MainActor @Suite(.timeLimit(.minutes(1))) struct SidebarDocMirrorTests {
    static let session = "s-studio", machine = "sec_m_s-studio"
    static func ref(_ id: String) -> SidebarDocWorkspaceRef { SidebarDocWorkspaceRef(sessionID: session, workspaceID: id) }

    @MainActor final class Remote: SidebarDocRemote {
        var document: Data
        var writes = 0
        init(_ document: Data) { self.document = document }
        var isAvailable: Bool { true }
        func get() async throws -> Data { document }
        private func wrote() -> SidebarDocReply { writes += 1; return SidebarDocReply(revision: nil, inverse: Data("[]".utf8)) }
        func move(_ items: [String], to target: SidebarDocTarget, key: String) async throws -> SidebarDocReply { wrote() }
        func pin(_ items: [String], key: String) async throws -> SidebarDocReply { wrote() }
        func unpin(_ items: [String], key: String) async throws -> SidebarDocReply { wrote() }
        func adopt(_ refs: [SidebarDocWorkspaceRef], key: String) async throws -> SidebarDocReply { wrote() }
        func apply(ops: Data, key: String) async throws -> SidebarDocReply { wrote() }
    }

    /// Pinned: `ws-3`. The machine list: `ws-2`, group "Work" (`ws-1`).
    static func document(groupName: String = "Work") -> Data {
        let pinned = SidebarDocStore.pinnedSection
        let records = SidebarDocRecords(sections: [
            pinned: SidebarDocSection(id: pinned, kind: .pinned), machine: SidebarDocSection(id: machine, kind: .machine(session: session)),
        ], items: [
            "itm_3": SidebarDocItem(id: "itm_3", section: pinned, body: .workspace(ref("ws-3"))),
            "itm_2": SidebarDocItem(id: "itm_2", section: machine, body: .workspace(ref("ws-2"))),
            "itm_g": SidebarDocItem(id: "itm_g", section: machine, body: .group(name: groupName, color: "blue", icon: nil, collapsed: false)),
            "itm_1": SidebarDocItem(id: "itm_1", section: machine, parent: "itm_g", body: .workspace(ref("ws-1"))),
        ])
        let rows = [
            SidebarDocRow(key: "itm_3", kind: "item", section: pinned, item: "itm_3", ref: ref("ws-3")),
            SidebarDocRow(key: "itm_2", kind: "item", section: machine, item: "itm_2", ref: ref("ws-2")),
            SidebarDocRow(key: "itm_g", kind: "group", section: machine, item: "itm_g"),
            SidebarDocRow(key: "itm_1", kind: "item", section: machine, parent: "itm_g", depth: 1, item: "itm_1", ref: ref("ws-1")),
        ]
        return SidebarDocTestDocument(rows: rows, records: records, revision: 1).json
    }

    private func store() -> DaemonStore {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: ["ws-1", "ws-2", "ws-3"].enumerated().map { index, id in
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: nil, resourceID: ResourceID(rawValue: id), name: id)
        }))
        store.registryID = Self.session
        return store
    }

    private func lists(_ mirror: SidebarDocMirror, _ store: DaemonStore) -> [[String]]? {
        mirror.sections(store.workspaces)?.map { section in
            (section.group.map { ["#\($0.name)"] } ?? []) + section.workspaces.compactMap(\.resourceID?.rawValue)
        }
    }

    @Test func itsGroupsOrderAndPinsShowAndNothingIsWritten() async throws {
        let store = store(), remote = Remote(Self.document())
        let mirror = SidebarDocMirror(of: store, remote: remote, connected: { true }, serves: { true })
        defer { mirror.close() }
        for await shown in ObservationStream({ mirror.shown != nil }) where shown { break }
        #expect(lists(mirror, store) == [["ws-3"], ["ws-2"], ["#Work", "ws-1"]])
        #expect(mirror.holds(group: "itm_g") && !mirror.holds(group: "itm_x"))
        #expect(remote.writes == 0, "the other Mac's sidebar is only read")
    }

    /// A lost connection keeps the rows where they are; the next connection reads the document again.
    @Test func itsRowsStayWhileItIsNotConnected() async throws {
        let store = store(), remote = Remote(Self.document())
        let link = LinkState()
        let mirror = SidebarDocMirror(of: store, remote: remote, connected: { link.up }, serves: { link.up })
        defer { mirror.close() }
        for await shown in ObservationStream({ mirror.shown != nil }) where shown { break }
        link.up = false
        #expect(lists(mirror, store) == [["ws-3"], ["ws-2"], ["#Work", "ws-1"]])
        remote.document = Self.document(groupName: "Play")
        link.up = true
        for await names in ObservationStream({ self.lists(mirror, store) ?? [] }) where names.last?.first == "#Play" { break }
    }

    /// Its groups and order change on that Mac; a fold is this window's own, and other rows are not concerned.
    @Test func changesOfItsArrangementAreRefusedHere() async throws {
        let store = store(), mirror = SidebarDocMirror(of: store, remote: Remote(Self.document()), connected: { true }, serves: { true })
        defer { mirror.close() }
        for await shown in ObservationStream({ mirror.shown != nil }) where shown { break }
        let macs = [(id: "mac", store: store, mirror: mirror)], work = GroupID("itm_g"), row = CmuxNextSidebar.WorkspaceID("w")
        #expect(SidebarDocMirror.decide(.toggleCollapse(.group(work)), macs: macs) == .fold(work))
        #expect(SidebarDocMirror.decide(.renameGroup(work, "x"), macs: macs) == .refuse(machine: "mac"))
        #expect(SidebarDocMirror.decide(.reorder([row], to: DropPosition(section: .machine(MachineID("mac")), index: 0)), macs: macs) == .refuse(machine: "mac"))
        #expect(SidebarDocMirror.decide(.renameGroup(GroupID("mine"), "x"), macs: macs) == .none)
        #expect(SidebarDocMirror.decide(.setPinned([row], true), macs: macs) == .none)
        #expect(SidebarDocMirror.decide(.renameGroup(work, "x"), macs: []) == .none)
    }

    @Observable @MainActor final class LinkState { var up = true }
}
