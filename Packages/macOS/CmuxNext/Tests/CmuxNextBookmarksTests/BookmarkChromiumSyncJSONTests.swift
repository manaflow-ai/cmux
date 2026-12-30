import CmuxNextBookmarks
import Foundation
import Testing

nonisolated struct BookmarkChromiumSyncJSONTests {
    @Test func chromiumIDFormatsValidBookmarkIDsAndLeavesRootsUnchanged() {
        #expect(BookmarkTree.chromiumID("bar") == "bar")
        #expect(BookmarkTree.chromiumID("other") == "other")
        #expect(BookmarkTree.chromiumID("bm_0123456789abcdef0123456789abcdef") == "01234567-89ab-cdef-0123-456789abcdef")
        #expect(BookmarkTree.chromiumID("bm_notvalid") == "bm_notvalid")
    }

    @Test func chromiumSyncJSONMatchesExpectedStructureAndEscaping() throws {
        var tree = BookmarkTree()
        let folder = BookmarkNode.folder("Work \"Docs\" \\ Notes", in: BookmarkRoot.bar.rawValue,
                                         id: "bm_0123456789abcdef0123456789abcdef",
                                         created: Date(timeIntervalSince1970: 1_700_000_000))
        let item = BookmarkNode.bookmark("Example", url: try #require(URL(string: "https://example.com/a?b=1&c=2")),
                                         in: folder.id, id: "bm_fedcba9876543210fedcba9876543210",
                                         created: Date(timeIntervalSince1970: 1_700_000_100))
        _ = try tree.apply(.create(folder, index: nil))
        _ = try tree.apply(.create(item, index: nil))
        let json = tree.chromiumSyncJSON()
        let parsed = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let nodes = try #require(parsed["nodes"] as? [[String: Any]])
        #expect(nodes.count == 2)
        #expect(nodes[0]["id"] as? String == "01234567-89ab-cdef-0123-456789abcdef")
        #expect(nodes[0]["kind"] as? String == "folder")
        #expect(nodes[0]["title"] as? String == #"Work "Docs" \ Notes"#)
        #expect(nodes[0]["url"] == nil)
        #expect(nodes[1]["id"] as? String == "fedcba98-7654-3210-fedc-ba9876543210")
        #expect(nodes[1]["parent"] as? String == "01234567-89ab-cdef-0123-456789abcdef")
        #expect(nodes[1]["kind"] as? String == "url")
        #expect(nodes[1]["url"] as? String == "https://example.com/a?b=1&c=2")
    }
}
