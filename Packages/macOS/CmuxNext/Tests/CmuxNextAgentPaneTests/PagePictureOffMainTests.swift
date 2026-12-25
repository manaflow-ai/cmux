#if DEBUG
import AppKit
import CmuxNextPagesTestSupport
import Testing
@testable import CmuxNextAgentPane
@testable import CmuxNextPages

/// A chat page's picture (the document cover's last frame, the next launch's first frame, a parked or released
/// chat's stand-in) is drawn off the main thread, and what its pane gets back is a finished bitmap.
///
/// 2026-12-07, two minutes of opening chats in a session of 1,500 workspaces: 24 of 128 main-thread stalls (2.0 s, 50
/// to 170 ms each) were the page's picture drawn into a full-size bitmap on the main actor. The engine hands the
/// picture over encoded (Chromium: a JPEG), so the decode ran inside that draw too.
@MainActor
struct PagePictureOffMainTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// A chat pane whose engine hands back `snapshot` as the page's picture.
    private static func pane(snapshot: NSImage?) throws -> AgentPaneView {
        _ = NSApplication.shared
        let terminations = AgentPageTerminations()
        terminations.afterTurn = { _ in }
        terminations.writeMarker = { _, _, _ in }
        let root = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: "s-picture"),
                                              source: .bundled(root), pageHost: true, testRoot: true,
                                              chromium: nil, terminations: terminations))
        view.snapshotPage = { snapshot }
        return view
    }

    /// A picture as an engine hands it over: a JPEG behind an `NSImage`, at two pixels a point, not decoded yet.
    private static func encoded(width: Int = 64, height: Int = 48) throws -> NSImage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let filled = try #require(context.makeImage())
        let jpeg = try #require(NSBitmapImageRep(cgImage: filled).representation(using: .jpeg, properties: [:]))
        let image = try #require(NSImage(data: jpeg))
        image.size = NSSize(width: width / 2, height: height / 2)
        return image
    }

    /// Whether `image` is still an encoded picture (it names the file type it decodes from): its pixels are made
    /// where it is first drawn, which for a layer's contents is the main thread.
    private static func isEncoded(_ image: NSImage) -> Bool {
        image.cgImage(forProposedRect: nil, context: nil, hints: nil)?.utType != nil
    }

    @Test func aPagesPictureIsDrawnOffTheMainThreadAndComesBackAFinishedBitmap() async throws {
        let snapshot = try Self.encoded()
        try #require(Self.isEncoded(snapshot), "the stand-in for the engine's picture is not an encoded one")
        let view = try Self.pane(snapshot: snapshot)
        defer { view.page?.close() }

        let picture = try #require(await view.pageImage(for: .cover))

        #expect(view.pictureCounts.drawnOnMain == 0, "the main thread drew the page's picture")
        #expect(view.pictureCounts.drawnOffMain == 1, "the page's picture was not drawn into a bitmap of its own")
        #expect(!Self.isEncoded(picture), "the pane got an encoded picture: it decodes where a layer first draws it")
        #expect(picture.size == snapshot.size)
        let pixels = try #require(picture.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(pixels.width == 64 && pixels.height == 48)
    }

    /// Every caller's picture goes the same way: none is drawn on the main thread, however many are taken.
    @Test func noCallersPictureIsDrawnOnTheMainThread() async throws {
        let view = try Self.pane(snapshot: try Self.encoded())
        defer { view.page?.close() }
        for use in PagePictureCounts.Use.allCases {
            let picture = try #require(await view.pageImage(for: use))
            #expect(!Self.isEncoded(picture), "\(use.rawValue): the pane got an encoded picture")
        }
        #expect(view.pictureCounts.drawnOnMain == 0, "the main thread drew \(view.pictureCounts.drawnOnMain) page pictures")
        #expect(view.pictureCounts.drawnOffMain == PagePictureCounts.Use.allCases.count)
    }

    /// The count a person reads to say who pictures a page and how often (`debug.agent_pane pacer`'s `pictures`).
    @Test func eachPictureIsCountedByWhoAsked() async throws {
        let view = try Self.pane(snapshot: try Self.encoded())
        defer { view.page?.close() }
        for use in [PagePictureCounts.Use.cover, .cover, .launch, .parked, .released] { _ = await view.pageImage(for: use) }
        #expect(view.pictureCounts.asked == [.cover: 2, .launch: 1, .parked: 1, .released: 1])
        let report = view.pictureCounts.report
        #expect(report["asked_cover"] == 2 && report["asked_launch"] == 1 && report["asked_parked"] == 1 && report["asked_released"] == 1)
        #expect(view.debugPacerState["pictures"] as? [String: Int] == report)
    }

    /// A hover card's picture is counted apart: in Chromium it is a PNG of the whole page that the engine encodes on
    /// the main thread, once for each chat that leaves the screen on a tab or workspace switch.
    @Test func aHoverCardsPictureIsCountedApart() async throws {
        let view = try Self.pane(snapshot: try Self.encoded())
        defer { view.page?.close() }
        _ = await view.cardPicture(maxPixelWidth: 640)
        _ = await view.cardPicture(maxPixelWidth: 640)
        #expect(view.pictureCounts.cards == 2)
        #expect(view.pictureCounts.report["asked_card"] == 2)
        #expect(view.pictureCounts.asked.isEmpty, "a hover card's picture was counted as a page picture")
    }

    @Test func aPictureTheEngineNeverGaveIsAskedForAndNotDrawn() async throws {
        let view = try Self.pane(snapshot: nil)
        defer { view.page?.close() }
        #expect(await view.pageImage(for: .parked) == nil)
        #expect(view.pictureCounts.asked == [.parked: 1])
        #expect(view.pictureCounts.drawnOnMain == 0 && view.pictureCounts.drawnOffMain == 0)
    }

    private static func screenshotJSON(pngWithClearAreas: Bool, width: Int = 64, height: Int = 48) throws -> String {
        let alpha = pngWithClearAreas ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: alpha.rawValue))
        if pngWithClearAreas {
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
            context.fill(CGRect(x: 0, y: height - 16, width: 16, height: 16))
        } else {
            context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        let image = try #require(context.makeImage())
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(
            using: pngWithClearAreas ? .png : .jpeg, properties: [:]
        ))
        return #"{"data":"\#(data.base64EncodedString())"}"#
    }

    private static func chromiumPane(newTab: AgentPaneNewTab? = nil) async throws -> (AgentPaneView, FakeChromiumPage) {
        _ = NSApplication.shared
        let terminations = AgentPageTerminations()
        terminations.afterTurn = { _ in }
        terminations.writeMarker = { _, _, _ in }
        let root = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let model = AgentPaneModel(host: NoHost(), sessionId: newTab == nil ? "s-chromium-picture" : nil, newTab: newTab)
        let view = try #require(AgentPaneView(model: model, source: .bundled(root), pageHost: true, testRoot: true,
                                              chromium: hosting, terminations: terminations))
        view.frame = NSRect(x: 0, y: 0, width: 32, height: 25)
        view.page?.frame = view.bounds
        await view.page?.chromiumStart?.value
        let chromium = try #require(hosting.made.first)
        return (view, chromium)
    }

    /// Regression: see-through Chromium panes used to return nil from `pageImage(for:)` because
    /// `snapshot()` captures a JPEG without alpha, leaving `agent-pane-images/` empty and breaking
    /// both relaunch covers and `CEFLaunchPrefetch`. They now capture via `clearAreaSnapshot()`
    /// (`Page.captureScreenshot` format=png) and preserve clear pixels off the main thread.
    @Test func aSeeThroughChromiumPaneCapturesAlphaPreservingCover() async throws {
        let (view, chromium) = try await Self.chromiumPane(newTab: AgentPaneNewTab(kind: .agent))
        defer { view.page?.close() }
        #expect(!view.snapshotKeepsClearAreas)
        let pngJSON = try Self.screenshotJSON(pngWithClearAreas: true)
        var formats: [String] = []
        chromium.answer = { method, params in
            guard method == "Page.captureScreenshot" else { return nil }
            formats.append((params["format"] as? String) ?? "")
            return pngJSON
        }

        let picture = try #require(await view.pageImage(for: .launch))
        #expect(formats == ["png"])
        #expect(view.pictureCounts.drawnOnMain == 0)
        #expect(view.pictureCounts.drawnOffMain == 1)
        #expect(!Self.isEncoded(picture))
        #expect(AgentPaneView.savedPictureCovers(picture, newTab: true, in: view))
        let rep = NSBitmapImageRep(cgImage: try #require(picture.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        #expect(try #require(rep.colorAt(x: 4, y: 4)).alphaComponent == 1)
        #expect(try #require(rep.colorAt(x: 40, y: 30)).alphaComponent == 0)
    }

    /// Safety invariant: if a see-through Chromium pane's capture lacks alpha, `pageImage(for:)` still refuses it.
    @Test func aSeeThroughChromiumPaneStillRejectsAnOpaquePicture() async throws {
        let (view, chromium) = try await Self.chromiumPane(newTab: AgentPaneNewTab(kind: .agent))
        defer { view.page?.close() }
        let jpegJSON = try Self.screenshotJSON(pngWithClearAreas: false)
        chromium.answer = { method, _ in method == "Page.captureScreenshot" ? jpegJSON : nil }
        #expect(await view.pageImage(for: .launch) == nil)
    }

    /// Opaque Chromium panes keep the fast JPEG `snapshot()` path without paying PNG encode cost.
    @Test func anOpaqueChromiumPaneKeepsTheFastSnapshotPath() async throws {
        let (view, chromium) = try await Self.chromiumPane(newTab: nil)
        defer { view.page?.close() }
        #expect(!view.snapshotKeepsClearAreas)
        let jpegJSON = try Self.screenshotJSON(pngWithClearAreas: false)
        var formats: [String] = []
        chromium.answer = { method, params in
            guard method == "Page.captureScreenshot" else { return nil }
            formats.append((params["format"] as? String) ?? "")
            return jpegJSON
        }

        let picture = try #require(await view.pageImage(for: .launch))
        #expect(formats == ["jpeg"])
        #expect(!Self.isEncoded(picture))
    }
}
#endif
