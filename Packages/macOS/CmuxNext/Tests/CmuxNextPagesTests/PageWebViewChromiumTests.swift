@testable import CmuxNextPages
import AppKit
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing

/// A ``PageWebView`` in Chromium mode, with a fake Chromium host: it sets the page up, loads the
/// document there, takes the page's messages, and falls back to WebKit when Chromium fails.
@MainActor @Suite(.serialized, .closesItsWindows)
struct PageWebViewChromiumTests {
    private let root: URL
    private let descriptor = PageDescriptor(id: "test.chromium-page", resource: "chromium-page", namespaces: [])

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("page-chromium-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("<!doctype html><title>Page</title>".utf8).write(to: root.appendingPathComponent("index.html"))
    }

    private func makeView(_ hosting: FakeChromiumHosting) throws -> PageWebView {
        try #require(PageWebView(descriptor: descriptor, root: root, routes: [], route: "#/start", chromium: hosting))
    }

    @Test func onlyOwnTopLevelPageCanOpenLinks() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let session = try #require(view.chromiumSession)
        let bridge = session.bridge
        let dispatch = try #require(bridge.onMessage)
        let target = try #require(URL(string: "https://example.com/linked"))
        let body = ["url": target.absoluteString]
        var opened: [URL] = []
        view.onOpenExternal = { opened.append($0) }
        #expect(session.deadline.isScheduled)

        page.senderURL = "https://other.example/"
        let foreignProcessed: Bool? = await PageTestWait.value("foreign page message") { done in
            bridge.onMessage = { message, name, body in
                dispatch(message, name, body)
                done(true)
            }
            page.onEvent?(.devTools(FakeChromiumPage.bindingCall([
                "name": PageChromiumDocumentScripts.navigateHandler, "body": body,
            ], context: 91)))
        }
        bridge.onMessage = dispatch
        #expect(foreignProcessed == true)
        #expect(opened.isEmpty)
        #expect(session.deadline.isScheduled)

