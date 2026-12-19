import Network
import XCTest

/// Aziz, 2026-12-14: "the pinch to exit the tab in an iOS workspace interferes with a native
/// non-mirrored browser's pinch to zoom capabilities. we should build it like Safari does where if
/// there is no more zoom out the moment the user initiates the pinch then we do the gestured tab
/// exiting via pinch."
///
/// Safari decides when the fingers come down: a page that can still zoom out keeps the whole pinch,
/// even once it reaches its smallest zoom halfway through; only a new pinch on a page already at its
/// smallest zoom goes to the tab grid. `SafariPinchReferenceUITests` records Safari doing it on the
/// same page; `BrowserPinchZoomUITests` checks a web page on this iPhone (its own web view) does the
/// same, and that a terminal's pinch still opens the grid.
///
/// Each step prints a `CMUX_PINCH_ZOOM` line and attaches the screen.
///
///     scripts/ios-live/ios-live test test ui=SafariPinchReferenceUITests,BrowserPinchZoomUITests video
final class BrowserPinchZoomUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    /// Zoomed in, one pinch in that goes past the page's smallest zoom: the page zooms out and stays,
    /// no grid. A new pinch on the page at its smallest zoom then opens the grid.
    @MainActor
    func testZoomedInPinchZoomsPageThenNewPinchOpensGrid() throws {
        let app = launchPage()
        let p = PinchZoomSteps(test: self, app: app, prefix: "web") { Self.gridShown(app) }
        let base = try p.pageReady()

        try p.zoomIn(from: base)
        p.pinchIn(to: 0.2, duration: 0.8)
        p.settle()
        let grid = Self.gridShown(app)
        p.log("zoomed-in pinch-in grid=\(grid) heading=\(p.headingHeight())", !grid)
        p.shot("3-zoomed-in-pinch-in")
        XCTAssertFalse(grid, "a pinch that began on a zoomed-in page opened the tab grid")
        XCTAssertTrue(p.waitForHeading(atMost: base * 1.15), "the page did not zoom back out (heading \(p.headingHeight()) vs \(base))")
        if grid { closeGrid(app) }

        p.pinchIn(to: 0.35, duration: 0.3)
        let opened = waitFor(6) { Self.gridShown(app) }
        p.log("min-zoom pinch-in grid=\(opened)", opened)
        p.shot("4-min-zoom-pinch-in")
        XCTAssertTrue(opened, "a pinch that began at the page's smallest zoom did not open the tab grid")
    }

    /// The quick version: zoomed in, a fast pinch in still belongs to the page, which zooms out.
    /// (A synthesized pinch over 0.12 s reached neither Safari's page nor this app: no step moved.)
    @MainActor
    func testZoomedInQuickPinchStaysOnPage() throws {
        let app = launchPage()
        let p = PinchZoomSteps(test: self, app: app, prefix: "web-quick") { Self.gridShown(app) }
        let base = try p.pageReady()

        try p.zoomIn(from: base)
        p.pinchIn(to: 0.25, duration: 0.25)
        p.settle()
        let grid = Self.gridShown(app)
        p.log("zoomed-in quick pinch-in grid=\(grid)", !grid)
        p.shot("3-zoomed-in-quick-pinch-in")
        XCTAssertFalse(grid, "a quick pinch that began on a zoomed-in page opened the tab grid")
        if grid { closeGrid(app) }
        XCTAssertTrue(p.waitForHeading(atMost: base * 1.15), "the quick pinch did not zoom the page out (heading \(p.headingHeight()) vs \(base))")
    }

    /// A pinch out on a page at its smallest zoom zooms the page (never the grid).
    @MainActor
    func testPinchOutZoomsPage() throws {
        let app = launchPage()
        let p = PinchZoomSteps(test: self, app: app, prefix: "web-out") { Self.gridShown(app) }
        let base = try p.pageReady()
        try p.zoomIn(from: base)
        XCTAssertFalse(Self.gridShown(app), "a pinch out opened the tab grid")
    }

    /// A terminal tab keeps today's pinch: a pinch in opens the grid.
    @MainActor
    func testTerminalPinchOpensGrid() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"]
        app.launch()
        XCTAssertTrue(app.textViews["terminal.composer.field"].waitForExistence(timeout: 30), "the terminal\n\(app.debugDescription)")
        let p = PinchZoomSteps(test: self, app: app, prefix: "terminal") { Self.gridShown(app) }
        pause(1.0)
        p.shot("0-page")
        p.pinchIn(to: 0.35, duration: 0.3)
        let opened = waitFor(6) { Self.gridShown(app) }
        p.log("terminal pinch-in grid=\(opened)", opened)
        p.shot("1-pinch-in")
        XCTAssertTrue(opened, "a pinch on the terminal did not open the tab grid")
    }

    // MARK: Helpers

    @MainActor
    private func launchPage() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_BROWSER_URL"] = PinchZoomPage.dataURL
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-browser-idle"]
        app.launch()
        return app
    }

    @MainActor
    static func gridShown(_ app: XCUIApplication) -> Bool {
        app.buttons["tabs.overview.done"].exists
    }

    @MainActor
    private func closeGrid(_ app: XCUIApplication) {
        let done = app.buttons["tabs.overview.done"]
        guard done.exists else { return }
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: done.frame.maxX - 24, dy: done.frame.midY)).tap()
        _ = waitFor(8) { !Self.gridShown(app) }
        pause(0.8)
    }
}

