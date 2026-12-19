import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import CmuxNextDesign
import Foundation
import Testing

/// Leo 2026-10-29: "could u guys also now work on the per space pins and groups? rn anything u make in teh default space
/// goes across to new ones". Each space owns its pins and groups (leo-workspace design/spaces.md): a group stores the
/// space it was made in (`profile`), a link, tab or app pinned to Pinned stores it too (`extra.room`), and a window draws
/// them only in that space. What was made before items stored a space is the default space's. A pinned workspace's
/// space is its own (spaces-overhaul-DESIGN.md rule 1, `SidebarRows.bandHides`), and a group lists wherever one of its
/// open workspaces lists, as before.
@MainActor @Suite struct SidebarSpaceOwnsPinsAndGroupsTests {
    static let session = "s-local"
    static let machine = "sec_m_s-local"
    static let custom = "sec_custom"
    static let pinned = "sec_pinned"
    static let work = "prof_work"
    static let home = SidebarDocItem.defaultRoom

    static func ref(_ id: String) -> SidebarDocWorkspaceRef { SidebarDocWorkspaceRef(sessionID: session, workspaceID: id) }

    static func group(_ id: String, _ section: String, room: String?) -> SidebarDocItem {
        SidebarDocItem(id: id, section: section, body: .group(name: id, color: nil, icon: nil, collapsed: false), room: room)
    }

    /// Pinned: link `itm_lw` made in Work, link `itm_lo` made before items stored a space, empty group `itm_gw` made
    /// in Work. Work: empty group `itm_gc` made in Work, empty group `itm_go` with no space, group `itm_gl` (no space)
    /// whose open workspace `ws-9` lists in Work. This Mac: `ws-1`.
    static func projection() -> SidebarDocProjection {
        let records = SidebarDocRecords(sections: [
            pinned: SidebarDocSection(id: pinned, kind: .pinned, region: .top),
            custom: SidebarDocSection(id: custom, kind: .custom, title: "Work"),
            machine: SidebarDocSection(id: machine, kind: .machine(session: session)),
        ], items: [
            "itm_lw": SidebarDocItem(id: "itm_lw", section: pinned, body: .url("https://work.example", title: "Work"), room: work),
            "itm_lo": SidebarDocItem(id: "itm_lo", section: pinned, body: .url("https://old.example", title: "Old")),
            "itm_gw": group("itm_gw", pinned, room: work),
            "itm_gc": group("itm_gc", custom, room: work),
            "itm_go": group("itm_go", custom, room: nil),
            "itm_gl": group("itm_gl", custom, room: nil),
            "itm_9": SidebarDocItem(id: "itm_9", section: custom, parent: "itm_gl", body: .workspace(ref("ws-9"))),
            "itm_1": SidebarDocItem(id: "itm_1", section: machine, body: .workspace(ref("ws-1"))),
        ])
        let rows = [
            SidebarDocRow(key: "itm_lw", kind: "url", section: pinned, item: "itm_lw"),
            SidebarDocRow(key: "itm_lo", kind: "url", section: pinned, item: "itm_lo"),
            SidebarDocRow(key: "itm_gw", kind: "group", section: pinned, item: "itm_gw"),
            SidebarDocRow(key: "itm_gc", kind: "group", section: custom, item: "itm_gc"),
            SidebarDocRow(key: "itm_go", kind: "group", section: custom, item: "itm_go"),
            SidebarDocRow(key: "itm_gl", kind: "group", section: custom, item: "itm_gl"),
            SidebarDocRow(key: "itm_9", kind: "item", section: custom, parent: "itm_gl", depth: 1, item: "itm_9", ref: ref("ws-9")),
            SidebarDocRow(key: "itm_1", kind: "item", section: machine, item: "itm_1", ref: ref("ws-1")),
        ]
        return SidebarDocProjection(rows: rows, records: records, revision: 1)
    }

    static let thisMac = SidebarMachine(id: .local, name: "This Mac", kind: .local)

    static func drag(room: String?) -> SidebarDocDrag {
        var drag = SidebarDocDrag(item: { key in
            if case let .workspace(id) = key { return "itm_" + id.rawValue.dropFirst(3) }
            return nil
        }, section: { id in id == .machine(.local) ? machine : nil }, begin: { _ in [:] }, drop: { _, _ in })
        drag.listedElsewhere = { _ in false }
        drag.room = room
        return drag
    }

    static func groupIDs(room: String?) -> Set<String> {
        let window = [SidebarSection(kind: .machine(thisMac), nodes: [.workspace(SidebarWorkspace(id: WorkspaceID("ws-1"), title: "ws-1"))])]
        let arranged = projection().arrange(window, drag: drag(room: room))
        return Set(arranged.flatMap(\.nodes).compactMap { if case let .group(group) = $0 { group.id.rawValue } else { nil } })
    }

    static func pinnedLinks(room: String) -> [String] {
        let layout = projection().layout.scopedToWindow(ownedElsewhere: { _ in false }, room: room)
        return layout.section(SidebarLayoutDocument.pinnedSectionID)?.items.map(\.id.rawValue) ?? []
    }

    /// A new space starts with none of the default space's groups; each space draws its own.
    @Test func aGroupDrawsOnlyInTheSpaceItWasMadeIn() {
        #expect(Self.groupIDs(room: Self.work) == ["itm_gw", "itm_gc"], "\(Self.groupIDs(room: Self.work))")
        #expect(Self.groupIDs(room: Self.home) == ["itm_go"], "\(Self.groupIDs(room: Self.home))")
    }

    /// No space filter (no window space): every group draws, as before spaces owned them.
    @Test func withoutASpaceEveryGroupDraws() {
        #expect(Self.groupIDs(room: nil) == ["itm_gw", "itm_gc", "itm_go", "itm_gl"])
    }

    /// A group listing an open workspace of this window lists here whatever space it stores: its workspace's space wins.
    @Test func aGroupListsWhereItsOpenWorkspaceLists() {
        let ws9 = SidebarWorkspace(id: WorkspaceID("ws-9"), title: "ws-9")
        let window = [SidebarSection(kind: .machine(Self.thisMac), nodes: [.group(SidebarGroup(id: GroupID("itm_gl"), name: "itm_gl", workspaces: [ws9]))])]
        let arranged = Self.projection().arrange(window, drag: Self.drag(room: Self.work))
        let ids = Set(arranged.flatMap(\.nodes).compactMap { if case let .group(group) = $0 { group.id.rawValue } else { nil } })
        #expect(ids.contains("itm_gl"), "\(ids)")
    }

    /// A link pinned in Work draws in Work only; one pinned before links stored a space is the default space's.
    @Test func aPinnedLinkDrawsOnlyInItsSpace() {
        #expect(Self.pinnedLinks(room: Self.work) == ["itm_lw"])
        #expect(Self.pinnedLinks(room: Self.home) == ["itm_lo"])
    }