        page.senderURL = descriptor.url().absoluteString
        let ownPageOpened: URL? = await PageTestWait.value("own page message") { done in
            view.onOpenExternal = { url in
                opened.append(url)
                done(url)
            }
            page.onEvent?(.devTools(FakeChromiumPage.bindingCall([
                "name": PageChromiumDocumentScripts.navigateHandler, "body": body,
            ], context: 92)))
        }
        #expect(ownPageOpened == target)
        #expect(opened == [target])
        #expect(!session.deadline.isScheduled)
        view.close()
    }

    @Test func onlyOwnTopLevelPageCallCancelsChromiumDeadline() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let session = try #require(view.chromiumSession)
        let body: [String: Any] = ["t": "call", "id": 1, "op": "unknown", "params": [String: String]()]
        #expect(session.deadline.isScheduled)

        page.senderURL = "https://other.example/"
        let refusedReply = ChromiumPageHostWire.resolveExpression(seq: 51, reply: nil)
        let foreignReplied: Bool? = await PageTestWait.value("foreign page call") { done in
            page.onCall = {
                if page.calls.contains(where: { $0.params["expression"] as? String == refusedReply }) { done(true) }
            }
            page.onEvent?(.devTools(FakeChromiumPage.bindingCall([
                "name": PageHostTrust.handlerName, "seq": 51, "body": body,
            ], context: 93)))
        }
        #expect(foreignReplied == true)
        #expect(session.deadline.isScheduled)

        page.senderURL = descriptor.url().absoluteString
        let ownReplied: Bool? = await PageTestWait.value("own page call") { done in
            page.onCall = {
                if page.calls.contains(where: { ($0.params["expression"] as? String)?.hasPrefix(
                    "globalThis.\(ChromiumPageHostBridge.resolveName)?.(52, ") == true }) { done(true) }
            }
            page.onEvent?(.devTools(FakeChromiumPage.bindingCall([
                "name": PageHostTrust.handlerName, "seq": 52, "body": body,
            ], context: 94)))
        }
        #expect(ownReplied == true)
        #expect(!session.deadline.isScheduled)
        view.close()
    }

    @Test func thePageShowsInChromiumAfterItsSetup() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        #expect(view.engineDecision == .chromium)
        let start = try #require(view.chromiumStart)
        await start.value
        let page = try #require(hosting.made.first)
        #expect(Array(page.calls.prefix(3).map(\.method)) == ["Page.enable", "Runtime.enable", "Runtime.addBinding"])
        #expect(page.calls.contains { $0.method == "Page.addScriptToEvaluateOnNewDocument" &&
            ($0.params["source"] as? String) == PageChromiumDocumentScripts.navigationScript })
        #expect(page.loaded == [descriptor.url(route: "#/start")])
        #expect(view.focusView === page.contentView)
        #expect(page.contentView.superview === view)
        #expect(view.webKitView.isHidden)
        #expect(view.chromiumSession != nil)

        // The paint probe's message reaches the host through the binding.
        let painted: Bool? = await PageTestWait.value("paint") { done in
            view.whenPainted { done(true) }
            page.onEvent?(.devTools(FakeChromiumPage.bindingCall(["name": PagePaintProbe.handlerName, "body": 5])))
        }
        #expect(painted == true)
        #expect(view.chromiumSession?.deadline.isScheduled == false)

        // Loading ends with the document's load event; the page then gets its theme.
        page.onEvent?(.devTools(#"{"method":"Page.frameNavigated","params":{"frame":{"id":"A","url":"\#(descriptor.url().absoluteString)"}}}"#))
        page.onEvent?(.devTools(#"{"method":"Page.loadEventFired","params":{"timestamp":1}}"#))
        #expect(view.loaded)
        view.close()
        #expect(page.closed)
    }

    @Test func chromiumVisibilityFollowsAncestorAlpha() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .titled,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: window.contentLayoutRect)
        window.contentView = container
        container.addSubview(view)
        window.orderFrontRegardless()
        view.setChromiumVisibility(true)
        container.alphaValue = 0
        view.setChromiumVisibility(true)
        container.alphaValue = 1
        view.setChromiumVisibility(true)
        // The page's own alpha (a pane awaiting its first frame) leaves it drawing.
        view.alphaValue = 0
        view.setChromiumVisibility(true)
        view.alphaValue = 1
        #expect(page.visibility.suffix(4).elementsEqual([true, false, true, true]))
        window.orderOut(nil)
        window.close()
        view.close()
    }

    /// Health times a page only while its document can beat. A Chromium page under a clear ancestor (the reserved Cmd-N
    /// workspace) is told it is hidden, so its document stops beating; health read it as shown and silent, called it
    /// stuck, reloaded it and restarted its renderer, again and again at idle (cmux20-bench, 2026-11-25: two hidden
    /// agent pages reloaded every 10 s, their boot ops and DevTools replies about 1 wakeup/s of the app's 3.4).
    @Test func aChromiumPageToldItIsHiddenIsNotShownForHealth() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .titled,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: window.contentLayoutRect)
        window.contentView = container
        container.addSubview(view)
        window.orderFrontRegardless()
        let feed = RecordingHealthFeed()
        view.healthFeed = feed
        view.setChromiumVisibility(true)
        #expect(view.chromiumShows)
        let shownBefore = feed.visibilityChanges
        container.alphaValue = 0
        view.setChromiumVisibility(true)
        #expect(!view.chromiumShows)
        #expect(!view.isShownForHealth, "Chromium was told the page is hidden: its document sends no beats")
        #expect(feed.visibilityChanges > shownBefore, "health hears that the page's visibility changed")
        container.alphaValue = 1
        view.setChromiumVisibility(true)
        #expect(view.chromiumShows)
        window.orderOut(nil)
        window.close()
        view.close()
    }

    /// A page out of sight (a New Tab spare or a kept closed chat in an off-screen parking) draws until it painted at
    /// its size there, then reports hidden, so Chromium stops drawing it and it can be frozen and released (CMUX-571,
    /// cmux#43767: 3 of 4 live pages reported visible 150 s after the last chat opened, the GPU process at 93
    /// wakeups/s). Resized there or pictured it draws again; held away by its owner it keeps drawing; adopted on
    /// screen it shows.
    @Test func aPaintedPageOutOfSightReportsHiddenOnceItDrewThere() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { view.close(); window.close() }
        let host = try #require(window.contentView)
        let parking = PageOffscreenParking()
        host.addSubview(parking)
        parking.fit(to: NSSize(width: 400, height: 300))
        view.frame = parking.bounds
        parking.addSubview(view)
        view.layoutSubtreeIfNeeded()
        #expect(page.visibility.last == true, "a spare paints before it is adopted")

        let painted: Bool? = await PageTestWait.value("paint") { done in
            view.whenPainted { done(true) }
            page.onEvent?(.devTools(FakeChromiumPage.bindingCall(["name": PagePaintProbe.handlerName, "body": 5])))
        }
        #expect(painted == true)
        #expect(await Self.settles { page.visibility.last == false }, "drawn at its parked size, a page out of sight is hidden")

        parking.fit(to: NSSize(width: 500, height: 300))
        #expect(page.visibility.last == true, "resized out of sight, it draws at the new size")
        #expect(await Self.settles { page.visibility.last == false })

        let capture = VisibilityAtCall()
        page.answer = { method, _ in
            if method == "Page.captureScreenshot" { capture.visible = page.visibility.last }
            return nil
        }
        _ = await view.snapshot()
        #expect(capture.visible == true, "its picture (a spare's cover) is taken while it draws")
        #expect(await Self.settles { page.visibility.last == false })

        view.drawsWhileAway = true
        #expect(page.visibility.last == true, "a page its owner holds away until it shows keeps drawing")
        view.drawsWhileAway = false
        #expect(page.visibility.last == false)

        view.removeFromSuperview()
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        host.addSubview(view)
        view.layoutSubtreeIfNeeded()
        #expect(page.visibility.last == true, "adopted on screen, it shows")
    }

    /// A page out of sight that never paints (a New Tab spare whose renderer hung, or whose document never painted)
    /// used to report visible for as long as it stayed parked, keeping the GPU process drawing it and out of reach of
    /// the hidden hung page bound. It draws ``PageAwayDrawing/unpaintedBound`` at most, then reports hidden; a hold
    /// draws it again, and shown on screen it shows with the bound reset.
    @Test func anUnpaintedPageOutOfSightReportsHiddenPastItsBound() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        view.awayDrawing.clock = PageTestClock.immediate
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { view.close(); window.close() }
        let host = try #require(window.contentView)
        let parking = PageOffscreenParking()
        host.addSubview(parking)
        parking.fit(to: NSSize(width: 400, height: 300))
        view.frame = parking.bounds
        parking.addSubview(view)
        view.layoutSubtreeIfNeeded()
        #expect(!view.hasPainted)
        #expect(await Self.settles { page.visibility.last == false }, "an unpainted page out of sight stops drawing past its bound")
        #expect(view.awayDrawing.unpaintedExpired)

        #expect(view.holdAwayDrawing())
        #expect(page.visibility.last == true, "a frame wait or picture draws it again")
        view.releaseAwayDrawing()
        #expect(page.visibility.last == false)

        view.removeFromSuperview()
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        host.addSubview(view)
        view.layoutSubtreeIfNeeded()
        #expect(page.visibility.last == true, "adopted on screen, it shows")
        #expect(!view.awayDrawing.unpaintedExpired, "shown, the next stay out of sight gets the whole bound")
    }

    /// The bound's clock that never ends: the unpainted page keeps drawing out of sight (the behavior before the bound).
    @Test func anUnpaintedPageOutOfSightDrawsWithinItsBound() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        view.awayDrawing.clock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { view.close(); window.close() }
        let host = try #require(window.contentView)
        let parking = PageOffscreenParking()
        host.addSubview(parking)
        parking.fit(to: NSSize(width: 400, height: 300))
        view.frame = parking.bounds
        parking.addSubview(view)
        view.layoutSubtreeIfNeeded()
        #expect(page.visibility.last == true, "a spare paints before it is adopted")
        #expect(view.awayDrawing.unpaintedTimer.isScheduled, "its bound runs while it draws unpainted out of sight")
        #expect(!view.awayDrawing.unpaintedExpired)
    }

    /// The visibility the fake page had when a call reached it.
    @MainActor private final class VisibilityAtCall {
        var visible: Bool?
    }

    /// Whether `condition` holds within about 3 s (the page's frame wait and its visibility pass are tasks).
    private static func settles(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<300 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func anOffscreenPageStartsRenderingWhenItsFirstLayoutGivesItArea() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 600), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { view.close(); window.close() }
        let host = try #require(window.contentView)
        let prewarm = NSView(frame: host.bounds.offsetBy(dx: -100_000, dy: -100_000))
        prewarm.alphaValue = 0
        host.addSubview(prewarm)
        view.frame = .zero
        prewarm.addSubview(view)
        #expect(page.visibility.last == false, "window entry has no page area yet")

        view.frame = prewarm.bounds
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        #expect(page.visibility.last == true, "the full-size reserved page must render before Cmd-N")
        #expect(view.frame.size == host.bounds.size)
        #expect(prewarm.alphaValue == 0)
    }

    /// A route asked for before the Chromium page exists (the composer's Open Cloud… opens a new
    /// Cloud tab at `#/get`) is the one the page loads, not the route the view was made with.
    @Test func aRouteOpenedBeforeChromiumStartsIsTheOneItLoads() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        view.open(route: "/get")
        let start = try #require(view.chromiumStart)
        await start.value
        let page = try #require(hosting.made.first)
        #expect(page.loaded == [descriptor.url(route: "#/get")])
        view.close()
    }

    @Test func aPageThatNeverReachesTheHostReopensInWebKit() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.immediate
        // The deadline fires on its own; the page closes when the view falls back.
        let closed: Bool? = await PageTestWait.value("fallback") { done in
            hosting.onMade = { page in page.onClose = { done(true) } }
            #expect(view.chromiumStart != nil)
        }
        #expect(closed == true)
        #expect(view.engineDecision == .webKit(.chromiumFailed))
        #expect(hosting.made.first?.closed == true)
        #expect(view.chromiumSession == nil)
        #expect(!view.webKitView.isHidden)
        #expect(view.focusView === view.webKitView)
    }

    @Test func aChromiumThatCannotMakeThePageFallsBackAtOnce() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        hosting.fails = true
        let view = try makeView(hosting)
        let start = try #require(view.chromiumStart)
        await start.value
        #expect(view.engineDecision == .webKit(.chromiumFailed))
        #expect(!view.webKitView.isHidden)
    }

    @Test func theWebKitChoiceNeverStartsChromium() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        hosting.preference = .webkit
        let view = try makeView(hosting)
        #expect(view.engineDecision == .webKit(.personChoseWebKit))
        #expect(view.chromiumStart == nil)
        #expect(hosting.made.isEmpty)
        view.close()
    }

    @Test func aLinkToAnotherOriginOpensOutsideThePage() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let opened: URL? = await PageTestWait.value("open") { done in
            view.onOpenExternal = { done($0) }
            page.onEvent?(.devTools(FakeChromiumPage.bindingCall([
                "name": PageChromiumDocumentScripts.navigateHandler,
                "body": ["url": "https://example.com/a", "command": true, "shift": true],
            ])))
        }
        #expect(opened == URL(string: "https://example.com/a"))
        #expect(view.externalLinkModifiers.intersection(.deviceIndependentFlagsMask) == [.command, .shift])
        #expect(page.loaded.count == 1)
        view.close()
    }

    @Test func aShiftMiddleClickDoesNotSynthesizeCommand() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let opened: URL? = await PageTestWait.value("open") { done in
            view.onOpenExternal = { done($0) }
            page.onEvent?(.devTools(FakeChromiumPage.bindingCall([
                "name": PageChromiumDocumentScripts.navigateHandler,
                "body": ["url": "https://example.com/shift-middle", "command": false, "shift": true],
            ])))
        }
        #expect(opened == URL(string: "https://example.com/shift-middle"))
        #expect(view.externalLinkModifiers.intersection(.deviceIndependentFlagsMask) == [.shift])
        view.close()
    }

    @Test func aShiftMiddleClickOnChromiumUsesTheSelectedBrowserInFront() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let router = LinkRouter.shared
        let oldRouting = router.routing
        let oldOpenInCmux = router.openInCmux
        let oldSourceTab = router.sourceTab
        defer {
            router.routing = oldRouting
            router.openInCmux = oldOpenInCmux
            router.sourceTab = oldSourceTab
        }
        router.routing = { .fallback }
        router.sourceTab = { _ in "source-tab" }
        var opened: (URL, Bool, String?)?
        router.openInCmux = { url, background, source in opened = (url, background, source) }

        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        page.onEvent?(.devTools(FakeChromiumPage.bindingCall([
            "name": PageChromiumDocumentScripts.navigateHandler,
            "body": ["url": "https://example.com/shift-middle-router", "command": false, "shift": true],
        ])))

        #expect(opened?.0 == URL(string: "https://example.com/shift-middle-router"))
        #expect(opened?.1 == false, "Shift-middle opens the new tab in front")
        #expect(opened?.2 == "source-tab", "Chromium preserves the clicked page as the source tab")
        #expect(view.externalLinkModifiers.intersection(.deviceIndependentFlagsMask) == [.shift])
        view.close()
    }

    /// A video in a Chromium page asks one byte range at a time: a ranged source gets the request's
    /// Range header and its 206 reaches Chromium with only Content-Range and Accept-Ranges (#34726).
    @Test func aChromiumPageGetsByteRangesFromARangedSource() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let dynamic = PageDescriptor(id: "test.chromium-ranged", resource: "chromium-page", namespaces: [], dynamicPrefixes: ["media"])
        let hosting = FakeChromiumHosting()
        let source = RangedResource()
        let view = try #require(PageWebView(descriptor: dynamic, root: root, routes: [], dynamicResources: source, chromium: hosting))
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let resources = try #require(hosting.made.first?.resources)
        let url = try #require(URL(string: "cmux-page://test.chromium-ranged/media/clip.mov"))
        let slice = await resources(url, "bytes=2-3")
        #expect(slice == PageChromiumResponse(status: 206, mimeType: "video/quicktime", body: Data([2, 3]),
                                              rangeHeaders: ["Content-Range": "bytes 2-3/8", "Accept-Ranges": "bytes"]))
        #expect(source.ranges == ["bytes=2-3"])
        view.close()
    }

    /// A Chromium page asks the host for its dynamic paths, as the WebKit scheme handler does: the
    /// page's source answers a path under one of its prefixes; anything else is a 404 that never
    /// reaches the source.
    @Test func aChromiumPageGetsItsDynamicPathsFromTheHost() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let dynamic = PageDescriptor(id: "test.chromium-dynamic", resource: "chromium-page", namespaces: [], dynamicPrefixes: ["asset"])
        let hosting = FakeChromiumHosting()
        let source = OneResource()
        let view = try #require(PageWebView(descriptor: dynamic, root: root, routes: [], dynamicResources: source, chromium: hosting))
        view.chromiumClock = PageTestClock.never
        #expect(view.engineDecision == .chromium)
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let resources = try #require(page.resources)
        let png = await resources(try #require(URL(string: "cmux-page://test.chromium-dynamic/asset/a.png")), nil)
        #expect(png == PageChromiumResponse(status: 200, mimeType: "image/png", body: Data([1, 2, 3])))
        let typeFromName = await resources(try #require(URL(string: "cmux-page://test.chromium-dynamic/asset/b.json")), nil)
        #expect(typeFromName == PageChromiumResponse(status: 200, mimeType: "application/json", body: Data("{}".utf8)))
        #expect(await resources(try #require(URL(string: "cmux-page://test.chromium-dynamic/asset/none.png")), nil).status == 404)
        #expect(await resources(try #require(URL(string: "cmux-page://test.chromium-dynamic/index.html")), nil).status == 404)
        #expect(await resources(try #require(URL(string: "cmux-page://other.page/asset/a.png")), nil).status == 404)
        #expect(source.asked.map(\.path) == [["a.png"], ["b.json"], ["none.png"]])
        view.close()
    }
}

