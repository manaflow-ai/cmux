import AppKit
import CmuxNextFiles
@testable import CmuxNextFilesUI
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct FileListViewCacheTests {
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

    @Test func showCachesSelectionResolutionAndFormattersCacheStrings() {
        let list = FileListView(actions: makeActions(), icons: FileIconProvider())
        let folder = URL(fileURLWithPath: "/tmp/list-cache")
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        let entries = [
            FileEntry(name: "alpha.txt", in: folder, kind: .file, size: 2048, modified: modified),
            FileEntry(name: "beta.txt", in: folder, kind: .file, size: 4096, modified: modified),
        ]

        list.show(entries, of: folder, selection: ["alpha.txt"])
        #expect(list.selectionResolveCount == 1)

        // Repeat show with identical folder, entries, and selection skips O(N) selection resolution.
        list.show(entries, of: folder, selection: ["alpha.txt"])
        #expect(list.selectionResolveCount == 1)

        // Changing selection resolves via cached O(1) index map.
        list.show(entries, of: folder, selection: ["beta.txt"])
        #expect(list.selectionResolveCount == 2)
        list.show(entries, of: folder, selection: ["beta.txt"])
        #expect(list.selectionResolveCount == 2)

        // Size and date formatters cache repeated values.
        let s1 = list.formattedSize(for: 2048)
        let s2 = list.formattedSize(for: 2048)
        #expect(s1 == s2)
        #expect(list.sizeFormatCount == 1)
        _ = list.formattedSize(for: 4096)
        #expect(list.sizeFormatCount == 2)

        let d1 = list.formattedDate(for: modified)
        let d2 = list.formattedDate(for: modified)
        #expect(d1 == d2)
        #expect(list.dateFormatCount == 1)
        _ = list.formattedDate(for: modified.addingTimeInterval(3600))
        #expect(list.dateFormatCount == 2)
    }
}
