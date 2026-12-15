@testable import CmuxNextSidebar
import Testing

@Suite struct SidebarGroupMembersTests {
    private func workspace(_ id: String, title: String? = nil) -> SidebarWorkspace {
        SidebarWorkspace(id: WorkspaceID(id), title: title ?? id)
    }

    private func item(_ id: String, after: String? = nil) -> SidebarGroupItem {
        SidebarGroupItem(item: SidebarListItem(id: id, ref: .url("https://example.com"), title: id),
                         after: after.map { WorkspaceID($0) })
    }

    private func group(_ rows: [SidebarWorkspace], items: [SidebarGroupItem]) -> SidebarGroup {
        var group = SidebarGroup(id: GroupID("g"), name: "Group", workspaces: rows)
        group.items = items
        return group
    }

    private func expected(_ group: SidebarGroup) -> [SidebarGroupMember] {
        let present = Set(group.workspaces.map(\.id))
        var result = group.items.filter { $0.after == nil }.map { SidebarGroupMember.item($0.item) }
        for row in group.workspaces {
            result.append(.workspace(row))
            result += group.items.filter { $0.after == row.id }.map { .item($0.item) }
        }
        result += group.items.filter { $0.after.map { !present.contains($0) } ?? false }.map { .item($0.item) }
        return result
    }

    @Test func leadingRepeatedAndMissingAnchorsKeepTheirOrder() {
        let a = workspace("a"), b = workspace("b"), repeated = workspace("a", title: "Other row")
        let entries = [item("tail1", after: "missing1"), item("a1", after: "a"), item("lead"),
                       item("tail2", after: "missing2"), item("b1", after: "b"),
                       item("a2", after: "a"), item("tail3", after: "missing1")]
        let mixed = group([a, b, repeated], items: entries)
        #expect(mixed.members == expected(mixed))
        let ids = mixed.members.map { member in
            switch member {
            case let .workspace(row): row.id.rawValue
            case let .item(item): item.id
            }
        }
        #expect(ids == ["lead", "a", "a1", "a2", "b", "b1", "a", "a1", "a2", "tail1", "tail2", "tail3"])
        for rows in [[], [a, b]] {
            for items in [[], [item("lead")], entries] {
                let fixture = group(rows, items: items)
                #expect(fixture.members == expected(fixture))
            }
        }
    }

    @Test func memberAssemblyMatchesDocumentOrderForSeededLists() {
        var seed: UInt64 = 785
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(bound))
        }
        for fixture in 0..<1_000 {
            let rows = (0..<next(40)).map { workspace("w\(next(20))", title: "Row \($0)") }
            let items = (0..<next(30)).map { index in
                item("i\(index)", after: next(5) == 0 ? nil : "w\(next(28))")
            }
            let value = group(rows, items: items)
            #expect(value.members == expected(value), "fixture \(fixture)")
        }
    }
}
