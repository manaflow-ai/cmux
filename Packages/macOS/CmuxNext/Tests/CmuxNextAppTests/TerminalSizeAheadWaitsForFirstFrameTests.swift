import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextLayout
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Testing

/// A terminal that shows no frame yet gets no size ahead of its bounds.
///
/// A split's, a close's or a zoom's turn asks each resized terminal for its next size ahead
/// (``TerminalHostView/drawAheadOfFollow(nextHostSize:keyPress:)``), and the window's presenter gives that size to Ghostty
/// after the turn's pass. A terminal that shows a frame keeps the frame of that size for its window's commit. A new
/// terminal before its first frame keeps nothing: Ghostty shows its first frame itself, at the size it has then. So a
/// size given ahead to it was its first picture's size, in bounds that did not have it (seen as a second split that
/// came before the first split's new terminal had shown: its first picture had the height after the second split in the
/// pane of the first).
///
/// The rule: the size waits for the terminal's first frame, at most ``TerminalFramePresenter/firstFramePasses`` passes,
/// and is dropped after them. The rows step the presenter's pass by hand, and whether the terminal shows a frame is the
/// test's (``TerminalFrameOwnership/showsNoFrameForTests``): a window of these rows does not draw.
/// ``TerminalFirstPictureFitsItsLayerTests`` reads the first picture itself, in a window that draws.
@MainActor
@Suite(.serialized, .closesItsWindows)
struct TerminalSizeAheadWaitsForFirstFrameTests {
    typealias Ground = PaneGroundCoversPaneTests

    /// p2's terminal in `rig`, said to show no frame yet, with half its pane's height asked ahead as a split's turn asks
    /// it. Returns the terminal's surface and the size that was asked.
    static func askAhead(in rig: Ground.Rig) throws -> (surface: TerminalSurfaceView, size: CGSize) {
        rig.root.layoutSubtreeIfNeeded() // sync-layout: what joined the window in the rig's pass lays out in this one
        let surface = try PaneContentPolicyTests.surface("p2", in: rig)
        let host = try #require(surface.superview as? TerminalHostView, "SETUP: p2's surface has no host")
        try #require(host.bounds.width >= 40 && host.bounds.height >= 40, "SETUP: p2's terminal has no size (\(host.bounds.size))")
        try #require(surface.frameOwnership.inFlight == nil && surface.frameOwnership.ahead == nil
            && surface.frameOwnership.pendingAhead == nil, "SETUP: p2's terminal does not rest")
        surface.frameOwnership.showsNoFrameForTests = true
        let next = CGSize(width: host.bounds.width, height: (host.bounds.height / 2).rounded())
        let size = host.surfaceSize(forHostSize: next)
        host.drawAheadOfFollow(nextHostSize: next, keyPress: false)
        try #require(surface.frameOwnership.pendingAhead == size, "SETUP: the terminal took no size to draw ahead")
        return (surface, size)
    }

    /// The turn's pass keeps the size back while nothing of the terminal shows: Ghostty keeps the size of the
    /// terminal's bounds, so its first frame fits them. The pass after its first frame showed gives Ghostty the size.
    @Test func aSizeAskedAheadGoesOnlyOnceTheTerminalShowsAFrame() throws {
        let rig = Ground.Rig(Ground.column(Ground.stack), focused: "p2")
        defer { rig.close() }
        let (surface, size) = try Self.askAhead(in: rig)
        let presenter = TerminalFramePresenter.forWindow(rig.window)
        let sent = surface.frameOwnership.resizeGeneration
        let waits = presenter.stats.firstFrameWaits

        presenter.pass()
        #expect(surface.frameOwnership.ahead == nil && surface.frameOwnership.resizeGeneration == sent,
                "a terminal that shows no frame yet got a size ahead of its bounds: its first frame would have that size")
        #expect(surface.frameOwnership.pendingAhead == size, "the size asked ahead was dropped at the first pass, not kept for the first frame")
        #expect(presenter.stats.firstFrameWaits == waits + 1, "the pass did not count its wait for the first frame")

        // That turn's commit showed the terminal's first frame, at its bounds' size.
        surface.frameOwnership.showsNoFrameForTests = false
        presenter.pass()
        #expect(surface.frameOwnership.ahead == size && surface.frameOwnership.pendingAhead == nil,
                "the size asked ahead did not go to Ghostty in the pass after the terminal's first frame showed")
        #expect(surface.frameOwnership.resizeGeneration != sent, "Ghostty got no new size in the pass after the terminal's first frame showed")
    }

    /// A terminal whose first frame does not come holds the size for ``TerminalFramePresenter/firstFramePasses`` passes
    /// and no longer: then the size is dropped, nothing waits, and Ghostty still has the size of the terminal's bounds.
    @Test func aSizeAskedAheadOfATerminalThatNeverShowsIsDropped() throws {
        let rig = Ground.Rig(Ground.column(Ground.stack), focused: "p2")
        defer { rig.close() }
        let (surface, size) = try Self.askAhead(in: rig)
        let presenter = TerminalFramePresenter.forWindow(rig.window)
        let sent = surface.frameOwnership.resizeGeneration
        let waits = presenter.stats.firstFrameWaits

        for pass in 1...TerminalFramePresenter.firstFramePasses {
            presenter.pass()
            #expect(surface.frameOwnership.pendingAhead == size && surface.frameOwnership.ahead == nil,
                    "pass \(pass) of \(TerminalFramePresenter.firstFramePasses) did not keep the size waiting for the first frame")
        }
        presenter.pass()
        #expect(surface.frameOwnership.pendingAhead == nil, "the size asked ahead still waits after its passes: its terminal's change would wait for it")
        #expect(surface.frameOwnership.ahead == nil && surface.frameOwnership.resizeGeneration == sent,
                "a terminal that never showed a frame got a size ahead of its bounds")
        #expect(presenter.stats.firstFrameWaits == waits + TerminalFramePresenter.firstFramePasses,
                "the presenter counted \(presenter.stats.firstFrameWaits - waits) waits for the first frame, not \(TerminalFramePresenter.firstFramePasses)")
    }
}