extension PageWebViewChromiumTests {
    /// A file dragged in from outside onto a Chromium page goes to the host's ``PageWebView/fileDrop``
    /// as it does on the WebKit page: the shim names the drag's files, the host tells the page to
    /// hand the drop over, and the page's drop message opens the first file once.
    @Test func aFileDraggedInFromOutsideOpensInTheHostWhenDropped() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        var opened: [URL] = []
        view.fileDrop = PageFileDrop(accepts: { $0.pathExtension == "png" }) { opened.append($0) }
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let image = URL(fileURLWithPath: "/tmp/a.png")
        let drop = FakeChromiumPage.bindingCall(["name": PageChromiumDocumentScripts.hostDropHandler, "body": [String: String]()])

        let told: Bool? = await PageTestWait.value("host drop on") { done in
            page.onCall = { if Self.hostDrop(in: page) == true { done(true) } }
            page.onEvent?(.filesDragged([image, URL(fileURLWithPath: "/tmp/b.png")]))
        }
        #expect(told == true)
        let first: URL? = await PageTestWait.value("drop") { done in
            view.fileDrop = PageFileDrop(accepts: { $0.pathExtension == "png" }) { opened.append($0); done($0) }
            page.onEvent?(.devTools(drop))
        }
        #expect(first == image)
        // The same drag drops once: a second message (page script can send one) opens nothing.
        page.onEvent?(.devTools(drop))
        await Self.barrier(view, page)
        #expect(opened == [image])

