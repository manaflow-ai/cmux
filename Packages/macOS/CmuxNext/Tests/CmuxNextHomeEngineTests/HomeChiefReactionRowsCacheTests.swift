import AppKit
@testable import CmuxNextHomeEngine
import Testing

@MainActor
@Suite(.serialized)
struct HomeChiefReactionRowsCacheTests {
    private func makeSnapshot(wake: String? = "true", harness: String? = "claude",
                              model: String? = "haiku", prompt: String? = nil) -> HomeChiefSnapshot {
        HomeChiefSnapshot(
            turns: [],
            classifierHarness: harness,
            classifierModel: model,
            classifierPrompt: prompt,
            reactionsCanWake: wake
        )
    }

    @Test func showReusesPopUpMenuItemsAndSkipsRedundantFieldWrites() {
        let rows = HomeChiefReactionRows(width: 320)
        #expect(rows.menuBuildCount == 1)

        let first = makeSnapshot()
        rows.show(first)
        #expect(rows.menuBuildCount == 1)
        let writesAfterFirst = rows.fieldWriteCount
        #expect(writesAfterFirst > 0)

        // Repeating the identical snapshot neither rebuilds the popup menu nor rewrites text fields.
        rows.show(first)
        #expect(rows.menuBuildCount == 1)
        #expect(rows.fieldWriteCount == writesAfterFirst)

        // Changing a field writes only the changed field without rebuilding the popup menu.
        rows.show(makeSnapshot(wake: "false", harness: "codex"))
        #expect(rows.menuBuildCount == 1)
        #expect(rows.fieldWriteCount == writesAfterFirst + 1)
        #expect(rows.canWake.selectedItem?.representedObject as? String == "false")

        // External popup menu clearance is detected and repaired cleanly.
        rows.canWake.removeAllItems()
        rows.show(makeSnapshot(wake: "false", harness: "codex"))
        #expect(rows.menuBuildCount == 2)
        #expect(rows.canWake.numberOfItems == 2)
        #expect(rows.canWake.selectedItem?.representedObject as? String == "false")
    }
}
