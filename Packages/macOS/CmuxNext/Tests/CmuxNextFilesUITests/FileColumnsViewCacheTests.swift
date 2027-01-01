import AppKit
import CmuxNextFiles
@testable import CmuxNextFilesUI
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct FileColumnsViewCacheTests {
    private struct StubLister: DirectoryListing {
        func list(_ folder: URL) async throws -> [FileEntry] { [] }
        func entry(at url: URL) async -> FileEntry? { nil }
    }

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

    @Test func showSkipsRedundantSortingAndSizedIconCachesImageCopies() {
        let view = FileColumnsView(actions: makeActions(), icons: FileIconProvider(), lister: StubLister())
        let folder = URL(fileURLWithPath: "/tmp/columns-cache")
        let entries = [
            FileEntry(name: "b.txt", in: folder, kind: .file),
            FileEntry(name: "a.txt", in: folder, kind: .file),
        ]

        view.show(entries, of: folder, selection: [])
        #expect(view.listingBuildCount == 1)

        // Repeat show with identical folder and entries skips sorting and FileColumnNode allocation.
        view.show(entries, of: folder, selection: ["a.txt"])
        #expect(view.listingBuildCount == 1)

        // Changing entries or toggling hidden files invalidates the listing cache.
        let updated = [FileEntry(name: "c.txt", in: folder, kind: .file)]
        view.show(updated, of: folder, selection: [])
        #expect(view.listingBuildCount == 2)

        view.setShowsHidden(true)
        view.show(updated, of: folder, selection: [])
        #expect(view.listingBuildCount == 3)

        // Sized 16x16 icons are copied once per shared base NSImage and reused across entries of the same type.
        let iconA = view.sizedIcon(for: entries[0])
        let iconB = view.sizedIcon(for: entries[1])
        #expect(iconA != nil)
        #expect(iconA === iconB)
        #expect(iconA?.size == NSSize(width: 16, height: 16))
        #expect(view.iconCopyCount == 1)

        // Different kind (folder) produces a second cached copy.
        let folderEntry = FileEntry(name: "Sub", in: folder, kind: .folder)
        let folderIcon = view.sizedIcon(for: folderEntry)
        #expect(folderIcon != nil)
        #expect(folderIcon !== iconA)
        #expect(view.iconCopyCount == 2)
    }
}
