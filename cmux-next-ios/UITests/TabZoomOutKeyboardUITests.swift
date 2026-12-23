import XCTest

/// Aziz, 2026-12-04: "when zooming out of a tab in a workspace on iOS the keyboard stays on".
///
/// A workspace tab with its keyboard up, zoomed out to the tab grid: the keyboard goes as the
/// page zooms into its card, for every tab kind and every way the zoom starts (the Tabs button,
/// a pinch). A pinch that is let go before it commits leaves the person on the page, and the
/// keyboard a page holds itself stays up.
///
/// Before cmux#74696, a page whose own view holds the keyboard (the Mac's browser streamed into the
/// tab, a web page's field on this iPhone) kept it up over the grid: nothing on the zoom's way
/// out took it. After it, a pinch still brought the terminal's keyboard back over the grid:
/// UIKit resigned the composer as the pinch started and handed it the keyboard back 70 ms later,
/// when SwiftUI moved the page's view (a probe of `becomeFirstResponder`, 2026-12-05). The agent
/// chat's composer row leaves the page as the zoom starts, so it is the check that the shared
/// exit path changes nothing there.
///
/// Each step prints a `CMUX_ZOOMOUT_KBD` line and attaches the screen.
///
///     scripts/ios-live/ios-live test test ui=TabZoomOutKeyboardUITests video
final class TabZoomOutKeyboardUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    // MARK: Tab kinds

    /// The Mac's browser tab streamed into the phone (`StreamView` holds the keyboard): the kind
    /// that kept its keyboard over the grid.
    @MainActor
    func testStreamedBrowserLight() throws {
        try streamedBrowser(.light)
    }

    @MainActor
    func testStreamedBrowserDark() throws {
        try streamedBrowser(.dark)
    }

    /// A web page on this iPhone (its own WKWebView) with a text field focused.
    @MainActor
    func testLocalWebPageField() throws {
        try localWebPageField("light")
    }

    @MainActor
    func testLocalWebPageFieldDark() throws {
        try localWebPageField("dark")
    }

    /// The terminal: its composer is part of its page, and a pinch's start takes its keyboard for a
    /// moment (UIKit, as the page stops taking touches) and gives it back. On the grid it stays down;
    /// a pinch let go short of the grid leaves it up on the page.
    @MainActor
    func testTerminal() throws {
        try terminal("light")
    }

    @MainActor
    func testTerminalDark() throws {
        try terminal("dark")
    }

    /// The agent chat (its composer is the row above the bar, which leaves at the zoom's start), dark and light.
    @MainActor
    func testAgentChat() throws {
        try agentChat("dark")
    }

    @MainActor
    func testAgentChatLight() throws {
        try agentChat("light")
    }

    /// Back to Workspaces with the keyboard up. A swipe from the left edge let go early leaves the
    /// person in the tab with the keyboard still up; the top bar's Back leaves the workspace, and
    /// the keyboard goes with it.
    @MainActor
    func testBackToWorkspaces() throws {
        let app = launchWorkspace("ws-terminal-idle")
        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the terminal's composer\n\(app.debugDescription)")
        field.tap()
        XCTAssertTrue(waitForKeyboard(app, up: true, timeout: 10), "back: no keyboard")
        dismissKeyboardTip(app)
        pause(0.8)
        shot(app, "back-1-keyboard-up")

        // The edge swipe back, let go a quarter of the way: the pop is cancelled.
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.3))
        edge.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.3)),
                   withVelocity: .slow, thenHoldForDuration: 0.4)
        pause(1.2)
        let stayed = !app.tabBars.firstMatch.exists && field.exists
        let kept = keyboardUp(app)
        log("back", "cancelled-edge-swipe in-tab=\(stayed) keyboard=\(kept)", stayed && kept)
        shot(app, "back-2-cancelled-edge-swipe")
        XCTAssertTrue(stayed, "back: an edge swipe let go early left the workspace")
        XCTAssertTrue(kept, "back: an edge swipe let go early took the keyboard")
        if !kept { field.tap(); _ = waitForKeyboard(app, up: true, timeout: 10) }

        // The navigation bar's Back on a pushed workspace; the kit's own where the page draws it.
        let barBack = app.navigationBars.buttons["BackButton"]
        let back = barBack.exists ? barBack : app.buttons["Back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5) && back.isHittable, "back: Back\n\(app.debugDescription)")
        back.tap()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 10), "back: Workspaces\n\(app.debugDescription)")
        let gone = waitForKeyboard(app, up: false, timeout: 3)
        log("back", "workspaces", gone)
        shot(app, "back-3-workspaces")
        XCTAssertTrue(gone, "back: the keyboard stayed up over Workspaces (\(keyboardFrame(app).map { "\($0)" } ?? "gone"))")
    }

    // MARK: The checks

    @MainActor
    private func streamedBrowser(_ appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        let name = appearance == .dark ? "dark" : "light"
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-browser-events", "resize", "-cmuxMobile.settings.horizontalTabs", "YES",
                                "-devswitch.shell.toolbarPlacement", "top", "-devswitch.browser.keybar", "groups",
                                "-cmuxMobile.settings.appearance", name]
        app.launch()
        let page = app.descendants(matching: .any)["browser.stream"]
        XCTAssertTrue(page.waitForExistence(timeout: 30), "the streamed page\n\(app.debugDescription)")
        let keyboard = app.buttons["browser.keyboard"]
        XCTAssertTrue(keyboard.waitForExistence(timeout: 15), "the page's Keyboard button\n\(app.debugDescription)")
        try zoomOutChecks(app, kind: "streamed-browser-\(name)") {
            let show = app.buttons["browser.keyboard"]
            if show.waitForExistence(timeout: 5), show.isHittable { show.tap() }
        }
    }

    @MainActor
    private func localWebPageField(_ appearance: String) throws {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_BROWSER_URL"] = Self.fieldPage
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-browser-idle",
                                "-cmuxMobile.settings.appearance", appearance]
        app.launch()
        let field = app.webViews.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the web page's field\n\(app.debugDescription)")
        try zoomOutChecks(app, kind: appearance == "dark" ? "web-page-dark" : "web-page") {
            field.tap()
        }
    }

    @MainActor
    private func terminal(_ appearance: String) throws {
        let app = launchWorkspace("ws-terminal-idle", appearance: appearance)
        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the terminal's composer\n\(app.debugDescription)")
        try zoomOutChecks(app, kind: appearance == "dark" ? "terminal-dark" : "terminal") {
            field.tap()
        }
    }

    @MainActor
    private func agentChat(_ appearance: String) throws {
        let app = launchWorkspace("ws-agent-idle", appearance: appearance)
        XCTAssertTrue(tabsButton(app).waitForExistence(timeout: 30), "the agent chat's page\n\(app.debugDescription)")
        try zoomOutChecks(app, kind: "agent-chat-\(appearance)", pinchKeepsKeyboard: false) {
            let collapsed = app.descendants(matching: .any)["agentChat.composer.collapsed"]
            if collapsed.waitForExistence(timeout: 3), collapsed.isHittable { collapsed.tap() }
            let field = app.textViews["chat.composer.field"]
            if field.waitForExistence(timeout: 5), field.isHittable { field.tap() }
        }
    }

    /// On the page with `raise` putting the keyboard up, three times:
    /// 1. a pinch let go before it commits: still the page; the keyboard is still up when the
    ///    page holds it itself (`pinchKeepsKeyboard`);
    /// 2. a pinch to the grid: the grid, the keyboard down;
    /// 3. back on the page, the Tabs button: the grid, the keyboard down.
    @MainActor
    private func zoomOutChecks(_ app: XCUIApplication, kind: String, pinchKeepsKeyboard: Bool = true,
                               raise: () -> Void) throws {
        XCTAssertTrue(tabsButton(app).waitForExistence(timeout: 20), "\(kind): the Tabs button\n\(app.debugDescription)")
        pause(1.0)
        shot(app, "\(kind)-0-page")

        // 1. A pinch let go short of the grid (past the zoom's 0.96 start, short of its 75 % release).
        raiseKeyboard(app, kind: kind, step: "cancelled-pinch", raise: raise)
        let holderBefore = focusHolder(app)
        pinch(app, kind: kind, to: 0.92, duration: 0.2)
        pause(0.6)
        // The zoom springs back to the page. On a busy page its grid can still be mounted (Done in
        // the tree) 1.2 s after the pinch: the dark agent chat on cmux-next-ios-2 (f149f257's run,
        // 2026-12-05), whose screenshot right after showed the page with its keyboard up. So wait
        // for Done to go, up to 5 s; a pinch that opened the grid keeps it there.
        let stillPage = waitForPage(app, timeout: 5)
        let keptKeyboard = pinchKeepsKeyboard ? waitForKeyboard(app, up: true, timeout: 2) : keyboardUp(app)
        log(kind, "cancelled-pinch page=\(stillPage) keyboard=\(keptKeyboard)", stillPage && (keptKeyboard || !pinchKeepsKeyboard))
        shot(app, "\(kind)-2-cancelled-pinch")
        XCTAssertTrue(stillPage, "\(kind): a short pinch let go opened the grid")
        if pinchKeepsKeyboard {
            XCTAssertTrue(keptKeyboard, "\(kind): a pinch let go before the grid took the keyboard")
            // The same field holds the keyboard, and a key typed now lands in it.
            if stillPage && keptKeyboard {
                XCTAssertEqual(focusHolder(app), holderBefore, "\(kind): a pinch let go moved the keyboard to another field")
                let before = focusValue(app)
                app.typeText("q")
                pause(0.4)
                XCTAssertEqual(focusHolder(app), holderBefore, "\(kind): the key after a pinch let go went to another field")
                if let before, let after = focusValue(app) {
                    XCTAssertNotEqual(after, before, "\(kind): the key typed after a pinch let go did not reach \(holderBefore)")
                }
            }
        }
        if !stillPage { closeGrid(app, kind: kind) }

        // 2. A pinch to the grid.
        raiseKeyboard(app, kind: kind, step: "pinch", raise: raise)
        pinch(app, kind: kind, to: 0.35, duration: 0.25)
        try expectGridWithoutKeyboard(app, kind: kind, step: "pinch")
        closeGrid(app, kind: kind)

        // 3. The Tabs button.
        raiseKeyboard(app, kind: kind, step: "tabs", raise: raise)
        // Back on the page from the grid: a key typed reaches the field that holds the keyboard.
        if keyboardUp(app) {
            let holder = focusHolder(app), before = focusValue(app)
            app.typeText("q")
            pause(0.4)
            XCTAssertEqual(focusHolder(app), holder, "\(kind): the key typed back from the grid went to another field")
            if let before, let after = focusValue(app) {
                XCTAssertNotEqual(after, before, "\(kind): the key typed back from the grid did not reach \(holder)")
            }
        }
        let tabs = tabsButton(app)
        XCTAssertTrue(tabs.exists && tabs.isHittable, "\(kind): the Tabs button above the keyboard\n\(app.debugDescription)")
        tabs.tap()
        try expectGridWithoutKeyboard(app, kind: kind, step: "tabs")
        closeGrid(app, kind: kind)
        shot(app, "\(kind)-9-back-on-page")
    }

    @MainActor
    private func raiseKeyboard(_ app: XCUIApplication, kind: String, step: String, raise: () -> Void) {
        if !keyboardUp(app) { raise() }
        let up = waitForKeyboard(app, up: true, timeout: 10)
        dismissKeyboardTip(app)
        pause(0.8)
        log(kind, "\(step) keyboard-up", up)
        shot(app, "\(kind)-1-\(step)-keyboard-up")
        XCTAssertTrue(up, "\(kind) \(step): the keyboard did not come up\n\(app.debugDescription)")
    }

    /// The grid shows, and once its zoom has settled no keyboard is left on screen. A keyboard that
    /// goes and comes back (a page taking it again) fails too: the screen is sampled for 3 s from
    /// the zoom's start, and each sample (keyboard, grid, what holds the keyboard) is attached.
    @MainActor
    private func expectGridWithoutKeyboard(_ app: XCUIApplication, kind: String, step: String) throws {
        let start = Date()
        var samples: [String] = []
        var opened = false, down = false
        while Date().timeIntervalSince(start) < 3 || !opened, Date().timeIntervalSince(start) < 10 {
            opened = gridShown(app)
            down = !keyboardUp(app)
            // Focus inside a web page's own content (its DOM's focused input) is marked `web`: the page
            // keeps it at the tip too (TIP-kbweb), with the keyboard down.
            let inWeb = app.webViews.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true")).count > 0
            samples.append(String(format: "%.2f s  grid=%@  keyboard=%@  focus=%@%@", Date().timeIntervalSince(start),
                                  opened ? "yes" : "no", down ? "down" : "UP", focusHolder(app), inWeb ? " web" : ""))
        }
        let trace = XCTAttachment(string: samples.joined(separator: "\n"))
        trace.name = "zoomout-trace-\(kind)-\(step)"
        trace.lifetime = .keepAlways
        add(trace)
        log(kind, "\(step) grid=\(opened) keyboard=\(down ? "down" : "UP \(keyboardFrame(app).map { "\($0)" } ?? "gone")")", opened && down)
        shot(app, "\(kind)-3-\(step)-grid")
        XCTAssertTrue(opened, "\(kind) \(step): the grid did not open\n\(app.debugDescription)")
        XCTAssertTrue(down, "\(kind) \(step): the keyboard stayed up over the grid (\(keyboardFrame(app).map { "\($0)" } ?? "gone")); held by \(focusHolder(app))")
        // No native field of the page under the grid takes the keyboard while the grid shows: the page
        // no longer has its touches turned off around it, only the stage's own hit test. A web page's
        // own focused input (`web`) is the page's DOM state, not a responder holding the keyboard.
        // From 1.5 s on: the zoom has settled by then, and the field it started from has let go.
        let focused = samples.filter { sample in
            let t = Double(sample.split(separator: " ").first ?? "") ?? 0
            return t >= 1.5 && sample.contains("grid=yes") && !sample.hasSuffix("focus=none") && !sample.hasSuffix(" web")
        }
        XCTAssertEqual(focused, [], "\(kind) \(step): a field held the keyboard while the grid showed")
    }

    /// The value of the element that holds the keyboard, when it reads as text.
    @MainActor
    private func focusValue(_ app: XCUIApplication) -> String? {
        guard let holder = try? app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch.snapshot()
        else { return nil }
        return holder.value as? String
    }

    /// The element that holds the keyboard, as `type identifier` ("none" when none does).
    @MainActor
    private func focusHolder(_ app: XCUIApplication) -> String {
        // A snapshot, not the element: the keyboard can go between a query and its read.
        guard let holder = try? app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch.snapshot()
        else { return "none" }
        return "\(holder.elementType.rawValue) \(holder.identifier.isEmpty ? holder.label : holder.identifier)"
    }

    /// Back to the page from the grid: Done (bottom right), the way TabZoomFrameTimeUITests taps it.
    @MainActor
    private func closeGrid(_ app: XCUIApplication, kind: String) {
        guard let done = grid(app) else { return }
        let frame = done.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.maxX - 24, dy: frame.midY)).tap()
        let deadline = Date().addingTimeInterval(8)
        while gridShown(app), Date() < deadline { pause(0.1) }
        XCTAssertFalse(gridShown(app), "\(kind): Done did not close the grid\n\(app.debugDescription)")
        pause(0.8)
    }

    // MARK: Helpers

    /// A sample page with one text field, for a web view on this iPhone.
    static let fieldPage: String = {
        let html = """
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1"></head>\
        <body style="font:20px -apple-system;padding:96px 20px 0"><p>Zoom out with the keyboard up</p>\
        <input id="q" placeholder="Type here" style="font-size:20px;width:100%;padding:10px"></body></html>
        """
        let encoded = html.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return "data:text/html;charset=utf-8,\(encoded)"
    }()

    @MainActor
    private func launchWorkspace(_ demo: String, appearance: String = "light") -> XCUIApplication {
        // The system's appearance too, so the keyboard matches the app.
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", demo,
                                "-cmuxMobile.settings.appearance", appearance]
        app.launch()
        return app
    }

    @MainActor
    private func tabsButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
    }

    /// The grid's Done in its bottom bar, when the grid is up and nothing covers it.
    @MainActor
    private func grid(_ app: XCUIApplication) -> XCUIElement? {
        let done = app.buttons["tabs.overview.done"]
        return done.exists && done.isHittable ? done : nil
    }

    /// The grid is up (its Done exists), whether or not a keyboard covers its bottom bar.
    @MainActor
    private func gridShown(_ app: XCUIApplication) -> Bool {
        app.buttons["tabs.overview.done"].exists
    }

    /// Two fingers on the page, between the top bar and the bars above the keyboard, closing to
    /// `scale` of their distance over `duration` and let go.
    @MainActor
    private func pinch(_ app: XCUIApplication, kind: String, to scale: CGFloat, duration: TimeInterval) {
        let screen = app.windows.firstMatch.frame
        let top = tabsButton(app).frame.maxY + 50
        let a = CGPoint(x: screen.width * 0.2, y: top)
        let b = CGPoint(x: screen.width * 0.8, y: top + 230)
        if keyboardUp(app), let keyboard = keyboardFrame(app) {
            XCTAssertLessThan(b.y, keyboard.minY - 60, "\(kind): the pinch reaches the keyboard's bars")
        }
        let sent = TwoFingers.pinch(a, b, to: scale, duration: duration)
        log(kind, "pinch to \(scale) from \(a) \(b) sent", sent)
        XCTAssertTrue(sent, "\(kind): XCTest did not send the two-finger pinch")
        pause(0.2)
    }

    @MainActor
    private func keyboardUp(_ app: XCUIApplication) -> Bool {
        guard let frame = keyboardFrame(app) else { return false }
        return frame.height > 1 && frame.minY < app.windows.firstMatch.frame.maxY - 1
    }

    /// The keyboard's frame, nil with none. Read from a snapshot: a keyboard that goes between
    /// an `exists` and a `frame` failed the test ("No matches found ... Keyboard", fix run 7).
    @MainActor
    private func keyboardFrame(_ app: XCUIApplication) -> CGRect? {
        (try? app.keyboards.firstMatch.snapshot())?.frame
    }

    @MainActor
    private func waitForKeyboard(_ app: XCUIApplication, up: Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while keyboardUp(app) != up, Date() < deadline { pause(0.1) }
        return keyboardUp(app) == up
    }

    /// The page again, the grid's Done gone, within `timeout`.
    @MainActor
    private func waitForPage(_ app: XCUIApplication, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while gridShown(app), Date() < deadline { pause(0.1) }
        return !gridShown(app)
    }

    /// A fresh simulator covers its first letter keyboard with the system's one-time
    /// slide-to-type tip: dismissed so the keyboard shows as a person sees it.
    @MainActor
    private func dismissKeyboardTip(_ app: XCUIApplication) {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 0.3), button.isHittable {
                button.tap()
                pause(0.6)
                return
            }
        }
    }

    private func log(_ kind: String, _ what: String, _ ok: Bool) {
        print("CMUX_ZOOMOUT_KBD \(kind) \(what): \(ok ? "ok" : "FAIL") t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "zoomout-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// UI-test pacing between steps (XCTWaiter, no thread sleep).
    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }
}

