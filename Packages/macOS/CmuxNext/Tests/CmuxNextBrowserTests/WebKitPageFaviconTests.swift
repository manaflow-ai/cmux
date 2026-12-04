import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Network
import Testing

/// T5 review: a Spotify tab moved to WebKit showed the globe, as did any WebKit tab on a site no Chromium tab had
/// fetched an icon for: the app's cookieless fetch goes through the egress gate, which refuses the site's host in dev
/// and nightly builds (`egress.unlisted host=open.spotify.com site=CmuxNextRemoteFetch.GuardedRemoteFetch`). A
/// WebKit page now fetches its own icon, as a Chromium tab does through its request context. The page here is on
/// loopback, which the app's fetch always refuses: an icon means the page fetched it.
@MainActor @Suite(.closesItsWindows, .serialized, .timeLimit(.minutes(2))) struct WebKitPageFaviconTests {
    @Test func aWebKitPageShowsTheIconItsDocumentNames() async throws {
        let server = try await IconServer.start()
        defer { server.stop() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer {
            window.orderOut(nil)
            window.close()
        }
        let engine = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory())  // the tab holds its engine weakly
        let page = engine.makeWebKitTab()
        defer { page.close() }
        window.contentView = page.contentView
        page.load(server.url("/"))

        let icon = server.url("/icon.png")
        try await Self.until("the page names its icon and the tab has it") { page.state.faviconURL == icon && page.favicon != nil }
        #expect(BrowserFaviconLoader.shared.cachedFavicon(at: icon, profile: page.profileID) != nil, "kept for the strip's read")
        // Another origin's icon (an address bar row's) is not fetched by this page; the app's fetch refuses loopback.
        let otherOrigin = try #require(URL(string: "http://localhost:\(server.port)/icon.png"))
        #expect(await page.fetchFavicon(otherOrigin) == nil)
    }

    @Test func thePageFetchesOnlyItsNamedIconOrItsOwnOrigin() throws {
        let page = try #require(URL(string: "https://open.spotify.com/embed/track/1"))
        let named = try #require(URL(string: "https://open.spotifycdn.com/cdn/images/favicon32.png"))
        #expect(WebKitPageFavicon.fetchesInPage(named, page: page, named: named))
        #expect(WebKitPageFavicon.fetchesInPage(try #require(URL(string: "https://open.spotify.com/favicon.ico")), page: page, named: nil))
        #expect(WebKitPageFavicon.fetchesInPage(try #require(URL(string: "https://open.spotify.com:443/favicon.ico")), page: page, named: nil))
        #expect(!WebKitPageFavicon.fetchesInPage(named, page: page, named: nil))
        #expect(!WebKitPageFavicon.fetchesInPage(try #require(URL(string: "http://open.spotify.com/favicon.ico")), page: page, named: nil))
        #expect(!WebKitPageFavicon.fetchesInPage(try #require(URL(string: "data:image/png;base64,AA==")), page: page, named: nil))
    }

    @Test func theFetchAnswerReadsAsBytes() {
        #expect(WebKitPageFavicon.data(fromDataURL: "data:image/x-icon;base64,AAEC") == Data([0, 1, 2]))
        #expect(WebKitPageFavicon.data(fromDataURL: "data:image/png,AAEC") == nil)
        #expect(WebKitPageFavicon.data(fromDataURL: "AAEC") == nil)
    }

    private static func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))  // test-only: WebKit loads the page and its icon on its own
        }
        Issue.record("timed out: \(what)")
        throw BrowserTabError.timedOut(what)
    }

    /// Serves `/`, a page that names `/icon.png`, and a 32 px PNG at `/icon.png`.
    nonisolated final class IconServer: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "cn-webkit-favicon")
        private(set) var port: UInt16 = 0
        private var ready: Bool?
        private let png: Data

        private init(listener: NWListener, png: Data) {
            self.listener = listener
            self.png = png
        }

        static func start() async throws -> IconServer {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let server = IconServer(listener: try NWListener(using: parameters), png: try makePNG())
            server.listener.newConnectionHandler = { [server] connection in server.serve(connection) }
            let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
                // The handler runs on the server's queue only, so it reads and sets `ready` there.
                server.listener.stateUpdateHandler = { [server] state in
                    guard server.ready == nil else { return }
                    switch state {
                    case .ready:
                        server.ready = true
                        continuation.resume(returning: server.listener.port?.rawValue ?? 0)
                    case .failed(let error):
                        server.ready = false
                        continuation.resume(throwing: error)
                    default: break
                    }
                }
                server.listener.start(queue: server.queue)
            }
            server.port = port
            return server
        }

        func url(_ path: String) -> URL {
            URL(string: "http://127.0.0.1:\(port)\(path)")! // swiftlint:disable:this force_unwrapping
        }

        func stop() { listener.cancel() }

        private static func makePNG() throws -> Data {
            let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4,
                                                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            for x in 0..<32 { for y in 0..<32 { rep.setColor(.systemGreen, atX: x, y: y) } }
            return try #require(rep.representation(using: .png, properties: [:]))
        }

        private func serve(_ connection: NWConnection) {
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, _, _ in
                let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                let (type, body): (String, Data) = path == "/icon.png"
                    ? ("image/png", png)
                    : ("text/html", Data("<!doctype html><title>icon</title><link rel='icon' href='/icon.png' sizes='32x32'><p>icon</p>".utf8))
                let head = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}
