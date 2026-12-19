@testable import CmuxNextSidebar
import Testing

@Suite struct SidebarWaitingProjectionTests {
    private func check(_ tree: SidebarSessionTreeState) {
        let expected = tree.hidesStarted ? tree.states.filter {
            SidebarSessionTreeState.needsPerson($0.value) && tree.parents[$0.key] != nil
        } : [:]
        let projected = tree.shape
        #expect(projected.states == expected)
        #expect(projected.needsPerson == Set(expected.keys))
        #expect(projected.laneStates == tree.states)
        #expect(projected.parents == tree.parents)
        #expect(projected.collapsed == tree.collapsed)
        #expect(projected.opened == tree.opened)
        #expect(projected.foldsDeep == tree.foldsDeep)
        #expect(projected.hidesStarted == tree.hidesStarted)
        #expect(projected.keeps == tree.keeps)
        #expect(projected.pullRequests.isEmpty)
    }

    @Test func indexedWaitingProjectionTracksIncrementalAndWholeMapUpdates() {
        let root = WorkspaceID("root")
        let ids = (0..<256).map { WorkspaceID("w\($0)") }
        var tree = SidebarSessionTreeState(
            parents: Dictionary(uniqueKeysWithValues: ids.dropFirst().map { ($0, root) }),
            states: Dictionary(uniqueKeysWithValues: ids.map { ($0, .running) }),
            collapsed: [root], opened: [ids[1]], foldsDeep: true, hidesStarted: true, keeps: [ids[2]])
        check(tree)
        tree.setState(.blocked, for: ids[0]) // A blocked root has no parent.
        tree.setState(.blocked, for: ids[1])
        check(tree)
        tree.parents[ids[0]] = root
        check(tree)
        tree.setState(nil, for: ids[1])
        tree.setState(.idle, for: ids[0])
        check(tree)
        tree.states = Dictionary(uniqueKeysWithValues: ids.map { ($0, .blocked) })
        check(tree)
        tree.hidesStarted = false
        check(tree)
        tree.hidesStarted = true
        tree.parents = [:]
        check(tree)
        tree.states = [:]
        check(tree)
    }

    @Test func sparseAndDenseProjectionsKeepTheSameWaitingStates() {
        let ids = (0..<512).map { WorkspaceID("s\($0)") }
        let parents = Dictionary(uniqueKeysWithValues: ids.enumerated().compactMap { index, id in
            index % 3 == 0 ? nil : (id, ids[0])
        })
        for stride in [0, 257, 128, 64, 32, 16, 4, 2, 1] {
            for hidesStarted in [false, true] {
                let states = Dictionary(uniqueKeysWithValues: ids.enumerated().map { index, id in
                    (id, stride > 0 && index % stride == 0 ? SidebarAgentState.blocked : .finishedUnread)
                })
                check(SidebarSessionTreeState(parents: parents, states: states, hidesStarted: hidesStarted))
            }
        }
    }
}
