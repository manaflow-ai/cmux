import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Network
import Testing

/// A side copy signs in with a callback scheme that another app registers. However its sign-in page goes to that
/// link, the link stays in this app: macOS is never asked for the app that opens it. Runs real WebKit pages.
@MainActor @Suite(.closesItsWindows, .serialized, .timeLimit(.minutes(2))) struct WebKitSignInCallbackTests {
    nonisolated static let right = "other-cmux://auth-callback?s=1", wrong = "other-cmux://auth-callback?s=2"

    @Test func everyWayToTheCallbackStaysInThisApp() async throws {
        let server = try await PageServer.start()
        defer { server.stop() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer {
            window.orderOut(nil)
            window.close()
        }
        let engine = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory()) // the tab holds its engine weakly
        let page = engine.makeWebKitTab(), host = Host()
        defer { page.close() }
        page.delegate = host
        window.contentView = page.contentView

        let apps = BrowserExternalApps.shared, signIn = server.url("/signin")
        let saved = (apps.ownSchemes, apps.openOwnURL, apps.closesHandoffTab, apps.signInCallback, apps.appFor)
        defer { (apps.ownSchemes, apps.openOwnURL, apps.closesHandoffTab, apps.signInCallback, apps.appFor) = saved }
        var judged: [String] = [], looked: [URL] = [], routed: [String] = []
        apps.ownSchemes = ["cmux-side"]
        apps.closesHandoffTab = nil
        apps.openOwnURL = { routed.append($0.absoluteString) }
        apps.appFor = { looked.append($0); return nil }
        apps.signInCallback = { url, pages in
            guard url.scheme == "other-cmux" else { return nil }
            judged.append(url.absoluteString)
            return pages == [signIn] && url.absoluteString == Self.right
        }
        apps.noteFlowPage(signIn)

        func run(_ script: String) async { _ = try? await page.evaluate(script + "; true", world: .page, gesture: .agent) }
        page.load(signIn)
        try await Self.until("the sign-in page loads") {
            (try? await page.evaluate("document.readyState === 'complete' && document.title", world: .page, gesture: .agent)) == .string("signin")
        }
        // `window.open` makes its page before it asks: that page is refused too, and signs nobody in.
        for (way, script, opens) in [
            ("a server redirect", "location.href = '/back?wrong'", 0),
            ("a script", "location.href = '\(Self.wrong)'", 0),
            ("a page link", "document.querySelector('#link').click()", 0),
            ("a link to a new window", "document.querySelector('#blank').click()", 0),
            ("window.open", "window.open('\(Self.wrong)')", 1),
            ("a sized popup", "window.open('\(Self.wrong)', 'p', 'width=320,height=240')", 1),
        ] {
            judged = []
            host.closeOpened()
            await run(script)
            try await Self.until("\(way) reaches the app") { !judged.isEmpty }
            #expect(judged == [Self.wrong] && routed.isEmpty && looked.isEmpty && host.closes == 0, "\(way): \(judged) \(routed) \(looked)")
            #expect(host.opened.count == opens && host.links == 0, "\(way) opened \(host.opened.count) pages")
        }
        host.closeOpened()
        // With nowhere to show a new page, the app closes it at once: the script gets no window, so no link loads in it.
        host.closesAtOnce = true
        for (way, script) in [
            ("window.open", "window.open('\(Self.right)') === null"),
            ("a sized popup", "window.open('\(Self.right)', 'q', 'width=320,height=240') === null"),
        ] {
            judged = []
            let blocked = try await page.evaluate(script, world: .page, gesture: .agent)
            #expect(blocked == .bool(true), "\(way) got a page the app had closed")
            #expect(host.opened.count == 1 && judged.isEmpty && routed.isEmpty && looked.isEmpty, "\(way): \(judged) \(routed) \(looked)")
            host.closeOpened()
        }
        host.closesAtOnce = false
        // A frame of the page takes no part in the flow: its link is dropped before anyone is asked.
        judged = []
        await run("const f = document.createElement('iframe'); f.src = '\(Self.right)'; document.body.append(f)")
        await run("const g = document.createElement('iframe'); g.src = '/back?right'; document.body.append(g)")
        try await Task.sleep(for: .seconds(1))
        #expect(judged.isEmpty && routed.isEmpty && looked.isEmpty && host.closes == 0, "a frame reached \(judged) \(routed) \(looked)")

        await run("location.href = '/back?right'")
        try await Self.until("the callback signs in") { !routed.isEmpty }
        #expect(routed == [Self.right] && host.closes == 1)
        judged = []
        await run("location.href = '\(Self.right)'")
        try await Self.until("a second callback reaches the app") { !judged.isEmpty }
        #expect(routed == [Self.right] && host.closes == 1 && looked.isEmpty, "a second callback finishes nothing")
    }

    private static func until(_ what: String, _ done: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !(await done()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out: \(what)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Keeps the pages it is asked to show, as the app's tabs and popup windows do: a page nobody keeps has no
    /// delegate to judge its link.
    final class Host: BrowserTabDelegate {
        private(set) var closes = 0, links = 0, opened: [any BrowserTab] = []
        var closesAtOnce = false
        func closeOpened() {
            opened.forEach { $0.close() }
            opened = []
        }
        func browserTab(_ tab: any BrowserTab, didRequest intent: BrowserTabIntent) {
            switch intent {
            case .close: closes += 1
            case .openPopup(let child, _), .adoptTab(let child, _):
                opened.append(child)
                if closesAtOnce { child.close() }
            case .openURL: links += 1
            default: break
            }
        }
    }

    /// `/signin`, a page with two links to the wrong callback, and `/back?right` or `/back?wrong`, a redirect to one.
    nonisolated final class PageServer: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "cn-sign-in-callback")

        private init(_ listener: NWListener) { self.listener = listener }

        static func start() async throws -> PageServer {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let server = PageServer(try NWListener(using: parameters))
            server.listener.newConnectionHandler = { [weak server] in server?.serve($0) }
            server.listener.start(queue: server.queue)
            let deadline = ContinuousClock.now + .seconds(10)
            while (server.listener.port?.rawValue ?? 0) == 0 || server.listener.state != .ready {
                guard ContinuousClock.now < deadline else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(20))
            }
            return server
        }

        func stop() { listener.cancel() }
        func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(listener.port?.rawValue ?? 0)\(path)") ?? URL(fileURLWithPath: "/dev/null") }

        private func serve(_ connection: NWConnection) {
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                let path = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first ?? "/"
                let reply = if path.hasPrefix("/back") {
                    "HTTP/1.1 302 Found\r\nLocation: \(path.hasSuffix("right") ? WebKitSignInCallbackTests.right : WebKitSignInCallbackTests.wrong)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                } else {
                    Self.page("<!doctype html><title>signin</title><a id=link href='\(WebKitSignInCallbackTests.wrong)'>a</a>"
                        + "<a id=blank target=_blank href='\(WebKitSignInCallbackTests.wrong)'>b</a>")
                }
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }

        private static func page(_ html: String) -> String {
            "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
        }
    }
}
