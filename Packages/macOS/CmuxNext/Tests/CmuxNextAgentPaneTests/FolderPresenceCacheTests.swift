@testable import CmuxNextAgentPane
import Testing

struct FolderPresenceCacheTests {
    @Test func fifoEvictionReplacesOldestEntryWithoutWipingHotEntries() {
        let presence = FolderPresence(maxEntries: 3)
        presence.note("/a", true)
        presence.note("/b", false)
        presence.note("/c", true)
        #expect(presence.cachedCount == 3)

        // Inserting a 4th distinct path evicts only "/a", preserving "/b" and "/c".
        presence.note("/d", false)
        #expect(presence.cachedCount == 3)
        #expect(presence.cachedAnswer(for: "/a") == nil)
        #expect(presence.cachedAnswer(for: "/b") == false)
        #expect(presence.cachedAnswer(for: "/c") == true)
        #expect(presence.cachedAnswer(for: "/d") == false)
    }

    @Test func updatingExistingPathDoesNotEvictOtherEntriesOrDuplicateOrder() {
        let presence = FolderPresence(maxEntries: 2)
        presence.note("/a", true)
        presence.note("/b", false)

        // Updating "/a" keeps both "/a" and "/b" cached and does not queue a duplicate.
        presence.note("/a", false)
        #expect(presence.cachedCount == 2)
        #expect(presence.cachedAnswer(for: "/a") == false)
        #expect(presence.cachedAnswer(for: "/b") == false)

        // Inserting "/c" evicts "/a" once and keeps "/b".
        presence.note("/c", true)
        #expect(presence.cachedCount == 2)
        #expect(presence.cachedAnswer(for: "/a") == nil)
        #expect(presence.cachedAnswer(for: "/b") == false)
        #expect(presence.cachedAnswer(for: "/c") == true)
    }

    @Test func sustainedChurnCompactsHeadCursorAndStaysBounded() {
        let presence = FolderPresence(maxEntries: 4)
        for i in 0..<200 {
            presence.note("/dir/\(i)", i.isMultiple(of: 2))
        }
        #expect(presence.cachedCount == 4)
        #expect(presence.cachedAnswer(for: "/dir/0") == nil)
        #expect(presence.cachedAnswer(for: "/dir/195") == nil)
        for i in 196..<200 {
            #expect(presence.cachedAnswer(for: "/dir/\(i)") == i.isMultiple(of: 2))
        }
    }
}
