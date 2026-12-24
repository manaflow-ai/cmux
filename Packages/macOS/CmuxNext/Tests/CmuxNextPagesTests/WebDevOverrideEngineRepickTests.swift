import AppKit
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing

/// A page open in Chromium when the live web loop turns on (`web-dev.json` names an overlay or a dev
/// server) and whose Chromium cannot serve the loop (``PageChromiumHosting/setLivePages(_:)`` false)
/// moves to WebKit at once, at the route and scroll it showed, instead of keeping its bundled files
/// until it next opens. An agent's loop on a NIGHTLY found Settings, opened before the overlay was
/// installed, never showing the applied change (cmuxterm-hq#7149 L8).
@MainActor
@Suite(.serialized, .closesItsWindows)
struct WebDevOverrideEngineRepickTests {
    private let root: URL
    private let descriptor = PageDescriptor(id: "test.live-repick", resource: "live-repick", namespaces: [])

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("page-live-repick-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let page = "<!doctype html><title>Page</title><body style=\"margin:0\"><div style=\"height:5000px\"></div></body>"
        try Data(page.utf8).write(to: root.appendingPathComponent("index.html"))
    }

    /// A page shown in Chromium, in a window, loaded, at `hash` and scrolled to `scrollY` (what its
    /// state capture answers).
    private func shownInChromium(_ hosting: FakeChromiumHosting, scrollY: Int, hash: String = "#/start") async throws -> (PageWebView, FakeChromiumPage, NSWindow) {
        hosting.onMade = { page in
            page.answer = { method, params in
                guard method == "Runtime.evaluate", (params["expression"] as? String)?.contains("scrollingElement") == true else { return nil }
                return #"{"result":{"type":"object","value":{"hash":"\#(hash)","spots":[{"path":null,"top":\#(scrollY),"left":0}]}}}"#
            }
        }
        let view = try #require(PageWebView(descriptor: descriptor, root: root, routes: [], route: "#/start", chromium: hosting))
        view.chromiumClock = PageTestClock.never
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless,
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        try #require(window.contentView).addSubview(view)
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        try #require(view.chromiumPage != nil)
        // The host reports the document's load event, as Chromium does for a shown page; a page
        // still loading waits out its safe point (PageGracefulReload's "page.loading", 10 s).
        page.onEvent?(.finished)
        try #require(view.loaded)
        return (view, page, window)
    }

    /// Runs `change` with a watcher and returns at the reload of `page` that it starts.
    ///
    /// The pages' first look runs on a task that holds the watcher's reload weakly (``PageGracefulReload/reload(_:)``;
    /// the app's watcher lives as long as the app). A watcher made in the call's arguments was gone before that look,
    /// so no page reloaded and the test read 0.
    private func untilReload(of page: FakeChromiumPage, _ change: (WebDevOverrideWatcher) -> Void) async {
        let watcher = WebDevOverrideWatcher()
        let _: Bool? = await PageTestWait.value("reload") { done in
            page.onNavigate = { done(true) }
            change(watcher)
        }
        page.onNavigate = nil
        withExtendedLifetime(watcher) {}
    }

    @Test(.timeLimit(.minutes(1))) func aChromiumPageMovesToWebKitAtItsRouteAndScrollWhenTheLoopTurnsOn() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let (view, page, window) = try await shownInChromium(hosting, scrollY: 1234)
        defer {
            window.closeAfterTest()
            view.close()
        }

        await WebDevOverrideWatcher.reloadPages(live: true, hosting: hosting, pages: [view], served: WebBundleServedViews(), watcher: WebDevOverrideWatcher())?.value

