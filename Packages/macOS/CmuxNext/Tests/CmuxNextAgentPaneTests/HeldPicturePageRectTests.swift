import AppKit
import Foundation
import Testing
@testable import CmuxNextAgentPane
#if DEBUG
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
#endif

/// 2026-12-07: a released chat in Chromium came back to its loading state (an empty pane until its page loaded
/// again) instead of the picture kept for it. The picture was kept with the size its engine declared for it, the
/// page view's, which in Chromium is a point taller than the pane's content area (the page window's frame band),
/// and it was asked for by the content area's size: the two never matched. The ask that missed also removed the
/// picture and its file before it compared, so no later ask found it either.
///
/// A kept picture is found by the size of the content area it was taken in, it is as large as the web contents it
/// shows, it says where those pixels go in the area, and an ask it does not answer leaves it where it is.
@MainActor @Suite(.serialized)
struct HeldPicturePageRectTests {
    /// An opaque bitmap of `width` by `height` pixels: an opaque page's picture.
    private static func bitmap(width: Int = 8, height: Int = 8) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    /// 2026-12-07: the ask that did not match a kept picture (the pane's size against the page view's) took the
    /// picture and its file away before it compared them, so the chat had no picture left: not for the pane once it
    /// asked at the right size, and not for the hover card's miniature. A picture an ask does not get stays kept.
    @Test func anAskAtAnotherSizeLeavesTheKeptPictureForTheAskThatMatches() async throws {
        let images = AgentPaneLaunchImages(directory: nil)
        let size = NSSize(width: 4, height: 4)
        #expect(await images.hold("tab_chat", try Self.bitmap(), size: size, appearance: nil))

        #expect(images.take("tab_chat", size: NSSize(width: 5, height: 5)) == nil, "a picture of another pane size was drawn")
        #expect(images.heldFrameCounts.count == 1, "the ask that did not match removed the kept picture")
        #expect(images.lastPage("tab_chat") != nil, "the hover card lost the chat's last page to an ask that did not match")

        let shown = images.take("tab_chat", size: size)
        #expect(shown != nil, "the pane at the picture's own size got no picture after an ask at another size")
        #expect(images.take("tab_chat", size: size) == nil, "the picture was handed out twice")
        await images.heldFramesSettled()
        #expect(images.heldFrameCounts.count == 0 && images.heldFrameCounts.bytes == 0, "the picture handed out left its file behind")
    }

    /// The same loss by the other half of the rule: a pane in the other light or dark look does not draw the
    /// picture, and its ask took the picture away from the pane in the look it was taken in.
    @Test func anAskInTheOtherLookLeavesTheKeptPictureForItsOwnLook() async throws {
        let images = AgentPaneLaunchImages(directory: nil)
        let size = NSSize(width: 4, height: 4)
        #expect(await images.hold("tab_chat", try Self.bitmap(), size: size, appearance: .darkAqua))

        #expect(images.take("tab_chat", size: size, appearance: .aqua) == nil, "a dark page's picture was drawn in a light pane")
        #expect(images.heldFrameCounts.count == 1, "the ask in the other look removed the kept picture")
        #expect(images.take("tab_chat", size: size, appearance: .darkAqua) != nil, "the pane in the picture's own look got no picture")
    }

