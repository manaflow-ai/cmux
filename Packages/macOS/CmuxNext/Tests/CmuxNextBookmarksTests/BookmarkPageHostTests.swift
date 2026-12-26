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
