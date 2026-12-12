import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing

/// A New Tab page under its address row keeps a picture of itself.
///
/// Every parked spare has its address row attached (`NewTabSparePool.warmNow`), so its page is laid out under the row
/// and a picture of the page is the page's viewport: the pane less the row's height. `AgentPageRedraw` kept a picture
/// only when its size was the PANE's (`image.size == pane.frame.size`), so under a row it kept none:
/// `AgentPaneNewTabFrame` stayed empty, and a Cmd-T with no spare to adopt showed the row over an empty page until the
/// page painted (the Cmd-T film of 2026-12-07 22:57: an empty page for 483 and 550 ms). A picture is now kept with
/// the page's area in its pane (`AgentPagePicture`), by the pane's size, and drawn in that area, under the row.
///
/// No test had both. The tests with a real picture had a page with no row (`ChromiumNewTabFrameTests`), and the tests
/// with the row gave the picture themselves, at the pane's size (`snapshotOverride` in `NewTabSpareVisibilityTests`).
/// Here the row is the app's own (`attachOmnibarRow`) and the picture is the page's own
/// (`PageWebView.clearAreaSnapshot()` over Chromium's `Page.captureScreenshot`): only the page gives it a size.
@MainActor @Suite(.serialized, .closesItsWindows)
struct NewTabKeptPictureUnderRowTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// Pane sizes no other test keeps a New Tab frame at (the frames are the app's, shared): a whole area's and a split's.
    private static let panes = [NSSize(width: 1117, height: 733), NSSize(width: 557, height: 419)]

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

    @Test(arguments: [0, 1], [false, true])
    func aNewTabPageUnderItsAddressRowKeepsItsPicture(pane index: Int, dark: Bool) async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let folder = FileManager.default.temporaryDirectory.appending(path: "kept-picture-under-row-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "index.html")
        try Data("<html><body></body></html>".utf8).write(to: file)

        // A New Tab page in Chromium (the default engine), with the row every parked spare gets: the app's own.
        let hosting = FakeChromiumHosting()
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
        let view = try #require(AgentPaneView(model: model, source: .bundled(file), pageHost: true, testRoot: true, chromium: hosting))
        defer { view.close() }
        await view.page?.chromiumStart?.value
        try #require(view.pageDrawsOverCovers, "fixture: the page does not show in Chromium")
        view.attachOmnibarRow(key: "", machine: nil, services: services)

        let pane = Self.panes[index]
        let appearance: NSAppearance.Name = dark ? .darkAqua : .aqua
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: pane), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        defer { window.close() }
        let host = NSView(frame: NSRect(origin: .zero, size: pane))
        window.contentView = host
        host.addSubview(view)
        view.frame = NSRect(origin: .zero, size: pane)
        view.layoutSubtreeIfNeeded()

        let row = try #require(view.topBar.view, "fixture: the page has no address row")
        let page = try #require(view.page, "fixture: the pane has no page view")
        try #require(view.frame.size == pane, "fixture: the pane is not at its size: \(view.frame)")
        try #require(view.showsToolbarRow && !row.isHidden && row.frame.height >= 20 && row.frame.width == pane.width,
                     "fixture: the address row does not show over the page: \(row.frame)")
        // The page's viewport is the pane less the row (its view is one point taller in Chromium, `chromiumFrameBand`).
        let viewport = NSSize(width: pane.width, height: pane.height - row.frame.height)
        try #require(page.frame.width == pane.width && page.frame.height == viewport.height + AgentPaneTopBar.chromiumFrameBand,
                     "fixture: the page is not laid out under its row: \(page.frame), row \(row.frame)")

        // The page's own picture, as the app takes it: nothing here gives it a size.
        let chromium = try #require(hosting.made.last, "fixture: no Chromium page was made")
        let png = try Self.clearPNG(viewport)
        chromium.answer = { method, _ in method == "Page.captureScreenshot" ? #"{"data":"\#(png)"}"# : nil }
        let taken = await page.clearAreaSnapshot()
        let picture = try #require(taken, "fixture: the page gave no picture")
        try #require(picture.size == viewport && picture.size != pane,
                     "fixture: the page's picture is not its viewport: \(picture.size), pane \(pane), row \(row.frame.height)")

        // The page draws today's chat list and model (what a kept picture is kept with), and has painted.
        let frames = AgentPaneNewTabFrame.shared
        frames.pageMade(model)
        frames.chatsAnswered(.init(chats: [], nextCursor: nil, ready: true, enabled: true, design: "kept-picture-under-row-\(index)-\(dark)"),
                             query: .init(text: nil, cursor: nil, limit: 50), to: model)
        try #require(frames.shows(model).0, "fixture: the page does not draw today's chat list and model")
        try #require(frames.picture(size: pane, appearance: appearance) == nil, "fixture: a New Tab picture is already kept at this size")
        model.markPainted()

        // What a parked spare's cover capture does once its page painted (`AgentPaneSpareCovers.capture`).
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            view.redraw.rememberFrame(of: view, appearance: appearance) { done.resume() }
        }
        let pictures = chromium.calls.filter { $0.method == "Page.captureScreenshot" }.count
        try #require(pictures == 2, "fixture: the page was not pictured for its cover (\(pictures) pictures, 2 expected)")
        let kept = try #require(frames.picture(size: pane, appearance: appearance), """
            a New Tab page under its address row kept no picture of itself: pane \(pane), row \(row.frame.height), the \
            page's picture \(picture.size). A Cmd-T with no spare to adopt shows the row over an empty page.
            """)
        // Where it goes in a pane of that size: the page's area, from the pane's top-left corner, under the row.
        #expect(kept.pane == pane, "the picture is kept for another pane size: \(kept.pane)")
        #expect(kept.page == CGRect(x: 0, y: row.frame.height, width: pane.width, height: viewport.height),
                "the picture goes under the row, in the page's area: \(kept.page), row \(row.frame.height)")
        #expect(kept.image.size == kept.page.size, "the picture is as large as the area it goes in: \(kept.image.size)")
        #expect(kept.image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil, "the picture draws")
        // A caller that draws at the pane's top-left corner gets none: this picture there is a row too high.
        #expect(frames.image(size: pane, appearance: appearance) == nil, "a picture taken under a row was handed out for the pane's top-left corner")
        // Held: the next capture at this size, look and content takes no picture again (a PNG on the main thread each).
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            view.redraw.rememberFrame(of: view, appearance: appearance) { done.resume() }
        }
        #expect(chromium.calls.filter { $0.method == "Page.captureScreenshot" }.count == pictures, "a picture already kept was taken again")
        // The other look has its own: none is kept for it by this capture.
        #expect(frames.picture(size: pane, appearance: dark ? .aqua : .darkAqua) == nil)
    }

    /// A parked spare in WebKit remembers its own cover (its move into a pane shows it until the page draws there):
    /// the same picture of the page under its row, with its area. The picture is given here, at the page's own size
    /// (WebKit takes none of a page that no window server composites, as on the test lane).
    @Test func aSparesOwnCoverUnderItsRowIsRememberedWithItsArea() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let folder = FileManager.default.temporaryDirectory.appending(path: "kept-cover-under-row-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "index.html")
        try Data("<html><body></body></html>".utf8).write(to: file)
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
        let view = try #require(AgentPaneView(model: model, source: .bundled(file)))
        defer { view.close() }
        view.attachOmnibarRow(key: "", machine: nil, services: services)
        let pane = Self.panes[0]
        view.frame = NSRect(origin: .zero, size: pane)
        view.layoutSubtreeIfNeeded()
        let row = try #require(view.topBar.view, "fixture: the page has no address row")
        try #require(view.showsToolbarRow && row.frame.height >= 20, "fixture: the address row does not show over the page: \(row.frame)")
        let area = view.pictureArea
        try #require(area == CGRect(x: 0, y: row.frame.height, width: pane.width, height: pane.height - row.frame.height),
                     "fixture: the page's area is not the pane under its row: \(area)")
        try #require(view.pageContent.frame.size == area.size, "fixture: the page is not laid out in its area: \(view.pageContent.frame)")
        let given = NSImage(size: area.size)
        view.redraw.snapshotOverride = { given }

        let frames = AgentPaneNewTabFrame.shared
        frames.pageMade(model)
        frames.chatsAnswered(.init(chats: [], nextCursor: nil, ready: true, enabled: true, design: "kept-cover-under-row"),
                             query: .init(text: nil, cursor: nil, limit: 50), to: model)
        try #require(frames.shows(model).0, "fixture: the page does not draw today's chat list and model")
        model.markPainted()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() }
        }
        #expect(frames.picture(size: pane, appearance: .darkAqua)?.image === given, "the app's New Tab picture at the pane's size is the spare's")
        let own = try #require(view.redraw.takeRememberedPicture(size: pane, appearance: .darkAqua), "the spare remembered no cover of itself under its row")
        #expect(own.image === given && own.page == area && own.pane == pane, "the cover goes in the page's area: \(own.page) in \(own.pane)")
        #expect(view.redraw.takeRememberedPicture(size: pane, appearance: .darkAqua) == nil, "a remembered cover is taken once")

        // A caller that draws at the pane's top-left corner gets none of a cover taken under a row.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() }
        }
        #expect(view.redraw.takeRememberedFrame(size: pane, appearance: .darkAqua) == nil, "a cover taken under a row was handed out for the pane's top-left corner")
    }
}