    /// The pane's size is matched to half a point, not bit for bit: a content area laid out a fraction of a point
    /// off the one the picture was taken in is the same pane, and it showed its loading state for that fraction.
    @Test func aPaneAFractionOfAPointOffStillGetsItsPicture() async throws {
        let images = AgentPaneLaunchImages(directory: nil)
        #expect(await images.hold("tab_chat", try Self.bitmap(), size: NSSize(width: 240, height: 180), appearance: nil))
        #expect(images.take("tab_chat", size: NSSize(width: 240.25, height: 179.75)) != nil,
                "a pane a quarter of a point off the picture's own got no picture")
    }

    /// A picture the pane may not draw for its page now (no alpha over a page that is see-through now) is not handed
    /// out, and it was lost to that ask all the same. It stays kept for the pane that may draw it.
    @Test func aPictureThePaneMayNotDrawStaysKept() async throws {
        let images = AgentPaneLaunchImages(directory: nil)
        let size = NSSize(width: 4, height: 4)
        #expect(await images.hold("tab_chat", try Self.bitmap(), size: size, appearance: nil))

        #expect(images.takePicture("tab_chat", size: size, where: { _ in false }) == nil, "a picture the pane may not draw was handed out")
        #expect(images.heldFrameCounts.count == 1, "the ask that may not draw the picture removed it")
        let picture = try #require(images.takePicture("tab_chat", size: size), "the pane that may draw the picture got none")
        #expect(picture.page == CGRect(origin: .zero, size: size) && picture.pane == size, "a whole-area picture does not fill its area: \(picture.page) \(picture.pane)")
    }

    #if DEBUG
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// The pane's content area in these tests: the size a tab's pane asks the store with. The page's view fills it.
    private static let area = NSSize(width: 240, height: 180)

    /// A bitmap of `width` by `height` pixels, clear but for one opaque square: a see-through page's picture.
    private static func clearBitmap(width: Int, height: Int) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        // Cleared on purpose: a context made with no data does not promise zeroed pixels.
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: min(width, 16), height: min(height, 16)))
        return try #require(context.makeImage())
    }

    /// What `Page.captureScreenshot` answers for an opaque page whose web contents are `size` points, at two pixels
    /// a point: a JPEG of the viewport, as base64.
    private static func viewportJPEG(_ size: NSSize) throws -> String {
        let image = try bitmap(width: Int(size.width) * 2, height: Int(size.height) * 2)
        return try #require(NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [:])).base64EncodedString()
    }

    /// A chat shown in Chromium, laid out at ``area`` out of any window (a chat not on screen, as a released one
    /// is), whose engine answers a picture of its viewport: nothing of the pane's own picture path is replaced.
    private static func chromiumChat(answering capture: String? = nil) async throws -> AgentPaneView {
        _ = NSApplication.shared
        let terminations = AgentPageTerminations()
        terminations.afterTurn = { _ in }
        terminations.writeMarker = { _, _, _ in }
        let hosting = FakeChromiumHosting()
        let root = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: "s-held"),
                                              source: .bundled(root), pageHost: true, testRoot: true,
                                              chromium: hosting, terminations: terminations))
        if let page = view.page { await page.chromiumStart?.value }
        view.frame = NSRect(origin: .zero, size: area)
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        let engine = try #require(hosting.made.last, "setup: the chat's page was not made in Chromium")
        let picture = try capture ?? viewportJPEG(area)
        engine.answer = { method, _ in method == "Page.captureScreenshot" ? #"{"data":"\#(picture)"}"# : nil }
        return view
    }

    /// The ground the fault stands on, so a test here fails for its own reason only: the chat shows in Chromium, its
    /// page view is a point taller than the content area, and its page is opaque (a see-through page keeps no JPEG).
    private static func requireChromiumChat(_ view: AgentPaneView) throws {
        try #require(view.pageDrawsOverCovers && view.debugShowsChromium, "setup: the chat does not show in Chromium")
        try #require(view.page?.bounds.size == NSSize(width: area.width, height: area.height + 1),
                     "setup: the Chromium page view is not a point taller than the content area: \(String(describing: view.page?.bounds.size))")
        let flat = NSImage(cgImage: try bitmap(), size: NSSize(width: 4, height: 4))
        try #require(AgentPaneView.savedPictureCovers(flat, newTab: false, in: view), "setup: the chat page is see-through here, so it keeps no picture")
    }

    /// 2026-12-07: a released chat in Chromium came back to its loading state because its kept picture was matched by
    /// the pane's size. Released with its engine's own picture and shown again in a pane of the same size, it gets
    /// that picture, kept for that content area and placed where its pixels lie.
    @Test func aChromiumChatReleasedAndShownAgainAtTheSamePaneSizeGetsItsPicture() async throws {
        let view = try await Self.chromiumChat()
        defer { view.close() }
        try Self.requireChromiumChat(view)
        let images = AgentPaneLaunchImages(directory: nil)

        // The release, as the app runs it for a chat: no frame is required of it, and the engine's own picture is taken.
        let released = await AgentPaneHibernationCapture(view: view).capture(
            key: "tab_chat", images: images, requiresFrame: false,
            wake: { _ in AgentPaneWakeState() },
            snapshot: { await AgentPaneHibernationCapture(view: $0).frame() })
        #expect(released.kept == nil)
        try #require(images.heldFrameCounts.count == 1, "setup: the released chat's picture was not kept")

        // The chat shows again: its tab's pane asks with the size and look of its content area, which this view fills.
        let picture = try #require(images.takeCoveringPicture("tab_chat", newTab: false, size: view.bounds.size,
                                                             appearance: view.launchImageAppearance, in: view),
                                   "the released chat came back to its loading state: its kept picture was not found by its pane's size")
        #expect(abs(picture.pane.width - Self.area.width) <= 0.5 && abs(picture.pane.height - Self.area.height) <= 0.5,
                "the picture is not of this content area: \(picture.pane)")
        #expect(picture.page.size == picture.image.size, "the picture's place is not as large as the picture: \(picture.page) \(picture.image.size)")
        #expect(picture.page == view.pictureArea, "the picture's place is not where the chat's web contents lie: \(picture.page)")
    }

    /// 2026-12-07: the picture a Chromium page gives is of its web contents, which start a point under the page view's
    /// top edge, and it was declared at the page view's size: a point taller than what its pixels show, and so never
    /// the size of the content area it was kept for. A page's picture is as large as its web contents.
    @Test func aChromiumChatsPictureIsAsLargeAsItsWebContents() async throws {
        let view = try await Self.chromiumChat()
        defer { view.close() }
        try Self.requireChromiumChat(view)

        let picture = try #require(await view.pageImage(for: .released), "setup: the chat gave no picture")
        let pixels = try #require(picture.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(picture.size == view.pictureArea.size, "the picture is declared at \(picture.size), its web contents are \(view.pictureArea.size)")
        // The engine drew two pixels a point both ways: a picture declared taller than its pixels is not.
        let across = CGFloat(pixels.width) / picture.size.width, down = CGFloat(pixels.height) / picture.size.height
        #expect(abs(across - down) < 0.001, "the picture has \(across) pixels a point across and \(down) down")
    }

    /// The same miss for a page under a native row: a New Tab page's picture is the page under its address row,
    /// shorter than the content area by the row, so it was kept at one size and asked for at another. Found by the
    /// area's size, it says where its pixels go: under the row.
    @Test func aNewTabPageReleasedUnderItsRowGetsItsPictureUnderTheRow() async throws {
        _ = NSApplication.shared
        let root = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
                                              source: .bundled(root), pageHost: false, testRoot: true,
                                              chromium: nil))
        defer { view.close() }
        view.frame = NSRect(origin: .zero, size: Self.area)
        view.topBar.reserveHeight { 40 }
        view.layoutSubtreeIfNeeded()
        let place = CGRect(x: 0, y: 40, width: Self.area.width, height: Self.area.height - 40)
        try #require(view.pictureArea == place, "setup: the page does not lie under a 40 pt row: \(view.pictureArea)")
        // The engine's picture of the page, its web contents at their size: WebKit pictures no page out of a window.
        let contents = NSImage(cgImage: try Self.clearBitmap(width: Int(place.width) * 2, height: Int(place.height) * 2), size: place.size)
        view.snapshotPage = { contents }
        let images = AgentPaneLaunchImages(directory: nil)

        // The release, as the app runs it for an untouched New Tab page: it goes only with its picture.
        let released = await AgentPaneHibernationCapture(view: view).capture(
            key: "tab_new", images: images, requiresFrame: true,
            wake: { _ in AgentPaneWakeState() },
            snapshot: { await AgentPaneHibernationCapture(view: $0).frame() })
        #expect(released.kept == nil, "the New Tab page was kept: \(released.kept ?? "")")
        try #require(images.heldFrameCounts.count == 1, "setup: the released page's picture was not kept")

        let picture = try #require(images.takeCoveringPicture("tab_new", newTab: true, size: view.bounds.size,
                                                             appearance: view.launchImageAppearance, in: view),
                                   "the released New Tab page came back with no picture: it was not found by its pane's size")
        #expect(picture.page == place, "the picture does not draw under the row: \(picture.page)")
        #expect(picture.page.size == picture.image.size, "the picture's place is not as large as the picture: \(picture.page) \(picture.image.size)")
        #expect(abs(picture.pane.width - Self.area.width) <= 0.5 && abs(picture.pane.height - Self.area.height) <= 0.5,
                "the picture is not of this content area: \(picture.pane)")
    }

    /// The points of the page's bottom that these tests paint as its composer.
    private static let composer: CGFloat = 20

    /// A bitmap of `width` by `height` pixels, blue with its bottom `band` rows red: a page with its composer at the bottom.
    private static func pageWithComposer(width: Int, height: Int, band: Int) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: band)) // y runs up: the bottom rows
        return try #require(context.makeImage())
    }

    /// Whether each row of `image`, from the top, is the composer's red at its middle pixel. `image` is drawn into
    /// `rect` (pixels, y up) of a bitmap of `pixels`, with no smoothing, as a layer at the screen's scale shows it.
    private static func composerRows(of image: CGImage, in rect: CGRect, pixels: (width: Int, height: Int)) throws -> [Bool] {
        let context = try #require(CGContext(data: nil, width: pixels.width, height: pixels.height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1)) // neither color of the page: a row the picture leaves bare
        context.fill(CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
        context.interpolationQuality = .none
        context.draw(image, in: rect)
        let data = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        // The bitmap's first row in memory is its top row.
        return (0..<pixels.height).map { row in
            let pixel = data + row * context.bytesPerRow + (pixels.width / 2) * 4
            return pixel[0] > 150 && pixel[2] < 120 // red, with room for a lossy copy of the picture
        }
    }

    /// 2026-12-07: a chat's kept picture has to lie on the page it stands in for, to the pixel: the composer the person
    /// types in must not move when the live page takes over. Declared a point taller than its pixels, a Chromium
    /// picture was laid over the page stretched, its rows a fraction of a point off, more the higher up. Drawn where
    /// it says (its `page` rectangle, at its own size), a released chat's picture has every row of the composer where
    /// the engine drew it.
    @Test func aChromiumChatsKeptPictureLiesOnItsLivePageToThePixelAtTheComposer() async throws {
        let scale = 2
        let pixels = (width: Int(Self.area.width) * scale, height: Int(Self.area.height) * scale)
        let band = Int(Self.composer) * scale
        // What the engine draws in its viewport: the live page, pixel for pixel. A PNG, so no row of it is smoothed.
        let live = try Self.pageWithComposer(width: pixels.width, height: pixels.height, band: band)
        let png = try #require(NSBitmapImageRep(cgImage: live).representation(using: .png, properties: [:])).base64EncodedString()
        let view = try await Self.chromiumChat(answering: png)
        defer { view.close() }
        try Self.requireChromiumChat(view)
        let images = AgentPaneLaunchImages(directory: nil)
        let released = await AgentPaneHibernationCapture(view: view).capture(
            key: "tab_chat", images: images, requiresFrame: false,
            wake: { _ in AgentPaneWakeState() },
            snapshot: { await AgentPaneHibernationCapture(view: $0).frame() })
        #expect(released.kept == nil)
        let picture = try #require(images.takeCoveringPicture("tab_chat", newTab: false, size: view.bounds.size,
                                                             appearance: view.launchImageAppearance, in: view),
                                   "the released chat has no kept picture to compare")
        let kept = try #require(picture.image.cgImage(forProposedRect: nil, context: nil, hints: nil))

        // The live page: the engine's pixels in the web contents' rectangle of the content area.
        let contents = view.pictureArea
        let liveRows = try Self.composerRows(
            of: live, in: CGRect(x: contents.minX * CGFloat(scale), y: (Self.area.height - contents.maxY) * CGFloat(scale),
                                 width: contents.width * CGFloat(scale), height: contents.height * CGFloat(scale)), pixels: pixels)
        // The kept picture as its pane draws it: at its `page` origin (top-left, y down), at the size it declares.
        let keptRows = try Self.composerRows(
            of: kept, in: CGRect(x: picture.page.minX * CGFloat(scale), y: (Self.area.height - picture.page.minY - picture.image.size.height) * CGFloat(scale),
                                 width: picture.image.size.width * CGFloat(scale), height: picture.image.size.height * CGFloat(scale)), pixels: pixels)

        try #require(liveRows.filter { $0 }.count == band && liveRows.suffix(band).allSatisfy { $0 }, "setup: the live page's composer is not its bottom \(band) rows")
        let firstLive = liveRows.firstIndex(of: true), firstKept = keptRows.firstIndex(of: true)
        #expect(firstKept == firstLive, "the composer starts at row \(String(describing: firstKept)) in the kept picture and at row \(String(describing: firstLive)) on the live page")
        #expect(keptRows == liveRows, "the kept picture's composer rows are not the live page's")
    }
    #endif
}
