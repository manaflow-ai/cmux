import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// `CEFDeferredTabShowTests`, the user's rule (2026-11-28) at a pane commit: "resizing windows or panes should never be
/// blocked by waiting for something for any reason". A zoom, an unzoom, a close and a split show in one commit, at the
/// first display frame after every surface it resizes reported (`ScreenContentView+SnapFrame`). So a page that reports
/// late holds the whole change, its first motion frame with it, for as long as the commit lets it.
///
/// The page here is stalled: it never answers that it laid out at its new size. It reports in the change's own turn and
/// asks the commit to wait no longer than it would for no page, so the change shows in the next display frame. The page
/// trails its pane instead.
extension CEFDeferredTabShowTests {
    /// Each change a pane commit makes that grows the page's pane: a zoom (larger on both sides) and the close of a
    /// neighbour (larger on one side, each way). A shrink draws nothing ahead (`aShrinkingCommitDrawsNothingAhead`).
    @Test(arguments: [CGSize(width: 480, height: 120), CGSize(width: 480, height: 0), CGSize(width: 0, height: 300)])
    func aPaneCommitOverAStalledPageIsReadyInItsOwnTurn(change: CGSize) throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, first, window, answers, frames) = try Self.zoomablePage(runtime)
        defer { window.closeAfterTest() }
        defer { answers.answer(false) }
        let page = first.container

        var ready = 0
        page.commitWillResize(by: change) { ready += 1 }
        #expect(ready == 1, "a page that never lays out held a \(change) commit: ready \(ready) times in the change's turn")
        #expect(page.commitWaitTicks == nil,
                "the stalled page asked the \(change) commit to wait \(page.commitWaitTicks ?? 0) display frames for it")
        for _ in 0..<CEFCommitPageWait.releaseFrames { frames.tick() }
        #expect(ready == 1, "the page reported \(ready) times for one commit")
    }

    /// A zoom over the stalled page still gives the page its zoomed size in the change's own turn, clipped to its old
    /// pane until the zoom shows, so a page that is only slow lays out as early as it can. It is ready in that turn, so
    /// the zoom shows at the next frame whatever the page did; its hold ends when its container takes the zoomed size.
    @Test func aZoomOverAStalledPageSizesItAheadAndEndsItsHoldWhenTheZoomShows() throws {
        let (runtime, root) = try Self.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, first, window, answers, frames) = try Self.zoomablePage(runtime)
        defer { window.closeAfterTest() }
        defer { answers.answer(false) }
        let page = first.container

        var ready = 0
        page.commitWillResize(by: CGSize(width: 480, height: 0)) { ready += 1 }
        #expect(host.hostView.frame.size == CGSize(width: 880, height: 300), "the page did not take the zoomed size ahead: \(host.hostView.frame)")
        #expect(page.layer?.masksToBounds == true, "the page drawn ahead is not clipped to its pane's old size")
        #expect(ready == 1, "the zoom waits for a page that never lays out")

        // The next frame tick shows the zoom: the container takes the size the page already has.
        frames.tick()
        page.setFrameSize(CGSize(width: 880, height: 300))
        page.layoutSubtreeIfNeeded()
        #expect(page.heldPageSize == nil, "the page still holds the size it took ahead after the zoom showed")
        #expect(host.hostView.frame == page.bounds)
        #expect(page.layer?.masksToBounds == false)
        #expect(ready == 1)
    }
}
