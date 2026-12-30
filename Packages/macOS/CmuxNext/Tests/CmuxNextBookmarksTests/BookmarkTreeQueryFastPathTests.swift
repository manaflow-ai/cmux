import CmuxNextBookmarks
import Foundation
import Testing

struct BookmarkTreeQueryFastPathTests {
    @Test func bookmarksForURLAndFolderQueriesMatchPreorderSemantics() throws {
        let docsURL = try #require(URL(string: "https://example.com/docs"))
        let missingURL = try #require(URL(string: "https://example.com/missing"))
        let otherURL = try #require(URL(string: "https://example.org/home"))

        let work = BookmarkNode.folder("Work", in: BookmarkRoot.bar.rawValue, id: "f-work")
        let nested = BookmarkNode.folder("Nested", in: "f-work", id: "f-nested")
        let imported = BookmarkNode(
            id: "f-imported",
            parent: BookmarkRoot.other.rawValue,
            kind: .folder,
            title: "Chrome",
            sourceKey: "chrome:default"
        )
        let b1 = BookmarkNode.bookmark("Docs 1", url: docsURL, in: "f-nested", id: "b-1")
        let b2 = BookmarkNode.bookmark("Other", url: otherURL, in: BookmarkRoot.bar.rawValue, id: "b-2")
        let b3 = BookmarkNode.bookmark("Docs 2", url: docsURL, in: "f-imported", id: "b-3")

        let tree = BookmarkTree(ordered: [work, nested, b1, b2, imported, b3])

        // Unbookmarked URL hits O(1) urlKeys fast path.
        #expect(tree.bookmarks(for: missingURL).isEmpty)

        // Bookmarked URL returns matching nodes in exact depth-first preorder.
        #expect(tree.bookmarks(for: docsURL).map(\.id) == ["b-1", "b-3"])

        // Direct DFS bookmarks excludes folders and preserves preorder.
        #expect(tree.bookmarks.map(\.id) == ["b-1", "b-2", "b-3"])

        // Early-exit folder(sourceKey:) finds imported folder and returns nil for unknown key.
        #expect(tree.folder(sourceKey: "chrome:default")?.id == "f-imported")
        #expect(tree.folder(sourceKey: "safari:default") == nil)

        // folderPath(of:) builds root-to-parent path in exact order.
        #expect(tree.folderPath(of: "b-1") == [BookmarkRoot.bar.rawValue, "Work", "Nested"])
        #expect(tree.folderPath(of: "b-3") == [BookmarkRoot.other.rawValue, "Chrome"])
    }
}
