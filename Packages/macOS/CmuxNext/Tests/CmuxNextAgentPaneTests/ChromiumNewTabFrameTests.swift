#if DEBUG
import AppKit
import CmuxNextDesign
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A New Tab page in Chromium (the default engine) that has not painted drew nothing: Cmd-T with no prewarmed page to
/// adopt (a second Cmd-T before the spare refills, or the first after a launch) showed the pane's ground until the page
/// loaded and painted, many frames after the key. The parked spare in Chromium now gives the app's New Tab frame (a
/// picture that keeps the page's clear areas), and a Chromium New Tab page that has not painted lies outside the window
/// over that picture until it paints, then comes back in that turn: the picture is the page's real empty state, and the
/// page never draws over it in pieces.
@MainActor @Suite(.serialized, .closesItsWindows)
struct ChromiumNewTabFrameTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// A size no other test stores a New Tab frame at (the frames are the app's, shared).
    private static let size = NSSize(width: 813, height: 611)

    /// A New Tab page in Chromium, laid out at `size` out of any window (a parked spare), shown in Chromium.
    private func chromiumNewTabPage(size: NSSize = ChromiumNewTabFrameTests.size, draft: String? = nil) async throws -> (AgentPaneView, FakeChromiumHosting) {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        var newTab = AgentPaneNewTab(kind: .agent)
        newTab.draft = draft
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: newTab),
                                              source: .bundled(file), pageHost: true, testRoot: true, chromium: hosting))
        if let page = view.page { await page.chromiumStart?.value }
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        #expect(view.debugShowsChromium, "the page shows in Chromium")
        view.layoutSubtreeIfNeeded()
        return (view, hosting)
    }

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

    /// `view` in a window of its own, as a parked spare lies in its window's parking: a picture takes the look of the
    /// window it is taken in, and a page in no window gives none.
    private func parked(_ view: AgentPaneView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.frame.size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(origin: .zero, size: view.frame.size))
        window.contentView = host
        host.addSubview(view)
        view.layoutSubtreeIfNeeded()
        return window
    }

    @Test func aParkedChromiumSpareGivesTheAppsNewTabFrameAPictureWithItsClearAreas() async throws {
        let (view, hosting) = try await chromiumNewTabPage()
        let window = parked(view)
        defer { window.close() }
        let page = try #require(hosting.made.last)
        let png = try Self.clearPNG(Self.size)
        page.answer = { method, _ in method == "Page.captureScreenshot" ? #"{"data":"\#(png)"}"# : nil }
        let frames = AgentPaneNewTabFrame.shared
        frames.pageMade(view.model)
        #expect(frames.image(size: Self.size, appearance: .darkAqua) == nil)
        await withCheckedContinuation { done in view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() } }
        let shots = page.calls.filter { $0.method == "Page.captureScreenshot" }
        #expect(shots.count == 1 && shots.first?.params["format"] as? String == "png",
                "a Chromium New Tab spare is pictured once, as a PNG (a JPEG draws its clear areas black): \(shots.map(\.params))")
        let image = try #require(frames.image(size: Self.size, appearance: .darkAqua),
                                 "the app's New Tab frame at the spare's size: a Chromium New Tab page that has not painted draws it")
        #expect(image.size == Self.size)
        #expect(image.cgImage(forProposedRect: nil, context: nil, hints: nil)?.keepsClearPixels == true, "the picture keeps the page's clear areas")
        // Held: the next spare at this size and content takes no picture again.
        await withCheckedContinuation { done in view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() } }
        #expect(page.calls.filter { $0.method == "Page.captureScreenshot" }.count == 1, "a frame already held is not pictured again")
    }

    /// In the app a New Tab page has its omnibar row over it, so the page's own picture is its pane less the row, and no
    /// picture of the pane's size was ever kept: a cold Cmd-T had nothing to show until its page painted
    /// (`debug.new_tab state` read `new_tab_frames: []`, 2026-12-04). The picture is kept as the page gave it (no copy
    /// padded to the pane: a decoded pane-size bitmap each) and found for a pane of that size with that row height only;
    /// the pane shows it the row's height under its top.
    @Test func aSpareUnderItsOmnibarRowGivesItsOwnAreasPictureForItsPaneAndRow() async throws {
        let size = NSSize(width: 797, height: 603), row: CGFloat = 40
        let (view, hosting) = try await chromiumNewTabPage(size: size)
        view.topBar.set(NSView(), height: { _ in row })
        view.layoutSubtreeIfNeeded()
        let window = parked(view)
        defer { window.close() }
        let page = try #require(hosting.made.last)
        let png = try Self.clearPNG(NSSize(width: size.width, height: size.height - row))
        page.answer = { method, _ in method == "Page.captureScreenshot" ? #"{"data":"\#(png)"}"# : nil }
        AgentPaneNewTabFrame.shared.pageMade(view.model)
        await withCheckedContinuation { done in view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() } }
        // The look of the window it was taken in (a 2x picture on a 1x screen is keyed 1x, as the pane there looks it up).
        let look = try #require(AgentPaneNewTabFrame.shared.look(in: view, size: size, row: view.newTabRow(in: size)), "the parked page is in no window")
        #expect(look.row == row, "the page's look in its pane has row \(look.row), not the omnibar row's \(row)")
        let image = try #require(AgentPaneNewTabFrame.shared.image(size: size, appearance: .darkAqua, look: look),
                                 "no New Tab picture for the pane's size and row: the page's picture under its row was dropped")
        let pixels = NSBitmapImageRep(cgImage: try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        #expect(image.size == NSSize(width: size.width, height: size.height - row) && pixels.pixelsHigh == Int(size.height - row) * 2,
                "the picture is not the page's own area as the page gave it: \(image.size), \(pixels.pixelsHigh) pixels high")
        #expect(AgentPaneNewTabFrame.row(over: image, in: size) == row, "the pane would not show the picture under the row")
        var other = look
        other.row = row + 8
        #expect(AgentPaneNewTabFrame.shared.image(size: size, appearance: .darkAqua, look: other) == nil,
                "a pane with another row height finds the picture: each pixel would show 8 points off")
    }

    /// A parked New Tab page that a person used (a draft typed in its field) gives no picture: the next Cmd-T drew that
    /// draft in a new tab until its own page painted (2026-12-04 review). Only an untouched page is pictured.
    @Test func aParkedPageWithATypedDraftGivesNoPicture() async throws {
        let size = NSSize(width: 789, height: 597)
        let (view, hosting) = try await chromiumNewTabPage(size: size, draft: "a draft the person typed")
        let page = try #require(hosting.made.last)
        let png = try Self.clearPNG(size)
        page.answer = { method, _ in method == "Page.captureScreenshot" ? #"{"data":"\#(png)"}"# : nil }
        try #require(view.model.newTab?.draft?.isEmpty == false, "setup: the page has no typed draft")
        AgentPaneNewTabFrame.shared.pageMade(view.model)
        await withCheckedContinuation { done in view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() } }
        #expect(page.calls.filter { $0.method == "Page.captureScreenshot" }.isEmpty, "a page with a typed draft was pictured")
        #expect(AgentPaneNewTabFrame.shared.image(size: size, appearance: .darkAqua) == nil, "a page with a typed draft gave the next Cmd-T its picture")
    }

    /// A row height that is not on the pixel grid, on a 3x screen: the picture's row (its pane less its whole pixels)
    /// and a page's row (its pane less its area) are made by other sums. Compared as points, they differed, and the
    /// picture of that pane was never found.
    @Test func aFractionalRowOnA3xScreenFindsItsPicture() throws {
        let size = NSSize(width: 781, height: 589), row: CGFloat = 40.3, scale: CGFloat = 3
        let high = Int(((size.height - row) * scale).rounded())
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: high, bitsPerSample: 8,
                                                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = NSSize(width: size.width, height: CGFloat(high) / scale)
        let picture = NSImage(size: rep.size)
        picture.addRepresentation(rep)
        let frames = AgentPaneNewTabFrame.shared
        // Stored with the row over the picture (the pane less its whole pixels), looked up with the page's own row.
        frames.store(picture, size: size, appearance: .darkAqua, generation: frames.generation,
                     look: AgentPaneNewTabFrame.Look(scale: scale, theme: "fractional-row", row: AgentPaneNewTabFrame.row(over: picture, in: size)))
        let look = AgentPaneNewTabFrame.Look(scale: scale, theme: "fractional-row", row: row)
        #expect(frames.image(size: size, appearance: .darkAqua, look: look) === picture,
                "a pane with a row of \(row) points at \(scale)x does not find the picture stored with row \(AgentPaneNewTabFrame.row(over: picture, in: size))")
    }

    @Test func aChromiumNewTabPageThatHasNotPaintedLiesOutsideTheWindowUntilItPaints() async throws {
        let (view, _) = try await chromiumNewTabPage()
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSView(frame: NSRect(origin: .zero, size: Self.size))
        window.contentView = host
        host.addSubview(view)
        view.frame = host.bounds
        view.layoutSubtreeIfNeeded()
        let place = view.pageContent.frame
        #expect(!view.model.hasPainted)
        view.holdChromiumPageUntilPainted()
        view.layoutSubtreeIfNeeded()
        #expect(!view.pageContent.frame.intersects(view.bounds), "the page lies outside the pane until it paints: \(view.pageContent.frame)")
        #expect(!view.debugPageOnScreen)
        view.model.markPainted()
        view.layoutSubtreeIfNeeded()
        #expect(view.pageContent.frame == place, "the page is back in place in the turn it painted")
        #expect(!view.holdsPageAway)
    }

    /// The New Tab picture under a cold page goes when the window shows the page (``AgentPaneView/clearPictureWhenShown(limit:_:)``):
    /// after its first paint, back in place, and two frames of the page begun there. The page's paint report comes
    /// before Chromium hands the window its frame: a picture cleared at the report showed an empty pane. No picture
    /// goes while the page lies outside the window or before its second frame in place.
    @Test func theNewTabPictureGoesOnlyAfterTwoFramesOfThePageInPlace() async throws {
        let (view, hosting) = try await chromiumNewTabPage()
        let page = try #require(hosting.made.last)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSView(frame: NSRect(origin: .zero, size: Self.size))
        window.contentView = host
        host.addSubview(view)
        view.frame = host.bounds
        view.layoutSubtreeIfNeeded()
        view.holdChromiumPageUntilPainted()
        view.layoutSubtreeIfNeeded()
        // Each frame the page is asked for, and whether the page then lay where the window shows it.
        var frames: [Bool] = [], cleared = false
        page.answer = { [weak view] method, params in
            if method == "Runtime.evaluate", (params["expression"] as? String)?.contains("requestAnimationFrame") == true { frames.append(view?.pageLiesInPlace == true) }
            return nil
        }
        await withCheckedContinuation { (gone: CheckedContinuation<Void, Never>) in
            _ = view.clearPictureWhenShown(limit: .seconds(30)) { cleared = true; gone.resume() }
            #expect(!cleared, "the picture went before the page painted")
            view.model.markPainted()
            view.layoutSubtreeIfNeeded()
        }
        #expect(frames.filter { $0 }.count >= 2, "the picture went after \(frames.filter { $0 }.count) frames of the page in place (\(frames)), not two")
        #expect(!frames.isEmpty && frames.allSatisfy { $0 }, "a frame counted for the picture was asked while the page lay out of place: \(frames)")
    }
}
#endif
