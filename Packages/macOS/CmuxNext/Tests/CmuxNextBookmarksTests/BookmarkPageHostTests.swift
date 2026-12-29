import AppKit
import CmuxNextBookmarks
import CmuxNextPages
import CmuxNextPageContract
import Foundation
import Observation
import Testing

/// The Bookmarks page shows the daemon's rows; the app's tree can lag them. `open` and `openAll`
/// resolve a row the app's tree lacks, or holds with another URL, on the daemon's tree.
@MainActor @Suite
struct BookmarkPageHostTests {
    /// The workspace a top page's window shows, as the app's observable state.
    @MainActor @Observable final class Workspace {
        var profile = "a"
    }

    @MainActor final class Host: BookmarkPageHost {
        var mirror = BookmarkTree()
        var owner = BookmarkTree()
        var ownerReads = 0
        var opened: [String] = []
        func bookmarkProfile(ofTab key: String) -> String { "default" }
        func bookmarkTree(_ profile: String) -> BookmarkTree { mirror }
        func bookmarkOwnerTree(_ profile: String) async throws -> BookmarkTree { ownerReads += 1; return owner }
        var bookmarkFolderIconsSupported: Bool { false }
        func bookmarkFavicon(_ node: BookmarkNode, profile: String) -> CGImage? { nil }
        func bookmarkFolderIcon(_ node: BookmarkNode, side: CGFloat) -> NSImage? { nil }
        var bookmarkIconRevision: Int { 0 }
        func openBookmark(_ node: BookmarkNode, profile: String, disposition: BookmarkOpenDisposition, fromTab key: String) {
            opened.append(node.url?.absoluteString ?? node.id)
        }
    }

