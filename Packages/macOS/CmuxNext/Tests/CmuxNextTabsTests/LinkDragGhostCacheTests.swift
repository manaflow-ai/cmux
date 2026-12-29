import AppKit
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

@Suite("LinkDragGhost cache", .closesItsWindows)
@MainActor
struct LinkDragGhostCacheTests {
    @Test func skipsDuplicateScreenPointMoves() {
        let ghost = LinkDragGhost(title: "example.com/path")
        defer { ghost.close() }

        var moves = 0
        ghost.onMoveOrigin = { moves += 1 }

        ghost.move(to: CGPoint(x: 100, y: 200))
        ghost.move(to: CGPoint(x: 100, y: 200))
        #expect(moves == 1)

        ghost.move(to: CGPoint(x: 140, y: 220))
        #expect(moves == 2)

        ghost.move(to: CGPoint(x: 140, y: 220))
        #expect(moves == 2)
    }
}
