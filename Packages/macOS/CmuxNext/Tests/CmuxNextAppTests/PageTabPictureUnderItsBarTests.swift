import AppKit
@testable import CmuxNextApp
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing

/// User 2026-12-07 (page and tab transitions: "Check whether Markdown files trigger an edge case"). A page tab that
/// went hidden while it waited comes back with a picture of its page under it (`AgentPageDrawnParking`). A Markdown
/// tab's page lies under the tab's own bar, and the picture drew at the pane's top: the page's first row showed on
/// the bar's line until the page drew (film of a bench build, 2026-12-08). The tab says where its page's pixels go
/// (`DrawnParkable.drawnPictureArea`); the keeper's side is `DrawnPictureUnderABarTests`.
@MainActor @Suite(.serialized) struct PageTabPictureUnderItsBarTests {
    private static let size = NSRect(x: 0, y: 0, width: 800, height: 600)

    /// A folder with a page to load, removed by the caller.
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("page-tab-picture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("<!doctype html><title>Page</title>".utf8).write(to: root.appendingPathComponent("index.html"))
        return root
    }

    /// A page that shows in Chromium (`chromium`), or in WebKit (nil).
    private func makePage(in root: URL, chromium: FakeChromiumHosting?) async throws -> PageWebView {
        let descriptor = PageDescriptor(id: "test.page-tab-picture", resource: "page-tab-picture", namespaces: [])
        let page = try #require(PageWebView(descriptor: descriptor, root: root, routes: [], route: "#/", chromium: chromium))
        await page.chromiumStart?.value
        return page
    }

    /// A page tab of `page` under a bar of `height` points (none: no bar), laid out at `size`.
    private func tab(_ page: PageWebView, bar height: CGFloat?) -> InternalPageView {
        var bar: NSView?
        if let height {
            let made = NSView()
            made.translatesAutoresizingMaskIntoConstraints = false
            made.heightAnchor.constraint(equalToConstant: height).isActive = true
            bar = made
        }
        let view = InternalPageView(key: "tab-with-bar", page: InternalPageID(rawValue: "cmux.markdown"), content: page, topBar: bar)
        view.frame = Self.size
        view.layoutSubtreeIfNeeded()
        return view
    }

    @Test(.timeLimit(.minutes(1))) func aChromiumPageUnderTheTabsBarIsPicturedUnderTheBar() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let page = try await makePage(in: root, chromium: hosting)
        defer { page.close() }
        try #require(page.showsChromium, "setup: the page does not show in Chromium")

        let view = tab(page, bar: 33)

        try #require(page.frame.height == 567, "setup: the page does not fill the tab under its bar")
        // The web contents start one point under the page view's top in Chromium, and the picture is that point shorter.
        #expect(view.drawnPictureArea == CGRect(x: 0, y: 33 + PageWebView.chromiumFrameBand, width: 800, height: 567 - PageWebView.chromiumFrameBand),
                "the picture of a page under its tab's bar is not placed under the bar")
    }

    @Test(.timeLimit(.minutes(1))) func aWebKitPageUnderTheTabsBarIsPicturedUnderTheBar() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let page = try await makePage(in: root, chromium: nil)
        defer { page.close() }
        try #require(!page.showsChromium, "setup: the page shows in Chromium")

        let view = tab(page, bar: 33)

        #expect(view.drawnPictureArea == CGRect(x: 0, y: 33, width: 800, height: 567))
    }

    @Test(.timeLimit(.minutes(1))) func aPageThatFillsItsTabIsPicturedFromTheTabsTopLeft() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let page = try await makePage(in: root, chromium: nil)
        defer { page.close() }

        let view = tab(page, bar: nil)

        try #require(page.frame == view.bounds, "setup: the page does not fill its tab")
        #expect(view.drawnPictureArea == nil, "a picture of a whole tab was given a place of its own")
    }
}
