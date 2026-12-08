import AppKit
@testable import CmuxNextBrowser
import Testing
import WebKit

/// Copy Picture in Annotate Page (CMUX-2261): a box, a drawn area or the visible page, framed on a
/// backdrop and put on the clipboard.
@MainActor @Suite struct BrowserPagePictureTests {
    private func message(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }

    @Test func thePageAsksWithARectInViewportPoints() throws {
        let asked = try message(["type": "picture", "x": 10, "y": 20.5, "width": 300, "height": 120, "viewport": 1000])
        #expect(BrowserPagePicture.request(asked) == .init(rect: CGRect(x: 10, y: 20.5, width: 300, height: 120), viewportWidth: 1000))
        #expect(BrowserPagePicture.request(try message(["type": "measure", "k": "snap"])) == nil, "Measure's own")
        #expect(BrowserPagePicture.request(try message(["type": "picture", "x": 0, "y": 0, "width": 0, "height": 5, "viewport": 10])) == nil,
                "an empty part")
        #expect(BrowserPagePicture.request(try message(["type": "picture", "x": 0, "y": 0, "width": 5])) == nil, "a part without a size")
    }

    /// The part keeps its pixels (2x: 300 points are 600 pixels) inside a margin on every side.
    @Test func thePartIsFramedWithAMarginOnEverySide() throws {
        let page = try #require(Self.page(width: 2000, height: 1200))
        let request = BrowserPagePicture.Request(rect: CGRect(x: 100, y: 50, width: 300, height: 200), viewportWidth: 1000)
        let framed = try #require(BrowserPagePicture.framed(page, request))
        let margin = 64 // 32 points at 2x: 6% of 600 pixels is less than the 32-point floor
        #expect(framed.width == 600 + margin * 2)
        #expect(framed.height == 400 + margin * 2)
        #expect(BrowserPagePicture.png(framed)?.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true, "PNG")
        let offPage = BrowserPagePicture.Request(rect: CGRect(x: 5000, y: 0, width: 10, height: 10), viewportWidth: 1000)
        #expect(BrowserPagePicture.framed(page, offPage) == nil, "a part off the page is no picture")
    }

    /// Whether this process reaches a pasteboard server: a fleet test step often does not, and there every write
    /// fails and every read returns nil (`AttachmentSourceTests.hasPasteboard`; aws-m4pro-3, 2026-12-08).
    nonisolated private static let hasPasteboard: Bool = {
        let board = NSPasteboard(name: NSPasteboard.Name("cmux-page-picture-probe-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        return board.setString("probe", forType: .string) && board.string(forType: .string) == "probe"
    }()

    @Test(.enabled(if: hasPasteboard, "needs a pasteboard server"))
    func copyPutsThePictureOnThePasteboardAndTellsThePage() async throws {
        let tab = MockBrowserEngine().makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/")))
        defer { tab.close() }
        tab.snapshotPixelSize = CGSize(width: 800, height: 600)
        let board = NSPasteboard(name: NSPasteboard.Name("cmux-page-picture-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let request = BrowserPagePicture.Request(rect: CGRect(x: 0, y: 0, width: 400, height: 300), viewportWidth: 400)
        #expect(await BrowserPagePicture.copy(request, from: tab, to: board))
        let png = try #require(board.data(forType: .png))
        let image = try #require(NSBitmapImageRep(data: png))
        #expect(image.pixelsWide > 800 && image.pixelsHigh > 600, "the whole page, framed")
        let told = tab.commands.compactMap { if case .evaluate(let script) = $0 { script } else { nil } }
        #expect(told.contains { $0.contains("prepareCapture") }, "design mode's outlines leave the capture")
        #expect(told.contains { $0.contains("pictureCopied(true)") })
    }

    private static func page(width: Int, height: Int) -> CGImage? {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.setFillColor(gray: 0.8, alpha: 1)
        context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context?.makeImage()
    }
}

/// The runtime's half, run for real in a WebKit page: Shift-P asks for the visible page.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct BrowserPagePictureRuntimeTests {
    final class Messages: NSObject, WKScriptMessageHandler {
        var bodies: [[String: Any]] = []
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let body = message.body as? [String: Any] { bodies.append(body) }
        }
    }

    @Test func shiftPAsksForTheVisiblePageAndTheBadgeSaysCopied() async throws {
        let configuration = WKWebViewConfiguration(), messages = Messages()
        let world = WKContentWorld.world(name: "cmux-page-picture-test")
        configuration.userContentController.add(messages, contentWorld: world, name: BrowserDesignModeScript.channel)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 400), configuration: configuration)
        view.loadHTMLString("<html><body><h1 id='title'>Example</h1></body></html>", baseURL: URL(string: "https://example.com/"))
        try await until("the page loaded") {
            (try? await view.evaluateJavaScript("document.readyState === 'complete' && !!document.getElementById('title')") as? Bool) == true
        }
        _ = try await view.evaluateJavaScript(try BrowserDesignModeScript().enableScript(chromium: false) + "; true", in: nil, contentWorld: world)
        _ = try await view.evaluateJavaScript("""
            document.dispatchEvent(new KeyboardEvent("keydown", { key: "P", shiftKey: true, bubbles: true, cancelable: true })); true
            """, in: nil, contentWorld: world)
        try await until("the page asked for a picture") { messages.bodies.contains { $0["type"] as? String == "picture" } }
        let asked = try #require(messages.bodies.first { $0["type"] as? String == "picture" })
        let request = try #require(BrowserPagePicture.request(try JSONSerialization.data(withJSONObject: asked)))
        #expect(request.rect == CGRect(x: 0, y: 0, width: 640, height: 400), "the visible page")
        #expect(request.viewportWidth == 640)
        let told = try await view.evaluateJavaScript("globalThis.__cmuxDesignMode.pictureCopied(true)", in: nil, contentWorld: world) as? Bool
        #expect(told == true)
    }

    private func until(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out: \(what)")
    }
}
