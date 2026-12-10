import Testing
@testable import CmuxConversationGeometry

/// The window's trim takes a display frame to itself: it used to share the frame of the page
/// or the message that asked for it, and the two came to more than a frame (the Chief bench's
/// late frames while paging through deep history and following a burst, 2026-12-10).
@Suite struct ConversationWindowTrimPacingTests {
    @Test func nothingAskedIsAFreeFrame() {
        var pacing = ConversationWindowTrimPacing()
        #expect(!pacing.wantsFrame)
        let frame = pacing.beginFrame()
        #expect(frame == .free)
        #expect(!pacing.isTrimFrame)
    }

    @Test func theTrimRunsInTheNextFrameNotTheOneThatAskedForIt() {
        var pacing = ConversationWindowTrimPacing()
        pacing.request()
        // Still the frame of the page that landed: it is not the trim's.
        #expect(!pacing.isTrimFrame)
        #expect(pacing.wantsFrame)
        let frame = pacing.beginFrame()
        #expect(frame == .trim)
        #expect(pacing.isTrimFrame)
    }

    @Test func whatWaitedLandsInTheFrameAfterTheTrim() {
        var pacing = ConversationWindowTrimPacing()
        pacing.request()
        _ = pacing.beginFrame()
        #expect(pacing.wantsFrame, "the frame after the trim is wanted: what waited lands in it")
        let after = pacing.beginFrame()
        #expect(after == .release)
        #expect(!pacing.isTrimFrame)
        #expect(!pacing.wantsFrame)
        let later = pacing.beginFrame()
        #expect(later == .free)
    }

    @Test func aRequestDuringTheTrimsFrameWaitsForTheLandings() {
        var pacing = ConversationWindowTrimPacing()
        pacing.request()
        _ = pacing.beginFrame()
        // Asked again while the trim's frame runs (a message arrived): not in the frame the
        // landings take, the one after it.
        pacing.request()
        let landings = pacing.beginFrame()
        #expect(landings == .release)
        #expect(pacing.wantsFrame)
        let second = pacing.beginFrame()
        #expect(second == .trim)
    }

    /// A frame with other people's changes to land is theirs; the trim takes the next free one.
    @Test func aBusyFrameIsNotTheTrims() {
        var pacing = ConversationWindowTrimPacing()
        pacing.request()
        let busy = pacing.beginFrame(isBusy: true)
        #expect(busy == .free)
        #expect(!pacing.isTrimFrame)
        #expect(pacing.wantsFrame, "the trim still waits for its frame")
        let free = pacing.beginFrame(isBusy: false)
        #expect(free == .trim)
    }

    /// A burst that fills every frame does not keep the window growing: the trim shares one.
    @Test func theTrimDoesNotWaitForeverUnderABurst() {
        var pacing = ConversationWindowTrimPacing()
        pacing.request()
        for _ in 0..<ConversationWindowTrimPacing.busyFramesWaited {
            let frame = pacing.beginFrame(isBusy: true)
            #expect(frame == .free)
        }
        let forced = pacing.beginFrame(isBusy: true)
        #expect(forced == .trim)
        // And the next request waits its own frames again.
        _ = pacing.beginFrame(isBusy: true)
        pacing.request()
        let again = pacing.beginFrame(isBusy: true)
        #expect(again == .free)
    }

    @Test func manyRequestsAreOneTrim() {
        var pacing = ConversationWindowTrimPacing()
        pacing.request()
        pacing.request()
        pacing.request()
        let first = pacing.beginFrame()
        let second = pacing.beginFrame()
        let third = pacing.beginFrame()
        #expect(first == .trim)
        #expect(second == .release)
        #expect(third == .free)
    }

    /// A trim beside a page on its way measured that page's rows itself, in its own frame
    /// (13 to 18 ms where a trim alone took 9). So from the request until the trim's frame
    /// is over no new page is asked for, while the pages already asked for land.
    @Test func noNewPageIsAskedForWhileATrimWaits() {
        var pacing = ConversationWindowTrimPacing()
        #expect(!pacing.holdsPages)
        pacing.request()
        #expect(pacing.holdsPages)
        // A page already on its way: its frames are busy, and the hold stays.
        let landing = pacing.beginFrame(isBusy: true)
        #expect(landing == .free)
        #expect(pacing.holdsPages)
        // Nothing on its way any more: the trim's frame, still without a new page.
        let trim = pacing.beginFrame()
        #expect(trim == .trim)
        #expect(pacing.holdsPages)
        // The frame after it asks for the next page.
        let after = pacing.beginFrame()
        #expect(after == .release)
        #expect(!pacing.holdsPages)
    }
}
