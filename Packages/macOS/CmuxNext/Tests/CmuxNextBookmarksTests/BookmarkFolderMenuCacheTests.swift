import AppKit
@testable import CmuxNextBookmarks
import Foundation
import Testing

@MainActor @Suite struct BookmarkFolderMenuCacheTests {
    private final class StubSource: BookmarksBarSource {
        var children: [BookmarkNode] = []
        var favicons: [String: NSImage] = [:]
        var childrenReads = 0
        var awaitedIconsLanded = false

        func bookmarkChildren(of parent: String) -> [BookmarkNode] {
            childrenReads += 1
            return children
        }

        func favicon(for node: BookmarkNode) -> NSImage? { favicons[node.id] }
        func open(_ node: BookmarkNode, disposition: BookmarkOpenDisposition) {}
        func openAll(in folder: String) {}
        func moveToBar(_ id: String, index: Int) {}
        func addToBar(url: URL, title: String, index: Int) {}
        func contextMenu(for node: BookmarkNode?) -> NSMenu? { nil }
    }

    @Test func skipsMenuRebuildsWhenChildrenAndFaviconsAreUnchangedAndReadsChildrenOnce() {
        _ = NSApplication.shared
        let source = StubSource()
        let iconA = NSImage(size: NSSize(width: 16, height: 16))
        let iconB = NSImage(size: NSSize(width: 16, height: 16))
        let nodeA = BookmarkNode(id: "b1", parent: "f1", kind: .url, title: "Docs", url: URL(string: "https://example.com/a"))
        let nodeB = BookmarkNode(id: "b2", parent: "f1", kind: .url, title: "Blog", url: URL(string: "https://example.com/b"))
        source.children = [nodeA, nodeB]
        source.favicons["b1"] = iconA

        let folderMenu = BookmarkFolderMenu(source: source, folder: "f1", title: "Work")
        folderMenu.menuNeedsUpdate(folderMenu.menu)
        #expect(folderMenu.rebuildCount == 1)
        #expect(source.childrenReads == 1)
        #expect(folderMenu.menu.items.count == 4) // 2 links + separator + Open All

        // Repeated opens with identical nodes and favicons reuse existing NSMenuItems.
        let firstItem = folderMenu.menu.items.first
        folderMenu.menuNeedsUpdate(folderMenu.menu)
        #expect(folderMenu.rebuildCount == 1)
        #expect(source.childrenReads == 2)
        #expect(folderMenu.menu.items.first === firstItem)

        // Updating a favicon instance invalidates and rebuilds once.
        source.favicons["b1"] = iconB
        folderMenu.menuNeedsUpdate(folderMenu.menu)
        #expect(folderMenu.rebuildCount == 2)

        // Updating folder children invalidates and rebuilds once.
        source.children = [nodeA]
        folderMenu.menuNeedsUpdate(folderMenu.menu)
        #expect(folderMenu.rebuildCount == 3)
        #expect(folderMenu.menu.items.count == 1)
    }
}