/// Two fingers at exact points on the screen, sent the way `XCUIElement.pinch(withScale:velocity:)`
/// sends its own: one `XCSynthesizedEventRecord` of two `XCPointerEventPath`s, through the
/// device's event synthesizer (XCTest's own classes, reached by name: XCUIAutomation has no public
/// call for it). `pinch(withScale:velocity:)` puts its fingers near the element's corners, so on a
/// page with the keyboard up the lower one comes down on the keyboard, which is not the app's: the
/// app sees one finger, no pinch (the first run of this suite, 2026-12-04).
enum TwoFingers {
    private typealias RecordInit = @convention(c) (Unmanaged<AnyObject>, Selector, NSString, Int) -> Unmanaged<AnyObject>?
    private typealias TouchInit = @convention(c) (Unmanaged<AnyObject>, Selector, CGPoint, Double) -> Unmanaged<AnyObject>?
    private typealias Move = @convention(c) (AnyObject, Selector, CGPoint, Double) -> Void
    private typealias Lift = @convention(c) (AnyObject, Selector, Double) -> Void
    private typealias Add = @convention(c) (AnyObject, Selector, AnyObject) -> Void
    /// XCTest keeps the completion and calls it later on its own queue: `@escaping` (a block a
    /// call keeps traps as "non-escaping closure has escaped") and `@Sendable` (not the main actor's).
    private typealias Synthesize = @convention(c) (AnyObject, Selector, AnyObject, @escaping @convention(block) @Sendable () -> Void) -> Unmanaged<AnyObject>?

