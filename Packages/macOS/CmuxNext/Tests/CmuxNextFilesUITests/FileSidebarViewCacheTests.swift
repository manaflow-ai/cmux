import AppKit
import CmuxNextDesign
import CmuxNextFiles
@testable import CmuxNextFilesUI
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct FileSidebarViewCacheTests {
    private func makeActions() -> FileSidebarActions {
        FileSidebarActions(
            open: { _ in },
            add: { _, _ in },
            remove: { _ in },
            eject: { _ in },
            drop: { _, _, _, _ in }
        )
    }

    @Test func showCachesRowIndexAndSelectionWritesAndTracksFontScale() {
        let design = DesignSettings.shared
        let previousFontSize = design.overrides[.chromeFontSize]
        defer { design.setOverride(.chromeFontSize, previousFontSize) }

        let sidebar = FileSidebarView(actions: makeActions())
        let docs = URL(fileURLWithPath: "/tmp/sidebar-docs")
        let downloads = URL(fileURLWithPath: "/tmp/sidebar-downloads")
        let rows: [FileSidebarRow] = [
            .header("Favorites"),
            .favorite(docs, name: "Docs", symbol: "doc"),
            .favorite(downloads, name: "Downloads", symbol: "arrow.down.circle"),
        ]

        sidebar.show(rows, current: docs)
        #expect(sidebar.indexBuildCount == 1)
        #expect(sidebar.selectionWriteCount == 1)

        // Repeat show with unchanged rows and folder skips row-index rebuild and selection rewrite.
        sidebar.show(rows, current: docs)
        #expect(sidebar.indexBuildCount == 1)
        #expect(sidebar.selectionWriteCount == 1)

        // Switching folder updates selection via O(1) index map without rebuilding row index.
        sidebar.show(rows, current: downloads)
        #expect(sidebar.indexBuildCount == 1)
        #expect(sidebar.selectionWriteCount == 2)
        sidebar.show(rows, current: downloads)
        #expect(sidebar.selectionWriteCount == 2)

        // Changing chrome font size override refreshes cleanly without rebuilding row index or selection.
        design.setOverride(.chromeFontSize, (previousFontSize ?? Metrics.tokens.bodySize) + 2)
        sidebar.show(rows, current: downloads)
        #expect(sidebar.indexBuildCount == 1)
        #expect(sidebar.selectionWriteCount == 2)

        // Changing rows invalidates and rebuilds the row index.
        let fewer: [FileSidebarRow] = [
            .header("Favorites"),
            .favorite(docs, name: "Docs", symbol: "doc"),
        ]
        sidebar.show(fewer, current: docs)
        #expect(sidebar.indexBuildCount == 2)
        #expect(sidebar.selectionWriteCount == 3)
    }
}