        // A drag the host does not take tells the page to keep it, and its drop message opens nothing.
        let off: Bool? = await PageTestWait.value("host drop off") { done in
            page.onCall = { if Self.hostDrop(in: page) == false { done(true) } }
            page.onEvent?(.filesDragged([URL(fileURLWithPath: "/tmp/a.txt")]))
        }
        #expect(off == true)
        page.onEvent?(.devTools(drop))
        await Self.barrier(view, page)
        #expect(opened == [image])
        view.close()
    }

    /// Returns once the page's messages sent so far reached the host: they are handled in order, so
    /// a link click sent last opens after them.
    private static func barrier(_ view: PageWebView, _ page: FakeChromiumPage) async {
        let opened: URL? = await PageTestWait.value("barrier") { done in
            view.onOpenExternal = { done($0) }
            page.onEvent?(.devTools(FakeChromiumPage.bindingCall([
                "name": PageChromiumDocumentScripts.navigateHandler, "body": ["url": "https://example.com/barrier"],
            ])))
        }
        view.onOpenExternal = nil
        #expect(opened == URL(string: "https://example.com/barrier"))
    }

    /// The last `__cmuxHostDrop(...)` value the host evaluated in `page`, nil when none.
    private static func hostDrop(in page: FakeChromiumPage) -> Bool? {
        let scripts = page.calls.filter { $0.method == "Runtime.evaluate" }.compactMap { $0.params["expression"] as? String }
        guard let last = scripts.last(where: { $0.contains("__cmuxHostDrop") }) else { return nil }
        return last.contains("(true)")
    }
}