/// Safari on the same page, the same pinches: the behavior `BrowserPinchZoomUITests` matches.
/// Records what Safari does; asserts only that each step ran (Safari's own answer is the log line).
final class SafariPinchReferenceUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    func testSafariPinchReference() throws {
        let server = try PinchZoomPage.Server()
        defer { server.stop() }
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.terminate()
        safari.launch()
        dismissSafariWelcome(safari)
        XCUIDevice.shared.system.open(server.url)
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 15), "Safari did not open the page")
        dismissSafariWelcome(safari)
        let p = PinchZoomSteps(test: self, app: safari, prefix: "safari") { Self.overviewShown(safari) }
        let base = try p.pageReady()
        p.log("safari tree at page\n\(safari.debugDescription)", true)

        // (a) Zoomed in, one slow pinch in past the smallest zoom.
        try p.zoomIn(from: base)
        p.pinchIn(to: 0.2, duration: 0.8)
        p.settle()
        let a = Self.overviewShown(safari)
        p.log("SAFARI zoomed-in slow pinch-in overview=\(a) heading=\(p.headingHeight()) base=\(base)", true)
        p.shot("3-zoomed-in-pinch-in")
        if a { closeOverview(safari) }

        // (b) A new pinch at the smallest zoom.
        p.pinchIn(to: 0.35, duration: 0.3)
        let b = waitFor(6) { Self.overviewShown(safari) }
        p.log("SAFARI min-zoom pinch-in overview=\(b)", true)
        p.shot("4-min-zoom-pinch-in")
        p.log("safari tree after min pinch\n\(safari.debugDescription)", true)
        if b { closeOverview(safari) }

        // (c) Zoomed in, one quick pinch in.
        _ = p.waitForHeading(atMost: base * 1.15)
        try p.zoomIn(from: base, step: "5")
        p.pinchIn(to: 0.25, duration: 0.25)
        p.settle()
        let c = Self.overviewShown(safari)
        p.log("SAFARI zoomed-in quick pinch-in overview=\(c) heading=\(p.headingHeight())", true)
        p.shot("6-zoomed-in-quick-pinch-in")
        if c { closeOverview(safari) }
        print("CMUX_PINCH_ZOOM SAFARI_SUMMARY zoomed-slow=\(a) min=\(b) zoomed-quick=\(c)")
    }

    /// Safari's tab overview is up: its New Tab button or the grid of tabs shows, the page's address bar does not.
    @MainActor
    static func overviewShown(_ safari: XCUIApplication) -> Bool {
        let newTab = safari.buttons.matching(NSPredicate(format: "label ==[c] 'New Tab' OR identifier ==[c] 'NewTabButton'")).firstMatch
        let grid = safari.collectionViews.matching(NSPredicate(format: "identifier CONTAINS[c] 'TabOverview' OR identifier CONTAINS[c] 'TabSwitcher'")).firstMatch
        return (newTab.exists && newTab.isHittable) || grid.exists
    }

    @MainActor
    private func closeOverview(_ safari: XCUIApplication) {
        let done = safari.buttons.matching(NSPredicate(format: "label ==[c] 'Done'")).firstMatch
        if done.exists, done.isHittable { done.tap() } else {
            let cell = safari.cells.firstMatch
            if cell.exists { cell.tap() }
        }
        _ = waitFor(6) { !Self.overviewShown(safari) }
        pause(1.0)
    }

    @MainActor
    private func dismissSafariWelcome(_ safari: XCUIApplication) {
        for label in ["Continue", "Not Now", "Close", "OK"] {
            let button = safari.buttons[label].firstMatch
            if button.waitForExistence(timeout: 1), button.isHittable { button.tap(); pause(0.6) }
        }
    }
}

/// The steps both suites take on the page: fingers in the middle of the page, away from bars.
@MainActor
struct PinchZoomSteps {
    let test: XCTestCase
    let app: XCUIApplication
    let prefix: String
    let overview: @MainActor () -> Bool

    var heading: XCUIElement {
        app.webViews.staticTexts.matching(NSPredicate(format: "label == %@", PinchZoomPage.heading)).firstMatch
    }

