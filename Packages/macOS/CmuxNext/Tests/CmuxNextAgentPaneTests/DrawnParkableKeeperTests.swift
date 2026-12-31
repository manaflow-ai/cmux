import AppKit
import CmuxNextPages
import CmuxNextTestSupport
import Testing
@testable import CmuxNextAgentPane

/// The drawn-parking keeper (``AgentPageDrawnParking``) holds any ``DrawnParkable`` page, not only chats: an internal page
/// (Settings, Markdown) waits drawn too, so its switch back shows its last frame. These pin the keeper's limits and
/// eviction across view types with stub pages (no engine), mixed in one window.
@Suite(.serialized, .closesItsWindows, .inTreePagesOff)
@MainActor
struct DrawnParkableKeeperTests {
    private static let size = NSRect(x: 0, y: 0, width: 800, height: 600)

    /// A page of another kind than a chat, counting what the keeper tells it.
    private final class StubPage: NSView, DrawnParkable {
        var keepsDrawnNow = true
        var away = 0, back = 0, placed = 0, shown = 0, wentOver = 0
        var picture: NSImage?
        func parkedAway() { away += 1 }
        func parkedBack() { back += 1 }
        func placeAfterDrawnPark() { placed += 1 }
        func shownAfterDrawnPark() { shown += 1 }
        func drawnPicture() async -> NSImage? { picture }
        func standOverDrawnPicture() {}
        func drawnPictureWent() { wentOver += 1 }
        var nextFrame: (@MainActor () -> Void)?
        func afterDrawnFrame(_ run: @escaping @MainActor () -> Void) { nextFrame = run }
    }