extension PageWebViewChromiumTests {
    /// A real key or mouse event in the Chromium page backs the page's calls as the person's gesture,
    /// as one in the WebKit view does.
    @Test func aKeyOrClickInTheChromiumPageIsTheUsersGesture() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        #expect(view.router.userGestureEvent?() == nil)
        let uptime = ProcessInfo.processInfo.systemUptime
        page.onEvent?(.userInput(uptime, press: true))
        #expect(view.lastUserEventUptime == uptime)
        #expect(view.router.userGestureEvent?() == uptime)
        view.close()
    }

    /// #66860: App health times a page's input and reloads a page that has not answered it with a
    /// beat in 10 s; the page's own listener answers only key downs and pointer downs it receives.
    /// A release, a drag or a key the host kept is still the person's gesture, but timed as input it
    /// went unanswered on a resting page, and agent chats and Settings reloaded (blank for a moment)
    /// while the person used them.
    @Test func onlyAPressThePageReceivesIsTimedAsItsInput() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let feed = RecordingHealthFeed()
        view.healthFeed = feed
        let uptime = ProcessInfo.processInfo.systemUptime
        page.onEvent?(.userInput(uptime, press: false))
        #expect(view.lastUserEventUptime == uptime, "a release is still the person's gesture")
        #expect(feed.inputs == 0, "a release reaches no listener of the page: health must not wait for its answer")
        page.onEvent?(.userInput(uptime + 1, press: true))
        #expect(feed.inputs == 1, "a press the page receives is timed")
        page.onEvent?(.filesChosen([]))
        #expect(feed.inputs == 1, "a file chooser's choice is no press")
        view.close()
    }

    /// A right-click in the Chromium page shows the host's menu, built as on the WebKit page: Copy on
    /// a selection, then the host's own rows (``PageWebView/contextMenuEditor``). Chromium hears
    /// the menu closed once, after it closed, also when nothing is shown. The menu pops up on a
    /// later pass of the run loop, never inside the event that asked for it (a CEF pump pass).
    @Test func aRightClickInTheChromiumPageShowsTheHostsMenu() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        var finished = 0
        func rightClick(selection: String) async -> [String]? {
            var shown: [String]?
            view.chromiumMenuPresenter = { menu, _, _ in
                #expect(PageMenuCallout.isRunLoopBlock, "the menu tracked inside the CEF event that asked for it")
                shown = menu.items.map(\.title)
            }
            let before = finished
            page.onEvent?(.contextMenu(PageChromiumContextMenu(location: CGPoint(x: 4, y: 5), selection: selection,
                                                               isEditable: false) { finished += 1 }))
            #expect(finished == before, "Chromium heard the menu closed before it showed")
            await PageMenuCallout.drain { shown != nil }
            return shown
        }

        // The desktop default: Copy on a selection.
        #expect(await rightClick(selection: "hello") == [PageWebView.copyTitle])
        #expect(finished == 1)

        // Nothing selected and no rows: no menu, and Chromium hears it closed at once.
        var shown = 0
        view.chromiumMenuPresenter = { _, _, _ in shown += 1 }
        page.onEvent?(.contextMenu(PageChromiumContextMenu(location: .zero, selection: "", isEditable: false) { finished += 1 }))
        #expect(shown == 0)
        #expect(finished == 2)

        // A host's editor gets the menu with Copy in it and adds its rows.
        view.contextMenuEditor = { menu in
            PageWebView.keepDefaultMenuItems(in: menu)
            menu.addItem(PageWebView.menuItem("Quote") {})
        }
        #expect(await rightClick(selection: "hello") == [PageWebView.copyTitle, "Quote"])
        #expect(finished == 3)
        view.close()
    }

    /// Leo, 2026-11-09: "feel like this should have a copy link button". A right-click on a link in
    /// the Chromium page offers Copy Link, as WebKit's page menu keeps it, and it copies the href.
    @Test func aRightClickOnALinkInTheChromiumPageOffersCopyLink() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        var shown: NSMenu?
        view.chromiumMenuPresenter = { menu, _, _ in shown = menu }
        let link = try #require(URL(string: "https://github.com/manaflow-ai/cmux/commit/50a4e17d"))
        page.onEvent?(.contextMenu(PageChromiumContextMenu(location: .zero, selection: "", isEditable: false, link: link) {}))
        await PageMenuCallout.drain { shown != nil }
        #expect(shown?.items.map(\.title) == [PageWebView.copyLinkTitle])
        #expect(shown?.items.first?.identifier?.rawValue == PageSelectionMenu.copyLinkItem)

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("cmux.test.copyLink.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        PageWebView.copyLink(link, to: pasteboard)
        #expect(pasteboard.string(forType: .string) == link.absoluteString)
        view.close()
    }
}

