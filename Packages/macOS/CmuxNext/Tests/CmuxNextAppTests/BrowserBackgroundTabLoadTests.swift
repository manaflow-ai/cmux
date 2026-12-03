import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextTabs
import Foundation
import Network
import Testing

/// User 2026-12-02 (Lawrence, a Command-click on x.com): "we need to fix and even improve on top of how chrome does it
/// (for new tab urls stuff)". A page's background tab (a Command-click, `.adoptTab(child, .backgroundTab)`) showed its
/// bare address, flipped to "New Tab", and loaded nothing a person could see until it was selected: its page waited in
/// `BrowserPageRequests.adoptions` until the tab was shown, so the strip and the record never read it. Chrome's rule,
/// through the app against a same-tree daemon: the tab loads now, in the background, with a spinner, then its page's
/// title, and its page stays selected; it never reads "New Tab".
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct BrowserBackgroundTabLoadTests {
    /// The engine's own page (a Chromium Command-click, a WebKit target=_blank): `.adoptTab(child, .backgroundTab)`.
    @Test func anAdoptedBackgroundTabLoadsWithASpinnerThenItsTitleWhileThePageStaysSelected() async throws {
        let server = try await SlowPageServer.start()
        defer { server.stop() }
        try await PinnedPageTests.withApp { services, connection in
            let (pane, id, page, before) = try await Self.openerPage(services, connection)
            // The engine made the child and loads it (a Command-click's tab): its document answers after 1.5 s.
            let child = services.cache.webKit.makeWebKitTab(initialURL: server.url("/slow"))
            services.cache.pageRequests.browserTab(page, didRequest: .adoptTab(child, .backgroundTab))
            let tab = try await Self.expectLoadsInTheBackground(services, pane: pane, page: id, before: before, server: server)
            #expect(services.cache.existingBrowser(tab)?.tab === child, "the tab's page is not the engine's child")
        }
    }

    /// A WebKit page's Command-click asks for a new tab by address (`.openURL(url, .backgroundTab)`): its page is
    /// made and loads now, not when the tab is first shown.
    @Test func aBackgroundTabOpenedByAddressLoadsWithASpinnerThenItsTitleWhileThePageStaysSelected() async throws {
        let server = try await SlowPageServer.start()
        defer { server.stop() }
        try await PinnedPageTests.withApp { services, connection in
            let (pane, id, page, before) = try await Self.openerPage(services, connection)
            services.cache.pageRequests.browserTab(page, didRequest: .openURL(server.url("/slow"), .backgroundTab))
            _ = try await Self.expectLoadsInTheBackground(services, pane: pane, page: id, before: before, server: server)
        }
    }

    /// Past Chrome (Lawrence 2026-12-02: "even improve on top of how chrome does it"): Chrome titles a loading
    /// background tab with its bare address; cmux shows the text of the link it came from until its page names
    /// itself.
    @Test func aCommandClickedLinksTextIsItsTabsTitleWhileItLoads() async throws {
        let server = try await SlowPageServer.start()
        defer { server.stop() }
        try await PinnedPageTests.withApp { services, connection in
            let (pane, id, page, before) = try await Self.openerPage(services, connection, url: server.url("/inbox").absoluteString)
            try await PinnedPageTests.until({ page.state.title == "Inbox" && !page.state.isLoading }, report: { "the inbox did not load" })
            services.cache.pageRequests.browserTab(page, didRequest: .openURL(server.url("/slow"), .backgroundTab))
            _ = try await Self.expectLoadsInTheBackground(services, pane: pane, page: id, before: before, server: server,
                                                          linkText: "Read the slow mail")
        }
    }

    /// The focused pane's selected WebKit page, shown, with the pane's tab ids before the click.
    private static func openerPage(_ services: AppServices, _ connection: DaemonConnection,
                                   url: String = "https://example.com/inbox") async throws
        -> (PaneController, String, any BrowserTab, Set<String>) {
        let store = services.daemon.store
        let pane = try #require(services.windows.active?.focusedPane)
        let opener = try await connection.newFrontendBrowserTab(url: url, engine: .webkit, in: pane.pane.handle, activate: true)
        try await PinnedPageTests.until({ store.tab(surface: opener.surface).map { pane.orderedIDs.map(\.rawValue).contains($0.id) } == true })
        let id = try #require(store.tab(surface: opener.surface)).id
        pane.select(StripTabID(id))
        try await PinnedPageTests.until({ pane.stripModel.selectedID?.rawValue == id && services.cache.browsers[id] != nil },
                                        report: { "the page of \(id) was never shown" })
        return (pane, id, try #require(services.cache.browsers[id]?.tab), Set(pane.orderedIDs.map(\.rawValue)))
    }

    /// Samples the new tab's strip item each 5 ms until its page's title shows, and checks Chrome's rule: a spinner
    /// while it loads, then the page's title, never "New Tab", no unread dot for its first title, one load, the page
    /// and its pane keep the selection and the focus. `linkText`: the title it shows while it loads. Returns the new
    /// tab's id.
    private static func expectLoadsInTheBackground(_ services: AppServices, pane: PaneController, page id: String,
                                                   before: Set<String>, server: SlowPageServer,
                                                   linkText: String? = nil) async throws -> String {
        var seen: [(title: String, busy: Bool)] = []
        var unread = false
        var newID: String?
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if newID == nil { newID = pane.orderedIDs.map(\.rawValue).first { !before.contains($0) } }
            if let newID, let item = pane.stripModel.tabs.first(where: { $0.id.rawValue == newID }) {
                if seen.last.map({ $0.title != item.title || $0.busy != item.isBusy }) ?? true { seen.append((item.title, item.isBusy)) }
                unread = unread || item.isUnread
                if item.title == "Slow mail", !item.isBusy { break }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let tab = try #require(newID, "no tab opened: \(pane.orderedIDs)")
        let shown = seen.map { "\($0.title)\($0.busy ? " (spinner)" : "")" }
        #expect(seen.last?.title == "Slow mail", "the background tab never showed its page's title before it was selected: \(shown)")
        #expect(seen.contains { $0.busy }, "the background tab showed no spinner while it loaded: \(shown)")
        #expect(!seen.contains { $0.title == Strings.untitledBrowser }, "the background tab read \"New Tab\": \(shown)")
        #expect(!unread, "the background tab's first title set the unread dot: \(shown)")
        if let linkText {
            #expect(seen.contains { $0.title == linkText && $0.busy }, "the tab did not show its link's text while it loaded: \(shown)")
        }
        #expect(services.daemon.store.tab(id: tab)?.titleText == "Slow mail", "the tab's record did not take its page's title")
        #expect(pane.stripModel.selectedID?.rawValue == id, "the background tab took the selection")
        #expect(services.windows.active?.focusedPane === pane, "the background tab moved the focus to another pane")
        #expect(server.count("/slow") == 1, "the background tab loaded \(server.count("/slow")) times")
        return tab
    }
}

/// One page, `/slow`, titled "Slow mail", answered 1.5 s after its request (a loading tab shows its spinner);
/// counts its requests.
nonisolated final class SlowPageServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "cn-slow-pages")
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private(set) var port: UInt16 = 0
    private var ready: Bool?

    private init(listener: NWListener) { self.listener = listener }

    static func start() async throws -> SlowPageServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = SlowPageServer(listener: try NWListener(using: parameters))
        server.listener.newConnectionHandler = { [server] connection in server.serve(connection) }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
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

    func count(_ path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[path] ?? 0
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, _, _ in
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            lock.lock()
            counts[path, default: 0] += 1
            lock.unlock()
            let page = path == "/slow" ? "<!doctype html><title>Slow mail</title><p>Mail"
                : path == "/inbox" ? "<!doctype html><title>Inbox</title><a href='/slow'>  Read the\n slow mail </a>" : ""
            let status = page.isEmpty ? "404 Not Found" : "200 OK"
            let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html\r\nCache-Control: no-store\r\n"
                + "Content-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)"
            // The test's one intentional delay: the document answers late, so its tab loads for a while.
            queue.asyncAfter(deadline: .now() + (path == "/slow" ? 1.5 : 0)) {
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}