    static func tree(_ url: String) throws -> BookmarkTree {
        var tree = BookmarkTree()
        try tree.apply(.create(.folder("Work", in: BookmarkRoot.bar.rawValue, id: "bm_00000000000000000000000000000f01"), index: nil))
        try tree.apply(.create(.bookmark("Docs", url: try #require(URL(string: url)), in: "bm_00000000000000000000000000000f01", id: "bm_00000000000000000000000000000d01"), index: nil))
        return tree
    }

    let context = PageCallContext(page: PageDescriptor.bookmarks.id)
    /// A call right after the person's click or key `n` in the page view.
    func clicked(_ n: TimeInterval) -> PageCallContext {
        PageCallContext(page: PageDescriptor.bookmarks.id, userGesture: true, gestureEvent: n)
    }

    @Test func openUsesTheDaemonsRowWhenTheAppsTreeLags() async throws {
        let host = Host()
        host.owner = try Self.tree("https://new.example/")
        let page = BookmarkPageHostProvider(host: host, tabKey: "t")
        // Not in the app's tree yet.
        _ = try await page.call("cmux.bookmarkPage.open", params: ["bookmark": "bm_00000000000000000000000000000d01", "url": "https://new.example/"], context: clicked(1))
        // In it with the old URL.
        host.mirror = try Self.tree("https://old.example/")
        _ = try await page.call("cmux.bookmarkPage.open", params: ["bookmark": "bm_00000000000000000000000000000d01", "url": "https://new.example/"], context: clicked(2))
        #expect(host.opened == ["https://new.example/", "https://new.example/"])
        #expect(host.ownerReads == 2)
        // The same row in both: no daemon read.
        host.mirror = host.owner
        _ = try await page.call("cmux.bookmarkPage.open", params: ["bookmark": "bm_00000000000000000000000000000d01", "url": "https://new.example/"], context: clicked(3))
        #expect(host.ownerReads == 2)
    }

    @Test func openAllReadsTheFolderFromTheDaemon() async throws {
        let host = Host()
        host.owner = try Self.tree("https://new.example/")
        let page = BookmarkPageHostProvider(host: host, tabKey: "t")
        _ = try await page.call("cmux.bookmarkPage.openAll", params: ["folder": "bm_00000000000000000000000000000f01"], context: clicked(4))
        #expect(host.opened == ["https://new.example/"])
    }

    @Test func aTopPageReReadsItsStateWhenItsWindowsProfileChanges() async throws {
        let host = Host()
        let workspace = Workspace()
        let page = BookmarkPageHostProvider(host: host, tabKey: "top")
        page.profileOverride = { workspace.profile }
        let state = try await page.call("cmux.bookmarkPage.state", params: .object([:]), context: context)
        #expect(state["browser_profile_id"]?.stringValue == "a")
        let (reasons, sink) = AsyncStream.makeStream(of: String.self)
        let subscription = try await page.subscribe(BookmarkPageHostProvider.changedStream, filter: .null, context: context) { event in
            sink.yield(event["reason"]?.stringValue ?? "")
        }
        defer { subscription.cancel() }
        // The window moves to a workspace of another profile; the page is never hidden and shown.
        workspace.profile = "b"
        var iterator = reasons.makeAsyncIterator()
        #expect(await iterator.next() == "state")
    }

    @Test func pageScriptAloneOpensNothing() async throws {
        let host = Host()
        host.mirror = try Self.tree("https://new.example/")
        host.owner = host.mirror
        let page = BookmarkPageHostProvider(host: host, tabKey: "t")
        for (op, params) in [("cmux.bookmarkPage.open", ["bookmark": "bm_00000000000000000000000000000d01"] as CmuxNextPageContract.JSONValue),
                             ("cmux.bookmarkPage.openAll", ["folder": "bm_00000000000000000000000000000f01"])] {
            await #expect(throws: PageError.self) { _ = try await page.call(op, params: params, context: context) }
        }
        #expect(host.opened.isEmpty)
        #expect(host.ownerReads == 0)
    }

    @Test func oneClickOpensOnce() async throws {
        let host = Host()
        host.mirror = try Self.tree("https://new.example/")
        host.owner = host.mirror
        let page = BookmarkPageHostProvider(host: host, tabKey: "t")
        let click = clicked(42)
        _ = try await page.call("cmux.bookmarkPage.open", params: ["bookmark": "bm_00000000000000000000000000000d01"], context: click)
        await #expect(throws: PageError.self) {
            _ = try await page.call("cmux.bookmarkPage.openAll", params: ["folder": "bm_00000000000000000000000000000f01"], context: click)
        }
        #expect(host.opened == ["https://new.example/"])
    }
}

@Suite struct BookmarkRuntimeParityTests {
    @Test func bookmarkURLKeyFaviconDisplayAndParseMatchReference() throws {
        func refKey(_ url: URL) -> String {
            guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
            c.scheme = c.scheme?.lowercased()
            if let h = c.host { c.host = h.lowercased() }
            if c.host != nil, c.path.isEmpty { c.path = "/" }
            return c.string ?? url.absoluteString
        }
        func refDisplay(_ url: URL) -> String {
            var text = url.absoluteString
            for prefix in ["https://", "http://"] where text.lowercased().hasPrefix(prefix) {
                text.removeFirst(prefix.count)
                if text.lowercased().hasPrefix("www.") { text.removeFirst(4) }
                if text.hasSuffix("/"), text.firstIndex(of: "/") == text.index(before: text.endIndex) { text.removeLast() }
                return text
            }
            return text
        }
        let rawURLs = [
            "https://example.com/", "https://EXAMPLE.COM", "HTTPS://EXAMPLE.COM:8443",
            "https://EXAMPLE.COM?a=1", "https://EXAMPLE.COM#frag", "https://EXAMPLE.COM/Path?Q=1#F",
            "HTTPS://User@EXAMPLE.COM/a", "http://[::1]:8080/a", "http://www.GitHub.com/",
            "HTTPS://WWW.GITHUB.COM/manaflow-ai/cmux/", "http://localhost:3000/",
            "mailto:TEST@Example.com", "file:///Users/Test", "about:blank", "cmux://BOOKMARKS",
            "cmux://bookmarks/sub?q=1", "https://example.com//a",
        ]
        for raw in rawURLs {
            let u = try #require(URL(string: raw))
            #expect(BookmarkURL.key(u) == refKey(u), "key mismatch for \(raw)")
            #expect(BookmarkURL.displayText(u) == refDisplay(u), "displayText mismatch for \(raw)")
            let refFav: String? = u.scheme.flatMap { s in
                guard let h = u.host()?.lowercased(), !h.isEmpty else { return nil }
                return u.port.map { "\(s.lowercased())://\(h):\($0)" } ?? "\(s.lowercased())://\(h)"
            }
            #expect(BookmarkURL.faviconKey(for: u) == refFav, "faviconKey mismatch for \(raw)")
            #expect(u.isBookmarkPage == (u.scheme?.lowercased() == "cmux" && u.host()?.lowercased() == "bookmarks"))
        }
        for input in ["", "   ", "has space.com", "example.com", "  localhost:3000  ", "https://cmux.com/a", "custom+scheme://host", "localhost", "not a url"] {
            let parsed = BookmarkURL.parse(input)
            if input.trimmingCharacters(in: .whitespacesAndNewlines) == "example.com" {
                #expect(parsed?.absoluteString == "https://example.com")
            } else if input.trimmingCharacters(in: .whitespacesAndNewlines) == "localhost:3000" {
                #expect(parsed?.absoluteString == "http://localhost:3000")
            }
        }
    }

    @Test func bookmarkIDAndTreeFastPaths() throws {
        for _ in 0..<20 {
            let id = BookmarkID.make()
            #expect(BookmarkID.isValid(id))
            #expect(!BookmarkID.isValid(id.uppercased()))
        }
        #expect(!BookmarkID.isValid("bm_short"))
        #expect(!BookmarkID.isValid("xx_" + String(repeating: "a", count: 32)))
        #expect(!BookmarkID.isValid("bm_" + String(repeating: "g", count: 32)))

        // Build tree with nested folders + bookmarks + test bookmarks(for:), folderPath, folder(sourceKey:)
        var f1 = BookmarkNode.folder("Work", in: BookmarkRoot.bar.rawValue, id: "bm_00000000000000000000000000000001")
        f1.sourceKey = "chrome:bar"
        let f2 = BookmarkNode.folder("Sub", in: f1.id, id: "bm_00000000000000000000000000000002")
        let u1 = try #require(URL(string: "https://EXAMPLE.COM"))
        let u2 = try #require(URL(string: "https://example.com/"))
        let uMiss = try #require(URL(string: "https://missing.example/"))
        let b1 = BookmarkNode.bookmark("A", url: u1, in: f2.id, id: "bm_00000000000000000000000000000003")
        let b2 = BookmarkNode.bookmark("B", url: u2, in: BookmarkRoot.other.rawValue, id: "bm_00000000000000000000000000000004")
        let tree = BookmarkTree(ordered: [f1, f2, b1, b2])
        #expect(tree.isBookmarked(u2))
        #expect(!tree.isBookmarked(uMiss))
        #expect(tree.bookmarks(for: u2).map(\.id) == [b1.id, b2.id])
        #expect(tree.bookmarks(for: uMiss).isEmpty)
        #expect(tree.folderPath(of: b1.id) == ["bar", "Work", "Sub"])
        #expect(tree.folder(sourceKey: "chrome:bar")?.id == f1.id)
        #expect(tree.folder(sourceKey: "missing") == nil)

        // Cyclic stored folders still get broken cleanly to Other Bookmarks
        let c1 = BookmarkNode.folder("C1", in: "bm_000000000000000000000000000000c2", id: "bm_000000000000000000000000000000c1")
        let c2 = BookmarkNode.folder("C2", in: "bm_000000000000000000000000000000c1", id: "bm_000000000000000000000000000000c2")
        let cyclic = BookmarkTree(ordered: [c1, c2])
        #expect(cyclic.depth(of: c1.id) != nil && cyclic.depth(of: c2.id) != nil)
    }
}
