import AppKit
@testable import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextTestSupport
import Testing

/// The two calls that worked on a parked New Tab page in someone else's turn, each counted on the page's parking view
/// (`PageOffscreenParking.Counts`). They use nothing the fix added, so they run on the base too, and fail there:
///
/// - ending a split prefetch fitted the page back at once, in its caller's turn: a Cmd-T that took the page, and the
///   pool's fit 120 ms after every pane layout change (132 ms of main thread with no tab opened by anyone, no-input
///   control of 2026-12-08);
/// - every answer of the chat list started a frame capture of the parked page (a show, a picture and a hide), which
///   then started the three split renders again (108 and 92 ms in the same control).
@MainActor @Suite(.serialized, .closesItsWindows) struct AgentPaneParkedPageEntryPointsTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static let full = CGSize(width: 931, height: 677), split = CGSize(width: 461, height: 677)

    /// A New Tab page parked at `full` in a window's parking view.
    private func parkedPage() throws -> (view: AgentPaneView, parking: PageOffscreenParking, window: NSWindow) {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
                                              source: .bundled(file), pageHost: false))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 900))
        window.contentView = content
        let parking = PageOffscreenParking()
        content.addSubview(parking)
        parking.fit(to: Self.full)
        parking.addSubview(view)
        view.frame = parking.bounds
        return (view, parking, window)
    }

    @Test func endingASplitPrefetchLaysNoParkedPageOut() throws {
        let (view, parking, window) = try parkedPage()
        defer { view.close(); window.close() }
        let prefetch = AgentPaneNewTabPrefetch(), frames = AgentPaneNewTabFrame()
        prefetch.start(view: view, parking: parking, covers: AgentPaneSpareCovers(), frames: frames,
                       appearance: view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), generation: frames.generation,
                       full: Self.full, plan: [Self.split, Self.full], valid: { true }, finished: {})
        #expect(prefetch.active && parking.bounds.size == Self.split, "setup: the first render fitted the page to the split's size")
        let rendering = parking.counts
        prefetch.cancel()
        #expect(!prefetch.active)
        #expect(parking.counts.fits == rendering.fits && parking.counts.pagesResized == rendering.pagesResized,
                "ending a prefetch laid the parked page out in its caller's turn: \(parking.counts) after \(rendering)")
    }

    @Test func anAnswerOfTheChatListStartsNoFrameCaptureOfAParkedPage() throws {
        let (view, parking, window) = try parkedPage()
        defer { view.close(); window.close() }
        let frames = AgentPaneNewTabFrame()
        frames.pageMade(view.model)
        view.model.markPainted()
        for _ in 0..<50 { frames.capture(view, in: parking) } // what `AgentTabs` does at each answer
        #expect(!view.redraw.givesNewTabFrame, "an answer of the chat list started a frame capture of a page nobody sees")
    }
}
