import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// Archived workspaces stay in their group, move to the end of it and draw dimmed (`SidebarLayoutOptions.sinksArchived`,
/// on by default): the sidebar's look before cmux#51635, restored at Aziz's ask (2026-11-28). The model's order never
/// changes, so unarchiving puts a row back in its manual place. Settings > Sidebar > Archived Workspaces still lists them.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarArchivedAtGroupEndTests {
    static let local = SidebarMachine(id: .local, name: "This Mac", kind: .local)

    static func ws(_ id: String, archived: Bool = false) -> SidebarWorkspace {
        var row = SidebarWorkspace(id: WorkspaceID(id), title: id)
        row.isArchived = archived
        return row
    }

    /// Loose a, b (archived), c; group g: g1, g2 (archived), g3, g4 (archived), g5; group k, every member archived.
    static func sections(unarchiving: Set<String> = []) -> [SidebarSection] {
        func w(_ id: String, _ archived: Bool = false) -> SidebarWorkspace { ws(id, archived: archived && !unarchiving.contains(id)) }
        return [SidebarSection(kind: .machine(local), nodes: [
            .workspace(w("a")), .workspace(w("b", true)), .workspace(w("c")),
            .group(SidebarGroup(id: GroupID("g"), name: "G", color: .green,
                                workspaces: [w("g1"), w("g2", true), w("g3"), w("g4", true), w("g5")])),
            .group(SidebarGroup(id: GroupID("k"), name: "K", color: .blue, workspaces: [w("k1", true), w("k2", true)])),
        ])]
    }

    static func options(active: String? = nil) -> SidebarLayoutOptions {
        var o = SidebarLayoutOptions()
        o.activeWorkspaceID = active.map(WorkspaceID.init)
        return o
    }

    static func keys(_ o: SidebarLayoutOptions, _ sections: [SidebarSection] = sections()) -> [SidebarRowKey] {
        SidebarLayout.make(sections: sections, metrics: .standard, options: o).rows.map(\.key)
            .filter { if case .section = $0 { false } else { true } }
    }

    static func w(_ id: String) -> SidebarRowKey { .workspace(WorkspaceID(id)) }
    static func g(_ id: String) -> SidebarRowKey { .group(GroupID(id)) }

    /// Each list's archived rows draw last, in their manual order; a wholly archived group keeps its rows.
    static let expected: [SidebarRowKey] = [
        w("a"), w("c"),
        g("g"), w("g1"), w("g3"), w("g5"), w("g2"), w("g4"),
        g("k"), w("k1"), w("k2"),
        w("b"),
    ]

    @Test func theDefaultsSinkArchivedRowsInsteadOfHidingOrFoldingThem() {
        let o = SidebarLayoutOptions()
        #expect(o.sinksArchived && !o.archiveSection && !o.foldsArchived)
    }

    @Test func archivedWorkspacesMoveToTheEndOfTheirGroupInOrder() {
        #expect(Self.keys(Self.options()) == Self.expected)
    }

    @Test func noFoldRowStandsForThem() {
        #expect(!Self.keys(Self.options()).contains { if case .doneFold = $0 { true } else { false } })
    }

    /// Selecting an archived row moves no row: it stays at the end, where the click was.
    @Test func aSelectedArchivedWorkspaceStaysAtTheEnd() {
        for id in ["g2", "g4", "b", "k1"] {
            #expect(Self.keys(Self.options(active: id)) == Self.expected, "selecting \(id)")
        }
    }

    /// Unarchiving puts the row back in its manual place: the document order never changed.
    @Test func unarchivingPutsTheRowBackInItsPlace() {
        #expect(Self.keys(Self.options(), Self.sections(unarchiving: ["g2"])) == [
            Self.w("a"), Self.w("c"),
            Self.g("g"), Self.w("g1"), Self.w("g2"), Self.w("g3"), Self.w("g5"), Self.w("g4"),
            Self.g("k"), Self.w("k1"), Self.w("k2"),
            Self.w("b"),
        ])
        #expect(Self.keys(Self.options(), Self.sections(unarchiving: ["b", "g2", "g4", "k1", "k2"])) == [
            Self.w("a"), Self.w("b"), Self.w("c"),
            Self.g("g"), Self.w("g1"), Self.w("g2"), Self.w("g3"), Self.w("g4"), Self.w("g5"),
            Self.g("k"), Self.w("k1"), Self.w("k2"),
        ])
    }

    /// The group's last drawn row is its last archived member, so the group's line ends under it.
    @Test func theLastArchivedMemberIsTheGroupsLastRow() throws {
        let layout = SidebarLayout.make(sections: Self.sections(), metrics: .standard, options: Self.options())
        #expect(try #require(layout.row(for: Self.w("g4"))).isLastInGroup)
        #expect(try #require(layout.row(for: Self.w("g5"))).isLastInGroup == false)
    }

    /// A filter lists its matches in place, archived ones too.
    @Test func aFilterListsArchivedMatchesInPlace() {
        var o = Self.options()
        o.filterMatches = [WorkspaceID("g1"), WorkspaceID("g2"), WorkspaceID("g3")]
        #expect(Self.keys(o).filter { if case .workspace = $0 { true } else { false } } == [Self.w("g1"), Self.w("g2"), Self.w("g3")])
    }

    /// The archived rows' views draw the archived look (dimmed, `SidebarStyle.archivedAlpha`); the live ones do not.
    /// A selected archived row stays dimmed, and an unarchived one draws at full strength in its place.
    @Test func archivedRowsDrawDimmedAndUnarchivedOnesDoNot() throws {
        _ = NSApplication.shared
        let model = SidebarModel(sections: Self.sections(), activeWorkspaceID: WorkspaceID("g4"))
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 640)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 260, height: 640), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(sidebar)
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)

        func drawn() -> [(key: String, archived: Bool)] {
            sidebar.debugRows().rows.filter { $0.key.hasPrefix("workspace") }.map { ($0.key, $0.archived) }
        }
        let archived = Set(["b", "g2", "g4", "k1", "k2"])
        let rows = drawn()
        #expect(rows.map(\.key) == Self.expected.filter { if case .workspace = $0 { true } else { false } }.map { String(describing: $0) })
        for row in rows {
            let id = Self.expected.first { String(describing: $0) == row.key }.flatMap { if case let .workspace(id) = $0 { id.rawValue } else { nil } }
            #expect(row.archived == archived.contains(id ?? ""), "\(row.key) dimmed: \(row.archived)")
        }

        model.sections = Self.sections(unarchiving: ["g2"])
        sidebar.list.reload(animated: false)
        let after = drawn()
        let g2 = try #require(after.firstIndex { $0.key == String(describing: Self.w("g2")) })
        #expect(after[g2 - 1].key == String(describing: Self.w("g1")), "g2 is back after g1")
        #expect(!after[g2].archived, "and drawn at full strength")
    }
}
