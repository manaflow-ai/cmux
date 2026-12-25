@testable import CmuxNextSidebar
import Foundation
import Testing

/// One workspace added to a list the sidebar document arranges. `SidebarDocProjection.arrange` marks each row archived
/// or pinned in its group, and it did so by asking the `marks` op about every listed row and writing both marks into
/// every workspace row, on every set. A written row gets storage of its own, so the set that followed knew no row as a
/// copy of the one it shows (`SidebarWorkspace.isSameCopy`) and compared every row field by field. One added row cost
/// more the longer the list. The contract here, as counts at two list sizes: a row whose marks stand keeps its
/// storage, one added row asks the op about one row, and the set that follows compares the changed rows only.
@MainActor @Suite(.serialized) struct SidebarDocMarksPerRowTests {
    static let session = "s-local"
    static let machine = "sec_m_s-local"
    static let group = "itm_gm"

    static func ref(_ id: String) -> SidebarDocWorkspaceRef { SidebarDocWorkspaceRef(sessionID: session, workspaceID: id) }
    static func ws(_ id: String) -> SidebarWorkspace { SidebarWorkspace(id: WorkspaceID(id), title: id) }

    /// This Mac's document: `count` loose workspaces `ws-0`... (items `itm_0`...), then group `gm` of `count` members
    /// `ws-m0`... (items `itm_m0`...); the items of `archived` are archived and the members of `pinned` pinned in the group.
    static func projection(_ count: Int, archived: Set<String> = [], pinned: Set<String> = []) -> SidebarDocProjection {
        var items = [group: SidebarDocItem(id: group, section: machine, body: .group(name: "G", color: nil, icon: nil, collapsed: false))]
        var rows: [SidebarDocRow] = []
        for index in 0..<count {
            let id = "itm_\(index)"
            items[id] = SidebarDocItem(id: id, section: machine, body: .workspace(ref("ws-\(index)")), archived: archived.contains(id))
            rows.append(SidebarDocRow(key: id, kind: "item", section: machine, item: id, ref: ref("ws-\(index)")))
        }
        rows.append(SidebarDocRow(key: group, kind: "group", section: machine, item: group))
        for index in 0..<count {
            let id = "itm_m\(index)"
            items[id] = SidebarDocItem(id: id, section: machine, parent: group, body: .workspace(ref("ws-m\(index)")),
                                       pinnedInGroup: pinned.contains(id), archived: archived.contains(id))
            rows.append(SidebarDocRow(key: id, kind: "item", section: machine, parent: group, depth: 1, item: id, ref: ref("ws-m\(index)")))
        }
        let records = SidebarDocRecords(sections: [machine: SidebarDocSection(id: machine, kind: .machine(session: session))], items: items)
        return SidebarDocProjection(rows: rows, records: records, revision: 1)
    }

