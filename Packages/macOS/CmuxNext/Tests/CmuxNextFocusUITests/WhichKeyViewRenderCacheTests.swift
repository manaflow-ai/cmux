import AppKit
@testable import CmuxNextFocusUI
import Testing

@MainActor
struct WhichKeyViewRenderCacheTests {
    @Test func skipsRedundantUpdateAndCachesRoundedCapPaths() {
        let view = WhichKeyView(frame: NSRect(x: 0, y: 0, width: 420, height: 140))
        let rowsA = [
            WhichKeyRow(key: "t", title: "New Tab", isEnabled: true),
            WhichKeyRow(key: "w", title: "Close Tab", isEnabled: true),
        ]
        let rowsB = [
            WhichKeyRow(key: "t", title: "New Tab", isEnabled: true),
            WhichKeyRow(key: "w", title: "Close Tab", isEnabled: false),
        ]

        view.update(prefix: ["g"], rows: rowsA)
        #expect(view.updateApplyCount == 1)

        view.update(prefix: ["g"], rows: rowsA)
        #expect(view.updateApplyCount == 1)

        view.update(prefix: ["g"], rows: rowsB)
        #expect(view.updateApplyCount == 2)

        let rectA = NSRect(x: 12, y: 12, width: 24, height: 22)
        let rectB = NSRect(x: 42, y: 12, width: 24, height: 22)
        let path1 = view.capPath(for: rectA, radius: 6)
        let path2 = view.capPath(for: rectA, radius: 6)
        #expect(path1 === path2)
        #expect(view.capPathBuildCount == 1)

        let path3 = view.capPath(for: rectB, radius: 6)
        #expect(path3 !== path1)
        #expect(view.capPathBuildCount == 2)
    }
}
