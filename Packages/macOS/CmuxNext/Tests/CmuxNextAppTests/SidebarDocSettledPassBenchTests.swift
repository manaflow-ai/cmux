import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import Foundation
import Testing

/// cmux#75753 (Leo: "Sidebar, though, still kind of a little bit whack"): the cost of one `SidebarDocSections.sections`
/// pass when the document already places every workspace (the settled sidebar, every pass but a create's). One loose row
/// per workspace, a group of ten every hundred rows. Uses only what the base has, so the same file times before and
/// after; it checks nothing (`SidebarDocHeldSlotTests` is the detector). One `SIDEBAR-DOC-SETTLED-BENCH` line per size.
@MainActor @Suite(.serialized) struct SidebarDocSettledPassBenchTests {
    static let session = "s-local"
    static let machine = "sec_m_s-local"
    static let sizes = [100, 1_000, 10_789]
    static let rounds = 15

    static func ref(_ id: String) -> SidebarDocWorkspaceRef { SidebarDocWorkspaceRef(sessionID: session, workspaceID: id) }

    static func projection(_ ids: [String]) -> SidebarDocProjection {
        var items: [String: SidebarDocItem] = [:]
        var rows: [SidebarDocRow] = []
        var index = 0
        while index < ids.count {
            if index % 100 == 0, index + 10 <= ids.count {
                let group = "itm_g\(index)"
                items[group] = SidebarDocItem(id: group, section: machine, body: .group(name: "G\(index)", color: nil, icon: nil, collapsed: false))
                rows.append(SidebarDocRow(key: group, kind: "group", section: machine, item: group))
                for id in ids[index..<index + 10] {
                    items["itm_" + id] = SidebarDocItem(id: "itm_" + id, section: machine, parent: group, body: .workspace(ref(id)))
                    rows.append(SidebarDocRow(key: "itm_" + id, kind: "item", section: machine, parent: group, depth: 1, item: "itm_" + id, ref: ref(id)))
                }
                index += 10
                continue
            }
            let id = ids[index]
            items["itm_" + id] = SidebarDocItem(id: "itm_" + id, section: machine, body: .workspace(ref(id)))
            rows.append(SidebarDocRow(key: "itm_" + id, kind: "item", section: machine, item: "itm_" + id, ref: ref(id)))
            index += 1
        }
        let records = SidebarDocRecords(sections: [machine: SidebarDocSection(id: machine, kind: .machine(session: session))], items: items)
        return SidebarDocProjection(rows: rows, records: records, revision: 1)
    }

    static func store(_ ids: [String]) -> DaemonStore {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: ids.enumerated().map { index, id in
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: nil, resourceID: ResourceID(rawValue: id), name: id)
        }))
        return store
    }

    @Test func settledPassCost() {
        for count in Self.sizes {
            let ids = (0..<count).map { "ws-\($0)" }
            let store = Self.store(ids)
            let projection = Self.projection(ids)
            let docSections = SidebarDocSections(document: { nil })
            let current = store.workspaces[count / 2].id
            docSections.newRowsPlace = { .below(current) }
            var ordered = 0
            let unplacedOrder: ([WorkspaceModel]) -> [WorkspaceModel] = { ordered += 1; return $0 }
            var listed = 0
            _ = docSections.sections(projection, session: Self.session, workspaces: store.workspaces, unplacedOrder: unplacedOrder)
            var ms: [Double] = []
            for _ in 0..<Self.rounds {
                let start = DispatchTime.now().uptimeNanoseconds
                let sections = docSections.sections(projection, session: Self.session, workspaces: store.workspaces, unplacedOrder: unplacedOrder)
                ms.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                listed = sections.reduce(0) { $0 + $1.workspaces.count }
            }
            ms.sort()
            print(String(format: "SIDEBAR-DOC-SETTLED-BENCH count=%d ms_per_pass p50 %.3f max %.3f rows_listed=%d unplaced_order_calls=%d",
                         count, ms[ms.count / 2], ms.last ?? 0, listed, ordered))
        }
    }
}
