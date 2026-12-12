import AppKit
import CmuxNextPages
import CmuxNextTestSupport
import Testing
@testable import CmuxNextAgentPane

/// User 2026-12-07 (page and tab transitions: "Check whether Markdown files trigger an edge case"). A page tab that
/// waited drawn and then went hidden comes back with a picture of its last frame under it (``AgentPageDrawnParking``).
/// The picture is the page's; a Markdown tab's page lies under the tab's own bar, and the picture drew at the pane's
/// top: the switch back showed the page's first row on the bar's line until the page drew (film of a bench build,
/// 2026-12-08, one film frame). The keeper passes on where the picture's pixels go (``DrawnParkable/drawnPictureArea``).
/// Stub pages, no engine.
@Suite(.serialized, .closesItsWindows, .inTreePagesOff)
@MainActor
struct DrawnPictureUnderABarTests {
    private static let size = NSRect(x: 0, y: 0, width: 800, height: 600)

    /// A page whose picture is of the part of it under a bar of `bar` points (none: a picture of all of it).
    private final class StubPage: NSView, DrawnParkable {
        var bar: CGFloat?
        var keepsDrawnNow = true
        func parkedAway() {}
        func parkedBack() {}
        func placeAfterDrawnPark() {}
        func shownAfterDrawnPark() {}
        func drawnPicture() async -> NSImage? { nil }
        var drawnPictureArea: CGRect? { bar.map { CGRect(x: 0, y: $0, width: bounds.width, height: bounds.height - $0) } }
        func standOverDrawnPicture() {}
        func drawnPictureWent() {}
        func afterDrawnFrame(_ run: @escaping @MainActor () -> Void) {}
    }

    /// The pane that draws covers, recording each picture it is given and where.
    private final class Cover: NSView, AgentPaneMoveCoverHost {
        var launchImageView: NSView?
        var launchImageInvokesResizeCallback = false
        var onLaunchImageCleared: (() -> Void)?
        var shown: [(image: NSImage, place: CGRect?)] = []
        func showLaunchImage(_ image: NSImage, at place: CGRect?, limit: Duration) { shown.append((image, place)) }
        func clearLaunchImage(ifShowing image: NSView) {}
    }

    /// `first` parked and gone hidden with `picture` (the keeper is past its limit), in a window with a pane to come back to.
    private func hidden(_ first: StubPage, picture: NSImage) async throws -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: Self.size, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: Self.size)
        window.contentView = host
        let others = (0..<AgentPageDrawnParking.limit).map { _ in StubPage() }
        for page in [first] + others { page.frame = host.bounds; host.addSubview(page) }
        #expect(AgentPageDrawnParking.park(first))
        let keeper = try #require(AgentPageDrawnParking.of(window))
        keeper.snapshotOverride = { _ in picture }
        for page in others { #expect(AgentPageDrawnParking.park(page)) }
        for _ in 0..<100 where !first.isHidden { await Task.yield() }
        try #require(first.isHidden, "setup: the oldest page did not go hidden")
        let pane = NSView(frame: Self.size)
        host.addSubview(pane)
        return (window, pane)
    }

    @Test func aPictureOfAPageUnderItsOwnBarIsDrawnUnderTheBar() async throws {
        let page = StubPage()
        page.bar = 33
        let picture = NSImage(size: NSSize(width: 800, height: 567))
        let (window, pane) = try await hidden(page, picture: picture)
        defer { window.close() }
        let cover = Cover()

        #expect(AgentPageDrawnParking.install(page, in: pane, at: pane.bounds, fills: true, cover: cover))

        try #require(cover.shown.count == 1, "the page came back with no picture under it")
        #expect(cover.shown[0].image === picture)
        #expect(cover.shown[0].place == CGRect(x: 0, y: 33, width: 800, height: 567), "the picture of the page is not drawn under the page's bar")
    }

    @Test func thePlaceFollowsTheFrameThePageShowsAt() async throws {
        let page = StubPage()
        page.bar = 33
        let (window, pane) = try await hidden(page, picture: NSImage(size: NSSize(width: 800, height: 547)))
        defer { window.close() }
        let cover = Cover()
        // The page shows in the pane's area less a band of 20 points along its top (a header band).
        let frame = pane.isFlipped ? NSRect(x: 0, y: 20, width: 800, height: 580) : NSRect(x: 0, y: 0, width: 800, height: 580)

        #expect(AgentPageDrawnParking.install(page, in: pane, at: frame, fills: false, cover: cover))

        try #require(cover.shown.count == 1)
        #expect(cover.shown[0].place == CGRect(x: 0, y: 53, width: 800, height: 547))
    }

    @Test func aPictureOfAWholePageIsDrawnOverTheWholeAreaAsBefore() async throws {
        let page = StubPage()
        let (window, pane) = try await hidden(page, picture: NSImage(size: Self.size.size))
        defer { window.close() }
        let cover = Cover()

        #expect(AgentPageDrawnParking.install(page, in: pane, at: pane.bounds, fills: true, cover: cover))

        try #require(cover.shown.count == 1)
        #expect(cover.shown[0].place == nil)
    }
}