        #expect(view.chromiumPage == nil, "the page stayed in Chromium, which serves only its bundled files")
        #expect(page.closed)
        #expect(view.engineDecision == .webKit(.liveWebOverride))
        #expect(view.webKitView.url?.fragment == "/start", "the page lost its route: \(view.webKitView.url?.absoluteString ?? "-")")
        let scrollY = await view.callPageFunction("return window.scrollY;") as? NSNumber
        #expect(scrollY?.intValue == 1234, "the page lost its scroll: \(String(describing: scrollY))")
    }

    /// The page's own links moved it on from the route the host opened: it reopens where it is.
    @Test(.timeLimit(.minutes(1))) func aPageReopensAtTheFragmentItShowsNotTheRouteItOpenedAt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let (view, _, window) = try await shownInChromium(hosting, scrollY: 0, hash: "#/appearance")
        defer {
            window.closeAfterTest()
            view.close()
        }

        await WebDevOverrideWatcher.reloadPages(live: true, hosting: hosting, pages: [view], served: WebBundleServedViews(), watcher: WebDevOverrideWatcher())?.value

        #expect(view.chromiumPage == nil)
        #expect(view.webKitView.url?.fragment == "/appearance", "the page reopened at the route it was opened at: \(view.webKitView.url?.absoluteString ?? "-")")
    }

    /// A page whose pane has a focus model: the model is told the keys go to the WebKit view now.
    @Test(.timeLimit(.minutes(1))) func theFocusModelIsToldTheWebKitViewTakesTheKeys() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let (view, _, window) = try await shownInChromium(hosting, scrollY: 0)
        defer {
            window.closeAfterTest()
            view.close()
        }
        let focusViews = RepickFocusViews()
        hosting.focusModel = { page in
            focusViews.views.append(page.focusView)
            return true
        }

        await WebDevOverrideWatcher.reloadPages(live: true, hosting: hosting, pages: [view], served: WebBundleServedViews(), watcher: WebDevOverrideWatcher())?.value

        #expect(focusViews.views.count == 1, "the focus model was not told the page moved engine")
        #expect((focusViews.views.first ?? nil) === view.webKitView)
    }

    /// No focus model takes the move (it answers false): the Chromium page had the keys in its own
    /// child window, so the WebKit view takes them.
    @Test(.timeLimit(.minutes(1))) func theWebKitViewTakesTheKeysTheChromiumPageHad() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let (view, page, window) = try await shownInChromium(hosting, scrollY: 0)
        defer {
            window.closeAfterTest()
            view.close()
        }
        hosting.focusModel = { _ in false }
        page.hasKeys = true

        await WebDevOverrideWatcher.reloadPages(live: true, hosting: hosting, pages: [view], served: WebBundleServedViews(), watcher: WebDevOverrideWatcher())?.value

        let responder = window.firstResponder as? NSView
        #expect(responder.map { $0 === view.webKitView || $0.isDescendant(of: view.webKitView) } == true,
                "the keys were lost in the move: \(String(describing: responder))")
    }

    /// `location.hash` is percent-encoded: `%20` a space, `%26` a `&` inside a value. It reopens as
    /// itself, neither encoded twice nor decoded into a separator.
    @Test(.timeLimit(.minutes(1))) func anEncodedFragmentReopensUnchanged() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let (view, _, window) = try await shownInChromium(hosting, scrollY: 0, hash: "#/search?q=a%26b%20c")
        defer {
            window.closeAfterTest()
            view.close()
        }

        await WebDevOverrideWatcher.reloadPages(live: true, hosting: hosting, pages: [view], served: WebBundleServedViews(), watcher: WebDevOverrideWatcher())?.value

        #expect(view.webKitView.url?.fragment(percentEncoded: true) == "/search?q=a%26b%20c",
                "the fragment changed: \(view.webKitView.url?.absoluteString ?? "-")")
    }

    @Test(.timeLimit(.minutes(1))) func aPageChromiumCanServeLiveStaysInChromium() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        hosting.servesLivePages = true
        let (view, page, window) = try await shownInChromium(hosting, scrollY: 0)
        defer {
            window.closeAfterTest()
            view.close()
        }

        await untilReload(of: page) { watcher in
            WebDevOverrideWatcher.reloadPages(live: true, hosting: hosting, pages: [view], served: WebBundleServedViews(), watcher: watcher)
        }

        #expect(view.chromiumPage === page)
        #expect(page.reloads == 1, "Chromium serves the loop: the page reloads in place")
    }

    /// A background change (`"trigger": "background"`: a layer rebuilt after an app update) never
    /// reloads a page in sight: it waits until the page is out of sight, then swaps it in place.
    @Test(.timeLimit(.minutes(1))) func aBackgroundChangeWaitsOutAPageInSightThenSwapsIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        hosting.servesLivePages = true
        let (view, page, window) = try await shownInChromium(hosting, scrollY: 0)
        defer {
            window.closeAfterTest()
            view.close()
        }
        let deferred = WebSwapDeferred()
        let sight = RepickSight()
        deferred.inSight = { _ in sight.shown }

        await WebDevOverrideWatcher.reloadPages(live: true, hosting: hosting, pages: [view], served: WebBundleServedViews(),
                                                watcher: WebDevOverrideWatcher(), background: true, deferred: deferred)?.value

        #expect(page.reloads == 0, "a background change reloaded a page in sight")
        #expect(deferred.count == 1)

        sight.shown = false
        deferred.look()
        for _ in 0..<200 where page.reloads == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(page.reloads == 1, "the page out of sight never took the change")
        #expect(deferred.count == 0)
    }

    /// A background change with the page out of sight swaps it at once.
    @Test(.timeLimit(.minutes(1))) func aBackgroundChangeSwapsAPageOutOfSightAtOnce() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        hosting.servesLivePages = true
        let (view, page, window) = try await shownInChromium(hosting, scrollY: 0)
        defer {
            window.closeAfterTest()
            view.close()
        }
        let deferred = WebSwapDeferred()
        deferred.inSight = { _ in false }

        await untilReload(of: page) { watcher in
            WebDevOverrideWatcher.reloadPages(live: true, hosting: hosting, pages: [view], served: WebBundleServedViews(),
                                              watcher: watcher, background: true, deferred: deferred)
        }

        #expect(page.reloads == 1)
        #expect(deferred.count == 0)
    }

    /// An asked change (no trigger, or `"asked"`) swaps a page in sight at once.
    @Test(.timeLimit(.minutes(1))) func anAskedChangeSwapsAPageInSightAtOnce() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        hosting.servesLivePages = true
        let (view, page, window) = try await shownInChromium(hosting, scrollY: 0)
        defer {
            window.closeAfterTest()
            view.close()
        }
        let deferred = WebSwapDeferred()
        deferred.inSight = { _ in true }

        await untilReload(of: page) { watcher in
            WebDevOverrideWatcher.reloadPages(live: true, hosting: hosting, pages: [view], served: WebBundleServedViews(),
                                              watcher: watcher, deferred: deferred)
        }

        #expect(page.reloads == 1)
        #expect(deferred.count == 0)
    }

    @Test func aPageThePersonKeepsInChromiumWithNoLoopIsLeftAlone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let (view, page, window) = try await shownInChromium(hosting, scrollY: 0)
        defer {
            window.closeAfterTest()
            view.close()
        }

        await WebDevOverrideWatcher.reloadPages(live: false, hosting: hosting, pages: [view], served: WebBundleServedViews(), watcher: WebDevOverrideWatcher())?.value

        #expect(view.chromiumPage === page)
        #expect(!page.closed)
    }
}

/// The focus view at each ``PageChromiumHosting/focusViewChanged(_:)`` call.
@MainActor
private final class RepickFocusViews {
    var views: [NSView?] = []
}

/// Whether the page counts as in sight now.
@MainActor
private final class RepickSight {
    var shown = true
}