extension PageWebViewChromiumTests {
    /// A page function runs in the Chromium page as it runs in WebKit: an async function of the
    /// named arguments, its promise awaited and its value returned by value.
    @Test func aPageFunctionRunsInTheChromiumPage() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try makeView(hosting)
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        _ = await view.callPageFunction("return text + selector;", arguments: ["text": "a\"b", "selector": NSNull()])
        let call = try #require(page.calls.last { $0.method == "Runtime.evaluate" })
        #expect(call.params["expression"] as? String == "(async function(selector, text) {\nreturn text + selector;\n}).apply(null, [null,\"a\\\"b\"])")
        #expect(call.params["awaitPromise"] as? Bool == true)
        #expect(call.params["returnByValue"] as? Bool == true)
        view.close()
    }
}

/// A ranged source with one 8-byte clip; it answers every range with bytes 2-3.
@MainActor
private final class RangedResource: PageDynamicResourceSource, PageRangedResourceSource {
    private(set) var ranges: [String?] = []

    func resource(for request: PageResourceRequest) async -> PageResource? { nil }

    func rangedResource(for request: PageResourceRequest, range: String?) async -> PageRangedResource? {
        ranges.append(range)
        return PageRangedResource(status: 206, headers: [
            "Content-Type": "video/quicktime", "Content-Range": "bytes 2-3/8", "Accept-Ranges": "bytes",
            "Content-Security-Policy": "default-src *", "Content-Length": "2",
        ], data: Data([2, 3]))
    }
}