    private func window(with pages: [StubPage]) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: Self.size, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: Self.size)
        window.contentView = host
        for page in pages { page.frame = host.bounds; host.addSubview(page) }
        return (window, host)
    }

    @Test func anInternalKindOfPageIsKeptDrawnAndComesBackDrawn() throws {
        let page = StubPage()
        let (window, _) = window(with: [page])
        defer { window.close() }
        #expect(AgentPageDrawnParking.park(page))
        #expect(page.away == 1)
        #expect(!page.isHiddenOrHasHiddenAncestor)
        #expect(page.frame.size == Self.size.size)
        guard case .drawn = AgentPageDrawnParking.takeBack(page) else { Issue.record("came back hidden"); return }
        #expect(page.back == 1 && page.placed == 1)
    }

    @Test func aPageThatIsNotReadyIsNotKept() throws {
        let page = StubPage()
        page.keepsDrawnNow = false
        let (window, _) = window(with: [page])
        defer { window.close() }
        #expect(!AgentPageDrawnParking.park(page), "a page that never drew in Chromium was moved")
        #expect(AgentPageDrawnParking.of(window) == nil)
    }

    @Test func pastTheLimitTheOldestOfAnyKindGoesHiddenWithItsPicture() async throws {
        let pages = (0...AgentPageDrawnParking.limit).map { _ in StubPage() }
        let (window, _) = window(with: pages)
        defer { window.close() }
        let picture = NSImage(size: Self.size.size)
        #expect(AgentPageDrawnParking.park(pages[0]))
        let keeper = try #require(AgentPageDrawnParking.of(window))
        keeper.snapshotOverride = { _ in picture }
        for page in pages.dropFirst() { #expect(AgentPageDrawnParking.park(page)) }
        for _ in 0..<100 where !pages[0].isHidden { await Task.yield() }
        #expect(pages[0].isHidden)
        #expect(keeper.drawnCount == AgentPageDrawnParking.limit)
        guard case .hidden(let cover) = AgentPageDrawnParking.takeBack(pages[0]) else { Issue.record("came back drawn"); return }
        #expect(cover === picture)
    }

    @Test func overlappingPicturesKeepOnlyTheMostRecentlyParkedPages() async throws {
        let count = AgentPageDrawnParking.coverLimit + 3
        let pages = (0..<(count + AgentPageDrawnParking.limit)).map { _ in StubPage() }
        let (window, _) = window(with: pages)
        defer { window.close() }
        try #require(AgentPageDrawnParking.park(pages[0]))
        let keeper = try #require(AgentPageDrawnParking.of(window))
        let picture = NSImage(size: Self.size.size)
        let newer = pages[1..<count]
        keeper.snapshotOverride = { page in
            if page === pages[0] {
                // Complete the oldest picture last, after the budget is already full.
                for _ in 0..<100 where !newer.allSatisfy(\.isHidden) { await Task.yield() }
                #expect(newer.allSatisfy { $0.isHidden })
            }
            return picture
        }
        for page in pages.dropFirst() { try #require(AgentPageDrawnParking.park(page)) }
        for _ in 0..<100 where !pages[0].isHidden { await Task.yield() }
        try #require(pages[0].isHidden)
        keeper.snapshotOverride = nil
        for page in pages.prefix(3) { #expect(AgentPageDrawnParking.hiddenCover(of: page) == nil) }
        for page in pages[3..<count] { #expect(AgentPageDrawnParking.hiddenCover(of: page) === picture) }
    }

    @Test func aFailedPictureDoesNotEvictAGoodOne() async throws {
        let count = AgentPageDrawnParking.coverLimit
        let pages = (0...(count + AgentPageDrawnParking.limit)).map { _ in StubPage() }
        let (window, _) = window(with: pages)
        defer { window.close() }
        let picture = NSImage(size: Self.size.size)
        for page in pages.prefix(count) { page.picture = picture }
        for page in pages.dropLast() { try #require(AgentPageDrawnParking.park(page)) }
        let pictured = pages.prefix(count)
        for _ in 0..<100 where !pictured.allSatisfy(\.isHidden) { await Task.yield() }
        try #require(pictured.allSatisfy { $0.isHidden })

        try #require(AgentPageDrawnParking.park(pages[count + AgentPageDrawnParking.limit]))
        for _ in 0..<100 where !pages[count].isHidden { await Task.yield() }
        try #require(pages[count].isHidden)
        #expect(AgentPageDrawnParking.hiddenCover(of: pages[count]) == nil)
        for page in pictured { #expect(AgentPageDrawnParking.hiddenCover(of: page) === picture) }
    }

    private final class Cover: NSView, AgentPaneMoveCoverHost {
        var launchImageView: NSView?
        var launchImageInvokesResizeCallback = false
        var onLaunchImageCleared: (() -> Void)?
        func showLaunchImage(_ image: NSImage, at _: CGRect?, limit: Duration) {
            if let launchImageView { clearLaunchImage(ifShowing: launchImageView) }
            launchImageView = NSView()
        }
        func clearLaunchImage(ifShowing image: NSView) {
            guard launchImageView === image else { return }
            launchImageView = nil
            onLaunchImageCleared?()
            onLaunchImageCleared = nil
        }
    }

    @Test func aLateFrameCannotClearTheNextPagesPicture() async throws {
        let pages = (0..<(AgentPageDrawnParking.limit + 2)).map { _ in StubPage() }
        let (window, host) = window(with: pages)
        defer { window.close() }
        for page in pages {
            page.picture = NSImage(size: Self.size.size)
            try #require(AgentPageDrawnParking.park(page))
        }
        let first = pages[0], next = pages[1]
        for _ in 0..<100 where !first.isHidden || !next.isHidden { await Task.yield() }
        try #require(first.isHidden && next.isHidden)
        let cover = Cover()
        try #require(AgentPageDrawnParking.install(first, in: host, at: host.bounds, fills: true, cover: cover))
        let oldFrame = try #require(first.nextFrame)
        try #require(AgentPageDrawnParking.install(next, in: host, at: host.bounds, fills: true, cover: cover))
        let replacement = try #require(cover.launchImageView)
        oldFrame()
        #expect(cover.launchImageView === replacement)
        #expect(next.wentOver == 0)
        next.nextFrame?()
        #expect(cover.launchImageView == nil)
        #expect(next.wentOver == 1)
    }

    @Test func installPutsAParkedPageBackInItsHostAndTellsItItIsShown() throws {
        let page = StubPage()
        let (window, host) = window(with: [page])
        defer { window.close() }
        #expect(AgentPageDrawnParking.park(page))
        let pane = NSView(frame: Self.size)
        host.addSubview(pane)
        let installed = AgentPageDrawnParking.install(page, in: pane, at: pane.bounds, fills: true, cover: Cover())
        #expect(installed)
        #expect(page.superview === pane && !page.isHidden)
        #expect(page.shown == 1)
        #expect(!AgentPageDrawnParking.install(page, in: pane, at: pane.bounds, fills: true, cover: Cover()), "a page not waiting came back through the keeper")
    }
}
