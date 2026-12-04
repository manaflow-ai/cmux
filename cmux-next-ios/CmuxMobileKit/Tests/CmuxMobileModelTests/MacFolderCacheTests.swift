import CmuxMobileModel
import Testing

/// The folders a phone read lately: bounded by folders and entries, least recently used first
/// out, and dropped whole on a memory warning.
struct MacFolderCacheTests {
    static func page(_ path: String, entries: Int) -> MacFolderPage {
        MacFolderPage(path: path, parent: "/", home: "/Users/me",
                      entries: (0..<entries).map { MacFolderEntry(path: "\(path)/e\($0)", name: "e\($0)", kind: .folder, hidden: false) },
                      nextCursor: nil)
    }

    static func key(_ path: String) -> MacFolderCache.Key { .init(path: path, hidden: false) }

    @Test func theLeastRecentlyUsedFolderGoesPastTheFolderBound() {
        var cache = MacFolderCache(maxFolders: 2, maxEntries: 1_000)
        cache.keep(Self.page("/a", entries: 1), for: Self.key("/a"))
        cache.keep(Self.page("/b", entries: 1), for: Self.key("/b"))
        // Reading /a makes /b the least recently used.
        #expect(cache.page(Self.key("/a")) != nil)
        cache.keep(Self.page("/c", entries: 1), for: Self.key("/c"))
        #expect(cache.count == 2)
        #expect(cache.page(Self.key("/b")) == nil)
        #expect(cache.page(Self.key("/a")) != nil)
        #expect(cache.page(Self.key("/c")) != nil)
    }

    @Test func entriesAreBoundedButTheFolderJustKeptStays() {
        var cache = MacFolderCache(maxFolders: 10, maxEntries: 100)
        cache.keep(Self.page("/a", entries: 60), for: Self.key("/a"))
        cache.keep(Self.page("/b", entries: 60), for: Self.key("/b"))
        #expect(cache.page(Self.key("/a")) == nil)
        #expect(cache.entryCount == 60)
        // One folder larger than the bound is still kept: it is on screen.
        cache.keep(Self.page("/huge", entries: 500), for: Self.key("/huge"))
        #expect(cache.count == 1)
        #expect(cache.entryCount == 500)
    }

    @Test func keepingAFolderAgainReplacesItsCount() {
        var cache = MacFolderCache()
        cache.keep(Self.page("/a", entries: 200), for: Self.key("/a"))
        cache.keep(Self.page("/a", entries: 400), for: Self.key("/a"))
        #expect(cache.count == 1)
        #expect(cache.entryCount == 400)
    }

    @Test func hiddenAndShownListingsAreSeparate() {
        var cache = MacFolderCache()
        cache.keep(Self.page("/a", entries: 2), for: .init(path: "/a", hidden: false))
        #expect(cache.page(.init(path: "/a", hidden: true)) == nil)
    }

    @Test func aMemoryWarningDropsEverything() {
        var cache = MacFolderCache()
        cache.keep(Self.page("/a", entries: 5), for: Self.key("/a"))
        cache.keep(Self.page("/b", entries: 5), for: Self.key("/b"))
        cache.purge()
        #expect(cache.count == 0)
        #expect(cache.entryCount == 0)
        #expect(cache.page(Self.key("/a")) == nil)
    }

    @Test func crumbsWalkFromTheRoot() {
        #expect(MacFolderPage.crumbs("/").map(\.path) == ["/"])
        #expect(MacFolderPage.crumbs("/Users/me/code").map(\.path) == ["/", "/Users", "/Users/me", "/Users/me/code"])
        #expect(MacFolderPage.crumbs("/Users/me/code").map(\.name) == ["/", "Users", "me", "code"])
    }

    @Test func onlyFoldersAndLinksOpen() {
        #expect(MacFolderEntry(path: "/a", name: "a", kind: .folder, hidden: false).opens)
        #expect(MacFolderEntry(path: "/l", name: "l", kind: .link, hidden: false).opens)
        #expect(!MacFolderEntry(path: "/f", name: "f", kind: .file, hidden: false).opens)
    }
}
