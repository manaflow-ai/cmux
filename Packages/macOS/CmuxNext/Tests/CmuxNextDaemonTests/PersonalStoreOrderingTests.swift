@testable import CmuxNextDaemon
import Testing

@MainActor @Suite struct PersonalStoreOrderingTests {
    private let group = WorkspaceGroupID(rawValue: "g")
    private let other = WorkspaceGroupID(rawValue: "other")

    private func row(_ session: String, _ key: String, _ index: Int, _ group: WorkspaceGroupID? = nil) -> PersonalWorkspace {
        var result = PersonalWorkspace(sessionID: session, workspaceKey: WorkspaceKey(rawValue: key), index: index)
        result.group = group
        return result
    }

    @Test func stableSortMatchesEnumeratedOrderAndSessionProjections() {
        let alphabet = [row("a", "same", 3, group), row("b", "same", 3, other),
                        row("a", "same", 3, other), row("a", "early", 0), row("b", "late", 8)]
        let store = PersonalStore()
        func check(_ rows: [PersonalWorkspace], remaining: Int) {
            let expected = rows.enumerated().sorted {
                $0.element.index == $1.element.index ? $0.offset < $1.offset : $0.element.index < $1.element.index
            }.map(\.element)
            store.workspaces = rows
            #expect(store.workspacesInOrder == expected)
            for session in ["a", "b", "missing"] {
                #expect(store.workspacesInOrder(session: session) == expected.filter { $0.sessionID == session })
            }
            if remaining > 0 {
                for item in alphabet { check(rows + [item], remaining: remaining - 1) }
            }
        }
        check([], remaining: 4)
    }

    @Test func placementMatchesFilteredIndexForRepeatedQualifiedKeys() {
        let store = PersonalStore()
        let fixtures: [[PersonalWorkspace]] = [
            [],
            [row("a", "same", 0, group)],
            [row("a", "same", 0, group), row("b", "same", 0, group)],
            [row("a", "same", 0, group), row("a", "same", 1, other),
             row("b", "same", 2, group), row("a", "same", 3, group),
             row("b", "middle", 1), row("a", "end", 4, other)],
            [row("a", "first", 8, group), row("b", "same", 3, group), row("a", "same", 7, group)]
        ]
        for rows in fixtures {
            store.workspaces = rows
            for target in [group, other, WorkspaceGroupID(rawValue: "missing")] {
                for session in ["a", "b", "missing"] {
                    for key in ["same", "first", "middle", "end", "missing"] {
                        let retained = store.workspacesInOrder.filter { $0.sessionID != session || $0.workspaceKey.rawValue != key }
                        let expected = retained.lastIndex { $0.group == target }.map { $0 + 1 }
                        #expect(store.index(afterLastMemberOf: target, moving: key, session: session) == expected)
                    }
                }
            }
        }
    }
}
