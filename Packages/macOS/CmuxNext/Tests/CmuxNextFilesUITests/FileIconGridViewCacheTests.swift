import AppKit
import CmuxNextDesign
import CmuxNextFiles
@testable import CmuxNextFilesUI
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct FileIconGridViewCacheTests {
    private func makeActions() -> FilesPaneActions {
        FilesPaneActions(
            activate: { _ in },
            select: { _, _ in },
            sort: { _ in },
            rename: { _, _ in },
            drop: { _, _, _, _ in },
            menu: { _ in NSMenu() },
            key: { _ in false },
            browse: { _ in }
        )
    }

    @Test func showCachesSelectionResolutionAndTracksTypographyScale() {
        let design = DesignSettings.shared
        let previous = design.overrides[.chromeFontSize]
        defer { design.setOverride(.chromeFontSize, previous) }
        design.setOverride(.chromeFontSize, nil)

        let grid = FileIconGridView(actions: makeActions(), icons: FileIconProvider())
        var selectionResolves = 0
        var typographyRefreshes = 0
        grid.onSelectionResolve = { selectionResolves += 1 }
        grid.onTypographyRefresh = { typographyRefreshes += 1 }

        let folder = URL(fileURLWithPath: "/tmp/grid-cache")
        let entries = [
            FileEntry(name: "alpha.txt", in: folder, kind: .file),
            FileEntry(name: "beta.txt", in: folder, kind: .file),
            FileEntry(name: "gamma.txt", in: folder, kind: .file),
        ]

        grid.show(entries, of: folder, selection: ["beta.txt"])
        #expect(selectionResolves == 1)
        #expect(typographyRefreshes == 0)

        // Repeat show with identical folder, entries, and selection hits the cache.
        grid.show(entries, of: folder, selection: ["beta.txt"])
        #expect(selectionResolves == 1)

        // Changing selection resolves once and caches the new selection.
        grid.show(entries, of: folder, selection: ["alpha.txt", "gamma.txt"])
        #expect(selectionResolves == 2)
        grid.show(entries, of: folder, selection: ["alpha.txt", "gamma.txt"])
        #expect(selectionResolves == 2)

        // Changing Typography.userScale triggers typography refresh once.
        design.setOverride(.chromeFontSize, Metrics.tokens.bodySize + 2)
        grid.show(entries, of: folder, selection: ["alpha.txt", "gamma.txt"])
        #expect(typographyRefreshes == 1)
        grid.show(entries, of: folder, selection: ["alpha.txt", "gamma.txt"])
        #expect(typographyRefreshes == 1)

        // Changing folder entries invalidates the selection cache and index map.
        let nextEntries = [FileEntry(name: "delta.txt", in: folder, kind: .file)]
        grid.show(nextEntries, of: folder, selection: ["delta.txt"])
        #expect(selectionResolves == 3)
    }
}