    /// Fingers down at `a` and `b`, closing on their midpoint to `scale` of their distance over
    /// `duration`, held still `hold` seconds, then up. Returns whether XCTest took and ran the gesture.
    @MainActor
    static func pinch(_ a: CGPoint, _ b: CGPoint, to scale: CGFloat, duration: TimeInterval, hold: TimeInterval = 0) -> Bool {
        let device = XCUIDevice.shared
        let synthesizerName = NSSelectorFromString("eventSynthesizer")
        guard let recordClass = NSClassFromString("XCSynthesizedEventRecord"),
              let pathClass = NSClassFromString("XCPointerEventPath"),
              device.responds(to: synthesizerName),
              let synthesizer = device.perform(synthesizerName)?.takeUnretainedValue(),
              let synthesizerClass = object_getClass(synthesizer),
              case let (recordInit, recordInitName)? = method(recordClass, "initWithName:interfaceOrientation:", as: RecordInit.self),
              case let (add, addName)? = method(recordClass, "addPointerEventPath:", as: Add.self),
              case let (touchInit, touchInitName)? = method(pathClass, "initForTouchAtPoint:offset:", as: TouchInit.self),
              case let (move, moveName)? = method(pathClass, "moveToPoint:atOffset:", as: Move.self),
              case let (lift, liftName)? = method(pathClass, "liftUpAtOffset:", as: Lift.self),
              case let (synthesize, synthesizeName)? = method(synthesizerClass, "synthesizeEvent:completion:", as: Synthesize.self),
              let record = make(recordClass, { recordInit($0, recordInitName, "zoom-out pinch" as NSString, 1) })
        else { return false }

        let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        let settle = 0.05
        let steps = 12
        for start in [a, b] {
            guard let path = make(pathClass, { touchInit($0, touchInitName, start, 0) }) else { return false }
            move(path, moveName, start, settle)
            for step in 1...steps {
                let t = CGFloat(step) / CGFloat(steps)
                let s = 1 - (1 - scale) * t
                let point = CGPoint(x: mid.x + (start.x - mid.x) * s, y: mid.y + (start.y - mid.y) * s)
                move(path, moveName, point, settle + duration * Double(t))
            }
            lift(path, liftName, settle + duration + hold)
            add(record, addName, path)
        }

        let done = XCTestExpectation(description: "pinch sent")
        _ = synthesize(synthesizer, synthesizeName, record) { done.fulfill() }
        return XCTWaiter.wait(for: [done], timeout: 10 + duration + hold) == .completed
    }

    private static func method<T>(_ cls: AnyClass, _ name: String, as _: T.Type) -> (T, Selector)? {
        let selector = NSSelectorFromString(name)
        guard class_respondsToSelector(cls, selector), let imp = class_getMethodImplementation(cls, selector) else { return nil }
        return (unsafeBitCast(imp, to: T.self), selector)
    }

    /// alloc, then the class's own init: the init takes the instance it is sent (one retain
    /// handed over) and returns one retained.
    private static func make(_ cls: AnyClass, _ initialize: (Unmanaged<AnyObject>) -> Unmanaged<AnyObject>?) -> AnyObject? {
        guard let instance = class_createInstance(cls, 0).map({ $0 as AnyObject }) else { return nil }
        return initialize(Unmanaged.passRetained(instance))?.takeRetainedValue()
    }
}