    func headingHeight() -> CGFloat { (try? heading.snapshot())?.frame.height ?? 0 }

    /// The page with its heading, at its first (smallest) zoom; returns the heading's height.
    func pageReady() throws -> CGFloat {
        XCTAssertTrue(heading.waitForExistence(timeout: 30), "\(prefix): the page\n\(app.debugDescription)")
        test.pauseFor(1.5)
        let base = headingHeight()
        log("page heading=\(base)", base > 0)
        shot("0-page")
        return base
    }

    /// Two fingers spread on the page: the page zooms in, no grid.
    func zoomIn(from base: CGFloat, step: String = "1") throws {
        let mid = middle()
        let sent = TwoFingers.pinch(CGPoint(x: mid.x - 45, y: mid.y - 55), CGPoint(x: mid.x + 45, y: mid.y + 55),
                                    to: 2.8, duration: 0.6)
        XCTAssertTrue(sent, "\(prefix): XCTest did not send the pinch out")
        settle()
        let zoomed = headingHeight()
        let ok = zoomed > base * 1.6 && !overview()
        log("zoom-in heading=\(zoomed) base=\(base) overview=\(overview())", ok)
        shot("\(step)-zoomed-in")
        XCTAssertTrue(ok, "\(prefix): the page did not zoom in (heading \(zoomed) vs \(base), overview \(overview()))")
    }

    /// Two fingers far apart on the page closing to `scale` of their distance over `duration`.
    func pinchIn(to scale: CGFloat, duration: TimeInterval) {
        let mid = middle()
        let w = app.windows.firstMatch.frame.width
        let sent = TwoFingers.pinch(CGPoint(x: w * 0.16, y: mid.y - 160), CGPoint(x: w * 0.84, y: mid.y + 160),
                                    to: scale, duration: duration)
        log("pinch-in to \(scale) over \(duration) s sent", sent)
        XCTAssertTrue(sent, "\(prefix): XCTest did not send the pinch in")
    }

    func waitForHeading(atMost height: CGFloat) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while headingHeight() > height, Date() < deadline { test.pauseFor(0.2) }
        return headingHeight() <= height
    }

    func settle() { test.pauseFor(1.6) }

    private func middle() -> CGPoint {
        let f = app.windows.firstMatch.frame
        return CGPoint(x: f.midX, y: f.minY + f.height * 0.48)
    }

    func log(_ what: String, _ ok: Bool) {
        print("CMUX_PINCH_ZOOM \(prefix) \(what): \(ok ? "ok" : "FAIL")")
    }

    func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "pinchzoom-\(prefix)-\(name)"
        attachment.lifetime = .keepAlways
        test.add(attachment)
    }
}

extension XCTestCase {
    /// UI-test pacing (XCTWaiter, no thread sleep).
    @MainActor
    func pauseFor(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }

    @MainActor
    fileprivate func pause(_ seconds: TimeInterval) { pauseFor(seconds) }

    @MainActor
    fileprivate func waitFor(_ seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { pauseFor(0.1) }
        return condition()
    }
}

/// One zoomable page (the default viewport: smallest zoom 1, largest 5), as a data URL for this
/// app's web view and served on the loopback for Safari.
enum PinchZoomPage {
    static let heading = "Pinch reference"

    static let html: String = {
        let rows = (1...14).map { i in
            "<p style=\"background:hsl(\(i * 25),70%,85%);padding:10px;margin:8px 0\">Row \(i): two fingers closing "
                + "zoom this page out until it is at its smallest; only a new pinch then leaves it.</p>"
        }.joined()
        return "<html><head><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>Pinch</title></head>"
            + "<body style=\"font:17px -apple-system;margin:0;padding:110px 16px 120px\"><h1>\(heading)</h1>\(rows)</body></html>"
    }()

    static var dataURL: String {
        "data:text/html;charset=utf-8,\(html.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")"
    }

    /// The page over HTTP on 127.0.0.1 (the simulator shares the host's loopback), every request answered with it.
    final class Server: @unchecked Sendable {
        private let listener: NWListener
        let url: URL

        init() throws {
            let port: NWEndpoint.Port = NWEndpoint.Port(rawValue: UInt16.random(in: 20_000...40_000))!
            listener = try NWListener(using: .tcp, on: port)
            url = URL(string: "http://127.0.0.1:\(port.rawValue)/pinch")!
            let body = Data(PinchZoomPage.html.utf8)
            let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            let response = Data(header.utf8) + body
            listener.newConnectionHandler = { connection in
                connection.start(queue: .global())
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                    connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                }
            }
            let ready = XCTestExpectation(description: "listening")
            listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
            listener.start(queue: .global())
            _ = XCTWaiter.wait(for: [ready], timeout: 5)
        }

        func stop() { listener.cancel() }
    }
}