    /// The band's change check sees a space switch: the groups it leaves out change with the window's space.
    @Test func theGroupsLeftOutFollowTheWindowsSpace() {
        let projection = Self.projection()
        #expect(projection.bandGroupsNotListedHere(drag: Self.drag(room: Self.work))
            != projection.bandGroupsNotListedHere(drag: Self.drag(room: Self.home)))
    }

    /// A nested group goes with its parent, whatever space it stores: a window never draws a child group whose parent
    /// it leaves out, and the child lists where the parent lists (the review of #27308 at 30be536: a Work child under a
    /// group moved to another space listed in no space). Work's group `itm_gk` sits under the default space's `itm_gp`.
    @Test func aNestedGroupGoesWithItsParent() {
        let records = SidebarDocRecords(sections: [
            Self.custom: SidebarDocSection(id: Self.custom, kind: .custom, title: "Work"),
            Self.machine: SidebarDocSection(id: Self.machine, kind: .machine(session: Self.session)),
        ], items: [
            "itm_gp": Self.group("itm_gp", Self.custom, room: nil),
            "itm_gk": SidebarDocItem(id: "itm_gk", section: Self.custom, parent: "itm_gp",
                                     body: .group(name: "itm_gk", color: nil, icon: nil, collapsed: false), room: Self.work),
            "itm_1": SidebarDocItem(id: "itm_1", section: Self.machine, body: .workspace(Self.ref("ws-1"))),
        ])
        let rows = [
            SidebarDocRow(key: "itm_gp", kind: "group", section: Self.custom, item: "itm_gp"),
            SidebarDocRow(key: "itm_gk", kind: "group", section: Self.custom, parent: "itm_gp", depth: 1, item: "itm_gk"),
            SidebarDocRow(key: "itm_1", kind: "item", section: Self.machine, item: "itm_1", ref: Self.ref("ws-1")),
        ]
        let projection = SidebarDocProjection(rows: rows, records: records, revision: 1)
        let window = [SidebarSection(kind: .machine(Self.thisMac), nodes: [.workspace(SidebarWorkspace(id: WorkspaceID("ws-1"), title: "ws-1"))])]
        func groups(_ room: String) -> Set<String> {
            let arranged = projection.arrange(window, drag: Self.drag(room: room))
            return Set(arranged.flatMap(\.nodes).compactMap { if case let .group(group) = $0 { group.id.rawValue } else { nil } })
        }
        #expect(groups(Self.work).isEmpty, "\(groups(Self.work))")
        #expect(groups(Self.home) == ["itm_gp", "itm_gk"], "\(groups(Self.home))")
    }

    /// The review of #27308: in Default, a pinned group made before groups stored a space, whose workspace `ws-1` is
    /// live in this window, lists here (its open workspace says where), and so does the link-only group `itm_pc`
    /// under it, with its link. The parent counted as another space's (its open workspace) and took the child along.
    @Test func aLinkOnlyChildOfAListedPinnedGroupStays() {
        let records = SidebarDocRecords(sections: [
            Self.pinned: SidebarDocSection(id: Self.pinned, kind: .pinned, region: .top),
            Self.machine: SidebarDocSection(id: Self.machine, kind: .machine(session: Self.session)),
        ], items: [
            "itm_pp": Self.group("itm_pp", Self.pinned, room: nil),
            "itm_1": SidebarDocItem(id: "itm_1", section: Self.pinned, parent: "itm_pp", body: .workspace(Self.ref("ws-1"))),
            "itm_pc": SidebarDocItem(id: "itm_pc", section: Self.pinned, parent: "itm_pp",
                                     body: .group(name: "itm_pc", color: nil, icon: nil, collapsed: false)),
            "itm_pl": SidebarDocItem(id: "itm_pl", section: Self.pinned, parent: "itm_pc", body: .url("https://kept.example", title: "Kept")),
        ])
        let rows = [
            SidebarDocRow(key: "itm_pp", kind: "group", section: Self.pinned, item: "itm_pp"),
            SidebarDocRow(key: "itm_1", kind: "item", section: Self.pinned, parent: "itm_pp", depth: 1, item: "itm_1", ref: Self.ref("ws-1")),
            SidebarDocRow(key: "itm_pc", kind: "group", section: Self.pinned, parent: "itm_pp", depth: 1, item: "itm_pc"),
            SidebarDocRow(key: "itm_pl", kind: "url", section: Self.pinned, parent: "itm_pc", depth: 2, item: "itm_pl"),
        ]
        let projection = SidebarDocProjection(rows: rows, records: records, revision: 1)
        let ws1 = SidebarWorkspace(id: WorkspaceID("ws-1"), title: "ws-1")
        let window = [SidebarSection(kind: .machine(Self.thisMac), nodes: [.group(SidebarGroup(id: GroupID("itm_pp"), name: "itm_pp", workspaces: [ws1]))])]
        // In Default and in Work alike (the review at 80d23843): the child stores no space, so it follows its parent.
        for room in [Self.home, Self.work] {
            let arranged = projection.arrange(window, drag: Self.drag(room: room))
            let nodes = arranged.flatMap(\.nodes)
            let groups = Set(nodes.compactMap { if case let .group(group) = $0 { group.id.rawValue } else { nil } })
            #expect(groups == ["itm_pp", "itm_pc"], "\(room): \(groups)")
            let links = nodes.flatMap(\.listedItems).map(\.id)
            #expect(links.contains("itm_pl"), "\(room): the child group's link is gone: \(links)")
        }
    }

    /// A Pinned group can list in a window because its workspace is open there, while each link, tab and app member
    /// keeps its stored space. An unstamped member follows the group and a deleted space falls back to Default. No profile
    /// capability leaves the list unfiltered because the window has no active space.
    @Test func aPinnedGroupFiltersMixedRoomMembers() {
        let records = SidebarDocRecords(sections: [
            Self.pinned: SidebarDocSection(id: Self.pinned, kind: .pinned, region: .top),
            Self.machine: SidebarDocSection(id: Self.machine, kind: .machine(session: Self.session)),
        ], items: [
            "itm_g": Self.group("itm_g", Self.pinned, room: Self.work),
            "itm_ws": SidebarDocItem(id: "itm_ws", section: Self.pinned, parent: "itm_g", body: .workspace(Self.ref("ws-1"))),
            "itm_link": SidebarDocItem(id: "itm_link", section: Self.pinned, parent: "itm_g", body: .url("https://work.example", title: nil), room: Self.work),
            "itm_tab": SidebarDocItem(id: "itm_tab", section: Self.pinned, parent: "itm_g", body: .tab("tab-home"), room: Self.home),
            "itm_app": SidebarDocItem(id: "itm_app", section: Self.pinned, parent: "itm_g", body: .app("acme.weather"), room: "deleted-space"),
            "itm_legacy": SidebarDocItem(id: "itm_legacy", section: Self.pinned, parent: "itm_g", body: .url("https://legacy.example", title: nil)),
        ])
        let rows = [
            SidebarDocRow(key: "itm_g", kind: "group", section: Self.pinned, item: "itm_g"),
            SidebarDocRow(key: "itm_ws", kind: "item", section: Self.pinned, parent: "itm_g", depth: 1, item: "itm_ws", ref: Self.ref("ws-1")),
            SidebarDocRow(key: "itm_link", kind: "url", section: Self.pinned, parent: "itm_g", depth: 1, item: "itm_link"),
            SidebarDocRow(key: "itm_tab", kind: "tab", section: Self.pinned, parent: "itm_g", depth: 1, item: "itm_tab"),
            SidebarDocRow(key: "itm_app", kind: "app", section: Self.pinned, parent: "itm_g", depth: 1, item: "itm_app"),
            SidebarDocRow(key: "itm_legacy", kind: "url", section: Self.pinned, parent: "itm_g", depth: 1, item: "itm_legacy"),
        ]
        let projection = SidebarDocProjection(rows: rows, records: records, revision: 1)
        let window = [SidebarSection(kind: .machine(Self.thisMac), nodes: [
            .group(SidebarGroup(id: GroupID("itm_g"), name: "itm_g",
                                workspaces: [SidebarWorkspace(id: WorkspaceID("ws-1"), title: "ws-1")])),
        ])]
        func members(room: String?, spaces: Set<String>?) -> Set<String> {
            var drag = Self.drag(room: room)
            drag.spaces = spaces
            let arranged = projection.arrange(window, drag: drag)
            return Set(arranged.flatMap(\.nodes).flatMap { node in
                guard case let .group(group) = node else { return [String]() }
                return group.items.map(\.item.id)
            })
        }
        #expect(members(room: Self.work, spaces: Self.spaces) == ["itm_link", "itm_legacy"], "Work members leaked: \(members(room: Self.work, spaces: Self.spaces))")
        #expect(members(room: Self.home, spaces: Self.spaces) == ["itm_app", "itm_legacy", "itm_tab"], "Default members missing: \(members(room: Self.home, spaces: Self.spaces))")
        #expect(members(room: nil, spaces: nil) == ["itm_app", "itm_legacy", "itm_link", "itm_tab"], "A daemon without profiles filtered members: \(members(room: nil, spaces: nil))")
    }

    /// #31378 item 1: Work's Pinned group `itm_pw` lists in Default too (its workspace `ws-1` is live in the Default
    /// window, rule 1's fallback). Its link `itm_uw` and its subgroup's link `itm_nw` store Work (moved into Pinned
    /// there): they draw only in Work, not in Default with the group. A link that stores no space (`itm_un`) or another
    /// space than the group's (`itm_uh`, moved in from the Default window) lists wherever the group lists, so it is never
    /// left out of every window. Without a space filter every member draws.
    @Test func aPinnedGroupsMemberOfItsSpaceDrawsOnlyThere() {
        let records = SidebarDocRecords(sections: [
            Self.pinned: SidebarDocSection(id: Self.pinned, kind: .pinned, region: .top),
            Self.machine: SidebarDocSection(id: Self.machine, kind: .machine(session: Self.session)),
        ], items: [
            "itm_pw": Self.group("itm_pw", Self.pinned, room: Self.work),
            "itm_1": SidebarDocItem(id: "itm_1", section: Self.pinned, parent: "itm_pw", body: .workspace(Self.ref("ws-1"))),
            "itm_uw": SidebarDocItem(id: "itm_uw", section: Self.pinned, parent: "itm_pw", body: .url("https://work.example", title: "W"), room: Self.work),
            "itm_un": SidebarDocItem(id: "itm_un", section: Self.pinned, parent: "itm_pw", body: .url("https://none.example", title: "N")),
            "itm_uh": SidebarDocItem(id: "itm_uh", section: Self.pinned, parent: "itm_pw", body: .tab("tab-h"), room: Self.home),
            "itm_pn": SidebarDocItem(id: "itm_pn", section: Self.pinned, parent: "itm_pw",
                                     body: .group(name: "itm_pn", color: nil, icon: nil, collapsed: false)),
            "itm_nw": SidebarDocItem(id: "itm_nw", section: Self.pinned, parent: "itm_pn", body: .app("acme.weather"), room: Self.work),
        ])
        let rows = [
            SidebarDocRow(key: "itm_pw", kind: "group", section: Self.pinned, item: "itm_pw"),
            SidebarDocRow(key: "itm_1", kind: "item", section: Self.pinned, parent: "itm_pw", depth: 1, item: "itm_1", ref: Self.ref("ws-1")),
            SidebarDocRow(key: "itm_uw", kind: "url", section: Self.pinned, parent: "itm_pw", depth: 1, item: "itm_uw"),
            SidebarDocRow(key: "itm_un", kind: "url", section: Self.pinned, parent: "itm_pw", depth: 1, item: "itm_un"),
            SidebarDocRow(key: "itm_uh", kind: "url", section: Self.pinned, parent: "itm_pw", depth: 1, item: "itm_uh"),
            SidebarDocRow(key: "itm_pn", kind: "group", section: Self.pinned, parent: "itm_pw", depth: 1, item: "itm_pn"),
            SidebarDocRow(key: "itm_nw", kind: "url", section: Self.pinned, parent: "itm_pn", depth: 2, item: "itm_nw"),
        ]
        let projection = SidebarDocProjection(rows: rows, records: records, revision: 1)
        let ws1 = SidebarWorkspace(id: WorkspaceID("ws-1"), title: "ws-1")
        func members(_ room: String?, window: [SidebarNode]) -> Set<String> {
            let arranged = projection.arrange([SidebarSection(kind: .machine(Self.thisMac), nodes: window)], drag: Self.drag(room: room))
            return Set(arranged.flatMap(\.nodes).flatMap(\.listedItems).map(\.id))
        }
        let defaultWindow: [SidebarNode] = [.group(SidebarGroup(id: GroupID("itm_pw"), name: "itm_pw", workspaces: [ws1]))]
        #expect(members(Self.home, window: defaultWindow) == ["itm_un", "itm_uh"], "\(members(Self.home, window: defaultWindow))")
        #expect(members(Self.work, window: []) == ["itm_uw", "itm_un", "itm_uh", "itm_nw"], "\(members(Self.work, window: []))")
        #expect(members(nil, window: defaultWindow) == ["itm_uw", "itm_un", "itm_uh", "itm_nw"], "\(members(nil, window: defaultWindow))")
    }

    /// A Pinned group holding a link moved into Pinned in Work (`itm_lw`, it stores Work), one that stores no space
    /// (`itm_ln`) and one of Play (`itm_lp`).
    static let memberDocument = Data("""
    {"revision": "3",
     "sections": [
       {"id": "sec_pinned", "kind": {"type": "pinned"}, "region": "top", "order": "a"},
       {"id": "sec_m_s-local", "kind": {"type": "machine", "session_id": "s-local"}, "order": "b"}
     ],
     "items": [
       {"id": "itm_g", "section": "sec_pinned", "order": "a", "body": {"type": "group", "name": "G", "profile": "prof_work"}},
       {"id": "itm_lw", "section": "sec_pinned", "parent": "itm_g", "order": "b", "body": {"type": "url", "url": "https://w.example"},
        "extra": {"room": "prof_work"}},
       {"id": "itm_ln", "section": "sec_pinned", "parent": "itm_g", "order": "c", "body": {"type": "url", "url": "https://n.example"}},
       {"id": "itm_lp", "section": "sec_pinned", "parent": "itm_g", "order": "d", "body": {"type": "url", "url": "https://p.example"},
        "extra": {"room": "prof_play"}}
     ]}
    """.utf8)

    /// Move Group to Space takes the group's own members along: a link, tab or app under it that stored the group's
    /// old space stores the new one in the same change, so it keeps drawing with its group (#31378). One that stores no
    /// space or another space keeps what it stores.
    @Test func movingAGroupToASpaceTakesItsMembersOfThatSpace() async throws {
        let remote = RecordingRemote(document: Self.memberDocument)
        let store = try await Self.loadedStore(remote)
        store.moveGroup("itm_g", toSpace: Self.home)
        await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { !remote.applied.isEmpty }
        let sent = remote.applied.flatMap { $0 }
        #expect(sent.first { $0["op"] as? String == "group.update" && $0["id"] as? String == "itm_g" }
            .flatMap { ($0["patch"] as? [String: Any])?["profile"] as? String } == Self.home, "\(sent)")
        #expect(Self.roomUpdate(sent, item: "itm_lw") == Self.home, "\(sent)")
        #expect(Self.roomUpdate(sent, item: "itm_ln") == nil && Self.roomUpdate(sent, item: "itm_lp") == nil, "\(sent)")
    }

    /// New Subgroup stores no space (`SidebarDocSubgroupPlan`): a group that stores none under another group follows
    /// that parent, in a band and in a machine section. Work's empty group `itm_wp` holds the unscoped empty `itm_ws`;
    /// This Mac's Work group `itm_mw` holds the unscoped empty `itm_mu`.
    @Test func aSubgroupThatStoresNoSpaceFollowsItsParent() {
        let records = SidebarDocRecords(sections: [
            Self.custom: SidebarDocSection(id: Self.custom, kind: .custom, title: "Work"),
            Self.machine: SidebarDocSection(id: Self.machine, kind: .machine(session: Self.session)),
        ], items: [
            "itm_wp": Self.group("itm_wp", Self.custom, room: Self.work),
            "itm_ws": SidebarDocItem(id: "itm_ws", section: Self.custom, parent: "itm_wp",
                                     body: .group(name: "itm_ws", color: nil, icon: nil, collapsed: false)),
            "itm_mw": Self.group("itm_mw", Self.machine, room: Self.work),
            "itm_mu": SidebarDocItem(id: "itm_mu", section: Self.machine, parent: "itm_mw",
                                     body: .group(name: "itm_mu", color: nil, icon: nil, collapsed: false)),
            "itm_1": SidebarDocItem(id: "itm_1", section: Self.machine, body: .workspace(Self.ref("ws-1"))),
        ])
        let rows = [
            SidebarDocRow(key: "itm_wp", kind: "group", section: Self.custom, item: "itm_wp"),
            SidebarDocRow(key: "itm_ws", kind: "group", section: Self.custom, parent: "itm_wp", depth: 1, item: "itm_ws"),
            SidebarDocRow(key: "itm_mw", kind: "group", section: Self.machine, item: "itm_mw"),
            SidebarDocRow(key: "itm_mu", kind: "group", section: Self.machine, parent: "itm_mw", depth: 1, item: "itm_mu"),
            SidebarDocRow(key: "itm_1", kind: "item", section: Self.machine, item: "itm_1", ref: Self.ref("ws-1")),
        ]
        let projection = SidebarDocProjection(rows: rows, records: records, revision: 1)
        let window = [SidebarSection(kind: .machine(Self.thisMac), nodes: [.workspace(SidebarWorkspace(id: WorkspaceID("ws-1"), title: "ws-1"))])]
        func band(_ room: String) -> Set<String> {
            Set(projection.arrange(window, drag: Self.drag(room: room)).flatMap(\.nodes).compactMap { if case let .group(group) = $0 { group.id.rawValue } else { nil } })
        }
        #expect(band(Self.work) == ["itm_wp", "itm_ws"], "\(band(Self.work))")
        #expect(band(Self.home).isEmpty, "\(band(Self.home))")

        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil,
                                                                        resourceID: ResourceID(rawValue: "ws-1"), name: "ws-1")]))
        func machine(_ room: String) -> [String] {
            SidebarDocSections(document: { nil }).sections(projection, session: Self.session, workspaces: store.workspaces, room: room)
                .compactMap { $0.group?.id.rawValue }
        }
        #expect(machine(Self.work) == ["itm_mw", "itm_mu"], "\(machine(Self.work))")
        #expect(machine(Self.home).isEmpty, "\(machine(Self.home))")
    }

    static let gone = "prof_gone"
    /// The spaces that exist: Default and Work (`prof_gone` was deleted, or is not mirrored back).
    static let spaces: Set<String> = [home, work]

    /// Pinned: link `itm_lg` of the gone space, link `itm_lw` of Work. Work: empty group `itm_gg` of the gone space.
    /// This Mac: empty group `itm_mg` of the gone space, `ws-1`.
    static func goneSpaceProjection() -> SidebarDocProjection {
        let records = SidebarDocRecords(sections: [
            pinned: SidebarDocSection(id: pinned, kind: .pinned, region: .top),
            custom: SidebarDocSection(id: custom, kind: .custom, title: "Work"),
            machine: SidebarDocSection(id: machine, kind: .machine(session: session)),
        ], items: [
            "itm_lg": SidebarDocItem(id: "itm_lg", section: pinned, body: .url("https://gone.example", title: "Gone"), room: gone),
            "itm_lw": SidebarDocItem(id: "itm_lw", section: pinned, body: .url("https://work.example", title: "Work"), room: work),
            "itm_gg": group("itm_gg", custom, room: gone),
            "itm_mg": group("itm_mg", machine, room: gone),
            "itm_1": SidebarDocItem(id: "itm_1", section: machine, body: .workspace(ref("ws-1"))),
        ])
        let rows = [
            SidebarDocRow(key: "itm_lg", kind: "url", section: pinned, item: "itm_lg"),
            SidebarDocRow(key: "itm_lw", kind: "url", section: pinned, item: "itm_lw"),
            SidebarDocRow(key: "itm_gg", kind: "group", section: custom, item: "itm_gg"),
            SidebarDocRow(key: "itm_mg", kind: "group", section: machine, item: "itm_mg"),
            SidebarDocRow(key: "itm_1", kind: "item", section: machine, item: "itm_1", ref: ref("ws-1")),
        ]
        return SidebarDocProjection(rows: rows, records: records, revision: 1)
    }

    /// The review of #27308 (Sol): a space deleted (with or without `moveTo`), or not mirrored back yet, leaves its
    /// Pinned links and its groups naming it. They list in Default, as base listed them everywhere, never in no window;
    /// in another space they stay out. Without the spaces (not mirrored yet at launch) every stored space counts.
    @Test func aGoneSpacesPinsAndGroupsListInDefault() {
        let projection = Self.goneSpaceProjection()
        func pinned(_ room: String, _ spaces: Set<String>?) -> [String] {
            projection.layout.scopedToWindow(ownedElsewhere: { _ in false }, room: room, spaces: spaces)
                .section(SidebarLayoutDocument.pinnedSectionID)?.items.map(\.id.rawValue) ?? []
        }
        #expect(pinned(Self.home, Self.spaces) == ["itm_lg"], "\(pinned(Self.home, Self.spaces))")
        #expect(pinned(Self.work, Self.spaces) == ["itm_lw"], "\(pinned(Self.work, Self.spaces))")
        #expect(pinned(Self.home, nil).isEmpty, "\(pinned(Self.home, nil))")

        func bandGroups(_ room: String) -> Set<String> {
            var drag = Self.drag(room: room)
            drag.spaces = Self.spaces
            let window = [SidebarSection(kind: .machine(Self.thisMac), nodes: [.workspace(SidebarWorkspace(id: WorkspaceID("ws-1"), title: "ws-1"))])]
            return Set(projection.arrange(window, drag: drag).flatMap(\.nodes).compactMap { if case let .group(group) = $0 { group.id.rawValue } else { nil } })
        }
        #expect(bandGroups(Self.home) == ["itm_gg"], "\(bandGroups(Self.home))")
        #expect(bandGroups(Self.work).isEmpty, "\(bandGroups(Self.work))")

        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil,
                                                                        resourceID: ResourceID(rawValue: "ws-1"), name: "ws-1")]))
        func machineGroups(_ room: String) -> [String] {
            SidebarDocSections(document: { nil }).sections(projection, session: Self.session, workspaces: store.workspaces, room: room, spaces: Self.spaces)
                .compactMap { $0.group?.id.rawValue }
        }
        #expect(machineGroups(Self.home) == ["itm_mg"], "\(machineGroups(Self.home))")
        #expect(machineGroups(Self.work).isEmpty, "\(machineGroups(Self.work))")
    }

    /// A document with one group `itm_g` made in Work.
    static let groupDocument = Data("""
    {"revision": "3",
     "sections": [
       {"id": "sec_custom", "kind": {"type": "custom"}, "region": "top", "order": "a", "title": "Work"},
       {"id": "sec_m_s-local", "kind": {"type": "machine", "session_id": "s-local"}, "order": "b"}
     ],
     "items": [
       {"id": "itm_g", "section": "sec_custom", "order": "a", "body": {"type": "group", "name": "G", "profile": "prof_work"}}
     ]}
    """.utf8)

    /// A group that is already in Pinned remains a group pin operation, without an item room stamp.
    static let pinnedGroupDocument = Data("""
    {"revision": "3",
     "sections": [
       {"id": "sec_pinned", "kind": {"type": "pinned"}, "region": "top", "order": "a"},
       {"id": "sec_m_s-local", "kind": {"type": "machine", "session_id": "s-local"}, "order": "b"}
     ],
     "items": [
       {"id": "itm_g", "section": "sec_pinned", "order": "a", "body": {"type": "group", "name": "G", "profile": "prof_work"}}
     ]}
    """.utf8)

    /// Move Group to Space stores the target on the document group, so it stays there once no workspace of it lists.
    /// A group already in the target sends nothing.
    @Test func movingAGroupToASpaceStoresItsSpace() async throws {
        let remote = RecordingRemote(document: Self.groupDocument)
        let store = try await Self.loadedStore(remote)
        store.moveGroup("itm_g", toSpace: Self.work)
        store.moveGroup("itm_g", toSpace: Self.home)
        await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { !remote.applied.isEmpty }
        let sent = remote.applied.flatMap { $0 }
        #expect(sent.count == 1 && sent.first?["op"] as? String == "group.update"
                && (sent.first?["patch"] as? [String: Any])?["profile"] as? String == Self.home, "\(remote.applied)")
    }

    /// The review of #27308 at 904e2435: a window on a home daemon without spaces (`profiles-v1`) has no space to
    /// filter by, though its state names the default one, so it draws every pin and group whatever space they store.
    /// With spaces, it filters by its own.
    @Test func aWindowWithoutSpacesDrawsEverything() {
        let store = DaemonStore()
        let document = SidebarDocument(stores: { [store] }, machine: { _ in store })
        #expect(document.room(Self.home) == nil)
        #expect(Self.goneSpaceProjection().layout.scopedToWindow(ownedElsewhere: { _ in false }, room: document.room(Self.home))
            .section(SidebarLayoutDocument.pinnedSectionID)?.items.map(\.id.rawValue) == ["itm_lg", "itm_lw"])
        store.noteHandshake(DaemonIdentity(capabilities: [DaemonCapability.profiles.rawValue], generation: DaemonGeneration(rawValue: "spaces")))
        #expect(document.room(Self.work) == Self.work)
    }

    /// The wire: a group's space is its body's `profile`, another item's is `extra.room`.
    @Test func theSpaceIsReadFromTheWire() throws {
        let group = Data(#"{"id":"itm_g","section":"sec_custom","body":{"type":"group","name":"G","profile":"prof_work"}}"#.utf8)
        let link = Data(#"{"id":"itm_l","section":"sec_pinned","body":{"type":"url","url":"https://a.example"},"extra":{"room":"prof_work"}}"#.utf8)
        let old = Data(#"{"id":"itm_o","section":"sec_pinned","body":{"type":"url","url":"https://b.example"}}"#.utf8)
        #expect(try JSONDecoder().decode(SidebarDocWire.Item.self, from: group).record.room == Self.work)
        #expect(try JSONDecoder().decode(SidebarDocWire.Item.self, from: link).record.room == Self.work)
        #expect(try JSONDecoder().decode(SidebarDocWire.Item.self, from: old).record.room == nil)
    }

    /// New Group stores the window's space on the group.
    @Test func aNewGroupStoresTheWindowsSpace() throws {
        let store = SidebarDocStore(remote: nil)
        let intent = SidebarIntent.createGroup(GroupID("grp_new"), name: "New", color: .palette(.blue), workspaces: [])
        let ops = try #require(store.groupOps(intent, room: Self.work, items: { _ in [] })?.ops)
        #expect(ops.first?["profile"] as? String == Self.work, "\(ops)")
    }

    /// A link pinned to Pinned stores the acting window's space; one added to another band stores none.
    @Test func aPinnedLinkStoresTheActingWindowsSpace() throws {
        let store = SidebarDocStore(remote: nil)
        store.newItemRoom = { Self.work }
        let link = LayoutItem(id: LayoutItemID("itm_new"), ref: .url("https://new.example"))
        let layout = SidebarLayoutDocument.defaults
        let pin = try #require(layout.pinOp(link.ref, newItem: link.id))
        let ops = try store.docOps(for: [pin], layout: layout)
        let add = try #require(ops.first { $0["op"] as? String == "item.add" }, "\(ops)")
        let item = try #require(add["item"] as? [String: Any])
        #expect((item["extra"] as? [String: String])?["room"] == Self.work, "\(item)")

        let top = try #require(layout.addToTopOp(link.ref, newItem: link.id))
        let topOps = try store.docOps(for: [top], layout: layout)
        let topAdd = try #require(topOps.first { $0["op"] as? String == "item.add" }, "\(topOps)")
        #expect((topAdd["item"] as? [String: Any])?["extra"] == nil, "\(topAdd)")
    }

    /// A link in a custom band (`sec_custom`) that stores no space, Pinned, and This Mac.
    static let linkDocument = Data("""
    {"revision": "3",
     "sections": [
       {"id": "sec_pinned", "kind": {"type": "pinned"}, "region": "top", "order": "a"},
       {"id": "sec_custom", "kind": {"type": "custom"}, "region": "top", "order": "b", "title": "Links"},
       {"id": "sec_m_s-local", "kind": {"type": "machine", "session_id": "s-local"}, "order": "c"}
     ],
     "items": [
       {"id": "itm_l", "section": "sec_custom", "order": "a", "body": {"type": "url", "url": "https://work.example"}},
       {"id": "itm_1", "section": "sec_m_s-local", "order": "a",
        "body": {"type": "workspace", "ref": {"session_id": "s-local", "workspace_id": "ws-1"}}}
     ]}
    """.utf8)

    /// A daemon that keeps every change it is sent and never answers (the change stays pending, as on a round trip).
    @MainActor final class RecordingRemote: SidebarDocRemote {
        let document: Data
        private(set) var applied: [[[String: Any]]] = []
        private(set) var moved: [[String]] = []
        private(set) var pinned: [[String]] = []
        init(document: Data) { self.document = document }
        var isAvailable: Bool { true }
        func get() async throws -> Data { document }
        func move(_ items: [String], to target: SidebarDocTarget, key: String) async throws -> SidebarDocReply {
            moved.append(items)
            return try await unanswered()
        }
        func pin(_ items: [String], key: String) async throws -> SidebarDocReply {
            pinned.append(items)
            return try await unanswered()
        }
        func unpin(_ items: [String], key: String) async throws -> SidebarDocReply { try await unanswered() }
        func adopt(_ refs: [SidebarDocWorkspaceRef], key: String) async throws -> SidebarDocReply { try await unanswered() }
        func apply(ops: Data, key: String) async throws -> SidebarDocReply {
            applied.append((try? JSONSerialization.jsonObject(with: ops) as? [[String: Any]]) ?? [])
            return try await unanswered()
        }
        private func unanswered() async throws -> SidebarDocReply {
            try await Task.sleep(for: .seconds(600))
            throw CancellationError()
        }
    }

    static func loadedStore(_ remote: RecordingRemote) async throws -> SidebarDocStore {
        let store = SidebarDocStore(remote: remote)
        store.refresh()
        await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { store.isActive }
        try #require(store.isActive, "the store did not load the document")
        return store
    }

    static func roomUpdate(_ ops: [[String: Any]], item: String) -> String? {
        ops.first { $0["op"] as? String == "item.update" && $0["id"] as? String == item }
            .flatMap { ($0["patch"] as? [String: Any])?["room"] as? String }
    }

    /// A link already in another band, moved into Pinned (the band's Move to Pinned), stores the acting window's
    /// space in the same change: without it the projection reads it as the default space's, and in Work it would
    /// vanish from Work and show in Default. One moved into another band stores none.
    @Test func anExistingLinkMovedIntoPinnedTakesTheActingSpace() async throws {
        let store = try await Self.loadedStore(RecordingRemote(document: Self.linkDocument))
        store.newItemRoom = { Self.work }
        let ops = try store.docOps(for: [.itemMove(LayoutItemID("itm_l"), section: SidebarLayoutDocument.pinnedSectionID, index: 0)],
                                   layout: .defaults)
        #expect(ops.contains { $0["op"] as? String == "move" }, "\(ops)")
        #expect(Self.roomUpdate(ops, item: "itm_l") == Self.work, "\(ops)")

        let other = try store.docOps(for: [.itemMove(LayoutItemID("itm_l"), section: LayoutSectionID("sec_top"), index: 0)],
                                     layout: .defaults)
        #expect(Self.roomUpdate(other, item: "itm_l") == nil, "\(other)")
    }

    /// A link dragged into Pinned (the document drag's drop) stores the acting window's space in the same change.
    /// The daemon gets the ops as the app FFI's reducer stamps them: one pinned before `item.update` took `room` sends
    /// that update with an empty patch (a no-op), so the space itself is checked where the store plans the change.
    @Test func aLinkDraggedIntoPinnedTakesTheActingSpace() async throws {
        let remote = RecordingRemote(document: Self.linkDocument)
        let store = try await Self.loadedStore(remote)
        store.newItemRoom = { Self.work }
        let target = SidebarDocTarget(section: Self.pinned)
        let planned = try #require(store.spaceKeepingMove(["itm_l"], to: target), "a move into Pinned planned no space")
        #expect(Self.roomUpdate(planned, item: "itm_l") == Self.work, "\(planned)")
        #expect(store.spaceKeepingMove(["itm_l"], to: SidebarDocTarget(section: "sec_top")) == nil)

        store.move(["itm_l"], to: target, title: SidebarDocStore.moveTitle)
        await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { !remote.applied.isEmpty || !remote.moved.isEmpty }
        let sent = remote.applied.flatMap { $0 }
        let updated = sent.contains { $0["op"] as? String == "item.update" && $0["id"] as? String == "itm_l" }
        #expect(sent.contains { $0["op"] as? String == "move" } && updated,
                "the move and its update go in one change: applied \(remote.applied), moved \(remote.moved)")
    }

    /// Pinning a mixed selection stamps every link that Pin takes to the top level of Pinned: one from a list's top
    /// level and one that is a group's member (Pin takes a link out of its group; only a workspace is pinned inside
    /// its group). An item already at the top level of Pinned retains its owner. Before, the member took no space
    /// (row O19 of the drag and pin matrix): the store read "has a parent" as "stays in its group".
    @Test func aPinActionIntoPinnedTakesTheActingSpace() async throws {
        let document = Data("""
        {"revision":"1","sections":[
          {"id":"sec_custom","kind":{"type":"custom"},"order":"a","title":"Links"},
          {"id":"sec_pinned","kind":{"type":"pinned"},"order":"b","region":"top"}
        ],"items":[
          {"id":"itm_g","section":"sec_custom","order":"a","body":{"type":"group","name":"G"}},
          {"id":"itm_l","section":"sec_custom","order":"b","body":{"type":"url","url":"https://new.example"}},
          {"id":"itm_member","section":"sec_custom","parent":"itm_g","order":"a","body":{"type":"url","url":"https://member.example"}},
          {"id":"itm_prev","section":"sec_pinned","order":"a","body":{"type":"url","url":"https://pinned.example"}}
        ]}
        """.utf8)
        let remote = RecordingRemote(document: document)
        let store = try await Self.loadedStore(remote)
        store.newItemRoom = { Self.work }
        let ids = ["itm_l", "itm_member", "itm_prev"]
        store.pin(ids, title: "Pin")
        await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { !remote.applied.isEmpty || !remote.pinned.isEmpty }
        let ops = try #require(remote.applied.first)
        #expect(ops.first?["op"] as? String == "pin")
        #expect(ops.first?["items"] as? [String] == ids)
        #expect(ops.count == 3, "\(ops)")
        #expect(Self.roomUpdate(ops, item: "itm_l") == Self.work, "\(ops)")
        #expect(Self.roomUpdate(ops, item: "itm_member") == Self.work, "the link taken out of its group took no space: \(ops)")
        #expect(Self.roomUpdate(ops, item: "itm_prev") == nil, "an item already in Pinned changed its owner: \(ops)")
    }

    /// Row O19 of the drag and pin matrix: a link that is a group's member, pinned from the Work window, lists in
    /// Work's Pinned before the daemon echoes the change. It stored no space, so without the pin's `item.update
    /// {room}` it read as the default space's: it left the window that pinned it and showed in Default's.
    @Test func aGroupsLinkPinnedFromAWindowStaysInThatWindowsPinned() async throws {
        let document = Data("""
        {"revision": "3",
         "sections": [
           {"id": "sec_pinned", "kind": {"type": "pinned"}, "region": "top", "order": "a"},
           {"id": "sec_custom", "kind": {"type": "custom"}, "region": "top", "order": "b", "title": "Links"},
           {"id": "sec_m_s-local", "kind": {"type": "machine", "session_id": "s-local"}, "order": "c"}
         ],
         "items": [
           {"id": "itm_g", "section": "sec_custom", "order": "a", "body": {"type": "group", "name": "G"}},
           {"id": "itm_member", "section": "sec_custom", "parent": "itm_g", "order": "a",
            "body": {"type": "url", "url": "https://member.example"}},
           {"id": "itm_1", "section": "sec_m_s-local", "order": "a",
            "body": {"type": "workspace", "ref": {"session_id": "s-local", "workspace_id": "ws-1"}}}
         ]}
        """.utf8)
        let store = try await Self.loadedStore(RecordingRemote(document: document))
        store.newItemRoom = { Self.work }
        store.pin(["itm_member"], title: "Pin")
        #expect(store.shownRecords.items["itm_member"]?.room == Self.work, "\(String(describing: store.shownRecords.items["itm_member"]))")
        let projection = try #require(store.projection(live: [Self.ref("ws-1")]))
        func pinned(_ room: String) -> [String] {
            projection.layout.scopedToWindow(ownedElsewhere: { _ in false }, room: room)
                .section(SidebarLayoutDocument.pinnedSectionID)?.items.map(\.id.rawValue) ?? []
        }
        #expect(pinned(Self.work) == ["itm_member"], "the window that pinned the link lost it: \(pinned(Self.work))")
        #expect(pinned(Self.home).isEmpty, "\(pinned(Self.home))")
    }

    /// Groups do not carry `extra.room`: pinning one outside Pinned and pinning one already in Pinned both use the
    /// reducer's pin operation without an item room stamp.
    @Test func pinningGroupsDoesNotStampAnItemRoom() async throws {
        for document in [Self.groupDocument, Self.pinnedGroupDocument] {
            let remote = RecordingRemote(document: document)
            let store = try await Self.loadedStore(remote)
            store.newItemRoom = { Self.work }
            store.pin(["itm_g"], title: "Pin")
            await RapidWorkspaceCreateTests.wait(within: .seconds(10)) { !remote.pinned.isEmpty || !remote.applied.isEmpty }
            #expect(remote.pinned == [["itm_g"]], "the group did not use pin: \(remote.pinned), applied \(remote.applied)")
            #expect(remote.applied.isEmpty, "pinning a group added a room stamp: \(remote.applied)")
        }
    }

    /// The review of #27308: a link moved into Pinned from the Work window stays in Work's Pinned before the daemon
    /// echoes the change. The move's `item.update {room}` is a pending record write: without it the optimistic view
    /// read the link's old space (none, so Default's) and the link left the acting window until the echo.
    @Test func aLinkMovedIntoPinnedStaysInTheActingSpaceBeforeTheEcho() async throws {
        let store = try await Self.loadedStore(RecordingRemote(document: Self.linkDocument))
        store.newItemRoom = { Self.work }
        store.move(["itm_l"], to: SidebarDocTarget(section: Self.pinned), title: SidebarDocStore.moveTitle)
        #expect(store.shownRecords.items["itm_l"]?.room == Self.work, "\(String(describing: store.shownRecords.items["itm_l"]))")
        let projection = try #require(store.projection(live: [Self.ref("ws-1")]))
        func pinned(_ room: String) -> [String] {
            projection.layout.scopedToWindow(ownedElsewhere: { _ in false }, room: room)
                .section(SidebarLayoutDocument.pinnedSectionID)?.items.map(\.id.rawValue) ?? []
        }
        #expect(pinned(Self.work) == ["itm_l"], "the acting space lost the link before the echo: \(pinned(Self.work))")
        #expect(pinned(Self.home).isEmpty, "\(pinned(Self.home))")
    }

    static func pendingOps(_ ops: [[String: Any]]) throws -> Data { try JSONSerialization.data(withJSONObject: ops) }

    /// A pending `item.update` writes the item fields it patches on the shown records (its space first); a JSON null
    /// clears one, and a patch with none of them writes nothing.
    @Test func aPendingItemUpdateWritesItsFields() throws {
        let records = SidebarDocRecords(sections: [
            Self.pinned: SidebarDocSection(id: Self.pinned, kind: .pinned, region: .top),
        ], items: [
            "itm_l": SidebarDocItem(id: "itm_l", section: Self.pinned, body: .url("https://a.example", title: nil), label: "Old"),
        ])
        var pending = SidebarDocPendingRecords()
        let wrote = pending.add(key: "k1", ops: try Self.pendingOps([
            ["op": "move", "items": ["itm_l"], "to": ["section": Self.pinned]],
            ["op": "item.update", "id": "itm_l", "patch": ["room": Self.work, "label": NSNull(), "shows_label": false]],
        ]), records: records)
        #expect(wrote)
        let item = try #require(pending.applied(to: records).items["itm_l"])
        #expect(item.room == Self.work && item.label == nil && item.showsLabel == false, "\(item)")

        var empty = SidebarDocPendingRecords()
        #expect(!empty.add(key: "k2", ops: try Self.pendingOps([["op": "item.update", "id": "itm_l", "patch": [String: Any]()]]), records: records))
    }

    /// A pending New Group keeps its space (`profile`): made in Work, it draws in Work before the echo.
    @Test func aPendingNewGroupKeepsItsSpace() throws {
        let records = SidebarDocRecords(sections: [
            Self.custom: SidebarDocSection(id: Self.custom, kind: .custom, title: "Work"),
        ], items: [:])
        var pending = SidebarDocPendingRecords()
        pending.add(key: "k1", ops: try Self.pendingOps([
            ["op": "group.create", "id": "itm_gn", "name": "New", "color": "blue", "items": [String](),
             "profile": Self.work, "to": ["section": Self.custom]],
        ]), records: records)
        #expect(pending.applied(to: records).items["itm_gn"]?.room == Self.work)
    }

    /// This Mac's section: `itm_mp` (no space stored, no workspace of its own) holds `itm_mc` (Work's, workspace `ws-5`
    /// live here) and `itm_me` (Work's, empty); `itm_mo` (Default's, empty) holds `itm_mk` (Work's, empty).
    static func machineGroups() -> SidebarDocProjection {
        let records = SidebarDocRecords(sections: [
            machine: SidebarDocSection(id: machine, kind: .machine(session: session)),
        ], items: [
            "itm_mp": group("itm_mp", machine, room: nil),
            "itm_mc": SidebarDocItem(id: "itm_mc", section: machine, parent: "itm_mp",
                                     body: .group(name: "itm_mc", color: nil, icon: nil, collapsed: false), room: work),
            "itm_5": SidebarDocItem(id: "itm_5", section: machine, parent: "itm_mc", body: .workspace(ref("ws-5"))),
            "itm_me": SidebarDocItem(id: "itm_me", section: machine, parent: "itm_mp",
                                     body: .group(name: "itm_me", color: nil, icon: nil, collapsed: false), room: work),
            "itm_mo": group("itm_mo", machine, room: home),
            "itm_mk": SidebarDocItem(id: "itm_mk", section: machine, parent: "itm_mo",
                                     body: .group(name: "itm_mk", color: nil, icon: nil, collapsed: false), room: work),
        ])
        let rows = [
            SidebarDocRow(key: "itm_mp", kind: "group", section: machine, item: "itm_mp"),
            SidebarDocRow(key: "itm_mc", kind: "group", section: machine, parent: "itm_mp", depth: 1, item: "itm_mc"),
            SidebarDocRow(key: "itm_5", kind: "item", section: machine, parent: "itm_mc", depth: 2, item: "itm_5", ref: ref("ws-5")),
            SidebarDocRow(key: "itm_me", kind: "group", section: machine, parent: "itm_mp", depth: 1, item: "itm_me"),
            SidebarDocRow(key: "itm_mo", kind: "group", section: machine, item: "itm_mo"),
            SidebarDocRow(key: "itm_mk", kind: "group", section: machine, parent: "itm_mo", depth: 1, item: "itm_mk"),
        ]
        return SidebarDocProjection(rows: rows, records: records, revision: 1)
    }

    /// The machine section's groups a window on `room` lists, each with its parent.
    static func machineGroupRows(room: String) -> [String: String?] {
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil,
                                                                        resourceID: ResourceID(rawValue: "ws-5"), name: "ws-5")]))
        let sections = SidebarDocSections(document: { nil }).sections(machineGroups(), session: session, workspaces: store.workspaces, room: room)
        return Dictionary(sections.compactMap { section in section.group.map { ($0.id.rawValue, $0.parent?.rawValue) } },
                          uniquingKeysWith: { first, _ in first })
    }

    /// A machine section never lists a group without its parent: a parent with no space stored lists where a group
    /// under it lists a workspace, and an empty group under another group lists wherever that parent lists.
    @Test func aMachineSectionGroupListsWithItsParent() {
        let work = Self.machineGroupRows(room: Self.work)
        for (id, parent) in work { if let parent { #expect(work[parent] != nil, "\(id) lists without its parent \(parent): \(work)") } }
        #expect(work["itm_mc"] != nil, "Work's group with a workspace here lists in Work: \(work)")
        #expect(work["itm_mk"] == nil, "a Work group under Default's group goes with it: \(work)")

        let home = Self.machineGroupRows(room: Self.home)
        for (id, parent) in home { if let parent { #expect(home[parent] != nil, "\(id) lists without its parent \(parent): \(home)") } }
        #expect(home["itm_mo"] != nil && home["itm_mk"] != nil, "\(home)")
    }

    /// Only a Pinned link, tab or app belongs to a space. A built-in, a room or a saved group stays shared: pinning
    /// or moving one into Pinned in Work stores no space, and one stored in Pinned draws in every space.
    @Test func onlyLinksTabsAndAppsBelongToASpace() throws {
        let store = SidebarDocStore(remote: nil)
        store.newItemRoom = { Self.work }
        let layout = SidebarLayoutDocument.defaults
        let shared: [LayoutItemRef] = [.builtIn(.settings), LayoutItemRef(kind: LayoutItemRef.roomKind, value: "room-1"),
                                       LayoutItemRef(kind: LayoutItemRef.savedGroupKind, value: "saved-1")]
        for (index, ref) in shared.enumerated() {
            let item = LayoutItem(id: LayoutItemID("itm_s\(index)"), ref: ref)
            let pin = try #require(layout.pinOp(ref, newItem: item.id), "\(ref)")
            let add = try #require(try store.docOps(for: [pin], layout: layout).first { $0["op"] as? String == "item.add" })
            #expect((add["item"] as? [String: Any])?["extra"] == nil, "\(ref) stored a space: \(add)")
        }
        let app = LayoutItem(id: LayoutItemID("itm_app"), ref: LayoutItemRef(kind: LayoutItemRef.appKind, value: "acme.weather"))
        let appPin = try #require(layout.pinOp(app.ref, newItem: app.id))
        let appAdd = try #require(try store.docOps(for: [appPin], layout: layout).first { $0["op"] as? String == "item.add" })
        #expect(((appAdd["item"] as? [String: Any])?["extra"] as? [String: String])?["room"] == Self.work, "\(appAdd)")

        let records = SidebarDocRecords(sections: [
            Self.pinned: SidebarDocSection(id: Self.pinned, kind: .pinned, region: .top),
            Self.custom: SidebarDocSection(id: Self.custom, kind: .custom, title: "Work"),
        ], items: [
            "itm_b": SidebarDocItem(id: "itm_b", section: Self.custom, body: .builtin("settings")),
            "itm_r": SidebarDocItem(id: "itm_r", section: Self.custom, body: .room("room-1")),
            "itm_t": SidebarDocItem(id: "itm_t", section: Self.custom, body: .tab("tab-1")),
        ])
        let stamped = SidebarDocStore.roomOps(moving: ["itm_b", "itm_r", "itm_t"], into: Self.pinned, room: Self.work, records: records)
        #expect(stamped.compactMap { $0["id"] as? String } == ["itm_t"], "\(stamped)")

        let pinnedRecords = SidebarDocRecords(sections: [
            Self.pinned: SidebarDocSection(id: Self.pinned, kind: .pinned, region: .top),
        ], items: [
            "itm_pb": SidebarDocItem(id: "itm_pb", section: Self.pinned, body: .builtin("settings")),
            "itm_pl": SidebarDocItem(id: "itm_pl", section: Self.pinned, body: .url("https://old.example", title: nil)),
        ])
        let rows = [
            SidebarDocRow(key: "itm_pb", kind: "built_in", section: Self.pinned, item: "itm_pb"),
            SidebarDocRow(key: "itm_pl", kind: "url", section: Self.pinned, item: "itm_pl"),
        ]
        let projection = SidebarDocProjection(rows: rows, records: pinnedRecords, revision: 1)
        let inWork = projection.layout.scopedToWindow(ownedElsewhere: { _ in false }, room: Self.work)
        #expect(inWork.section(SidebarLayoutDocument.pinnedSectionID)?.items.map(\.id.rawValue) == ["itm_pb"],
                "a pinned built-in draws in every space; an old link is Default's")
    }
}
