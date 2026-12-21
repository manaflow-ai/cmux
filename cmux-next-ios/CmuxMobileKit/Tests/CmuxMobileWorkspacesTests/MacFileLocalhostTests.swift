#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileTransport
import Darwin
import Foundation
import Network
import Testing
import UIKit
import WebKit
@testable import CmuxMobileBrowserStream
@testable import CmuxMobileWorkspaces

/// A Mac file's page (`file:///…/report/index.html`, opened on the phone as a `cmux-mac-file:` page)
/// that uses the Mac's dev server at `http://localhost:<port>`: its pictures, its video (read in
/// ranges), its API, a tapped link and a link that opens a new window, all through this iPhone's
/// real `LocalhostForwarder` and its request gate, to a fake dev server on the far side of each
/// `localhost` channel. Addresses are `127.0.0.1`: the test runner has no App Transport Security
/// exception for the name `localhost` (the app has `NSAllowsLocalNetworking`).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5))) struct MacFileLocalhostTests {
    static let mac = "mac-studio"

    /// A tab of the Mac `mac` that reads its Mac's files from this device (root `/`) and forwards
    /// `localhost` to `server`.
    func tabs(_ server: MacDevServer, forwards: Bool = true) -> NativeBrowserTabs {
        let native = NativeBrowserTabs.unsaved()
        native.macFiles = DirectoryMacFileReader(root: URL(filePath: "/"))
        native.forwarder = LocalhostForwarder { _, port in server.channel(port: port) }
        native.macForwardsLocalhost = { _ in forwards }
        return native
    }

    /// The report: a picture, a video and an API call on port `p`, a script beside it that calls
    /// port `r` (named nowhere in the page itself), a link to `p` and a new-window link to `q`.
    static func report(p: UInt16, q: UInt16, r: UInt16) throws -> URL {
        let root = try MacFilePageTests.folder("localhost")
        try MacFilePageTests.write("""
        fetch('http://127.0.0.1:\(r)/late.json').then(r => r.json())
          .then(j => window.__checks.push('script:' + j.rows), e => window.__checks.push('script-error:' + e));
        """, "report/app.js", in: root)
        try MacFilePageTests.write("""
        <!doctype html><html><head><meta charset=utf-8><title>Report</title>
        <script>window.__checks = []; window.__checksExpected = 2;</script>
        <script src="app.js"></script>
        </head><body>
        <img id=pic src="http://127.0.0.1:\(p)/pic.png">
        <video id=clip src="http://127.0.0.1:\(p)/clip.mp4" muted playsinline preload="metadata"></video>
        <p><a id=tap href="http://127.0.0.1:\(p)/next.html">Next</a>
        <p><a id=blank target="_blank" href="http://127.0.0.1:\(q)/other.html">Other</a>
        <script>
          fetch('http://127.0.0.1:\(p)/data.json').then(r => r.json())
            .then(j => window.__checks.push('fetch:' + j.rows), e => window.__checks.push('fetch-error:' + e));
        </script>
        </body></html>
        """, "report/index.html", in: root)
        return URL(filePath: root.appending(path: "report/index.html").path)
    }

    func open(_ native: NativeBrowserTabs, _ file: URL) async -> BrowserTabModel {
        await NativeBrowserTabTests.warmWebKit()
        let model = native.open(tab: "report", macID: Self.mac, at: file)
        // On screen, as a tab is: WebKit loads no media in a page that is in no window.
        MacFilePageTests.show(model.webView)
        await until { model.problem != nil || model.webView.isLoading || model.webView.url != nil }
        await until(seconds: 60) { model.problem != nil || (!model.isLoading && model.title == "Report") }
        return model
    }

    func until(seconds: Double = 20, _ check: () -> Bool) async {
        let end = ContinuousClock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while !check(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// Clicks a link of the page as a tap does (a click on the anchor: WebKit's `linkActivated`; a
    /// script the app runs counts as the person's gesture).
    func click(_ model: BrowserTabModel, _ id: String) async throws {
        _ = try await model.webView.callAsyncJavaScript("document.getElementById(id).click()",
                                                         arguments: ["id": id], contentWorld: .page)
    }

    // MARK: Everything the page loads from the Mac's dev server

    @Test func aMacFilePageLoadsItsDevServersPictureVideoAndAPI() async throws {
        let server = MacDevServer()
        let native = tabs(server)
        let (p, q, r) = (try NativeBrowserTabTests().freePort(), try NativeBrowserTabTests().freePort(), try NativeBrowserTabTests().freePort())
        let model = await open(native, try Self.report(p: p, q: q, r: r))
        defer { native.drop(tab: "report", macID: Self.mac) }
        #expect(model.problem == nil)
        #expect(model.title == "Report")
        let page = try await MacFilePageTests.loaded(model.webView)
        let seen = server.summary
        let refused = native.forwarder?.counts.refused ?? -1
        #expect(page.images == 1 && page.imagesOK == 1, "the picture: \(page); the server saw \(seen); refused \(refused)")
        #expect(page.media == 1 && page.mediaOK == 1, "the video: \(page); the server saw \(seen); refused \(refused)")
        #expect(page.checks.contains("fetch:3"), "the page's API call: \(page.checks); the server saw \(seen); refused \(refused)")
        #expect(page.checks.contains("script:7"), "a port only its script names: \(page.checks); the server saw \(seen); refused \(refused)")
        #expect(server.ranged("/clip.mp4"), "the video is read in ranges: \(seen)")
        #expect(refused == 0, "no request of the Mac's own page is refused: \(seen)")
        #expect(native.forwarder?.ports.isSuperset(of: [p, q, r]) == true, "\(String(describing: native.forwarder?.ports))")
    }

    // MARK: Links

    @Test func aTappedLinkOpensTheDevServersPage() async throws {
        let server = MacDevServer()
        let native = tabs(server)
        let (p, q, r) = (try NativeBrowserTabTests().freePort(), try NativeBrowserTabTests().freePort(), try NativeBrowserTabTests().freePort())
        let model = await open(native, try Self.report(p: p, q: q, r: r))
        defer { native.drop(tab: "report", macID: Self.mac) }
        try await click(model, "tap")
        await until { model.title == "Next" || model.problem != nil }
        #expect(model.title == "Next", "\(String(describing: model.problem)); the server saw \(server.summary)")
        #expect(model.url?.absoluteString == "http://127.0.0.1:\(p)/next.html")
    }

    /// `<a target="_blank">`: the tab has no other window to give it, so the page opens in the tab
    /// itself (before, nothing happened: no web view answered the new window).
    @Test func aNewWindowLinkOpensInTheTab() async throws {
        let server = MacDevServer()
        let native = tabs(server)
        let (p, q, r) = (try NativeBrowserTabTests().freePort(), try NativeBrowserTabTests().freePort(), try NativeBrowserTabTests().freePort())
        let model = await open(native, try Self.report(p: p, q: q, r: r))
        defer { native.drop(tab: "report", macID: Self.mac) }
        // A person's tap is a user gesture, which a script's click is not: WebKit opens a new
        // window for a script only when windows may open by themselves.
        model.webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        try await click(model, "blank")
        await until { model.title == "Other" || model.problem != nil }
        #expect(model.title == "Other", "\(String(describing: model.problem)); the server saw \(server.summary)")
        #expect(model.url?.absoluteString == "http://127.0.0.1:\(q)/other.html")
    }

    /// The security rule stays: a page's script never sends the tab to a port nothing opened.
    @Test func aScriptCannotSendTheTabToANewPort() async throws {
        let server = MacDevServer()
        let native = tabs(server)
        let (p, q, r) = (try NativeBrowserTabTests().freePort(), try NativeBrowserTabTests().freePort(), try NativeBrowserTabTests().freePort())
        let model = await open(native, try Self.report(p: p, q: q, r: r))
        defer { native.drop(tab: "report", macID: Self.mac) }
        let s = try NativeBrowserTabTests().freePort()
        // Made at run time, so no scan of the page sees the port.
        _ = try await model.webView.callAsyncJavaScript("setTimeout(() => { location.href = 'http://127.0.0.1:' + port + '/' }, 0)",
                                                         arguments: ["port": Int(s)], contentWorld: .page)
        await until { model.problem != nil }
        #expect(model.problem?.detail?.contains("A page tried to open") == true, "\(String(describing: model.problem))")
        #expect(native.forwarder?.ports.contains(s) == false)
    }

    /// A Mac from before `localhost-forward-v1`: the page opens, and no port forwards (its
    /// `localhost` pictures don't load; the mirrored page shows them).
    @Test func aMacThatDoesNotForwardOpensThePageWithoutItsPorts() async throws {
        let server = MacDevServer()
        let native = tabs(server, forwards: false)
        let (p, q, r) = (try NativeBrowserTabTests().freePort(), try NativeBrowserTabTests().freePort(), try NativeBrowserTabTests().freePort())
        let model = await open(native, try Self.report(p: p, q: q, r: r))
        defer { native.drop(tab: "report", macID: Self.mac) }
        #expect(model.problem == nil)
        #expect(model.title == "Report")
        #expect(native.forwarder?.ports.isEmpty == true)
        #expect(server.summary.isEmpty)
    }

    // MARK: Temporary: what WebKit sends from a Mac file's page

    @Test func whatWebKitSends() async throws {
        let capture = try await RawCapture.start()
        let root = try MacFilePageTests.folder("capture")
        let port = capture.port
        try MacFilePageTests.write("""
        <!doctype html><html><head><title>Report</title><script>window.__checks = []; window.__checksExpected = 1;</script></head><body>
        <img src="http://127.0.0.1:\(port)/pic.png">
        <video src="http://127.0.0.1:\(port)/clip.mp4" muted playsinline preload="metadata"></video>
        <script>fetch('http://127.0.0.1:\(port)/data.json').then(r => r.text()).then(t => __checks.push('f:' + t), e => __checks.push('e:' + e));</script>
        </body></html>
        """, "index.html", in: root)
        let native = tabs(MacDevServer(), forwards: false)
        let model = await open(native, URL(filePath: root.appending(path: "index.html").path))
        defer { native.drop(tab: "report", macID: Self.mac) }
        let page = try await MacFilePageTests.loaded(model.webView)
        Issue.record("CAPTURE page=\(page) heads=\(capture.heads)")
    }
}

/// The Mac's dev server on the far side of each `localhost` channel: every request head it gets
/// (with the port the phone forwarded), answered from its routes, `Range` read as a server reads it.
final class MacDevServer: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [(port: UInt16, head: String)] = []
    let routes: [String: (type: String, body: Data)]

    @MainActor init() {
        let video = Bundle.module.url(forResource: "LocalFiles", withExtension: nil)
            .flatMap { try? Data(contentsOf: $0.appending(path: "assets/media/tiny.mp4")) } ?? Data()
        routes = [
            "/pic.png": ("image/png", MacFilePageTests.png(.systemTeal)),
            "/clip.mp4": ("video/mp4", video),
            "/data.json": ("application/json", Data(#"{"rows": 3}"#.utf8)),
            "/late.json": ("application/json", Data(#"{"rows": 7}"#.utf8)),
            "/next.html": ("text/html", Data("<!doctype html><title>Next</title><p>next".utf8)),
            "/other.html": ("text/html", Data("<!doctype html><title>Other</title><p>other".utf8)),
        ]
    }

    func channel(port: UInt16) -> any LinkChannel { Channel(server: self, port: port) }

    /// `GET /pic.png (range bytes=0-1) @port` for each request, in order.
    var summary: [String] {
        lock.withLock {
            seen.map { entry in
                let lines = entry.head.components(separatedBy: "\r\n")
                let range = lines.first { $0.lowercased().hasPrefix("range:") }.map { " (\($0))" } ?? ""
                return "\(lines.first ?? "") @\(entry.port)\(range)"
            }
        }
    }

    func ranged(_ path: String) -> Bool {
        lock.withLock { seen.contains { $0.head.hasPrefix("GET \(path) ") && $0.head.lowercased().contains("\r\nrange: bytes=") } }
    }

    func reply(to head: String, port: UInt16) -> Data {
        lock.withLock { seen.append((port, head)) }
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        let path = parts.count > 1 ? String(parts[1].split(separator: "?").first ?? "") : "/"
        let cors = "Access-Control-Allow-Origin: *\r\n"
        guard let route = routes[path] else {
            return Data("HTTP/1.1 404 Not Found\r\n\(cors)Content-Length: 0\r\n\r\n".utf8)
        }
        let body = route.body
        if let range = lines.first(where: { $0.lowercased().hasPrefix("range:") })
            .flatMap({ MacFileScheme.ByteRange(header: String($0.drop { $0 != ":" }.dropFirst())) }),
           let part = range.resolve(size: Int64(body.count), cap: Int64.max) {
            let slice = body.subdata(in: Int(part.start)..<Int(part.start + part.count))
            var out = Data("HTTP/1.1 206 Partial Content\r\n\(cors)Content-Type: \(route.type)\r\nAccept-Ranges: bytes\r\nContent-Range: bytes \(part.start)-\(part.start + part.count - 1)/\(body.count)\r\nContent-Length: \(slice.count)\r\n\r\n".utf8)
            out.append(slice)
            return out
        }
        var out = Data("HTTP/1.1 200 OK\r\n\(cors)Content-Type: \(route.type)\r\nAccept-Ranges: bytes\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        out.append(body)
        return out
    }

    /// One `localhost` connection: request heads in (bodies skipped by their length), replies out.
    final class Channel: LinkChannel, @unchecked Sendable {
        let id: UInt32 = 1
        let server: MacDevServer
        let port: UInt16
        private let lock = NSLock()
        private var buffer = Data()
        private let replies: AsyncStream<Data>.Continuation
        private var iterator: AsyncStream<Data>.Iterator

        init(server: MacDevServer, port: UInt16) {
            self.server = server
            self.port = port
            let (stream, replies) = AsyncStream<Data>.makeStream()
            self.replies = replies
            iterator = stream.makeAsyncIterator()
        }

        func send(_ data: Data) async throws {
            let heads: [String] = lock.withLock {
                buffer.append(data)
                var heads: [String] = []
                while let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex..<end.upperBound)
                    let length = head.components(separatedBy: "\r\n")
                        .first { $0.lowercased().hasPrefix("content-length:") }
                        .flatMap { Int($0.drop { $0 != ":" }.dropFirst().trimmingCharacters(in: .whitespaces)) } ?? 0
                    buffer.removeFirst(min(length, buffer.count))
                    heads.append(head)
                }
                return heads
            }
            for head in heads { replies.yield(server.reply(to: head, port: port)) }
        }

        func receive() async throws -> Data? {
            var next = lock.withLock { iterator }
            let data = await next.next()
            lock.withLock { iterator = next }
            return data
        }

        func close(code: String, reason: String) async { replies.finish() }
    }
}

/// Temporary: a plain listener on 127.0.0.1 that keeps each request head and answers 200.
final class RawCapture: @unchecked Sendable {
    let listener: NWListener
    let port: UInt16
    private let lock = NSLock()
    private var seen: [String] = []
    var heads: [String] { lock.withLock { seen } }

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    @MainActor static func start() async throws -> RawCapture {
        let port = try NativeBrowserTabTests().freePort()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
        let listener = try NWListener(using: parameters)
        let capture = RawCapture(listener: listener, port: port)
        let server = MacDevServer()
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            func next() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, _ in
                    guard let data, !data.isEmpty else { return connection.cancel() }
                    let text = String(decoding: data, as: UTF8.self)
                    let head = text.components(separatedBy: "\r\n\r\n").first ?? text
                    capture.lock.withLock { capture.seen.append(head) }
                    connection.send(content: server.reply(to: head, port: port), completion: .contentProcessed { _ in
                        if done { connection.cancel() } else { next() }
                    })
                }
            }
            next()
        }
        listener.start(queue: .global())
        try await Task.sleep(for: .milliseconds(300))
        return capture
    }
}
#endif
