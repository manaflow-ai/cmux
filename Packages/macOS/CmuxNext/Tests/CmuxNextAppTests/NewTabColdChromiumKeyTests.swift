import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
@testable import CmuxNextTabs
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// A cold Cmd-T whose New Tab page is in Chromium (the default engine), entered as the key reaches the app
/// (`NewTabPageAtItsFrameTests.cmdT`: the person's `newTab.default` on the pane), with the app's tab store, picture
/// store and theme. The page is made at the frame and shown under the pane's paint hold, which keeps the tab before it
/// and its strip cell until the page draws.
///
/// - The hold's clear view hid the page from Chromium, and a hidden Chromium page draws no frame: every cold Cmd-T
///   showed the new tab only at the hold's limit. The page draws its first frame out of sight, outside the pane.
/// - That frame ends the hold, and the strip shows the new tab's cell in the transaction that ends it.
/// - At the limit a picture of the page stands in; the page stays outside the pane until its first frame (in place
///   over the picture, Chromium drew its first frames in pieces: the composer row twice).
///
/// The Chromium host is the package's fake (the tests have no Chromium); the hold's clock is the test's, so the limit
/// passes only when a test moves it.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"),
                  .closesItsWindows)
struct NewTabColdChromiumKeyTests {
    /// The app's pages in Chromium (the fake host) for `body`.
    private static func inChromium(_ body: () async throws -> Void) async throws {
        let before = PageWebView.chromiumHosting
        PageWebView.chromiumHosting = FakeChromiumHosting()
        defer { PageWebView.chromiumHosting = before }
        try await body()
    }

    /// The strip's selected cells.
    private static func selectedCells(_ pane: PaneController) -> [String] {
        pane.view.stripView.cells.filter { $0.value.isSelected }.map(\.key.rawValue)
    }

    /// Cmd-T with no picture and no spare, its frame, and its page started in Chromium under the pane's paint hold.
    private static func coldKey(_ services: AppServices, _ pane: PaneController, clock: ManualClock) async throws -> (page: AgentPaneView, kept: NSView) {
        pane.view.paintHold.clock = clock
        NewTabPageAtItsFrameTests.dropNewTabPictures()
        try NewTabPageAtItsFrameTests.cmdT(services, pane)
        await NewTabPageAtItsFrameTests.frame(services)
        let page = try #require(pane.view.content as? AgentPaneView, "setup: the pane shows no page at the new tab's frame")
        await page.page?.chromiumStart?.value
        try #require(page.pageDrawsOverCovers, "setup: the new tab's page does not show in Chromium")
        try #require(!page.model.hasPainted, "setup: the new tab's page painted before the row looked")
        let kept = try #require(pane.view.paintHold.kept, "setup: the cold page with no picture took no paint hold, so this row judges nothing")
        return (page, kept)
    }