/// A dynamic source with two resources: `a.png` (typed) and `b.json` (typed by its name).
@MainActor
private final class OneResource: PageDynamicResourceSource {
    private(set) var asked: [PageResourceRequest] = []

    func resource(for request: PageResourceRequest) async -> PageResource? {
        asked.append(request)
        switch request.path {
        case ["a.png"]: return PageResource(data: Data([1, 2, 3]), mimeType: "image/png")
        case ["b.json"]: return PageResource(data: Data("{}".utf8))
        default: return nil
        }
    }
}

/// Counts the page view's health reports (the App's feed is AppHealthPageFeed).
@MainActor
private final class RecordingHealthFeed: PageHealthFeed {
    private(set) var visibilityChanges = 0
    func pageBeat(_ page: PageWebView, handled: UInt64, resting: Bool) {}
    var takesRestBeats: Bool { true }
    private(set) var inputs = 0
    func pageInput(_ page: PageWebView) { inputs += 1 }
    func pageVisibilityChanged(_ page: PageWebView) { visibilityChanges += 1 }
    func pageNavigationStarted(_ page: PageWebView) {}
    func pageLoaded(_ page: PageWebView) {}
    func pageLoadFailed(_ page: PageWebView) {}
    func pageCrashed(_ page: PageWebView) {}
    func pageBusy(_ page: PageWebView) {}
    func pageRenderer(_ page: PageWebView, unresponsive: Bool) {}
    func pageClosed(_ page: PageWebView) {}
}
