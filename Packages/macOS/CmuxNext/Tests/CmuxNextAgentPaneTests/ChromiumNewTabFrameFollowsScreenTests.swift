#if DEBUG
import AppKit
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A parked New Tab spare in Chromium gives the app's New Tab picture once per size and look, as its PNG costs the
/// main thread. The spare follows the focused pane: the pool gives it the context of another folder when the person
/// goes there. The picture held was then still the one of the folder before, and a Cmd-T with no loaded page drew it
/// under the new folder's page: the old folder's chip, until the page painted (2026-12-08).
///
/// A picture held of another screen is no picture of this page: the spare gives a new one.
@MainActor @Suite(.serialized, .closesItsWindows)
struct ChromiumNewTabFrameFollowsScreenTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// A size no other test stores a New Tab frame at (the frames are the app's, shared).
    private static let size = NSSize(width: 829, height: 617)

    /// A PNG of `size` at 2x, clear but for one opaque square: what `Page.captureScreenshot` answers for a see-through page.
    private static func clearPNG(_ size: NSSize) throws -> String {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(x: 10, y: 10, width: 40, height: 40).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try #require(rep.representation(using: .png, properties: [:])).base64EncodedString()
    }

    @Test func aParkedChromiumSpareGivenAnotherFoldersContextGivesItsPictureAgain() async throws {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let here = AgentPaneNewTab(kind: .agent, cwd: "/work/here"), there = AgentPaneNewTab(kind: .agent, cwd: "/work/there")
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: here),
                                              source: .bundled(file), pageHost: true, testRoot: true, chromium: hosting))
        if let page = view.page { await page.chromiumStart?.value }
        view.frame = NSRect(origin: .zero, size: Self.size)
        view.layoutSubtreeIfNeeded()
        try #require(view.debugShowsChromium, "fixture: the page does not show in Chromium")
        view.layoutSubtreeIfNeeded()
        let page = try #require(hosting.made.last)
        let png = try Self.clearPNG(Self.size)
        page.answer = { method, _ in method == "Page.captureScreenshot" ? #"{"data":"\#(png)"}"# : nil }
        let shots = { page.calls.filter { $0.method == "Page.captureScreenshot" }.count }
        let frames = AgentPaneNewTabFrame.shared
        frames.pageMade(view.model)

        try #require(frames.picture(size: Self.size, appearance: .darkAqua) == nil, "fixture: a New Tab picture is already kept at this size")
        await withCheckedContinuation { done in view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() } }
        let first = try #require(frames.picture(size: Self.size, appearance: .darkAqua), "fixture: the parked spare gave no picture")
        try #require(shots() == 1)
        // The same screen again: held, no second picture.
        await withCheckedContinuation { done in view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() } }
        #expect(shots() == 1, "a picture already held of this screen was taken again")

        // The person goes to a pane of another folder: the pool gives the parked spare that context
        // (`AgentPaneView.prepareNewTab`: the model's context, the page's own picture forgotten), and takes its cover again.
        view.model.adoptNewTab(there)
        view.redraw.forgetRememberedFrame()
        await withCheckedContinuation { done in view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() } }
        #expect(shots() == 2, """
            the spare draws another folder's screen now and gave no new picture: the one held is of the folder before, \
            and the next Cmd-T with no loaded page draws that folder under this one's page
            """)
        let newest = try #require(frames.picture(size: Self.size, appearance: .darkAqua))
        #expect(newest.image !== first.image, "the newest picture at this size is still the one of the folder before")

        // Back in the first folder: its picture is still held, nothing is taken.
        view.model.adoptNewTab(here)
        view.redraw.forgetRememberedFrame()
        await withCheckedContinuation { done in view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() } }
        #expect(shots() == 2, "a screen whose picture is held was pictured again")
    }
}
#endif