    /// The page's paint report, through the pane's own message route (the request the page posts). `newTabDrawn` false:
    /// the New Tab screen did not draw yet (its chunk or its composer); true: it drew (App.tsx `pane.painted`).
    private static func paintReport(_ page: AgentPaneView, newTabDrawn: Bool) async {
        _ = await page.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["newTabDrawn": newTabDrawn]]))
    }

    /// Waits for the hold that keeps `kept` to end; `cause` runs after the wait is set. At the end: the strip's selected
    /// cells, the tab the pane shows, and whether the page shows in place.
    private static func holdEnd(of kept: NSView, _ pane: PaneController, _ page: AgentPaneView,
                                _ cause: () -> Void) async -> (cells: [String], shown: String?, pageShows: Bool)? {
        await withCheckedContinuation { (ended: CheckedContinuation<(cells: [String], shown: String?, pageShows: Bool)?, Never>) in
            let waits = pane.view.paintHold.afterHold(of: kept) {
                ended.resume(returning: (selectedCells(pane), pane.currentTabKey, page.isOpaqueUpToItsWindow && page.pageContent.frame.intersects(page.bounds)))
            }
            if !waits { return ended.resume(returning: nil) }
            cause()
        }
    }

    @Test func aColdChromiumNewTabDrawsItsFirstFrameAwayAndEndsTheHoldWithItsCell() async throws {
        try await Self.inChromium {
            try await NewTabPageAtItsFrameTests.withAnEmptyPool("cn-cold-chromium-first-frame") { services, _, pane, _ in
                let before = try #require(pane.stripModel.selectedID?.rawValue, "setup: the pane selects no tab")
                let (page, kept) = try await Self.coldKey(services, pane, clock: ManualClock())
                #expect(Self.selectedCells(pane) == [before], "the strip shows cells \(Self.selectedCells(pane)) while the pane still shows the tab before the new one")
                // The fault: under the hold's clear view the page was hidden to Chromium and drew nothing until the limit.
                #expect(page.page?.chromiumShows == true, "the page that never painted is hidden to Chromium during the hold: it draws no first frame, and the hold runs to its limit")
                #expect(!page.pageContent.frame.intersects(page.bounds), "the page draws its first frame in place under the hold's clear view, where it is hidden")

                // A report that the New Tab screen has not drawn (no composer yet) ends nothing.
                await Self.paintReport(page, newTabDrawn: false)
                #expect(pane.view.paintHold.kept === kept && !page.model.hasPainted, "a report with no composer drawn ended the hold")
                let end = try #require(await Self.holdEnd(of: kept, pane, page) { Task { await Self.paintReport(page, newTabDrawn: true) } },
                                       "the hold ended before the row could wait for its end")
                #expect(pane.view.paintHold.kept == nil, "the page's first frame did not end the hold: it keeps the tab before it until its limit")
                #expect(end.cells == [end.shown].compactMap { $0 } && end.shown != before,
                        "the hold ended with the strip's selected cells \(end.cells), not the new tab's (the pane shows \(end.shown ?? "none"))")
                #expect(end.pageShows, "the hold ended and the page is clear or still outside the pane: the pane shows neither tab")
            }
        }
    }

    /// The hold's limit passes before the page painted, and a picture of the page's look came meanwhile (a resize or
    /// the end of a launch read stores one): the page stands in with it, and stays outside the pane until its first frame.
    @Test func aColdChromiumPageUnpaintedAtTheLimitOverItsPictureStaysAwayUntilItsFirstFrame() async throws {
        try await Self.inChromium {
            try await NewTabPageAtItsFrameTests.withAnEmptyPool("cn-cold-chromium-limit") { services, _, pane, _ in
                let clock = ManualClock()
                let (page, kept) = try await Self.coldKey(services, pane, clock: clock)
                let frames = AgentPaneNewTabFrame.shared, host = pane.view.contentHost, size = host.bounds.size
                let look = try #require(frames.look(in: host, size: size, row: page.newTabRow(in: size)), "setup: the pane is in no window")
                frames.store(try NewTabPageAtItsFrameTests.newTabPicture(size, look), size: size, appearance: pane.view.launchImageAppearance,
                             generation: frames.generation, look: look)
                try await clock.waitForSleeper()
                let end = try #require(await Self.holdEnd(of: kept, pane, page) { clock.advance(by: PanePaintHold.limit) }, "the hold ended before the row could wait for its end")
                try #require(!page.model.hasPainted && pane.view.launchImageView != nil, "setup: no picture came under the page at the limit")
                #expect(end.cells == [end.shown].compactMap { $0 }, "the hold ended with the strip's selected cells \(end.cells), not the new tab's (the pane shows \(end.shown ?? "none"))")
                #expect(!page.pageContent.frame.intersects(page.bounds), "the page came back in place over its picture before its first frame: Chromium draws it there in pieces")

                page.model.markPainted()
                #expect(page.pageContent.frame.intersects(page.bounds), "the page painted and stayed outside the pane")
            }
        }
    }
}