    /// The App's rows for that document, no row marked.
    static func raw(_ count: Int) -> [SidebarSection] {
        let loose = (0..<count).map { SidebarNode.workspace(ws("ws-\($0)")) }
        let members = (0..<count).map { ws("ws-m\($0)") }
        return [SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)),
                               nodes: loose + [.group(SidebarGroup(id: GroupID(group), name: "G", workspaces: members))])]
    }

    /// `sections` with one more member, second in the group.
    static func adding(_ member: String, to sections: [SidebarSection]) -> [SidebarSection] {
        var sections = sections
        for index in sections[0].nodes.indices {
            guard case .group(var listed) = sections[0].nodes[index] else { continue }
            listed.workspaces.insert(ws(member), at: 1)
            sections[0].nodes[index] = .group(listed)
        }
        return sections
    }

    static let drag = SidebarDocDrag(item: { key in
        if case let .workspace(id) = key { return "itm_" + id.rawValue.dropFirst(3) }
        return nil
    }, section: { id in id == .machine(.local) ? machine : nil }, begin: { _ in [:] }, drop: { _, _ in })

    static func workspaces(_ sections: [SidebarSection]) -> [SidebarWorkspace] {
        sections.flatMap(\.nodes).flatMap { node -> [SidebarWorkspace] in
            switch node {
            case .workspace(let workspace): [workspace]
            case .group(let listed): listed.workspaces
            case .item: []
            }
        }
    }

    /// The workspace rows of `new` that are not copies of their row in `old`: rows that got storage of their own.
    static func rewritten(from old: [SidebarSection], to new: [SidebarSection]) -> Int {
        var before: [WorkspaceID: SidebarWorkspace] = [:]
        for workspace in workspaces(old) { before[workspace.id] = workspace }
        return workspaces(new).filter { workspace in before[workspace.id].map { !$0.isSameCopy(as: workspace) } ?? true }.count
    }

    /// The ids of the rows drawn archived, and of the rows drawn pinned in their group.
    static func marked(_ sections: [SidebarSection]) -> (archived: Set<String>, pinned: Set<String>) {
        let rows = workspaces(sections)
        return (Set(rows.filter(\.isArchived).map(\.id.rawValue)), Set(rows.filter(\.isPinnedInGroup).map(\.id.rawValue)))
    }

    @Test(arguments: [15, 1_500])
    func aRowWhoseMarksStandKeepsItsStorage(count: Int) {
        let raw = Self.raw(count)
        let arranged = Self.projection(count).arrange(raw, drag: Self.drag)
        let rewritten = Self.rewritten(from: raw, to: arranged)
        #expect(rewritten == 0, "\(rewritten) of \(2 * count) rows got storage of their own with nothing archived or pinned")
        #expect(Self.workspaces(arranged).map(\.id) == Self.workspaces(raw).map(\.id), "the arranged list holds other rows")
        let marks = Self.marked(arranged)
        #expect(marks.archived.isEmpty && marks.pinned.isEmpty, "a row is marked with nothing archived or pinned: \(marks)")
    }

    @Test(arguments: [15, 1_500])
    func onlyARowWhoseMarkChangesIsWritten(count: Int) {
        let raw = Self.raw(count)
        let marking = Self.projection(count, archived: ["itm_3", "itm_m5"], pinned: ["itm_m2"])
        let arranged = marking.arrange(raw, drag: Self.drag)
        #expect(Self.rewritten(from: raw, to: arranged) == 3, "\(Self.rewritten(from: raw, to: arranged)) rows written for three marked rows")
        var marks = Self.marked(arranged)
        #expect(marks.archived == ["ws-3", "ws-m5"], "archived: \(marks.archived)")
        #expect(marks.pinned == ["ws-m2"], "pinned in the group: \(marks.pinned)")
        // A fold passes the shown list back in: the marks stand, so no row is written.
        let again = marking.arrange(arranged, drag: Self.drag)
        #expect(Self.rewritten(from: arranged, to: again) == 0, "a list arranged before had rows written again")
        #expect(Self.marked(again) == marks, "a list arranged before lost a mark")
        // The same list under a document with one mark less: that row alone is written, and its mark is gone.
        let cleared = Self.projection(count, archived: ["itm_m5"], pinned: ["itm_m2"]).arrange(again, drag: Self.drag)
        #expect(Self.rewritten(from: again, to: cleared) == 1, "\(Self.rewritten(from: again, to: cleared)) rows written for one cleared mark")
        marks = Self.marked(cleared)
        #expect(marks.archived == ["ws-m5"] && marks.pinned == ["ws-m2"], "after the unarchive: \(marks)")
        // And none at all: the old marks must not stay on a list arranged before.
        let none = Self.marked(Self.projection(count).arrange(cleared, drag: Self.drag))
        #expect(none.archived.isEmpty && none.pinned.isEmpty, "an old mark stayed: \(none)")
    }

    @Test(arguments: [15, 1_500])
    func oneAddedRowAsksAboutOneRow(count: Int) {
        let raw = Self.raw(count)
        let projection = Self.projection(count, archived: ["itm_3"], pinned: ["itm_m2"])
        // The document store keeps the op's answers: the list is arranged through a drag that names its store, as a window's is.
        let store = SidebarDocStore(remote: nil)
        store.shown = projection
        let drag = SidebarDocDrag(document: store, item: { Self.drag.item($0) }, section: { id in id == .machine(.local) ? Self.machine : nil },
                                  begin: { _ in [:] }, drop: { _, _ in })
        _ = projection.arrange(raw, drag: drag)
        func asked(_ projection: SidebarDocProjection, _ sections: [SidebarSection]) -> (rows: Int, marks: (archived: Set<String>, pinned: Set<String>)) {
            let before = SidebarPerfCounters.count(.docMarkRows)
            let arranged = projection.arrange(sections, drag: drag)
            return (SidebarPerfCounters.count(.docMarkRows) - before, Self.marked(arranged))
        }
        // The same rows again: every answer stands.
        let same = asked(projection, raw)
        #expect(same.rows == 0, "\(same.rows) rows asked about for a list arranged before, at \(count) rows")
        // One member more (a create's row): the op is asked about that row.
        let added = Self.adding("ws-mnew\(count)", to: raw)
        let one = asked(projection, added)
        #expect(one.rows == 1, "\(one.rows) rows asked about for one added row, at \(count) rows")
        #expect(one.marks.archived == ["ws-3"] && one.marks.pinned == ["ws-m2"], "the marks after the add: \(one.marks)")
        // The document as its next revision reads it, the same items archived and pinned: nothing is asked again.
        let next = asked(Self.projection(count, archived: ["itm_3"], pinned: ["itm_m2"]), added)
        #expect(next.rows == 0, "\(next.rows) rows asked about under the same marks, at \(count) rows")
        // Another item archived: the answers are the op's again, for that row and for the rest.
        let changed = asked(Self.projection(count, archived: ["itm_3", "itm_m0"], pinned: ["itm_m2"]), added)
        #expect(changed.marks.archived == ["ws-3", "ws-m0"] && changed.marks.pinned == ["ws-m2"], "after one more archive: \(changed.marks)")
    }

    @Test(arguments: [15, 1_500])
    func aSetThatAddsOneRowComparesTheChangedRowsOnly(count: Int) {
        let store = SidebarDocStore(remote: nil)
        store.shown = Self.projection(count)
        let model = SidebarModel()
        model.docDrag = SidebarDocDrag(document: store, item: { Self.drag.item($0) }, section: { id in id == .machine(.local) ? Self.machine : nil },
                                       begin: { _ in [:] }, drop: { _, _ in })
        let raw = Self.raw(count)
        model.setSections(raw)
        var next = raw
        next[0].nodes.insert(.workspace(Self.ws("ws-new")), at: count / 2)
        let before = SidebarPerfCounters.count(.nodesCompared)
        model.setSections(next)
        let compared = SidebarPerfCounters.count(.nodesCompared) - before
        #expect(compared <= 4, "\(compared) rows compared field by field for one added row, at \(count) loose rows")
        #expect(Self.workspaces(model.sections).map(\.id) == Self.workspaces(next).map(\.id), "the list shows other rows than the set's")
    }
}
